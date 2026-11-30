;;; test-arc-acp-fs.el --- agents read and write through Emacs buffers -*- lexical-binding: t; -*-
(require 'ert)
(defvar aaf-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path aaf-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'cl-lib)
(require 'arc-acp)
(require 'arc-acp-fs)
(require 'arc-chat)
(require 'arc-test-helpers)

(defvar aaf--dir nil "Scratch project directory of the running test.")

(defmacro aaf--with-dir (&rest body)
  "Run BODY with `aaf--dir' a scratch directory, deleted afterwards.
Buffers visiting files in it are killed first."
  (declare (indent 0))
  `(let ((aaf--dir (file-name-as-directory (make-temp-file "aaf" t)))
         (arc-session-events-functions nil))
     (unwind-protect (progn ,@body)
       (dolist (b (buffer-list))
         (when (and (buffer-file-name b)
                    (string-prefix-p aaf--dir (buffer-file-name b)))
           (with-current-buffer b (set-buffer-modified-p nil))
           (kill-buffer b)))
       (delete-directory aaf--dir t))))

(defun aaf--file (name text)
  "Write TEXT to NAME in the scratch directory and return its path."
  (let ((path (expand-file-name name aaf--dir)))
    (with-temp-file path (insert text))
    path))

(defun aaf--disk (path)
  (with-temp-buffer (insert-file-contents path) (buffer-string)))

(defun aaf--session ()
  (arc-session-create (make-arc-test-backend) aaf--dir "t"))

(defun aaf--write (session path content)
  "Write CONTENT to PATH for SESSION; return a cons cell, its car the reply once given.
The car is (ERROR) when the reply came, so a nil error is told from no reply."
  (let ((cell (list nil)))
    (arc-acp-fs-write session (list :path path :content content)
                      (lambda (err) (setcar cell (list err))))
    cell))

(defun aaf--conflict (session)
  (arc-session-last-entry session 'conflict))

(ert-deftest aaf-read-prefers-the-live-buffer ()
  (aaf--with-dir
    (let ((path (aaf--file "a.txt" "on disk\n")))
      (with-current-buffer (find-file-noselect path)
        (insert "unsaved "))
      (should (equal "unsaved on disk\n"
                     (plist-get (arc-acp-fs-read (list :path path)) :content))))))

(ert-deftest aaf-read-honours-line-and-limit ()
  (aaf--with-dir
    (let ((path (aaf--file "a.txt" "one\ntwo\nthree\nfour\n")))
      (should (equal "two\nthree\n"
                     (plist-get (arc-acp-fs-read (list :path path :line 2 :limit 2))
                                :content)))
      (should (equal "three\nfour\n"
                     (plist-get (arc-acp-fs-read (list :path path :line 3)) :content)))
      (should (equal "one\n"
                     (plist-get (arc-acp-fs-read (list :path path :limit 1)) :content))))))

(ert-deftest aaf-read-of-a-missing-file-is-an-error-naming-it ()
  (aaf--with-dir
    (let* ((path (expand-file-name "nope.txt" aaf--dir))
           (err (should-error (arc-acp-fs-read (list :path path)) :type 'jsonrpc-error)))
      (should (eql -32002 (alist-get 'jsonrpc-error-code (cdr err))))
      (should (string-match-p (regexp-quote path)
                              (alist-get 'jsonrpc-error-message (cdr err)))))))

(ert-deftest aaf-write-without-a-buffer-writes-disk ()
  (aaf--with-dir
    (let* ((path (expand-file-name "new/dir/a.txt" aaf--dir))
           (reply (aaf--write (aaf--session) path "hello\n")))
      (should (equal '(nil) (car reply)))
      (should (equal "hello\n" (aaf--disk path))))))

(ert-deftest aaf-write-into-an-unmodified-buffer-saves-it ()
  (aaf--with-dir
    (let* ((path (aaf--file "a.txt" "old\n"))
           (buffer (find-file-noselect path))
           (reply (aaf--write (aaf--session) path "new\n")))
      (should (equal '(nil) (car reply)))
      (should (equal "new\n" (aaf--disk path)))
      (should (equal "new\n" (with-current-buffer buffer (buffer-string))))
      (should-not (buffer-modified-p buffer)))))

(defun aaf--unsaved (name)
  "Return the path of a file NAME on disk \"disk\\n\" whose buffer has unsaved edits."
  (let ((path (aaf--file name "disk\n")))
    (with-current-buffer (find-file-noselect path)
      (insert "mine "))
    path))

(ert-deftest aaf-write-into-unsaved-edits-asks ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session))
           (reply (aaf--write s path "theirs\n")))
      (should-not (car reply))
      (should (eq 'needs-you (arc-session-status s)))
      (should (equal path (plist-get (aaf--conflict s) :path)))
      (should (equal "theirs\n" (plist-get (aaf--conflict s) :incoming)))
      (should (equal "disk\n" (aaf--disk path)))
      (should (equal "mine disk\n" (with-current-buffer (find-buffer-visiting path)
                                     (buffer-string)))))))

(ert-deftest aaf-keep-mine-replies-with-an-error-and-writes-nothing ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session))
           (reply (aaf--write s path "theirs\n")))
      (arc-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'keep)
      (let ((err (car (car reply))))
        (should (eql -32001 (plist-get err :code)))
        (should (string-match-p (regexp-quote (format "the user kept their unsaved edits to %s; nothing was written" path))
                                (plist-get err :message))))
      (should (equal "disk\n" (aaf--disk path)))
      (should (buffer-modified-p (find-buffer-visiting path)))
      (should (eq 'keep (plist-get (aaf--conflict s) :answer)))
      (should (eq 'working (arc-session-status s))))))

(ert-deftest aaf-take-theirs-replaces-and-saves ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session))
           (reply (aaf--write s path "theirs\n")))
      (arc-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'take)
      (should (equal '(nil) (car reply)))
      (should (equal "theirs\n" (aaf--disk path)))
      (should-not (buffer-modified-p (find-buffer-visiting path)))
      (should (eq 'take (plist-get (aaf--conflict s) :answer))))))

(ert-deftest aaf-diff-keeps-waiting ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session))
           (reply (aaf--write s path "theirs\n")))
      (save-window-excursion
        (arc-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'diff)
        (should (get-buffer "*Diff*"))
        (arc-test-wait-until (lambda () (not (get-buffer-process "*Diff*"))))
        (let ((kill-buffer-query-functions nil))
          (kill-buffer "*Diff*")))
      (should-not (car reply))
      (should-not (plist-get (aaf--conflict s) :answer))
      (should (eq 'needs-you (arc-session-status s))))))

(ert-deftest aaf-two-writes-to-one-buffer-are-two-conflicts ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session)))
      (aaf--write s path "one\n")
      (aaf--write s path "two\n")
      (let ((ids (mapcar (lambda (e) (plist-get e :id))
                         (cl-remove-if-not (lambda (e) (eq 'conflict (plist-get e :type)))
                                           (arc-session-entries s)))))
        (should (= 2 (length ids)))
        (arc-session-resolve-conflict s (car ids) 'keep)
        (should (eq 'needs-you (arc-session-status s)))
        (arc-session-resolve-conflict s (cadr ids) 'keep)
        (should (eq 'working (arc-session-status s)))))))

(ert-deftest aaf-a-pending-permission-keeps-needs-you-past-a-conflict ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session)))
      (arc-session-request-permission s '(:request (:id 1) :title "run" :options nil))
      (aaf--write s path "theirs\n")
      (arc-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'keep)
      (should (eq 'needs-you (arc-session-status s)))
      (should (arc-session-permissions s))
      (arc-session-answer s 'allow)
      (should (eq 'working (arc-session-status s))))))

(ert-deftest aaf-a-permission-answer-leaves-a-pending-conflict-needs-you ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session)))
      (arc-session-request-permission s '(:request (:id 1) :title "run" :options nil))
      (aaf--write s path "theirs\n")
      (arc-session-answer s 'allow)
      (should (eq 'needs-you (arc-session-status s)))
      (arc-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'keep)
      (should (eq 'working (arc-session-status s))))))

;;;; Buffers whose file moved on

(defun aaf--touch-disk (path text)
  "Change PATH on disk behind its buffer's back, with a clearly newer mtime."
  (with-temp-file path (insert text))
  (set-file-times path (time-add (current-time) 100)))

(ert-deftest aaf-a-file-changed-on-disk-is-a-conflict ()
  (aaf--with-dir
    (let* ((path (aaf--file "a.txt" "old\n"))
           (buffer (find-file-noselect path))
           (s (aaf--session)))
      (aaf--touch-disk path "other\n")
      (let ((reply (aaf--write s path "theirs\n")))
        (should-not (car reply))
        (should (eq 'needs-you (arc-session-status s)))
        (should (equal "other\n" (aaf--disk path)))
        (should (equal "old\n" (with-current-buffer buffer (buffer-string))))
        (should-not (buffer-modified-p buffer))
        (arc-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'take)
        (should (equal '(nil) (car reply)))
        (should (equal "theirs\n" (aaf--disk path)))
        (should (equal "theirs\n" (with-current-buffer buffer (buffer-string))))
        (should-not (buffer-modified-p buffer))))))

(ert-deftest aaf-a-failed-take-keeps-the-supersession-warning ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (buffer (find-buffer-visiting path))
           (s (aaf--session)))
      (aaf--touch-disk path "other\n")
      (should-not (verify-visited-file-modtime buffer))
      (aaf--write s path "theirs\n")
      (set-file-modes path #o444)
      (arc-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'take)
      (should (equal "other\n" (aaf--disk path)))
      (should (buffer-modified-p buffer))
      (should-not (verify-visited-file-modtime buffer)))))

(ert-deftest aaf-a-write-keeps-markers-in-the-unchanged-prefix ()
  (aaf--with-dir
    (let* ((path (aaf--file "a.txt" "keep\nold\n"))
           (buffer (find-file-noselect path))
           (marker (with-current-buffer buffer (copy-marker 3))))
      (aaf--write (aaf--session) path "keep\nnew\n")
      (should (= 3 (marker-position marker)))
      (should (equal "keep\nnew\n" (with-current-buffer buffer (buffer-string))))
      (should-not (buffer-modified-p buffer)))))

(ert-deftest aaf-a-failed-write-leaves-the-buffer-alone ()
  (aaf--with-dir
    (let* ((path (aaf--file "a.txt" "old\n"))
           (buffer (find-file-noselect path))
           (reply nil))
      (set-file-modes path #o444)
      (setq reply (aaf--write (aaf--session) path "new\n"))
      (should (eql -32603 (plist-get (car (car reply)) :code)))
      (should (equal "old\n" (with-current-buffer buffer (buffer-string))))
      (should-not (buffer-modified-p buffer)))))

(ert-deftest aaf-a-failed-take-is-marked-and-reported ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session))
           (reply (aaf--write s path "theirs\n")))
      (set-file-modes path #o444)
      (arc-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'take)
      (should (eql -32603 (plist-get (car (car reply)) :code)))
      (should (eq 'error (plist-get (aaf--conflict s) :answer)))
      (should (cl-find 'notice (arc-session-entries s)
                       :key (lambda (e) (plist-get e :type))))
      (should (equal "disk\n" (aaf--disk path))))))

(ert-deftest aaf-a-write-keeps-the-files-line-endings ()
  (aaf--with-dir
    (let* ((path (expand-file-name "crlf.txt" aaf--dir)))
      (let ((coding-system-for-write 'binary))
        (write-region "one\r\ntwo\r\n" nil path nil 'silent))
      (find-file-noselect path)
      (aaf--write (aaf--session) path "one\ntwo\nthree\n")
      (should (equal "one\r\ntwo\r\nthree\r\n"
                     (with-temp-buffer
                       (set-buffer-multibyte nil)
                       (insert-file-contents-literally path)
                       (buffer-string)))))))

;;;; Paths from the agent

(ert-deftest aaf-relative-paths-resolve-against-the-project ()
  (aaf--with-dir
    (let ((s (aaf--session)))
      (aaf--file "a.txt" "x\n")
      (should (equal (expand-file-name "a.txt" aaf--dir)
                     (arc-acp-fs-resolve s "a.txt")))
      (should (equal "/etc/passwd" (arc-acp-fs-resolve s "/etc/passwd"))))))

(ert-deftest aaf-a-relative-path-may-not-escape-the-project ()
  (aaf--with-dir
    (let* ((s (aaf--session))
           (err (should-error (arc-acp-fs-resolve s "../outside.txt") :type 'jsonrpc-error)))
      (should (eql -32002 (alist-get 'jsonrpc-error-code (cdr err))))
      (should (string-match-p (regexp-quote "../outside.txt")
                              (alist-get 'jsonrpc-error-message (cdr err)))))))

;;;; Through the fake agent

(defvar aaf--log nil)

(defun aaf--agent-session (scenario)
  "Start a session on the fake agent running SCENARIO, and return it."
  (let* ((file (make-temp-file "aaf-scn"))
         (_ (with-temp-file file (prin1 scenario (current-buffer))))
         (backend (make-arc-acp-backend
                   :name "fake" :command (arc-test-fake-agent file aaf--log)))
         (s (arc-session-create backend aaf--dir "t")))
    (arc-backend-start backend s)
    (arc-test-wait-until (lambda () (eq 'idle (arc-session-status s))))
    s))

(defun aaf--stop (s)
  (when-let* ((p (plist-get (arc-session-state s) :process)))
    (set-process-sentinel p #'ignore)
    (delete-process p)))

(defun aaf--replies ()
  (cl-remove-if (lambda (m) (plist-get m :method)) (arc-test-fake-log aaf--log)))

(ert-deftest aaf-end-to-end-through-the-fake ()
  (aaf--with-dir
    (let* ((aaf--log (make-temp-file "aaf-log"))
           (path (aaf--unsaved "a.txt"))
           (process-environment (cons (concat "FAKE_ACP_FILE=" path) process-environment))
           (s (aaf--agent-session
               '(:turns (((:request "fs/write_text_file"
                                    (:sessionId "fake-1" :path "FILE" :content "theirs\n"))))))))
      (unwind-protect
          (progn
            (arc-session-send s "go")
            (arc-test-wait-until (lambda () (eq 'needs-you (arc-session-status s))))
            (should (null (aaf--replies)))
            (arc-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'take)
            (arc-test-wait-until (lambda () (eq 'idle (arc-session-status s))))
            (let ((reply (car (aaf--replies))))
              (should (plist-member reply :result))
              (should-not (plist-get reply :error)))
            (should (equal "theirs\n" (aaf--disk path))))
        (aaf--stop s)))))

(ert-deftest aaf-keep-mine-reaches-the-agent-as-an-error ()
  (aaf--with-dir
    (let* ((aaf--log (make-temp-file "aaf-log"))
           (path (aaf--unsaved "a.txt"))
           (process-environment (cons (concat "FAKE_ACP_FILE=" path) process-environment))
           (s (aaf--agent-session
               '(:turns (((:request "fs/write_text_file"
                                    (:sessionId "fake-1" :path "FILE" :content "theirs\n"))))))))
      (unwind-protect
          (progn
            (arc-session-send s "go")
            (arc-test-wait-until (lambda () (eq 'needs-you (arc-session-status s))))
            (arc-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'keep)
            (arc-test-wait-until (lambda () (eq 'idle (arc-session-status s))))
            (should (eql -32001 (plist-get (plist-get (car (aaf--replies)) :error) :code)))
            (should (equal "disk\n" (aaf--disk path))))
        (aaf--stop s)))))

(ert-deftest aaf-a-cancel-with-a-write-waiting-touches-nothing ()
  (aaf--with-dir
    (let* ((aaf--log (make-temp-file "aaf-log"))
           (path (aaf--unsaved "a.txt"))
           (process-environment (cons (concat "FAKE_ACP_FILE=" path) process-environment))
           (s (aaf--agent-session
               '(:turns (((:request "fs/write_text_file"
                                    (:sessionId "fake-1" :path "FILE" :content "theirs\n"))))))))
      (unwind-protect
          (progn
            (arc-session-send s "go")
            (arc-test-wait-until (lambda () (eq 'needs-you (arc-session-status s))))
            (arc-session-cancel s)
            (arc-test-wait-until (lambda () (eq 'idle (arc-session-status s))))
            (should (eq 'cancelled (plist-get (aaf--conflict s) :answer)))
            (should (eql -32001 (plist-get (plist-get (car (aaf--replies)) :error) :code)))
            (should (equal "disk\n" (aaf--disk path)))
            (should (buffer-modified-p (find-buffer-visiting path))))
        (aaf--stop s)))))

(ert-deftest aaf-a-dead-agent-cancels-a-waiting-write ()
  (aaf--with-dir
    (let* ((aaf--log (make-temp-file "aaf-log"))
           (path (aaf--unsaved "a.txt"))
           (process-environment (cons (concat "FAKE_ACP_FILE=" path) process-environment))
           (s (aaf--agent-session
               '(:turns (((:request "fs/write_text_file"
                                    (:sessionId "fake-1" :path "FILE" :content "theirs\n"))))))))
      (unwind-protect
          (progn
            (arc-session-send s "go")
            (arc-test-wait-until (lambda () (eq 'needs-you (arc-session-status s))))
            (delete-process (plist-get (arc-session-state s) :process))
            (arc-test-wait-until (lambda () (eq 'failed (arc-session-status s))))
            (should (eq 'cancelled (plist-get (aaf--conflict s) :answer)))
            (should (equal "disk\n" (aaf--disk path))))
        (aaf--stop s)))))

(ert-deftest aaf-a-write-replies-with-an-empty-object ()
  (aaf--with-dir
    (let* ((aaf--log (make-temp-file "aaf-log"))
           (path (expand-file-name "new.txt" aaf--dir))
           (process-environment (cons (concat "FAKE_ACP_FILE=" path) process-environment))
           (s (aaf--agent-session
               '(:turns (((:request "fs/write_text_file"
                                    (:sessionId "fake-1" :path "FILE" :content "x\n"))))))))
      (unwind-protect
          (let* ((results nil)
                 (spy (lambda (_conn &rest args)
                        (when (plist-member args :result)
                          (push (plist-get args :result) results)))))
            (advice-add 'jsonrpc-connection-send :before spy)
            (unwind-protect
                (progn
                  (arc-session-send s "go")
                  (arc-test-wait-until (lambda () (eq 'idle (arc-session-status s)))))
              (advice-remove 'jsonrpc-connection-send spy))
            (should (plist-member (car (aaf--replies)) :result))
            (should (cl-find-if (lambda (r) (and (hash-table-p r) (zerop (hash-table-count r))))
                                results)))
        (aaf--stop s)))))

(ert-deftest aaf-malformed-parameters-are-answered-with-invalid-params ()
  (aaf--with-dir
    (let* ((aaf--log (make-temp-file "aaf-log"))
           (s (aaf--agent-session
               '(:turns (((:request "fs/write_text_file" (:sessionId "fake-1" :content "x"))
                          (:request "fs/write_text_file" (:sessionId "fake-1" :path 5 :content "x"))
                          (:request "fs/write_text_file" (:sessionId "fake-1" :path "a.txt" :content 5))
                          (:request "fs/read_text_file" (:sessionId "fake-1"))
                          (:request "fs/read_text_file" (:sessionId "fake-1" :path "a.txt" :line "x"))))))))
      (unwind-protect
          (progn
            (arc-session-send s "go")
            (arc-test-wait-until (lambda () (eq 'idle (arc-session-status s))))
            (let ((replies (aaf--replies)))
              (should (= 5 (length replies)))
              (dolist (r replies)
                (should (eql -32602 (plist-get (plist-get r :error) :code))))))
        (aaf--stop s)))))

(ert-deftest aaf-a-read-through-the-fake-sees-unsaved-edits ()
  (aaf--with-dir
    (let* ((aaf--log (make-temp-file "aaf-log"))
           (path (aaf--unsaved "a.txt"))
           (process-environment (cons (concat "FAKE_ACP_FILE=" path) process-environment))
           (s (aaf--agent-session
               '(:turns (((:request "fs/read_text_file"
                                    (:sessionId "fake-1" :path "FILE"))))))))
      (unwind-protect
          (progn
            (arc-session-send s "go")
            (arc-test-wait-until (lambda () (eq 'idle (arc-session-status s))))
            (should (equal "mine disk\n"
                           (plist-get (plist-get (car (aaf--replies)) :result) :content))))
        (aaf--stop s)))))

;;;; The chat keys

(ert-deftest aaf-the-chat-entry-carries-k-t-and-d ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session))
           (chat (arc-chat-open s)))
      (unwind-protect
          (progn
            (aaf--write s path "theirs\n")
            (with-current-buffer chat
              (goto-char (point-min))
              (let* ((pos (text-property-any (point-min) (point-max) 'arc-entry-id
                                             (plist-get (aaf--conflict s) :id)))
                     (map (get-text-property pos 'keymap)))
                (should (eq #'arc-chat-conflict-keep (lookup-key map "k")))
                (should (eq #'arc-chat-conflict-take (lookup-key map "t")))
                (should (eq #'arc-chat-conflict-diff (lookup-key map "d")))
                (goto-char pos)
                (arc-chat-conflict-take)))
            (should (equal "theirs\n" (aaf--disk path)))
            (with-current-buffer chat
              (should-not (get-text-property
                           (text-property-any (point-min) (point-max) 'arc-entry-id
                                              (plist-get (aaf--conflict s) :id))
                           'keymap))))
        (kill-buffer chat)))))

;;;; Files the agent wrote itself

(defun aaf--locations (&rest paths)
  "Return PATHS as an ACP `locations' array: a vector of (:path PATH)."
  (vconcat (mapcar (lambda (p) (list :path p)) paths)))

(defun aaf--completed (session &rest fields)
  "Send SESSION a completed tool call with FIELDS; return its entry."
  (arc-acp--update session (append (list :sessionUpdate "tool_call" :toolCallId "c1"
                                         :status "completed")
                                   fields))
  (arc-session-last-entry session 'tool))

(defun aaf--behind-emacs (path text)
  "Write TEXT to PATH as an agent would, with a modtime clearly unlike the buffer's."
  (with-temp-file path (insert text))
  (set-file-times path (time-add (current-time) 100)))

(ert-deftest aaf-a-completed-tool-reverts-an-unmodified-buffer ()
  (aaf--with-dir
    (let* ((path (aaf--file "a.txt" "old\n"))
           (buffer (find-file-noselect path))
           (s (aaf--session)))
      (aaf--behind-emacs path "agent\n")
      (aaf--completed s :locations (aaf--locations path))
      (should (equal "agent\n" (with-current-buffer buffer (buffer-string))))
      (should-not (aaf--conflict s)))))

(ert-deftest aaf-a-completed-tool-never-reverts-unsaved-edits ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (buffer (find-buffer-visiting path))
           (s (aaf--session)))
      (aaf--behind-emacs path "agent\n")
      (aaf--completed s :locations (aaf--locations path))
      (should (aaf--conflict s))
      (should (eq 'needs-you (arc-session-status s)))
      (should (equal "mine disk\n" (with-current-buffer buffer (buffer-string)))))))

(ert-deftest aaf-keep-mine-after-the-fact-saves-over-the-agents-file ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session)))
      (aaf--behind-emacs path "agent\n")
      (aaf--completed s :locations (aaf--locations path))
      (arc-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'keep)
      (should (equal "mine disk\n" (aaf--disk path)))
      (should (eq 'keep (plist-get (aaf--conflict s) :answer))))))

(ert-deftest aaf-take-after-the-fact-reverts-the-buffer ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session)))
      (aaf--behind-emacs path "agent\n")
      (aaf--completed s :locations (aaf--locations path))
      (arc-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'take)
      (should (equal "agent\n" (with-current-buffer (find-buffer-visiting path) (buffer-string))))
      (should (equal "agent\n" (aaf--disk path))))))

(ert-deftest aaf-a-diff-item-path-counts-too ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session)))
      (aaf--behind-emacs path "agent\n")
      (aaf--completed s :content (vector (list :type "diff" :path path :oldText "disk\n" :newText "x\n")))
      (should (aaf--conflict s)))))

