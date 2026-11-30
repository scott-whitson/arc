;;; test-arc-session-store.el --- sessions outlive Emacs -*- lexical-binding: t; -*-
(require 'ert)
(defvar ass-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path ass-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'cl-lib)
(require 'arc-sessions)
(require 'arc-index)
(require 'arc-test-helpers)
(require 'arc-test-vec0)
(arc-test-ensure-vec0-or-skip!)

(defmacro ass--with-store (&rest body)
  "Run BODY with a scratch database, transcript directory and registry."
  (declare (indent 0))
  `(arc-test-with-temp-db
    (let ((arc-session-directory (make-temp-file "ass-dir" t))
          (arc-session--registry (make-hash-table :test #'equal))
          (arc-session-events-functions nil))
      (unwind-protect (progn ,@body)
        (delete-directory arc-session-directory t)))))

(defun ass--session (&optional backend)
  "Return a session with a user turn, a thought, an answer and a tool call."
  (let ((s (arc-session-create (or backend (make-arc-test-backend)) "/proj" "My title")))
    (setf (arc-session-backend-id s) "fake-1")
    (arc-session-add-entry s '(:type user :text "hello agent"))
    (arc-session-add-entry s '(:type thought :text "secret musing"))
    (arc-session-add-entry s '(:type tool :title "Read foo.el"))
    (arc-session-add-entry s '(:type agent :text "hello human"))
    s))

(ert-deftest ass-save-writes-the-row-and-the-transcript ()
  (ass--with-store
    (let ((s (ass--session)))
      (arc-session-save s)
      (arc-session-save s)              ; idempotent
      (should (= 1 (caar (sqlite-select (arc-db) "SELECT count(*) FROM sessions;"))))
      (should (equal (list (arc-session-id s) "test" "fake-1" "/proj" "My title")
                     (car (sqlite-select (arc-db) "SELECT id, backend, backend_id, project, title
FROM sessions;"))))
      (let ((text (with-temp-buffer
                    (insert-file-contents (arc-session-file s))
                    (buffer-string))))
        (should (string-prefix-p "# My title\n" text))
        (should (string-match-p "^## You\n\nhello agent" text))
        (should (string-match-p "^## Agent\n\nhello human" text))
        (should (string-match-p "Tool: Read foo.el" text))
        (should-not (string-match-p "secret musing" text)))
      (should (equal (list (concat (arc-session-id s) ".md"))
                     (directory-files arc-session-directory nil "\\`[^.]"))))))

(ert-deftest ass-a-turn-ending-saves-through-the-hook ()
  (ass--with-store
    (let ((arc-session-events-functions (list #'arc-session--persist))
          (s (ass--session)))
      (arc-session-turn-ended s nil)
      (should (file-exists-p (arc-session-file s)))
      (should (equal '("idle") (car (sqlite-select (arc-db) "SELECT status FROM sessions;")))))))

(ert-deftest ass-stored-sessions-load-as-done ()
  (ass--with-store
    (let ((s (ass--session)) (backend (make-arc-test-backend)))
      (arc-session-save s)
      (clrhash arc-session--registry)
      (let ((arc-session-backend-resolver (lambda (_name) backend)))
        (arc-session-load-stored)
        (arc-session-load-stored))      ; twice: no duplicates
      (let ((loaded (arc-session-get (arc-session-id s))))
        (should (= 1 (length (arc-session-all))))
        (should (eq 'done (arc-session-status loaded)))
        (should (equal "fake-1" (arc-session-backend-id loaded)))
        (should (equal "My title" (arc-session-title loaded)))
        (should (= (arc-session-created s) (arc-session-created loaded)))
        (should-not (arc-session-state loaded))))))

(defun ass--resume (capabilities)
  "Save a session, reload it, and resume it on a fake agent with CAPABILITIES.
Return (SESSION . LOG-FILE)."
  (let* ((log (make-temp-file "ass-log"))
         (scenario (make-temp-file "ass-scn"))
         (backend (make-arc-acp-backend
                   :name "fake" :command (arc-test-fake-agent scenario log)))
         (s (ass--session backend)))
    (with-temp-file scenario
      (prin1 `(:capabilities ,capabilities) (current-buffer)))
    (arc-session-save s)
    (setf (arc-session-entries s) nil (arc-session-status s) 'done)
    (arc-backend-resume backend s)
    (cons s log)))

(ert-deftest ass-resume-loads-when-the-agent-can ()
  (ass--with-store
    (pcase-let ((`(,s . ,log) (ass--resume '(:loadSession t))))
      (unwind-protect
          (progn
            (arc-test-wait-until (lambda () (eq (arc-session-status s) 'idle)))
            (let ((load (cl-find "session/load" (arc-test-fake-log log)
                                 :key (lambda (m) (plist-get m :method)) :test #'equal)))
              (should load)
              (should (equal "fake-1" (plist-get (plist-get load :params) :sessionId)))
              (should (equal "/proj" (plist-get (plist-get load :params) :cwd)))))
        (arc-session-end s)))))

(ert-deftest ass-resume-opens-the-transcript-when-it-cannot ()
  (ass--with-store
    (save-window-excursion
      (pcase-let ((`(,s . ,log) (ass--resume '(:loadSession :json-false))))
        (unwind-protect
            (progn
              (arc-test-wait-until (lambda () (get-file-buffer (arc-session-file s))))
              (with-current-buffer (get-file-buffer (arc-session-file s))
                (should view-mode)
                (should (string-match-p "hello agent" (buffer-string))))
              (should-not (cl-find "session/load" (arc-test-fake-log log)
                                   :key (lambda (m) (plist-get m :method)) :test #'equal))
              (should (eq 'done (arc-session-status s)))
              (should (cl-find-if (lambda (e) (eq (plist-get e :type) 'notice))
                                  (arc-session-entries s))))
          (when-let* ((b (get-file-buffer (arc-session-file s)))) (kill-buffer b))
          (arc-session-end s))))))

(ert-deftest ass-opening-a-done-session-resumes-it-or-fails-it-with-a-notice ()
  "The stub backend cannot resume, so RET leaves the session failed, saying why."
  (ass--with-store
    (save-window-excursion
      (let ((s (arc-session-create (make-arc-test-backend) "/proj" "t")))
        (setf (arc-session-status s) 'done)
        (cl-letf (((symbol-function 'tabulated-list-get-id) (lambda () s)))
          (arc-sessions-open))
        (should (eq 'failed (arc-session-status s)))
        (should (string-match-p "cannot resume"
                                (plist-get (arc-session-last-entry s 'notice) :text)))
        (when-let* ((b (arc-chat-buffer s))) (kill-buffer b))))))

(ert-deftest aidx-the-sessions-collection-is-planned-but-not-enabled ()
  (should (equal 'file (alist-get "sessions" arc-index-plan nil nil #'equal)))
  (should (equal arc-session-directory
                 (alist-get "sessions" arc-collection-directory-alist nil nil #'equal)))
  (should-not (member "sessions" arc-enabled-collections)))

(provide 'test-arc-session-store)
;;; test-arc-session-store.el ends here
