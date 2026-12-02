;;; arc-chat.el --- one buffer per agent session, on arc-shell -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; The chat buffer is a view of one `arc-session'.  It reads the session's
;; public slots and subscribes to `arc-session-events-functions'; it never
;; calls a backend and never reads the session's `state'.  Actions go
;; through `arc-session-send', `-cancel', `-steer' and `-answer', so the
;; buffer works the same on any backend.
;;
;; The buffer is an `arc-shell' buffer, as agent-shell's is a shell-maker
;; one: `arc-chat-mode' comes from `arc-shell-define-major-mode', and the
;; prompt, its input ring and history search are arc-shell's.  The prompt
;; is the backend's name, as agent-shell's is: "Claude> ", "Pi> ".
;;
;; The session owns the turn.  Many `user' entries never pass through the
;; prompt: crew sends and steers, queued prompts sent when a turn ends, and
;; `session/load' replay.  So RET only hands the typed text to
;; `arc-session-send' and draws nothing, and the event wiring draws every
;; `user' entry, whatever sent it, the way comint's echo looks: the prompt
;; string, the input, and arc-shell's hidden end-of-prompt marker.
;; arc-shell's busy flag follows the session's status, and arc-shell's own
;; request ids and finish callbacks are not used.
;;
;; The prompt stays at the end of the buffer for the whole turn, as with
;; agent-shell's persistent prompt.  Every entry is drawn above it, so text
;; typed there while a reply streams stays where it is.  An agent reply
;; arrives as many small updates, so an update redraws only its own entry,
;; found by its `arc-entry-id' text property.
;;
;; Permission keys (`y', `a', `n') sit in a `keymap' text property on the
;; permission entry, so they are active only there and typing the same
;; letters in the prompt inserts them.  A conflict entry (an agent's write
;; over unsaved edits) has `k', `t' and `d' the same way, and a tool entry
;; `TAB'.  These drawings are interim: agent-shell's replace them.
;;
;; The subscriber runs unprotected inside the session's own transitions, so
;; a drawing error here must not escape: it is reported with `message' and
;; the session carries on.

;;; Code:

