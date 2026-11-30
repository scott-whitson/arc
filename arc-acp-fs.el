;;; arc-acp-fs.el --- serve an agent's file requests from Emacs buffers -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; An ACP agent may ask its client to read and write files
;; (`fs/read_text_file', `fs/write_text_file').  Serving them from Emacs
;; instead of letting the agent touch the disk keeps the agent and the
;; person on one copy of each file: a read sees edits not yet saved, and
;; a write goes through the buffer that visits the file, so the buffer
;; never goes stale behind the person's back.
;;
;; The one case that needs a person is a write to a buffer with unsaved
;; edits, or whose file changed on disk since it was visited.  Either
;; side's text would be lost, so the write is held as a
;; `conflict' entry and the person picks: keep their edits (the agent gets
;; an error and can adapt), take the agent's text, or look at the diff
;; first.  Whichever they choose, the reply to the agent is sent from here.
;;
;; This file knows files and sessions, not the wire.  A write is given a
;; REPLY function and calls it once, now or after the person answers, with
;; nil for success or an error plist (:code :message).  `arc-acp' turns that
;; into the JSON-RPC reply.
;;
;; The paths are the agent's, so they are untrusted.  `arc-acp-fs-resolve'
;; expands one against the project and refuses a relative path that climbs
;; out of it.  An absolute path is allowed: agents edit outside the
;; project for good reasons, and the agent's own permission prompts govern
;; that.

;;; Code:

(require 'cl-lib)
(require 'jsonrpc)
(require 'diff)
(require 'arc-session)

(defconst arc-acp-fs--not-found -32002
  "Error code for a missing file, and for a path refused.")
(defconst arc-acp-fs--kept -32001
  "Error code for a write the person declined or cancelled.")

(defun arc-acp-fs--invalid (field)
  "Signal the `jsonrpc-error' for a missing or malformed request FIELD."
  (jsonrpc-error :code -32602 :message (format "Invalid params: %s" field)))

(defun arc-acp-fs-check (params &optional content)
  "Signal -32602 unless PARAMS is a well-formed file request, naming the field.
`:path' must be a non-empty string, `:line' and `:limit' integers when
given.  With CONTENT non-nil, `:content' must be a string too."
  (unless (let ((path (plist-get params :path))) (and (stringp path) (not (string-empty-p path))))
    (arc-acp-fs--invalid ":path"))
  (dolist (key '(:line :limit))
    (unless (or (null (plist-get params key)) (integerp (plist-get params key)))
      (arc-acp-fs--invalid key)))
  (when (and content (not (stringp (plist-get params :content))))
    (arc-acp-fs--invalid ":content")))

(defun arc-acp-fs-resolve (session path)
  "Return PATH, from the agent, as an absolute file name for SESSION.
A relative PATH is taken from SESSION's project and may not leave it with
`..': that is a `jsonrpc-error' with code -32002 naming PATH."
  (let* ((project (file-name-as-directory (expand-file-name (arc-session-project session))))
         (full (expand-file-name path project)))
    (when (and (not (file-name-absolute-p path))
               (not (string-prefix-p project full)))
      (jsonrpc-error :code arc-acp-fs--not-found
                     :message (format "Path leaves the project: %s" path)))
    full))

;;;; Reading

(defun arc-acp-fs--text (path)
  "Return the text of PATH: its visiting buffer's, else the file's."
  (if-let* ((buffer (find-buffer-visiting path)))
      (with-current-buffer buffer
        (save-restriction (widen) (buffer-substring-no-properties (point-min) (point-max))))
    (unless (file-regular-p path)
      (jsonrpc-error :code arc-acp-fs--not-found
                     :message (format "File not found: %s" path)))
    (with-temp-buffer (insert-file-contents path) (buffer-string))))

(defun arc-acp-fs-read (params)
  "Return (:content TEXT) for the `fs/read_text_file' request PARAMS.
`:line' (1-based) and `:limit' select lines.  A missing file is a
`jsonrpc-error' with code -32002."
  (arc-acp-fs-check params)
  (let ((text (arc-acp-fs--text (plist-get params :path)))
        (line (plist-get params :line))
        (limit (plist-get params :limit)))
    (when (or line limit)
      (let ((lines (nthcdr (1- (or line 1)) (string-lines text nil t))))
        (setq text (apply #'concat (if limit (take limit lines) lines)))))
    (list :content text)))

;;;; Writing

(defun arc-acp-fs--put (path content)
  "Write CONTENT to PATH, and bring the buffer visiting it in line.
The file is written exactly as with no buffer, in the buffer's own coding
system when there is one, so a CRLF file stays CRLF.  The buffer is
reverted afterwards, which keeps its markers in text that did not change.
Nothing is changed in the buffer before the write succeeds, so a failed
write strands no text there."
  (let* ((buffer (find-buffer-visiting path))
         (modtime (and buffer (with-current-buffer buffer (visited-file-modtime))))
         (inhibit-interaction t))       ; a prompt would wait on nobody
    (make-directory (file-name-directory path) t)
    (when buffer
      ;; The caller has settled that the disk's version may be replaced;
      ;; without this, `write-region' asks about a file newer than the
      ;; buffer's.
      (with-current-buffer buffer (set-visited-file-modtime)))
    (let ((coding-system-for-write
           (or (and buffer (buffer-local-value 'buffer-file-coding-system buffer))
               'utf-8-unix)))
      (condition-case err
          (write-region content nil path nil 'silent)
        ;; The disk was not replaced, so the buffer must still know its
        ;; file is newer than it: a later save would otherwise overwrite
        ;; that change without a warning.
        (error (when buffer
                 (with-current-buffer buffer (set-visited-file-modtime modtime)))
               (signal (car err) (cdr err)))))
    (when buffer
      (with-current-buffer buffer (revert-buffer t t t)))))

(defun arc-acp-fs--error (err)
  "Return the error plist for the Lisp error ERR."
  (list :code -32603 :message (error-message-string err)))

(defun arc-acp-fs--show-diff (path content)
  "Show the buffer visiting PATH against CONTENT, the agent's version."
  (when-let* ((buffer (find-buffer-visiting path)))
    (let ((incoming (generate-new-buffer (format "*agent version of %s*"
                                                 (file-name-nondirectory path)))))
      (with-current-buffer incoming (insert content))
      (diff-buffers buffer incoming))))

(defun arc-acp-fs--resolve (session entry content reply choice)
  "Settle the conflict ENTRY on SESSION with the person's CHOICE.
CHOICE is `keep', `take', `diff', or `cancelled' when the turn or the
agent is gone.  CONTENT is the agent's text.  `diff' only shows it, so
the person can still choose; the others mark ENTRY and call REPLY once.
`take' marks ENTRY only once the write has worked: a failure marks it
`error' and adds a notice."
  (let ((path (plist-get entry :path))
        (id (plist-get entry :id)))
    (pcase choice
      ('diff (arc-acp-fs--show-diff path content))
      ('take
       (let ((failure (condition-case err
                          (progn (arc-acp-fs--put path content) nil)
                        (error (arc-acp-fs--error err)))))
         (arc-session-update-entry session id (list :answer (if failure 'error 'take)))
         (when failure
           (arc-session-add-entry
            session (list :type 'notice
                          :text (format "Could not write %s: %s" path (plist-get failure :message)))))
         (funcall reply failure)))
      (_
       (arc-session-update-entry session id (list :answer choice))
       (funcall reply
                (list :code arc-acp-fs--kept
                      :message (if (eq choice 'keep)
                                   (format "the user kept their unsaved edits to %s; nothing was written" path)
                                 (format "the turn ended before the user chose; nothing was written to %s" path))))))))

(defun arc-acp-fs-write (session params reply)
  "Write for the `fs/write_text_file' request PARAMS on SESSION, then call REPLY.
REPLY gets nil on success or an error plist.  A buffer with unsaved edits,
or whose file changed on disk, is not written over: a `conflict' entry
asks the person, and REPLY waits.
The entry's `:resolve' function takes the choice, as
`arc-session-resolve-conflict' passes it."
  (let* ((path (plist-get params :path))
         (content (plist-get params :content))
         (buffer (find-buffer-visiting path))
         entry)
    (if (and buffer (or (buffer-modified-p buffer)
                        (not (verify-visited-file-modtime buffer))))
        (progn
          ;; The closure reads ENTRY when called, after it is set.
          (setq entry (arc-session-add-entry
                       session
                       (list :type 'conflict :path path :incoming content :answer nil
                             :resolve (lambda (choice)
                                        (arc-acp-fs--resolve session entry content reply choice)))))
          (arc-session-set-status session 'needs-you))
      (funcall reply (condition-case err
                         (progn (arc-acp-fs--put path content) nil)
                       (error (arc-acp-fs--error err)))))))

(provide 'arc-acp-fs)
;;; arc-acp-fs.el ends here
