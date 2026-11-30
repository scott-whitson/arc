;;; arc-test-helpers.el --- shared test isolation helpers -*- lexical-binding: t; -*-
(require 'arc)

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

(provide 'arc-test-helpers)
;;; arc-test-helpers.el ends here
