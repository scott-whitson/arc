;;; test-arc-agents-live.el --- the real agents, opt in -*- lexical-binding: t; -*-
;; Every other suite runs against the fake agent.  These two start the real
;; `pi-bolt' and `claude-agent-acp' and make one small model call each, through
;; whatever provider the agent is configured with, so they cost money and need
;; credentials.  They run only with ARC_LIVE_AGENTS=1, and CI does not set it.
(require 'ert)
(defvar aal-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path aal-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'cl-lib)
(require 'arc-acp)
(require 'arc-test-helpers)

(defun aal--live-p (program)
  "Return non-nil when live tests are enabled and PROGRAM is on `exec-path'."
  (and (equal (getenv "ARC_LIVE_AGENTS") "1") (executable-find program)))

(defun aal--ready-p (session)
  "Return non-nil when SESSION is idle and an agent entry says \"ready\"."
  (and (eq (arc-session-status session) 'idle)
       (cl-some (lambda (e)
                  (and (eq (plist-get e :type) 'agent)
                       (string-match-p "ready" (downcase (or (plist-get e :text) "")))))
                (arc-session-entries session))))

(defun aal--answers (name command)
  "Start backend NAME running COMMAND and check it answers a prompt.
On failure the agent's stderr buffer is included in the error."
  (arc-test-with-temp-db
   (let* ((arc-session-directory (make-temp-file "aal-sessions" t))
          (arc-session-events-functions nil)
          ;; The default server runs `arc mcp', which needs a daemon.
          (arc-session-mcp-servers nil)
          (project (make-temp-file "aal-project" t))
          (backend (make-arc-acp-backend :name name :command command))
          (session (arc-session-create backend project name)))
     (unwind-protect
         (progn
           (arc-backend-start backend session)
           ;; The session is `starting', so the prompt waits in the queue.
           (arc-session-send session "reply with the single word ready")
           (condition-case err
               (arc-test-wait-until (lambda () (aal--ready-p session)) 120)
             (ert-test-failed
              (let ((stderr (get-buffer (format "*arc-acp %s stderr*" (arc-session-id session)))))
                (ert-fail (list (cadr err) (arc-session-status session)
                                (arc-session-entries session)
                                (and stderr (with-current-buffer stderr (buffer-string)))))))))
       (ignore-errors (arc-session-end session))
       (delete-directory project t)
       (delete-directory arc-session-directory t)))))

(ert-deftest alive-pi-answers-a-prompt ()
  (skip-unless (aal--live-p "pi-bolt"))
  (aal--answers "pi" '("pi-bolt" "--acp")))

(ert-deftest alive-claude-answers-a-prompt ()
  (skip-unless (aal--live-p "claude-agent-acp"))
  (aal--answers "claude" '("claude-agent-acp")))

(provide 'test-arc-agents-live)