(ert-deftest aaf-a-relative-location-resolves-against-the-project ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session)))
      (aaf--behind-emacs path "agent\n")
      (aaf--completed s :locations (vector (list :path "a.txt")))
      (should (equal path (plist-get (aaf--conflict s) :path))))))

(ert-deftest aaf-a-repeated-completed-raises-one-conflict ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session)))
      (aaf--behind-emacs path "agent\n")
      (aaf--completed s :locations (aaf--locations path))
      (arc-acp--update s (list :sessionUpdate "tool_call_update" :toolCallId "c1"
                               :status "completed"))
      (should (= 1 (length (arc-session-pending-conflicts s)))))))

(ert-deftest aaf-a-refused-path-is-a-notice-not-an-error ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session)))
      (aaf--behind-emacs path "agent\n")
      (aaf--completed s :locations (aaf--locations "../outside" path))
      (should (arc-session-last-entry s 'notice))
      (should (aaf--conflict s)))))

(ert-deftest aaf-a-cancel-leaves-an-after-the-fact-conflict-pending ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session)))
      (aaf--behind-emacs path "agent\n")
      (aaf--completed s :locations (aaf--locations path))
      (arc-acp--cancel-conflicts s)
      (should (= 1 (length (arc-session-pending-conflicts s)))))))

