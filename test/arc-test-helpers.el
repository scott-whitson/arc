;;; arc-test-helpers.el --- shared test isolation helpers -*- lexical-binding: t; -*-
(require 'ert)
(require 'arc)
(require 'arc-session)

(defmacro arc-test-with-temp-db (&rest body)
  "Run BODY against a throwaway arc database.
Binds `arc-db-directory' to a fresh temp directory and `arc--db' to
nil, so BODY can never read or write the user's real arc.sqlite, then
cleans up unconditionally, regardless of how BODY exits."
  `(let* ((arc-db-directory (make-temp-file "arc-test" t))
          (arc--db nil)
          ;; A fresh database must not see a previous test's cached stats or
          ;; freshness report: both caches are keyed by the write generation,
          ;; and opening a new temp DB does not move it.  Without these the
          ;; tool tests read whichever report the last suite left behind.
          (arc-index--stats-cache nil)
          (arc--freshness-cache nil))
     (unwind-protect (progn ,@body)
       (arc-close-db)
       (delete-directory arc-db-directory t))))

(defconst arc-test--dir (file-name-directory (or load-file-name buffer-file-name))
  "Directory holding the test helpers and the fake agent.")

(defun arc-test-fake-agent (scenario-file log-file)
  "Return the command list that runs the fake ACP agent on SCENARIO-FILE.
The agent appends each message it receives to LOG-FILE; see
test/fake-acp-agent.el for the scenario format."
  (list (expand-file-name invocation-name invocation-directory)
        "-Q" "-batch"
        "-l" (expand-file-name "fake-acp-agent.el"
                               arc-test--dir)
        scenario-file log-file))

(defun arc-test-fake-log (log-file)
  "Return the message plists the fake agent logged to LOG-FILE, in order."
  (when (file-exists-p log-file)
    (with-temp-buffer
      (insert-file-contents log-file)
      (goto-char (point-min))
      (let (msgs)
        (condition-case nil
            (while t (push (read (current-buffer)) msgs))
          (end-of-file nil))
        (nreverse msgs)))))

(defun arc-test-wait-until (pred &optional seconds)
  "Run process output until PRED returns non-nil, and return its value.
Give up after SECONDS (default 5) by failing the running test, so a
test waiting on an agent that never answers reports what it waited for
instead of hanging."
  (let ((deadline (+ (float-time) (or seconds 5)))
        value)
    (while (and (not (setq value (funcall pred)))
                (< (float-time) deadline))
      (accept-process-output nil 0.02))
    (or value (ert-fail (format "timed out after %ss waiting for %S"
                                (or seconds 5) pred)))))

;;; A stub session backend.  Every `arc-backend-*' method records
;; (METHOD . ARGS) on `calls', newest first, so a test can assert what the
;; session model asked of its backend without any agent behind it.
;; `can-steer' makes `arc-backend-steer' succeed instead of returning nil.
(cl-defstruct arc-test-backend calls can-steer)

(defun arc-test-backend--note (backend method &rest args)
  "Record METHOD and ARGS on BACKEND's call log."
  (push (cons method args) (arc-test-backend-calls backend)))

(defun arc-test-backend-methods (backend method)
  "Return BACKEND's logged calls to METHOD, oldest first, as argument lists."
  (cl-loop for call in (reverse (arc-test-backend-calls backend))
           when (eq (car call) method) collect (cdr call)))

(cl-defmethod arc-backend-name ((_b arc-test-backend)) "test")
(cl-defmethod arc-backend-start ((b arc-test-backend) s)
  (arc-test-backend--note b 'start s))
(cl-defmethod arc-backend-prompt ((b arc-test-backend) s text)
  (arc-test-backend--note b 'prompt s text))
(cl-defmethod arc-backend-cancel ((b arc-test-backend) s)
  (arc-test-backend--note b 'cancel s))
(cl-defmethod arc-backend-answer ((b arc-test-backend) s request choice)
  (arc-test-backend--note b 'answer s request choice))
(cl-defmethod arc-backend-stop ((b arc-test-backend) s)
  (arc-test-backend--note b 'stop s))
(cl-defmethod arc-backend-steer ((b arc-test-backend) s text)
  (arc-test-backend--note b 'steer s text)
  (arc-test-backend-can-steer b))

(provide 'arc-test-helpers)
;;; arc-test-helpers.el ends here
