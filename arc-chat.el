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
;; letters in the prompt inserts them.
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
(defvar-local arc-chat--subscriber nil "This buffer's function on the events hook.")

(defconst arc-chat--lang-modes
  '(("elisp" . emacs-lisp-mode) ("el" . emacs-lisp-mode)
    ("bash" . sh-mode) ("shell" . sh-mode) ("py" . python-mode))
  "Fence languages whose major mode is not named LANG-mode.")

;;;; Drawing

(defun arc-chat--fontify (code lang)
  "Return CODE fontified with the major mode for fence language LANG.
Return CODE unchanged when LANG names no mode."
  (let ((mode (or (cdr (assoc lang arc-chat--lang-modes))
                  (intern-soft (concat lang "-mode")))))
    (if (not (and (string-match-p "\\`[[:alnum:]_+-]+\\'" lang)
                  (fboundp mode)))
        code
      (with-temp-buffer
        (insert code)
        ;; Mode hooks are for editing; they would start checkers and
        ;; completion in a buffer that lives for one call.
        (delay-mode-hooks (funcall mode))
        (font-lock-mode 1)
        (font-lock-ensure)
        (buffer-string)))))

(defun arc-chat--insert-text (text)
  "Insert TEXT, fontifying each fenced code block.
A fence that is not closed yet, as in a reply still streaming, runs to
the end of TEXT."
  (let ((text (string-trim-right text))
        (pos 0))
    (while (string-match (rx bol "```" (group (* (not (any "\n")))) "\n") text pos)
      ;; Read the match data now: fontifying runs other regexps.
      (let* ((fence-start (match-beginning 0))
             (lang (string-trim (match-string 1 text)))
             (code-start (match-end 0))
             (close (string-match (rx bol "```" (* blank) eol) text code-start))
             (after (if close (min (length text) (1+ (match-end 0))) (length text))))
        (insert (substring text pos fence-start))
        (insert (arc-chat--fontify (substring text code-start close) lang))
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
      (dolist (item (plist-get entry :content))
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

(defun arc-chat--insert-plan (entry)
  "Insert plan ENTRY as a list of its items."
  (insert "Plan")
  (dolist (item (plist-get entry :items))
    (insert (format "\n  [%s] %s" (or (plist-get item :status) "pending")
                    (or (plist-get item :content) "")))))

(defun arc-chat--print (entry)
  "Print ENTRY at point; the ewoc pretty-printer."
  (let ((start (point))
        (text (or (plist-get entry :text) "")))
    (pcase (plist-get entry :type)
      ('user (insert (propertize (string-trim-right text) 'face 'bold)))
      ('agent (arc-chat--insert-text text))
      ('thought (insert (propertize (string-trim-right text) 'face 'shadow)))
      ('notice (insert (propertize (string-trim-right text) 'face 'shadow)))
      ('tool (arc-chat--insert-tool entry))
      ('plan (arc-chat--insert-plan entry))
      ('permission (arc-chat--insert-permission entry))
      ('conflict (insert (format "%s conflict" (or (plist-get entry :path) ""))))
      (_ (insert (format "%S" entry))))
    (put-text-property start (point) 'arc-entry-id (plist-get entry :id))))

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
  "Return the header line: backend, then status."
  (let ((s arc-chat--session))
    (format " %s · %s" (arc-backend-name (arc-session-backend s))
            (arc-session-status s))))

;;;; Events

(defun arc-chat--add (entry)
  "Append a node for ENTRY before the prompt."
  (let* ((inhibit-read-only t)
         (node (ewoc-enter-last arc-chat--ewoc entry)))
    (puthash (plist-get entry :id) node arc-chat--nodes)
    (arc-chat--seal (ewoc-location node))))

(defun arc-chat--redraw (entry)
  "Redraw only the node of ENTRY."
  (when-let* ((node (gethash (plist-get entry :id) arc-chat--nodes)))
    (let ((inhibit-read-only t))
      (ewoc-invalidate arc-chat--ewoc node)
      (arc-chat--seal (ewoc-location node)))))

(defun arc-chat--handle (event entry)
  "Update this buffer for session EVENT and ENTRY."
  (pcase event
    ('entry-added (arc-chat--add entry))
    ('entry-updated (arc-chat--redraw entry))
    ((or 'status-changed 'ended) (force-mode-line-update))))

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

(defun arc-chat-open (session)
  "Return SESSION's chat buffer, creating it and drawing its entries first."
  (or (arc-chat-buffer session)
      (with-current-buffer
          (generate-new-buffer (format "*arc: %s*" (arc-session-title session)))
        (arc-chat-mode)
        (setq arc-chat--session session
              arc-chat--nodes (make-hash-table)
              arc-chat--open (make-hash-table)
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