(ert-deftest aaf-a-second-completion-adds-a-second-conflict ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session)))
      (aaf--behind-emacs path "agent\n")
      (aaf--completed s :locations (aaf--locations path))
      (arc-acp--update s (list :sessionUpdate "tool_call" :toolCallId "c2"
                               :status "completed" :locations (aaf--locations path)))
      (should (= 2 (length (arc-session-pending-conflicts s)))))))

(ert-deftest aaf-a-failed-keep-restores-the-modtime-and-reports ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session)))
      (aaf--behind-emacs path "agent\n")
      (aaf--completed s :locations (aaf--locations path))
      (cl-letf (((symbol-function 'save-buffer) (lambda (&rest _) (error "disk full"))))
        (arc-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'keep))
      (should (eq 'error (plist-get (aaf--conflict s) :answer)))
      (should (arc-session-last-entry s 'notice))
      (should-not (verify-visited-file-modtime (find-buffer-visiting path))))))

(ert-deftest aaf-a-tool-naming-an-unchanged-file-does-nothing ()
  (aaf--with-dir
    (let* ((clean (aaf--file "clean.txt" "same\n"))
           (dirty (aaf--unsaved "dirty.txt"))
           (clean-buffer (find-file-noselect clean))
           (s (aaf--session))
           (reverted nil))
      (cl-letf (((symbol-function 'revert-buffer)
                 (lambda (&rest _) (setq reverted t))))
        (aaf--completed s :locations (vector (list :path clean) (list :path dirty))))
      (should-not reverted)
      (should-not (aaf--conflict s))
      (should (equal "same\n" (with-current-buffer clean-buffer (buffer-string))))
      (should (equal "mine disk\n" (with-current-buffer (find-buffer-visiting dirty) (buffer-string)))))))

(ert-deftest aaf-take-refuses-after-the-person-edited-again ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (buffer (find-buffer-visiting path))
           (s (aaf--session)))
      (aaf--behind-emacs path "agent\n")
      (aaf--completed s :locations (aaf--locations path))
      (with-current-buffer buffer (insert "more "))
      (arc-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'take)
      (should (equal "mine more disk\n" (with-current-buffer buffer (buffer-string))))
      (should (= 1 (length (arc-session-pending-conflicts s))))
      (should (arc-session-last-entry s 'notice)))))

(ert-deftest aaf-keep-and-take-with-the-buffer-gone-report-an-error ()
  (dolist (choice '(keep take))
    (aaf--with-dir
      (let* ((path (aaf--unsaved "a.txt"))
             (s (aaf--session)))
        (aaf--behind-emacs path "agent\n")
        (aaf--completed s :locations (aaf--locations path))
        (with-current-buffer (find-buffer-visiting path)
          (set-buffer-modified-p nil) (kill-buffer))
        (arc-session-resolve-conflict s (plist-get (aaf--conflict s) :id) choice)
        (should (eq 'error (plist-get (aaf--conflict s) :answer)))
        (should (string-match-p "nothing was done"
                                (plist-get (arc-session-last-entry s 'notice) :text)))
        (should (equal "agent\n" (aaf--disk path)))))))