(require 'cl-lib)
(require 'comint)
(require 'diff)
(require 'diff-mode)
(require 'arc-faces)
(require 'arc-markdown)
(require 'arc-session)
(require 'arc-shell)

(defvar-local arc-chat--session nil "The session this buffer shows.")
(defvar-local arc-chat--starts nil
  "Hash table from entry id to a marker at the start of its drawing.
Markers advance on insertion, so an entry redrawn just before another
pushes the other's start along; `arc-chat--render' resets its own.")
(defvar-local arc-chat--open nil "Hash table of the ids of expanded entries.")
(defvar-local arc-chat--fence-cache nil
  "Hash table from (LANG . CODE) to fontified text of closed code blocks.")
(defvar-local arc-chat--subscriber nil "This buffer's function on the events hook.")

(defvar arc-chat-before-send-hook nil
  "Hook run in the chat buffer before its prompt text is sent or steered.")

(defconst arc-chat--lang-modes
  '(("elisp" . emacs-lisp-mode) ("el" . emacs-lisp-mode)
    ("python" . python-mode) ("py" . python-mode)
    ("sh" . sh-mode) ("bash" . sh-mode) ("shell" . sh-mode)
    ("js" . js-mode) ("javascript" . js-mode) ("json" . js-json-mode)
    ("c" . c-mode) ("c++" . c++-mode) ("cpp" . c++-mode)
    ("rust" . rust-mode) ("go" . go-mode) ("ruby" . ruby-mode) ("rb" . ruby-mode)
    ("yaml" . yaml-mode) ("yml" . yaml-mode) ("toml" . conf-toml-mode)
    ("nix" . nix-mode) ("sql" . sql-mode) ("css" . css-mode) ("html" . html-mode))
  "Fence languages and the major mode that fontifies each.
A fixed allow-list, so its modes are trusted without the derivation check
in `arc-chat--lang-mode', which fails for an autoloaded mode that is not
loaded yet.  A mode that is not installed is skipped, as `fboundp' finds.")

;;;; Drawing

(defun arc-chat--lang-mode (lang)
  "Return the major mode to fontify a fence tagged LANG, or nil.
LANG comes from agent text, so it is not trusted to name any function.
A mode named in `arc-chat--lang-modes' is allowed.  Any other must be
derived from `prog-mode', `conf-mode' or `text-mode'.  A bound symbol is
a minor mode (`server-mode' and `display-time-mode' would act on the whole
session), and modes such as `dired-mode' need a real buffer."
  (when (string-match-p "\\`[[:alnum:]_+-]+\\'" lang)
    (let* ((listed (cdr (assoc lang arc-chat--lang-modes)))
           (mode (or listed (intern-soft (concat lang "-mode")))))
      (and mode (fboundp mode) (not (boundp mode))
           (or listed
               (provided-mode-derived-p mode '(prog-mode conf-mode text-mode)))
           mode))))

(defun arc-chat--fontify (code lang)
  "Return CODE fontified with the major mode for fence language LANG.
Return CODE unchanged when LANG names no allowed mode or fontifying fails."
  (if-let* ((mode (arc-chat--lang-mode lang)))
      (condition-case nil
          (with-temp-buffer
            (insert code)
            ;; `delay-mode-hooks' keeps the major mode's own hook from
            ;; running in a buffer that lives for one call.
            (delay-mode-hooks (funcall mode))
            (font-lock-ensure)
            (buffer-string))
        (error code))
    code))

(defun arc-chat--fontify-closed (code lang)
  "Return `arc-chat--fontify' of CODE and LANG, cached for this buffer.
A reply streams in as many updates and each redraws the whole entry, so
a block that is already closed must not be fontified again."
  (let ((key (cons lang code)))
    (or (gethash key arc-chat--fence-cache)
        (puthash key (arc-chat--fontify code lang) arc-chat--fence-cache))))

(defun arc-chat--insert-text (text)
  "Insert TEXT, fontifying each fenced code block.
A fence that is not closed yet, as in a reply still streaming, runs to
the end of TEXT and is not cached."
  (let ((text (string-trim-right text))
        (pos 0))
    (while (string-match (rx bol "```" (group (* (not (any "\n")))) "\n") text pos)
      ;; Read the match data now: fontifying runs other regexps.
      (let* ((fence-start (match-beginning 0))
             (lang (string-trim (match-string 1 text)))
             (code-start (match-end 0))
             (close (string-match (rx bol "```" (* blank) eol) text code-start))
             (after (if close (min (length text) (1+ (match-end 0))) (length text)))
             (code (substring text code-start close)))
        (insert (substring text pos fence-start))
        (insert (if close
                    (arc-chat--fontify-closed code lang)
                  (arc-chat--fontify code lang)))
        (setq pos after)))
    (insert (substring text pos))))

(defun arc-chat--diff (item)
  "Return the diff of content ITEM, a (:type \"diff\" ...) plist, as a string.
`diff-no-select' compares buffers or files, so the two texts go into
temporary buffers.  Its own header names those buffers, so the output
starts at the first hunk and the entry's path is put in its place."
  (let ((old (generate-new-buffer " *arc-chat-old*"))
        (new (generate-new-buffer " *arc-chat-new*"))
        (path (or (plist-get item :path) "")))
    (unwind-protect
        (progn
          (with-current-buffer old (insert (or (plist-get item :oldText) "")))
          (with-current-buffer new (insert (or (plist-get item :newText) "")))
          (with-current-buffer (diff-no-select old new "-u" t (generate-new-buffer " *arc-chat-diff*"))
            (unwind-protect
                (progn
                  (font-lock-ensure)
                  (goto-char (point-min))
                  (concat (propertize path 'face 'diff-file-header) "\n"
                          (if (re-search-forward "^@@" nil t)
                              (buffer-substring (line-beginning-position) (point-max))
                            "(no changes)\n")))
              (kill-buffer))))
      (kill-buffer old)
      (kill-buffer new))))

(defun arc-chat--insert-content (item)
  "Insert the tool content ITEM: a diff, or text."
  (let ((type (plist-get item :type)))
    (cond
     ((equal type "diff") (insert (string-trim-right (arc-chat--diff item))))
     ((equal type "text") (insert (or (plist-get item :text) "")))
     ;; ACP wraps text as (:type "content" :content (:type "text" ...)).
     ((plist-get item :content)
      (arc-chat--insert-content (plist-get item :content))))))

(defvar arc-chat--tool-map
  (define-keymap "TAB" #'arc-chat-toggle)
  "Keys of a tool entry, attached to its text.")

(defun arc-chat--insert-tool (entry)
  "Insert tool ENTRY: one line, and its content when it is expanded."
  (let ((open (gethash (plist-get entry :id) arc-chat--open))
        (start (point)))
    (insert (string-join
             (delq nil (list (if open "▾" "▸")
                             (plist-get entry :kind)
                             (plist-get entry :title)
                             (plist-get entry :status)))
             " "))
    (when open
      (dolist (item (append (plist-get entry :content) nil))
        (insert "\n")
        (arc-chat--insert-content item)))
    (put-text-property start (point) 'keymap arc-chat--tool-map)))

(defvar arc-chat--permission-map
  (define-keymap
    "y" #'arc-chat-allow
    "a" #'arc-chat-always
    "n" #'arc-chat-deny)
  "Keys of a pending permission entry, attached to its text.")

(defun arc-chat--insert-permission (entry)
  "Insert permission ENTRY, with key hints only while it is unanswered."
  (let ((answer (plist-get entry :answer))
        (title (or (plist-get entry :title) "permission")))
    (if answer
        (insert (propertize (format "✓ %s  (%s)" title answer) 'face 'shadow))
      (insert (propertize (format "? %s  [y]es [n]o [a]lways" title)
                          'face 'warning
                          'keymap arc-chat--permission-map)))))

(defvar arc-chat--conflict-map
  (define-keymap
    "k" #'arc-chat-conflict-keep
    "t" #'arc-chat-conflict-take
    "d" #'arc-chat-conflict-diff)
  "Keys of a pending conflict entry, attached to its text.")

(defun arc-chat--insert-conflict (entry)
  "Insert conflict ENTRY, with key hints only while it is unanswered."
  (let ((answer (plist-get entry :answer))
        (path (or (plist-get entry :path) "")))
    (if answer
        (insert (propertize (format "✓ %s  (%s)" path answer) 'face 'shadow))
      (insert (propertize (if (plist-get entry :after-the-fact)
                              (format "? the agent wrote %s, which has your unsaved edits  [k]eep mine, saving over it [t]ake theirs [d]iff" path)
                            (format "? the agent wants to write %s, which has unsaved edits or changed on disk  [k]eep mine [t]ake theirs [d]iff"
                                    path))
                          'face 'warning
                          'keymap arc-chat--conflict-map)))))

(defvar arc-chat--proposal-map
  (define-keymap
    "RET" #'arc-chat-proposal-diff
    "a" #'arc-chat-proposal-approve
    "A" #'arc-chat-proposal-apply)
  "Keys of a proposal entry, attached to its text.")

(defun arc-chat--proposal-applicable-p (entry)
  "Return non-nil when proposal ENTRY may be applied now."
  (let ((status (plist-get (plist-get entry :verdict) :status)))
    (and (or (equal status "accepted")
             (and (equal status "needs-you") (plist-get entry :approved)))
         (not (plist-get entry :superseded))
         (not (plist-get entry :applied)))))

(defun arc-chat--insert-proposal (entry)
  "Insert proposal ENTRY: its files, gate verdict, note and the keys that apply."
  (let* ((v (plist-get entry :verdict))
         (status (plist-get v :status))
         (before (car (plist-get v :before)))
         (after (car (plist-get v :after)))
         (keys (concat
                "[RET] view diff"
                (and (equal status "needs-you")
                     (not (plist-get entry :approved))
                     (not (plist-get entry :superseded))
                     (not (plist-get entry :applied))
                     "  [a]pprove")
                (and (arc-chat--proposal-applicable-p entry)
                     "  [A] apply + reload")))
         (start (point)))
    (insert (propertize "── proposal to ARC ─────────────────────────────" 'face 'bold)
            "\n "
            (mapconcat #'identity (plist-get entry :files) ", ")
            "  "
            (if (equal status "gating")
                (format "gating (%s)…" (plist-get v :stage))
              (concat (format "static %s · test %s" (plist-get v :static) (plist-get v :test))
                      (and before after (format " · score %s -> %s" before after))
                      "  " (or status ""))))
    (when-let* ((note (plist-get v :note))
                ((not (string-empty-p note))))
      (insert "\n " (propertize (car (split-string note "\n")) 'face 'shadow)))
    (insert "\n ")
    (cond ((plist-get entry :applied)
           (insert (propertize (format "✓ applied as %s" (plist-get entry :applied)) 'face 'shadow)))
          ((plist-get entry :superseded)
           (insert (propertize "superseded by a newer proposal" 'face 'shadow)))
          (t (insert keys)))
    (put-text-property start (point) 'keymap arc-chat--proposal-map)))

(defun arc-chat--insert-plan (entry)
  "Insert plan ENTRY as a list of its items."
  (insert "Plan")
  ;; `:entries' is a vector: see "Entries" in arc-session.el.
  (dolist (item (append (plist-get entry :entries) nil))
    (insert (format "\n  [%s] %s" (or (plist-get item :status) "pending")
                    (or (plist-get item :content) "")))))

(defun arc-chat--insert-user (entry)
  "Insert user ENTRY as comint echoes a submitted input.
That is the prompt, the input, a newline, arc-shell's hidden
end-of-prompt marker and another newline, as arc-shell leaves them."
  (insert (propertize (arc-shell-prompt arc-shell--config)
                      'font-lock-face '(comint-highlight-prompt comint-highlight-prompt)
                      'field 'output)
          (propertize (or (plist-get entry :text) "")
                      'font-lock-face 'comint-highlight-input)
          "\n"
          (propertize "<arc-shell-end-of-prompt>"
                      'arc-shell--marker t
                      'invisible (not arc-shell--show-invisible-markers)
                      'field 'output)
          (propertize "\n" 'field 'output)))

(defun arc-chat--draw (entry)
  "Insert the text of ENTRY at point, by type."
  (let ((text (or (plist-get entry :text) "")))
    (pcase (plist-get entry :type)
      ('agent (arc-chat--insert-text text))
      ('thought (insert (propertize (string-trim-right text) 'face 'shadow)))
      ('notice (insert (propertize (string-trim-right text) 'face 'shadow)))
      ('tool (arc-chat--insert-tool entry))
      ('plan (arc-chat--insert-plan entry))
      ('permission (arc-chat--insert-permission entry))
      ('conflict (arc-chat--insert-conflict entry))
      ('proposal (arc-chat--insert-proposal entry))
      (_ (insert (format "%S" entry))))))

(defun arc-chat--print (entry)
  "Insert ENTRY at point: a user echo, or another entry and a blank line.
An error while drawing leaves a one-line stand-in, so the entry always
has text and later updates of it can draw it properly."
  (if (eq (plist-get entry :type) 'user)
      (arc-chat--insert-user entry)
    (let ((start (point)))
      (condition-case err
          (arc-chat--draw entry)
        (error
         (delete-region start (point))
         (insert (propertize (format "[could not draw this entry: %s]"
                                     (error-message-string err))
                             'face 'error))))
      (insert "\n\n")
      (put-text-property start (point) 'field 'output))))

(defun arc-chat--entry-end (start)
  "Return the end of the entry drawing that begins at START."
  (next-single-property-change start 'arc-entry-id nil
                               (marker-position (car comint-last-prompt))))

(defun arc-chat--reset-undo-history ()
  "Reset `buffer-undo-list' to undo the prompt's input only.
As `agent-shell--reset-undo-history': undo entries hold positions that
text drawn above the prompt makes stale, and everything but the input is
output, so the history becomes one insertion of the whole input, or
nothing when the input is empty.  No-op where undo is disabled."
  (unless (eq buffer-undo-list t)
    (setq buffer-undo-list
          (when-let* (((arc-chat--live-prompt-p))
                      (input-start (arc-chat--input-start))
                      ((< input-start (point-max))))
            (list (cons input-start (point-max)))))))

(defun arc-chat--render (entry)
  "Draw ENTRY above the prompt, or redraw it in place once it is drawn.
Text typed at the prompt is left alone, and point keeps its place: its
offset inside the entry, or its place in the text around it.  The edit
is not recorded for undo, and the undo history is reset to the input,
whose recorded positions it made stale."
  (let* ((id (plist-get entry :id))
         (start (gethash id arc-chat--starts))
         (prompt (car comint-last-prompt))
         (type (marker-insertion-type prompt))
         (inhibit-read-only t))
    (save-restriction
      (widen)
      (let* ((from (if start (marker-position start) (marker-position prompt)))
             (to (if start (arc-chat--entry-end from) from))
             (offset (and (<= from (point)) (< (point) to) (- (point) from)))
             (here (copy-marker (point) (>= (point) to)))
             (buffer-undo-list t))
        ;; The prompt and what is typed after it move down past new text.
        (set-marker-insertion-type prompt t)
        (unwind-protect
            (progn
              (delete-region from to)
              (goto-char from)
              (arc-chat--print entry)
              (setq to (point))
              (add-text-properties from to `(arc-entry-id ,id read-only t
                                             front-sticky (read-only)
                                             rear-nonsticky t))
              (if start
                  (set-marker start from)
                (puthash id (copy-marker from t) arc-chat--starts)))
          (set-marker-insertion-type prompt type)
          (goto-char (if offset (min (+ from offset) to) here))
          (set-marker here nil))))
    ;; Outside the binding of `buffer-undo-list' above, which would
    ;; swallow the reset.
    (arc-chat--reset-undo-history)))

;;;; Header

(defun arc-chat--header ()
  "Return the header line: backend, status and, when it has one, mode."
  (let* ((s arc-chat--session)
         (backend (arc-session-backend s)))
    (string-join (delq nil (list (arc-backend-name backend)
                                 (symbol-name (arc-session-status s))
                                 (arc-backend-mode backend s)))
                 " · ")))

;;;; Events

(defun arc-chat--live-prompt-p ()
  "Return non-nil when the last prompt is live: only input follows it.
As `agent-shell--live-input-prompt-p': output after it would make it a
stale prompt, and the next one has to be printed."
  (when-let* ((prompt comint-last-prompt)
              (end (marker-position (cdr prompt)))
              ((< (marker-position (car prompt)) end)))
    (not (text-property-any end (point-max) 'field 'output))))

(defun arc-chat--follow-status ()
  "Make arc-shell's busy flag follow the session's status.
`working' sets it.  Any other status clears it and brings the prompt
back, as `agent-shell--finish-output' does: a live prompt is kept, so
only `arc-shell-finish-output-hook' runs."
  (if (eq (arc-session-status arc-chat--session) 'working)
      (setq arc-shell--busy t)
    (setq arc-shell--busy nil)
    (unless (arc-chat--live-prompt-p)
      (arc-shell--output-filter (arc-shell--process)
                                (arc-shell-prompt arc-shell--config)))
    (run-hooks 'arc-shell-finish-output-hook)))

(defun arc-chat--handle (event entry)
  "Update this buffer for session EVENT and ENTRY."
  (pcase event
    ((or 'entry-added 'entry-updated) (arc-chat--render entry))
    ('status-changed (arc-chat--follow-status) (force-mode-line-update))
    ((or 'info-changed 'ended) (force-mode-line-update))))

(defun arc-chat--make-subscriber (buffer session)
  "Return the hook function that feeds BUFFER with events of SESSION."
  (lambda (changed event entry)
    (when (and (eq changed session) (buffer-live-p buffer))
      (condition-case err
          (with-current-buffer buffer (arc-chat--handle event entry))
        (error (message "arc-chat: %s: %s" (buffer-name buffer)
                        (error-message-string err)))))))

(defun arc-chat--unsubscribe ()
  "Stop listening for events; the session lives on."
  (remove-hook 'arc-session-events-functions arc-chat--subscriber))

;;;; Commands

(defun arc-chat--input-start ()
  "Return where the text typed at the prompt begins."
  (marker-position (cdr comint-last-prompt)))

(defun arc-chat--input ()
  "Return the text typed at the prompt, trimmed, or nil when it is blank."
  (let ((text (string-trim (buffer-substring-no-properties
                            (arc-chat--input-start) (point-max)))))
    (unless (string-empty-p text) text)))

(defun arc-chat--expand-truncated-regions (prompt)
  "Return PROMPT with each `arc-chat-region-id' span replaced by its full text.
As `agent-shell--expand-truncated-regions': a region quoted into the
prompt shows at most five lines, and the full text is what is sent."
  (arc-with-work-buffer
    (insert prompt)
    (goto-char (point-min))
    (let (match)
      (while (setq match (text-property-search-forward
                          'arc-chat-region-id nil (lambda (_ val) val)))
        (when-let* ((full-text (get-text-property (prop-match-beginning match)
                                                  'arc-chat-region-text))
                    (beg (prop-match-beginning match)))
          (delete-region beg (prop-match-end match))
          (goto-char beg)
          (insert full-text))))
    (buffer-string)))

(defun arc-chat--take-input ()
  "Clear the prompt and return its text, or signal when it is blank.
Truncated regions in it are expanded.  `arc-chat-before-send-hook' runs
first, and the text joins the input ring."
  (unless (arc-chat--input) (user-error "The prompt is empty"))
  (let ((text (string-trim
               (substring-no-properties
                (arc-chat--expand-truncated-regions
                 (buffer-substring (arc-chat--input-start) (point-max)))))))
    (run-hooks 'arc-chat-before-send-hook)
    (comint-add-to-input-history text)
    (arc-shell--write-input-ring-history arc-shell--config)
    (delete-region (arc-chat--input-start) (point-max))
    text))

(defconst arc-chat--builtins '("help" "clear" "config")
  "Inputs arc-shell handles itself while idle, as shell-maker does.")

(defun arc-chat-send (&optional steer)
  "Send the prompt text to the session, which queues it while busy.
The session draws the prompt as its `user' entry.  With a prefix
argument STEER, steer instead, as \\[arc-chat-steer].

While idle, as with agent-shell's `shell-maker-submit', a blank prompt
and the inputs in `arc-chat--builtins' go to `arc-shell-submit' and are
not sent.  \"clear\" erases the buffer's text, not the session's entries:
an entry updated afterwards is drawn anew above the prompt.  While busy
they are queued like any prompt."
  (interactive "P")
  (let ((text (arc-chat--input)))
    (cond (steer (arc-chat-steer))
          ((and text (or (arc-shell-busy) (not (member text arc-chat--builtins))))
           (arc-session-send arc-chat--session (arc-chat--take-input)))
          ((not (arc-shell-busy))
           (arc-shell-submit)
           (when (equal text "clear")
             (maphash (lambda (_id marker) (set-marker marker nil)) arc-chat--starts)
             (clrhash arc-chat--starts)
             ;; The cleared transcript is not the input's to bring back.
             (arc-chat--reset-undo-history))))))

(defun arc-chat-steer ()
  "Redirect the running turn with the prompt text, and clear the prompt."
  (interactive)
  (arc-session-steer arc-chat--session (arc-chat--take-input)))

(defun arc-chat-cancel ()
  "Cancel the session's running turn."
  (interactive)
  (arc-session-cancel arc-chat--session))

(defun arc-chat-toggle ()
  "Expand or collapse the tool entry at point."
  (interactive)
  (let* ((id (get-text-property (point) 'arc-entry-id))
         (entry (and id (arc-session--entry arc-chat--session id))))
    (unless entry (user-error "Not on an entry"))
    (when (eq (plist-get entry :type) 'tool)
      (if (gethash id arc-chat--open)
          (remhash id arc-chat--open)
        (puthash id t arc-chat--open))
      (arc-chat--render entry))))

(defun arc-chat--answer (choice)
  "Answer the head permission request with CHOICE."
  (arc-session-answer arc-chat--session choice))

(defun arc-chat-allow () "Allow the requested action once." (interactive) (arc-chat--answer 'allow))
(defun arc-chat-always () "Allow the requested action from now on." (interactive) (arc-chat--answer 'always))
(defun arc-chat-deny () "Deny the requested action." (interactive) (arc-chat--answer 'deny))

(defun arc-chat--resolve (choice)
  "Resolve the conflict at point with CHOICE."
  (if-let* ((id (get-text-property (point) 'arc-entry-id)))
      (arc-session-resolve-conflict arc-chat--session id choice)
    (user-error "Not on a conflict")))

(defun arc-chat-conflict-keep () "Keep the unsaved edits; the agent's write is refused." (interactive) (arc-chat--resolve 'keep))
(defun arc-chat-conflict-take () "Replace the buffer with the agent's text, and save it." (interactive) (arc-chat--resolve 'take))
(defun arc-chat-conflict-diff () "Show the buffer against the agent's text; the conflict stays open." (interactive) (arc-chat--resolve 'diff))

(defun arc-chat--proposal-act (action)
  "Call the proposal at point's :act with ACTION."
  (let* ((id (get-text-property (point) 'arc-entry-id))
         (entry (and id (arc-session--entry arc-chat--session id))))
    (unless (and entry (eq (plist-get entry :type) 'proposal))
      (user-error "Not on a proposal"))
    (when (and (eq action 'apply) (not (arc-chat--proposal-applicable-p entry)))
      (user-error "This proposal cannot be applied"))
    (funcall (plist-get entry :act) action)))

(defun arc-chat-proposal-diff () "Show the proposal's diff." (interactive) (arc-chat--proposal-act 'diff))
(defun arc-chat-proposal-approve () "Approve the proposal at point." (interactive) (arc-chat--proposal-act 'approve))
(defun arc-chat-proposal-apply () "Apply the proposal at point and reload ARC." (interactive) (arc-chat--proposal-act 'apply))

;;;; Sending a region

(cl-defun arc-chat--make-button (&key text help action properties (boxed t))
  "Return TEXT acting as a button: RET or mouse-1 call ACTION.
HELP is its help echo and PROPERTIES more text properties.  BOXED draws
it as a button; nil leaves TEXT verbatim, as for a link whose text is
also prompt content.  As `agent-shell--make-button'."
  (let ((map (make-sparse-keymap)))
    (define-key map [mouse-1] action)
    (define-key map (kbd "RET") action)
    (define-key map [remap self-insert-command] 'ignore)
    (apply #'arc--add-text-properties
           (apply #'arc--add-text-properties
                  (cond ((not boxed) text)
                        ((display-graphic-p) (format " %s " text))
                        (t (format "[ %s ]" text)))
                  (append (when boxed (list 'font-lock-face '(:box t) 'face '(:box t)))
                          (list 'help-echo help 'pointer 'hand 'keymap map
                                'rear-nonsticky t)))
           properties)))

(defun arc-chat--file-link (label file line-start line-end)
  "Return LABEL as a link opening FILE at lines LINE-START to LINE-END.
As `agent-shell--make-file-link' with the hint \"open file\"."
  (arc-chat--make-button
   :text label
   :boxed nil
   :action (lambda ()
             (interactive)
             (arc-markdown-visit-file :file file :line-start line-start
                                      :line-end line-end))
   :properties (list 'font-lock-face 'arc-link 'face 'arc-link
                     'cursor-sensor-functions
                     (list (lambda (_window _old-pos action)
                             (when (eq action 'entered)
                               (message "Press RET to open file")))))))

(defun arc-chat--substring-with-faces (start end)
  "Return the text from START to END with only its face properties."
  (let ((text (buffer-substring start end)))
    (set-text-properties 0 (length text) nil text)
    (dolist (prop '(face font-lock-face) text)
      (let ((pos start))
        (while (< pos end)
          (let ((next (next-single-property-change pos prop nil end)))
            (when-let* ((value (get-text-property pos prop)))
              (put-text-property (- pos start) (- next start) prop value text))
            (setq pos next)))))))

(defun arc-chat--numbered-region (from to cap)
  "Return the lines from FROM to TO numbered, as agent-shell previews them.
Past CAP lines, the rest is behind an \"Expand...\" button."
  (save-excursion
    (let* ((first (line-number-at-pos from))
           (last (progn (goto-char to)
                        (when (and (bolp) (not (bobp))) (backward-char))
                        (line-number-at-pos)))
           (lines (progn
                    (goto-char (point-min))
                    (forward-line (1- first))
                    (cl-loop for n from first to last
                             collect (concat (format "   %d: " n)
                                             (arc-chat--substring-with-faces
                                              (line-beginning-position)
                                              (line-end-position)))
                             do (forward-line 1)))))
      (if (<= (length lines) cap)
          (string-join lines "\n")
        (let ((full (string-join lines "\n"))
              (id (gensym "arc-chat-region-")))
          (arc--add-text-properties
           (concat (string-join (seq-take lines cap) "\n")
                   "\n\n   "
                   (arc-chat--make-button
                    :text "Expand..."
                    :help "RET to expand"
                    :action (lambda ()
                              (interactive)
                              (save-excursion
                                (goto-char (point-min))
                                (when-let* ((match (text-property-search-forward
                                                    'arc-chat-region-id id t))
                                            (inhibit-read-only t))
                                  (delete-region (prop-match-beginning match)
                                                 (prop-match-end match))
                                  (goto-char (prop-match-beginning match))
                                  (insert full))))))
           'arc-chat-region-id id
           'arc-chat-region-text full))))))

(defun arc-chat--region-text (start end project)
  "Return the text from START to END as `agent-shell-send-region' sends it.
As `agent-shell--get-region-context': in a file buffer, a link labelled
with the file, relative to PROJECT when inside it, and its lines, then
the text numbered and capped at five lines, or with its faces and no
numbers when it is one line.  Elsewhere, the plain text."
  (let ((file (buffer-file-name)))
    (if (not file)
        (buffer-substring-no-properties start end)
      (let* ((first (line-number-at-pos start))
             (last (save-excursion
                     (goto-char end)
                     (when (and (bolp) (not (bobp))) (backward-char))
                     (line-number-at-pos)))
             (path (if (file-in-directory-p file project)
                       (file-relative-name file project)
                     file)))
        (concat (arc-chat--file-link (if (= first last)
                                         (format "%s:%d" path first)
                                       (format "%s:%d-%d" path first last))
                                     file first last)
                "\n\n"
                (if (= (count-lines start end) 1)
                    (arc-chat--substring-with-faces start end)
                  (arc-chat--numbered-region start end 5)))))))

(defun arc-chat--region-target ()
  "Return the chat buffer a region goes to.
The most recently used one whose session's project holds this buffer's
directory, else the most recently used one."
  (let ((chats (cl-remove-if-not (lambda (b) (eq (buffer-local-value 'major-mode b)
                                                 'arc-chat-mode))
                                 (buffer-list))))
    (or (cl-find-if (lambda (b)
                      (file-in-directory-p
                       default-directory
                       (arc-session-project (buffer-local-value 'arc-chat--session b))))
                    chats)
        (car chats)
        (user-error "No ARC chat buffer"))))

(defun arc-chat-send-region (start end)
  "Quote the text from START to END into a session's prompt.
As `agent-shell-send-region': nothing is sent, and the chat buffer is
shown with point after the text.  The session is the one
`arc-chat--region-target' picks."
  (interactive "r")
  (let* ((buffer (arc-chat--region-target))
         (text (arc-chat--region-text
                start end
                (arc-session-project (buffer-local-value 'arc-chat--session buffer)))))
    (deactivate-mark)
    (pop-to-buffer buffer)
    (goto-char (point-max))
    (insert "\n\n" text)))

;;;; The mode

(defvar-keymap arc-chat-mode-map
  :parent arc-shell-mode-map
  :doc "Keys of the session buffer."
  "<remap> <comint-send-input>" #'arc-chat-send
  "<remap> <comint-delchar-or-maybe-eof>" #'delete-char
  "<remap> <comint-history-isearch-backward-regexp>" #'arc-shell-search-history
  "C-c C-c" #'arc-chat-cancel
  "M-RET" #'arc-chat-steer
  "M-<return>" #'arc-chat-steer)

(defconst arc-chat--shell-name "arc-chat"
  "The arc-shell config name: it names `arc-chat-mode' and its map.")

;; RET is `arc-chat-send', so no input reaches arc-shell's `execute-command'.
(arc-shell-define-major-mode (make-arc-shell-config :name arc-chat--shell-name)
                             arc-chat-mode-map)
(declare-function arc-chat-mode "arc-chat")

(defun arc-chat--prompt (backend-name)
  "Return the prompt for a backend named BACKEND-NAME, as agent-shell's.
\"claude\" gives \"Claude> \" and \"pi\" gives \"Pi> \"."
  (concat (capitalize backend-name) "> "))

;;;; Entry points

(defun arc-chat-buffer (session)
  "Return the live chat buffer of SESSION, or nil."
  (cl-find-if (lambda (b) (eq (buffer-local-value 'arc-chat--session b) session))
              (buffer-list)))

(defun arc-chat-draft-p (session)
  "Return non-nil when SESSION's chat buffer holds unsent prompt text."
  (when-let* ((buffer (arc-chat-buffer session)))
    (with-current-buffer buffer (and (arc-chat--input) t))))

(defun arc-chat-open (session)
  "Return SESSION's chat buffer, creating it and drawing its entries first."
  (or (arc-chat-buffer session)
      (with-current-buffer
          (generate-new-buffer (format "*arc: %s*" (arc-session-title session)))
        (arc-chat-mode)
        (let ((prompt (arc-chat--prompt
                       (arc-backend-name (arc-session-backend session)))))
          (setq-local arc-shell--buffer-name-override (buffer-name)
                      arc-shell-prompt-before-killing-buffer nil)
          (arc-shell--initialize (make-arc-shell-config
                                  :name arc-chat--shell-name
                                  :prompt prompt
                                  :prompt-regexp (regexp-quote prompt))))
        (setq arc-chat--session session
              arc-chat--starts (make-hash-table)
              arc-chat--open (make-hash-table)
              arc-chat--fence-cache (make-hash-table :test #'equal)
              header-line-format '(:eval (arc-chat--header)))
        (let ((arc-shell-inhibit-auto-scroll t))
          (mapc #'arc-chat--render (arc-session-entries session)))
        (setq arc-shell--busy (eq (arc-session-status session) 'working))
        (setq arc-chat--subscriber (arc-chat--make-subscriber (current-buffer) session))
        (add-hook 'arc-session-events-functions arc-chat--subscriber)
        (add-hook 'kill-buffer-hook #'arc-chat--unsubscribe nil t)
        (set-buffer-modified-p nil)
        (goto-char (point-max))
        (current-buffer))))

(provide 'arc-chat)
;;; arc-chat.el ends here
