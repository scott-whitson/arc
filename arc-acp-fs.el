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
;; Some agents (`claude-agent-acp') never use those methods: they write the
;; file themselves.  Emacs hears of it only when the tool call completes,
;; with the paths in its `locations' and its diff items.  A visiting buffer
;; with no edits is reverted quietly.  One with unsaved edits gets a second
;; kind of `conflict' entry, `:after-the-fact', where the disk already holds
;; the agent's text: keep saves the person's buffer over it, take reverts
;; the buffer to it, diff compares the buffer with the file.  Nothing waits
;; on the answer, so no reply is sent, and a cancel or a dead agent leaves
;; it open: it is about the person's buffer, not the agent's turn.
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

;;;; Files the agent wrote itself

(defun arc-acp-fs--tool-paths (entry)
  "Return the file names the tool ENTRY says it touched, as the agent gave them.
They come from `:paths' and `:locations' (strings or plists with `:path')
and from the `:path' of each `diff' item in `:content'.  ACP arrays arrive
as vectors, hence `append'."
  (let (paths)
    (dolist (item (append (plist-get entry :paths) (plist-get entry :locations) nil))
      (push (if (stringp item) item (plist-get item :path)) paths))
    (dolist (item (append (plist-get entry :content) nil))
      (when (equal (plist-get item :type) "diff")
        (push (plist-get item :path) paths)))
    (delete-dups (cl-remove-if-not (lambda (p) (and (stringp p) (not (string-empty-p p))))
                                   (nreverse paths)))))

(defun arc-acp-fs--notice (session format &rest args)
  "Add a notice entry to SESSION from FORMAT and ARGS."
  (arc-session-add-entry session (list :type 'notice :text (apply #'format format args))))

(defun arc-acp-fs--resolve-written (session entry choice)
  "Settle the after-the-fact conflict ENTRY on SESSION with the person's CHOICE.
Acts on the buffer only: the agent's write already happened, so no reply
goes to the agent, and `cancelled' (the turn or the agent is gone) leaves
the entry pending.  So does a `take' after the buffer's text changed since
the entry was raised (`:tick'): the notice asks the person to choose again.
`keep' saves the buffer over the agent's file, `take'
reverts the buffer to it, `diff' shows the two and keeps waiting.  A failure
marks ENTRY `error' and adds a notice."
  (let* ((path (plist-get entry :path))
         (buffer (find-buffer-visiting path))
         (inhibit-interaction t))
    (cond
     ((eq choice 'cancelled))
     ((eq choice 'diff)
      (when buffer (diff-buffer-with-file buffer)))
     ;; Take would discard text typed since the question was asked.
     ((and buffer (eq choice 'take)
           (/= (plist-get entry :tick) (with-current-buffer buffer (buffer-chars-modified-tick))))
      (arc-acp-fs--notice session "%s changed since the question was asked; nothing was reverted.  Choose again."
                          path))
     (t
      (let ((failure
             (if (null buffer)
                 (list :message (format "no buffer is visiting %s any more; nothing was done" path))
               (with-current-buffer buffer
                 (let ((modtime (visited-file-modtime)))
                   (condition-case err
                       (progn
                         (if (eq choice 'keep)
                             ;; The disk is newer than the buffer, which
                             ;; the person has just said to overwrite.
                             (progn (set-visited-file-modtime)
                                    (set-buffer-modified-p t)
                                    (save-buffer))
                           (revert-buffer t t t))
                         nil)
                     (error
                      ;; The disk was not replaced: the buffer must
                      ;; still know it is stale.
                      (set-visited-file-modtime modtime)
                      (arc-acp-fs--error err))))))))
        (arc-session-update-entry session (plist-get entry :id)
                                  (list :answer (if failure 'error choice)))
        (when failure
          (arc-acp-fs--notice session (if buffer "Could not %s %s: %s" "%s %s: %s")
                              (if buffer (if (eq choice 'keep) "save" "reload") "Nothing done for")
                              path (plist-get failure :message))))))))

(defun arc-acp-fs-after-tool (session entry)
  "Reconcile the buffers of the files the completed tool ENTRY touched.
For each path, resolved against SESSION's project, a visiting buffer
whose file has not changed since it was visited is left alone (the call
only read it).  Otherwise a buffer without edits is reverted at once.  One with unsaved edits is never
touched: a `conflict' entry marked `:after-the-fact' is added for each
such path, and SESSION goes `needs-you'.  A path that cannot be resolved
is skipped with a notice, since the agent chose it."
  (dolist (raw (arc-acp-fs--tool-paths entry))
    (condition-case err
        (let* ((path (arc-acp-fs-resolve session raw))
               (buffer (find-buffer-visiting path)))
          (cond
           ;; Real agents also send locations for reads and searches.
           ((or (null buffer) (verify-visited-file-modtime buffer)))
           ((buffer-modified-p buffer)
            (let (conflict)
              (setq conflict
                    (arc-session-add-entry
                     session
                     (list :type 'conflict :path path :after-the-fact t :answer nil
                           :tick (buffer-chars-modified-tick buffer)
                           :resolve (lambda (choice)
                                      (arc-acp-fs--resolve-written session conflict choice)))))
              (arc-session-set-status session 'needs-you)))
           (t (let ((inhibit-interaction t))
                (with-current-buffer buffer (revert-buffer t t t))))))
      (error (arc-acp-fs--notice session "Skipped %s after the tool call: %s"
                                 raw (error-message-string err))))))

(provide 'arc-acp-fs)
;;; arc-acp-fs.el ends here
