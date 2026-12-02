;;; test-arc-sessions.el --- the session commands -*- lexical-binding: t; -*-
(require 'ert)
(defvar asn-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path asn-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'cl-lib)
(require 'arc-sessions)
(require 'arc-test-helpers)

;; The pane loads stored sessions the first time it is shown, which opens
;; the database.  These tests are about the pane, so they start loaded.
(setq arc-sessions--loaded t)

(ert-deftest asn-the-project-picks-the-backend ()
  (let ((arc-session-default-backend "pi")
        (arc-session-project-backends '(("~/work/x" . "claude"))))
    (should (equal (arc-session-backend-for (expand-file-name "~/work/x/")) "claude"))
    (should (equal (arc-session-backend-for "~/work/x") "claude"))
    (should (equal (arc-session-backend-for "/elsewhere/") "pi"))))

(ert-deftest asn-a-prefix-argument-asks ()
  (let ((arc-session-backends '(("pi" "p") ("claude" "c")))
        (arc-session-project-backends nil)
        (arc-session-default-backend "pi")
        asked)
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_prompt collection &rest _)
                 (setq asked (mapcar #'car collection))
                 "claude")))
      (should (equal (arc-session--choose-backend "/x/" t) "claude"))
      (should (equal asked '("pi" "claude")))
      (setq asked nil)
      (should (equal (arc-session--choose-backend "/x/" nil) "pi"))
      (should-not asked))))

(ert-deftest asn-an-unknown-backend-is-named ()
  (let ((arc-session-backends '(("pi" "p"))))
    (should (string-match-p "nope" (error-message-string
                                    (should-error (arc-session-make-backend "nope")
                                                  :type 'user-error))))))

(ert-deftest asn-new-starts-the-session-and-opens-its-buffer ()
  (let* ((scenario (make-temp-file "asn-scenario"))
         (log (make-temp-file "asn-log"))
         (dir (file-name-as-directory (make-temp-file "asn-proj" t)))
         (arc-session-backends
          (list (cons "fake" (arc-test-fake-agent scenario log))))
         (arc-session-default-backend "fake")
         (arc-session-project-backends nil)
         (arc-session-events-functions nil)
         (default-directory dir)
         session buf)
    (with-temp-file scenario (prin1 '(:turns nil) (current-buffer)))
    (unwind-protect
        (cl-letf (((symbol-function 'project-current) (lambda (&rest _) nil))
                  ((symbol-function 'read-directory-name) (lambda (&rest _) dir))
                  ((symbol-function 'read-string)
                   (lambda (_prompt default &rest _) default))
                  ((symbol-function 'pop-to-buffer) #'set-buffer))
          (setq buf (arc-session-new))
          (setq session (car (arc-session-all)))
          (should (eq buf (arc-chat-buffer session)))
          (should (equal (arc-session-project session) dir))
          (should (equal (arc-session-title session)
                         (file-name-nondirectory (directory-file-name dir))))
          (should (equal (arc-backend-name (arc-session-backend session)) "fake"))
          (arc-test-wait-until (lambda () (eq (arc-session-status session) 'idle))))
      (when session
        (when-let* ((p (plist-get (arc-session-state session) :process)))
          (set-process-sentinel p #'ignore)
          (delete-process p)))
      (when (buffer-live-p buf) (kill-buffer buf))
      (delete-directory dir t))))

;; The one-key commands bind the backend, so they start without asking
;; for a title; with C-u they ask where to start instead.
(defun asess-run-new (command &optional prefix)
  "Call COMMAND on the fake agent as `claude' and `pi' from a project-less dir.
PREFIX is the prefix argument.  Return (SESSION ASKED-DIR), where
ASKED-DIR is the prompt `read-directory-name' was called with, if any."
  (let* ((scenario (make-temp-file "asess-scenario"))
         (dir (file-name-as-directory (make-temp-file "asess-proj" t)))
         (fake (arc-test-fake-agent scenario (make-temp-file "asess-log")))
         (arc-session--registry (make-hash-table :test #'equal))
         (arc-session-backends (list (cons "claude" fake) (cons "pi" fake)))
         (arc-session-project-backends nil)
         (arc-session-events-functions nil)
         (default-directory temporary-file-directory)
         asked session buf)
    (with-temp-file scenario (prin1 '(:turns nil) (current-buffer)))
    (unwind-protect
        (cl-letf (((symbol-function 'project-current) (lambda (&rest _) nil))
                  ((symbol-function 'read-directory-name)
                   (lambda (prompt &rest _) (setq asked prompt) dir))
                  ((symbol-function 'read-string)
                   (lambda (&rest _) (error "Asked for a title")))
                  ((symbol-function 'pop-to-buffer) #'set-buffer))
          (let ((current-prefix-arg prefix))
            (setq buf (call-interactively command)))
          (setq session (car (arc-session-all)))
          (should (eq buf (arc-chat-buffer session)))
          (list (list (arc-session-project session)
                      (arc-session-title session)
                      (arc-backend-name (arc-session-backend session)))
                asked))
      (when session
        (when-let* ((p (plist-get (arc-session-state session) :process)))
          (set-process-sentinel p #'ignore)
          (delete-process p)))
      (when (buffer-live-p buf) (kill-buffer buf))
      (delete-directory dir t))))

(ert-deftest asess-new-claude-no-title-prompt ()
  (pcase-let ((`((,project ,title ,backend) ,asked)
               (asess-run-new #'arc-session-new-claude)))
    (should (equal project (file-name-as-directory temporary-file-directory)))
    (should (equal title (file-name-nondirectory
                          (directory-file-name temporary-file-directory))))
    (should (equal backend "claude"))
    (should-not asked)))

(ert-deftest asess-new-c-u-asks-directory ()
  (pcase-let ((`((,project ,_title ,backend) ,asked)
               (asess-run-new #'arc-session-new-pi '(4))))
    (should (string-prefix-p (file-name-as-directory temporary-file-directory)
                             project))
    (should (string-match-p "asess-proj" project))
    (should (equal backend "pi"))
    (should (equal asked "Start pi in: "))))

(ert-deftest asess-new-pi-without-its-program-is-refused ()
  (let ((arc-session--registry (make-hash-table :test #'equal))
        (arc-session-backends '(("pi" "asess-no-such-program" "--acp"))))
    (should (string-match-p "asess-no-such-program"
                            (error-message-string
                             (should-error (call-interactively #'arc-session-new-pi)
                                           :type 'user-error))))
    (should-not (arc-session-all))))

;;; The sessions pane

(defmacro asp-with-sessions (specs &rest body)
  "Run BODY with fresh sessions made from SPECS, each (VAR PROJECT STATUS CREATED).
`arc-session-events-functions' is empty, so the pane is not subscribed."
  (declare (indent 1))
  `(let ((arc-session--registry (make-hash-table :test #'equal))
         (arc-session-events-functions nil)
         (backend (make-arc-test-backend)))
     (let ,(mapcar (lambda (spec)
                     `(,(nth 0 spec)
                       (let ((s (arc-session-create backend ,(nth 1 spec)
                                                    ,(symbol-name (nth 0 spec)))))
                         (setf (arc-session-status s) ',(nth 2 spec)
                               (arc-session-created s) ,(nth 3 spec))
                         s)))
                   specs)
       ,@body)))

(defun asp-ids ()
  "Return the pane's row ids with sessions shown by title."
  (mapcar (lambda (row) (if (arc-session-p (car row))
                            (arc-session-title (car row))
                          (car row)))
          (arc-sessions--rows)))

(ert-deftest asp-capital-i-starts-a-self-session ()
  (should (eq 'arc-self-new (lookup-key arc-sessions-mode-map "I"))))

(ert-deftest asp-rows-put-needs-you-first ()
  (asp-with-sessions ((a "/p/" idle 1.0) (b "/p/" needs-you 0.5)
                      (c "/p/" working 2.0) (d "/q/" idle 9.0)
                      (e "/r/" needs-you 0.1))
    (should (equal (asp-ids) '("/p/" "b" "c" "a" "/r/" "e" "/q/" "d")))))

(ert-deftest asp-rows-group-by-project ()
  (asp-with-sessions ((a "/p/" idle 1.0) (b "/q/" idle 2.0) (c "/p" done 3.0))
    (should (equal (asp-ids) '("/p/" "c" "a" "/q/" "b")))
    (let ((row (car (cdr (arc-sessions--rows)))))
      (should (equal (aref (cadr row) 0) "✓"))
      (should (equal (aref (cadr row) 2) "test")))))

(ert-deftest asp-a-status-change-refreshes-the-pane ()
  (asp-with-sessions ((a "/p/" idle 1.0))
    (unwind-protect
        (save-window-excursion
          (arc-sessions)
          (with-current-buffer arc-sessions--buffer-name
            (should (string-match-p "○" (buffer-string))))
          (arc-session-set-status a 'needs-you)
          (arc-session-set-status a 'working)
          (arc-session-set-status a 'needs-you)
          ;; Batch Emacs is never idle, so run the pending timer by hand.
          ;; Three events must have armed exactly one.
          (should (timerp arc-sessions--timer))
          (should (= 1 (cl-count #'arc-sessions--refresh timer-idle-list
                                 :key #'timer--function)))
          (timer-event-handler arc-sessions--timer)
          (should-not arc-sessions--timer)
          (with-current-buffer arc-sessions--buffer-name
            (should (string-match-p "◐" (buffer-string))))
          (with-current-buffer arc-sessions--buffer-name
            (should-not (string-match-p "○" (buffer-string)))))
      (when (get-buffer arc-sessions--buffer-name)
        (kill-buffer arc-sessions--buffer-name))
      (should-not (memq 'arc-sessions--on-event arc-session-events-functions)))))

(ert-deftest asp-a-hook-error-does-not-propagate ()
  (cl-letf (((symbol-function 'run-with-idle-timer)
             (lambda (&rest _) (error "boom"))))
    (let ((arc-sessions--timer nil))
      (arc-sessions--on-event nil 'created nil))))

(ert-deftest asp-ret-opens-the-session-buffer ()
  (asp-with-sessions ((a "/p/" idle 1.0))
    (let (chat)
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (arc-sessions)
            (with-current-buffer arc-sessions--buffer-name
              (goto-char (point-min))
              (arc-sessions-open)   ; on the heading: nothing happens
              (forward-line 1)
              (should (eq (tabulated-list-get-id) a))
              (arc-sessions-open))
            (setq chat (arc-chat-buffer a))
            (should chat)
            (should (eq (window-buffer (selected-window)) chat))
            (should-not (window-parameter (selected-window) 'window-side)))
        (when (get-buffer arc-sessions--buffer-name)
          (kill-buffer arc-sessions--buffer-name))
        (when (buffer-live-p chat) (kill-buffer chat))))))

(ert-deftest asp-running-it-again-hides-the-pane ()
  (asp-with-sessions ((a "/p/" idle 1.0))
    (save-window-excursion
      (arc-sessions)
      (should (get-buffer-window arc-sessions--buffer-name))
      (arc-sessions)
      (should-not (get-buffer-window arc-sessions--buffer-name)))
    (kill-buffer arc-sessions--buffer-name)))

(ert-deftest asn-a-missing-project-directory-is-refused ()
  (let ((arc-session--registry (make-hash-table :test #'equal))
        (arc-session-backends '(("pi" "p")))
        (arc-session-default-backend "pi")
        (gone (expand-file-name "asn-no-such-dir/" temporary-file-directory)))
    (cl-letf (((symbol-function 'project-current) (lambda (&rest _) nil))
              ((symbol-function 'read-directory-name) (lambda (&rest _) gone))
              ((symbol-function 'read-string)
               (lambda (_prompt default &rest _) default)))
      (should (string-match-p "asn-no-such-dir"
                              (error-message-string
                               (should-error (arc-session-new)
                                             :type 'user-error))))
      (should-not (arc-session-all)))))

;;; Lifetimes

(defun asp-fake-session (dir)
  "Start a session on the fake agent in DIR, and wait until it is idle."
  (let* ((scenario (make-temp-file "asp-scenario"))
         (backend (make-arc-acp-backend
                   :name "fake"
                   :command (arc-test-fake-agent scenario (make-temp-file "asp-log"))))
         (session (arc-session-create backend dir "fake")))
    (with-temp-file scenario (prin1 '(:turns nil) (current-buffer)))
    (arc-backend-start backend session)
    (arc-test-wait-until (lambda () (eq (arc-session-status session) 'idle)))
    session))

(defun asp-process (session)
  (plist-get (arc-session-state session) :process))

(ert-deftest asp-killing-the-buffer-keeps-the-session ()
  (let ((arc-session--registry (make-hash-table :test #'equal))
        (arc-session-events-functions nil)
        (dir (file-name-as-directory (make-temp-file "asp-proj" t)))
        session chat)
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (setq session (asp-fake-session dir))
          (arc-session-add-entry session (list :type 'notice :text "hello"))
          (setq chat (arc-chat-open session))
          (kill-buffer chat)
          (should (memq session (arc-session-all)))
          (should (process-live-p (asp-process session)))
          (should-not (arc-chat-buffer session))
          (arc-sessions)
          (with-current-buffer arc-sessions--buffer-name
            (goto-char (point-min))
            (forward-line 1)
            (should (eq (tabulated-list-get-id) session))
            (arc-sessions-open))
          (setq chat (arc-chat-buffer session))
          (should chat)
          (with-current-buffer chat
            (should (string-match-p "hello" (buffer-string)))))
      (when (get-buffer arc-sessions--buffer-name)
        (kill-buffer arc-sessions--buffer-name))
      (when (buffer-live-p chat) (kill-buffer chat))
      (when session (arc-session-end session))
      (delete-directory dir t))))

(ert-deftest asp-kill-emacs-leaves-no-agent-process ()
  (let ((arc-session--registry (make-hash-table :test #'equal))
        (arc-session-events-functions nil)
        (dir (file-name-as-directory (make-temp-file "asp-proj" t)))
        (sessions nil))
    (unwind-protect
        (progn
          (should (memq #'arc-acp--stop-all kill-emacs-hook))
          (push (asp-fake-session dir) sessions)
          (push (asp-fake-session dir) sessions)
          (should (cl-every (lambda (s) (process-live-p (asp-process s))) sessions))
          (arc-acp--stop-all)
          (arc-test-wait-until
           (lambda () (not (cl-some (lambda (s) (process-live-p (asp-process s)))
                                    sessions)))
           2))
      (dolist (s sessions) (arc-session-end s))
      (delete-directory dir t))))

(ert-deftest asp-ending-a-session-stops-it-and-says-so ()
  (let ((arc-session--registry (make-hash-table :test #'equal))
        (arc-session-events-functions nil)
        (dir (file-name-as-directory (make-temp-file "asp-proj" t)))
        session events)
    (unwind-protect
        (progn
          (setq session (asp-fake-session dir))
          (add-hook 'arc-session-events-functions
                    (lambda (_s event _e) (push event events)))
          (arc-session-end session)
          (should (eq (arc-session-status session) 'done))
          (should (memq 'ended events))
          (arc-test-wait-until (lambda () (not (process-live-p (asp-process session))))
                               2))
      (delete-directory dir t))))

(ert-deftest asp-c-in-the-pane-offers-the-project-at-point ()
  (asp-with-sessions ((a "/p/" idle 1.0) (b "/q/" idle 2.0))
    (let (offered)
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (arc-sessions)
            (cl-letf (((symbol-function 'project-current) (lambda (&rest _) nil))
                      ((symbol-function 'read-directory-name)
                       (lambda (_prompt dir &rest _)
                         (setq offered dir)
                         (user-error "stop"))))
              (with-current-buffer arc-sessions--buffer-name
                (setq default-directory "/elsewhere/")
                (goto-char (point-min))
                (while (not (eq (tabulated-list-get-id) a)) (forward-line 1))
                (should-error (call-interactively #'arc-session-new)
                              :type 'user-error)))
            (should (equal offered "/p/")))
        (when (get-buffer arc-sessions--buffer-name)
          (kill-buffer arc-sessions--buffer-name))))))

(ert-deftest asp-the-columns-fit-the-pane ()
  (should (<= (+ 1 (apply #'+ (mapcar (lambda (c) (1+ (nth 1 c)))
                                      (with-temp-buffer (arc-sessions-mode)
                                                        tabulated-list-format))))
              30)))

(provide 'test-arc-sessions)
;;; test-arc-sessions.el ends here
