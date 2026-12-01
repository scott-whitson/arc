;;; arc-chat.el --- one buffer per agent session, drawn with ewoc -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; The chat buffer is a view of one `arc-session'.  It reads the session's
;; public slots and subscribes to `arc-session-events-functions'; it never
;; calls a backend and never reads the session's `state'.  Actions go
;; through `arc-session-send', `-cancel', `-steer' and `-answer', so the
;; buffer works the same on any backend.
;;
;; The transcript is an `ewoc' with one node per entry.  An agent reply
;; arrives as many small updates, so the subscriber redraws only the node
;; of the entry that changed.  Redrawing the whole buffer per chunk would
;; make the text jump under the person reading it.
;;
;; The prompt is plain buffer text after the ewoc's footer, behind a marker.
;; Everything before the marker is `read-only', so the transcript cannot be
;; edited by accident.  The ewoc writes with `inhibit-read-only', and the
;; last character before the marker is `rear-nonsticky' so the first
;; character typed in the prompt does not inherit `read-only'.  Nodes are
;; inserted before the footer, which is before the marker, so a point
;; inside the prompt moves with the text and stays where the person typed.
;;
;; Permission keys (`y', `a', `n') sit in a `keymap' text property on the
;; permission entry, so they are active only there and typing the same
;; letters in the prompt inserts them.  A conflict entry (an agent's write
;; over unsaved edits) has `k', `t' and `d' the same way.
;;
;; The subscriber runs unprotected inside the session's own transitions, so
;; a drawing error here must not escape: it is reported with `message' and
;; the session carries on.

;;; Code:

(require 'cl-lib)
(require 'ewoc)
(require 'diff)
(require 'diff-mode)
(require 'arc-session)

(defvar-local arc-chat--session nil "The session this buffer shows.")
(defvar-local arc-chat--ewoc nil "The ewoc holding the transcript.")
(defvar-local arc-chat--nodes nil "Hash table from entry id to its ewoc node.")
(defvar-local arc-chat--open nil "Hash table of the ids of expanded entries.")
(defvar-local arc-chat--prompt-start nil "Marker where the prompt text begins.")
(defvar-local arc-chat--fence-cache nil
  "Hash table from (LANG . CODE) to fontified text of closed code blocks.")
(defvar-local arc-chat--subscriber nil "This buffer's function on the events hook.")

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

(defun arc-chat--insert-tool (entry)
  "Insert tool ENTRY: one line, and its content when it is expanded."
  (let ((open (gethash (plist-get entry :id) arc-chat--open)))
    (insert (string-join
             (delq nil (list (if open "▾" "▸")
                             (plist-get entry :kind)
                             (plist-get entry :title)
                             (plist-get entry :status)))
             " "))
    (when open
      (dolist (item (append (plist-get entry :content) nil))
        (insert "\n")
        (arc-chat--insert-content item)))))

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

(defun arc-chat--print (entry)
  "Print ENTRY at point; the ewoc pretty-printer.
An error while drawing leaves a one-line stand-in, so the node is always
whole and later updates of the entry can draw it properly."
  (let ((start (point)))
    (condition-case err
        (arc-chat--draw entry)
      (error
       (delete-region start (point))
       (insert (propertize (format "[could not draw this entry: %s]"
                                   (error-message-string err))
                           'face 'error))))
    (put-text-property start (point) 'arc-entry-id (plist-get entry :id))))

(defun arc-chat--draw (entry)
  "Insert the text of ENTRY at point, by type."
  (let ((text (or (plist-get entry :text) "")))
    (pcase (plist-get entry :type)
      ('user (insert (propertize (string-trim-right text) 'face 'bold)))
      ('agent (arc-chat--insert-text text))
      ('thought (insert (propertize (string-trim-right text) 'face 'shadow)))
      ('notice (insert (propertize (string-trim-right text) 'face 'shadow)))
      ('tool (arc-chat--insert-tool entry))
      ('plan (arc-chat--insert-plan entry))
      ('permission (arc-chat--insert-permission entry))
      ('conflict (arc-chat--insert-conflict entry))
      ('proposal (arc-chat--insert-proposal entry))
      (_ (insert (format "%S" entry))))))

(defun arc-chat--seal (from)
  "Make the transcript from FROM up to the prompt `read-only'.
The newlines the ewoc adds between nodes are part of the range."
  (let ((inhibit-read-only t))
    (put-text-property from arc-chat--prompt-start 'read-only t)
    ;; `read-only' is rear-sticky; without this the prompt's first
    ;; character would be refused.
    (put-text-property (1- arc-chat--prompt-start) arc-chat--prompt-start
                       'rear-nonsticky t)))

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

(defun arc-chat--add (entry)
  "Append a node for ENTRY before the prompt."
  (let* ((inhibit-read-only t)
         (node (ewoc-enter-last arc-chat--ewoc entry)))
    (puthash (plist-get entry :id) node arc-chat--nodes)
    (arc-chat--seal (ewoc-location node))))

(defun arc-chat--node-end (start)
  "Return the end of the entry text that begins at START."
  (or (next-single-property-change start 'arc-entry-id nil arc-chat--prompt-start)
      arc-chat--prompt-start))

(defun arc-chat--redraw (entry)
  "Redraw only the node of ENTRY, keeping point's offset inside it.
`ewoc-invalidate' deletes and reinserts the text, which would otherwise
send the reader's point to the node start on every streamed chunk."
  (when-let* ((node (gethash (plist-get entry :id) arc-chat--nodes)))
    (let* ((inhibit-read-only t)
           (start (ewoc-location node))
           (end (arc-chat--node-end start))
           (offset (and (<= start (point) end) (- (point) start))))
      (ewoc-invalidate arc-chat--ewoc node)
      (arc-chat--seal (ewoc-location node))
      (when offset
        (goto-char (min (+ (ewoc-location node) offset)
                        (arc-chat--node-end (ewoc-location node))))))))

(defun arc-chat--handle (event entry)
  "Update this buffer for session EVENT and ENTRY."
  (pcase event
    ('entry-added (arc-chat--add entry))
    ('entry-updated (arc-chat--redraw entry))
    ((or 'status-changed 'info-changed 'ended) (force-mode-line-update))))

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

(defun arc-chat--prompt-text ()
  "Return the prompt text, or signal an error when it is blank."
  (let ((text (string-trim (buffer-substring-no-properties
                            arc-chat--prompt-start (point-max)))))
    (when (string-empty-p text) (user-error "The prompt is empty"))
    text))

(defun arc-chat--clear-prompt ()
  "Delete the prompt text."
  (delete-region arc-chat--prompt-start (point-max)))

(defun arc-chat-send ()
  "Send the prompt text to the session and clear the prompt."
  (interactive)
  (let ((text (arc-chat--prompt-text)))
    (arc-chat--clear-prompt)
    (arc-session-send arc-chat--session text)))

(defun arc-chat-steer ()
  "Redirect the running turn with the prompt text, and clear the prompt."
  (interactive)
  (let ((text (arc-chat--prompt-text)))
    (arc-chat--clear-prompt)
    (arc-session-steer arc-chat--session text)))

(defun arc-chat-cancel ()
  "Cancel the session's running turn."
  (interactive)
  (arc-session-cancel arc-chat--session))

(defun arc-chat-toggle ()
  "Expand or collapse the tool entry at point."
  (interactive)
  (unless (< (point) arc-chat--prompt-start)
    (user-error "Not on an entry"))
  (let* ((node (ewoc-locate arc-chat--ewoc))
         (entry (ewoc-data node))
         (id (plist-get entry :id)))
    (when (eq (plist-get entry :type) 'tool)
      (if (gethash id arc-chat--open)
          (remhash id arc-chat--open)
        (puthash id t arc-chat--open))
      (arc-chat--redraw entry))))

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

(defvar-keymap arc-chat-mode-map
  :doc "Keys of the session buffer."
  "C-c C-c" #'arc-chat-send
  "C-c C-k" #'arc-chat-cancel
  "C-c C-s" #'arc-chat-steer
  "TAB" #'arc-chat-toggle)

(define-derived-mode arc-chat-mode nil "ARC-Chat"
  "Major mode of an agent session buffer; see `arc-chat-open'."
  (setq-local word-wrap t
              truncate-lines nil
              buffer-undo-list t
              header-line-format '(:eval (arc-chat--header))))

;;;; Entry points

(defun arc-chat-buffer (session)
  "Return the live chat buffer of SESSION, or nil."
  (cl-find-if (lambda (b) (eq (buffer-local-value 'arc-chat--session b) session))
              (buffer-list)))

(defun arc-chat-draft-p (session)
  "Return non-nil when SESSION's chat buffer holds unsent prompt text."
  (when-let* ((buffer (arc-chat-buffer session)))
    (with-current-buffer buffer
      (not (string-blank-p (buffer-substring-no-properties
                            arc-chat--prompt-start (point-max)))))))

(defun arc-chat-open (session)
  "Return SESSION's chat buffer, creating it and drawing its entries first."
  (or (arc-chat-buffer session)
      (with-current-buffer
          (generate-new-buffer (format "*arc: %s*" (arc-session-title session)))
        (arc-chat-mode)
        (setq arc-chat--session session
              arc-chat--nodes (make-hash-table)
              arc-chat--open (make-hash-table)
              arc-chat--fence-cache (make-hash-table :test #'equal)
              arc-chat--ewoc (ewoc-create
                              #'arc-chat--print nil
                              "─── prompt: C-c C-c send, C-c C-s steer, C-c C-k cancel ───\n"))
        (setq arc-chat--prompt-start (copy-marker (point-max)))
        (arc-chat--seal (point-min))
        (dolist (entry (arc-session-entries session))
          (arc-chat--add entry))
        (setq arc-chat--subscriber (arc-chat--make-subscriber (current-buffer) session))
        (add-hook 'arc-session-events-functions arc-chat--subscriber)
        (add-hook 'kill-buffer-hook #'arc-chat--unsubscribe nil t)
        (goto-char (point-max))
        (current-buffer))))

(provide 'arc-chat)
;;; arc-chat.el ends here
