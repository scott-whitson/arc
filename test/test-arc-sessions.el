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

(defconst asess-models
  '(:sessionId "fake-1"
    :configOptions [(:id "model" :category "model" :currentValue "opus"
                     :options [(:value "opus" :name "Opus")
                               (:group "more" :name "More"
                                :options [(:value "sonnet" :name "Sonnet")])])])
  "A session/new result that reports two models, one inside a group.")

(defvar asess-sessions nil "Sessions started by the running test.")

(defmacro asess-with-agents (backends &rest body)
  "Run BODY with fake agents BACKENDS, an alist of name to t or a program.
A name mapped to t runs the fake agent; a string names a missing program.
Sessions start in a fresh project-less directory, `asess-dir', and the
agent cache lives in a fresh `arc-session-directory'.  Any title,
completion or directory prompt fails the test unless BODY rebinds it."
  (declare (indent 1))
  `(let* ((scenario (make-temp-file "asess-scenario"))
          (fake (arc-test-fake-agent scenario (make-temp-file "asess-log")))
          (asess-dir (file-name-as-directory (make-temp-file "asess-proj" t)))
          (arc-session-directory (make-temp-file "asess-sessions" t))
          (arc-session--agents-warned nil)
          (arc-session--registry (make-hash-table :test #'equal))
          (arc-session-backends
           (mapcar (lambda (cell)
                     (if (eq (cdr cell) t) (cons (car cell) fake)
                       (list (car cell) (cdr cell))))
                   ,backends))
          (arc-session-default-backend "claude")
          (arc-session-project-backends nil)
          (arc-session-events-functions (list #'arc-session--note-agent))
          (default-directory asess-dir)
          (asess-sessions nil))
     (with-temp-file scenario
       (prin1 (list :turns nil :new-result asess-models) (current-buffer)))
     (unwind-protect
         (cl-letf (((symbol-function 'project-current) (lambda (&rest _) nil))
                   ((symbol-function 'read-string)
                    (lambda (&rest _) (error "Asked for a title")))
                   ((symbol-function 'completing-read)
                    (lambda (&rest _) (error "Asked to complete")))
                   ((symbol-function 'read-directory-name)
                    (lambda (&rest _) (error "Asked for a directory")))
                   ((symbol-function 'pop-to-buffer) #'set-buffer))
           ,@body)
       (dolist (s asess-sessions)
         (when-let* ((p (plist-get (arc-session-state s) :process)))
           (set-process-sentinel p #'ignore)
           (delete-process p))
         (when-let* ((b (arc-chat-buffer s))) (kill-buffer b)))
       (delete-directory asess-dir t)
       (delete-directory arc-session-directory t))))

(defun asess-start (&rest args)
  "Call `arc-session-new' with ARGS interactively, wait until idle.
ARGS is the prefix argument, or nothing.  Return the new session."
  (let ((current-prefix-arg (car args)))
    (call-interactively #'arc-session-new))
  (let ((session (car (sort (seq-difference (arc-session-all) asess-sessions)
                            (lambda (a b) (> (arc-session-created a)
                                             (arc-session-created b)))))))
    (push session asess-sessions)
    (arc-test-wait-until (lambda () (eq (arc-session-status session) 'idle)))
    session))

(defun asess-agent-model (session)
  (list (arc-backend-name (arc-session-backend session)) (arc-session-model session)))

(ert-deftest asess-plain-call-asks-nothing ()
  (asess-with-agents '(("claude" . t) ("pi" . t))
    (let ((session (asess-start)))
      (should (equal (asess-agent-model session) '("claude" "opus")))
      (should (equal (arc-session-project session) asess-dir))
      (should (equal (arc-session-title session)
                     (file-name-nondirectory (directory-file-name asess-dir)))))))

(ert-deftest asess-plain-call-respects-the-project-backend ()
  (asess-with-agents '(("claude" . t) ("pi" . t))
    (let ((arc-session-project-backends (list (cons asess-dir "pi"))))
      (should (equal (car (asess-agent-model (asess-start))) "pi")))))

(ert-deftest asess-models-are-cached-and-last-used-survives-restart ()
  (asess-with-agents '(("claude" . t) ("pi" . t))
    (let (picked)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt collection &rest _)
                   (setq picked (all-completions "" collection))
                   "pi · default"))
                ((symbol-function 'read-directory-name)
                 (lambda (_prompt dir &rest _) dir)))
        ;; Nothing cached yet: one bare default per agent.
        (should (equal (asess-agent-model (asess-start '(4))) '("pi" "opus")))
        (should (equal picked '("claude · default" "pi · default"))))
      (let ((file (expand-file-name ".agents.eld" arc-session-directory)))
        (should (file-exists-p file))
        (let ((data (with-temp-buffer (insert-file-contents file)
                                      (read (current-buffer)))))
          (should (equal (assoc "pi" (plist-get data :models))
                         '("pi" "opus" "sonnet")))))
      (should (equal (asess-agent-model (asess-start)) '("pi" "opus"))))))

(ert-deftest asess-picking-a-pair-starts-that-agent-and-model ()
  (asess-with-agents '(("claude" . t) ("pi" . t))
    (asess-start)                       ; caches claude's models, not pi's
    (let (picked)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt collection &rest _)
                   (setq picked (all-completions "" collection))
                   "claude · sonnet"))
                ((symbol-function 'read-directory-name)
                 (lambda (_prompt dir &rest _) dir)))
        (let ((session (asess-start '(4))))
          (should (equal (asess-agent-model session) '("claude" "sonnet")))
          (should (equal (arc-session-project session) asess-dir))))
      (should (equal picked '("claude · default" "claude · opus" "claude · sonnet"
                              "pi · default"))))
    (should (equal (asess-agent-model (asess-start)) '("claude" "sonnet")))))

(ert-deftest asess-the-picker-hides-a-missing-agent ()
  (asess-with-agents '(("claude" . t) ("pi" . "asess-no-such-program"))
    (let (picked)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt collection &rest _)
                   (setq picked (all-completions "" collection))
                   (user-error "stop"))))
        (should-error (asess-start '(4)) :type 'user-error))
      (should (equal picked '("claude · default"))))))

(ert-deftest asess-a-model-change-updates-last-used ()
  (asess-with-agents '(("claude" . t))
    (let ((session (asess-start)))
      (arc-session-set-model session "sonnet")
      (arc-test-wait-until (lambda () (equal (arc-session-model session) "sonnet")))
      (should (equal (asess-agent-model (asess-start)) '("claude" "sonnet"))))))

(ert-deftest asess-naming-a-missing-agent-is-refused ()
  (asess-with-agents '(("pi" . "asess-no-such-program"))
    (should (string-match-p "Cannot start pi: .asess-no-such-program. is not on PATH"
                            (error-message-string
                             (should-error (arc-session-new nil "pi")
                                           :type 'user-error))))
    (should-not (arc-session-all))))

;; The cache is a convenience: a bad file or a failed write never stops a
;; session from starting.

(ert-deftest asess-a-malformed-cache-reads-as-empty ()
  (dolist (text '("42" "\"str\"" "[1 2]" "(a b c)" "(:last)"
                  "(:last (\"claude\" . 5))" "(:last 5)" "(:models 7)"))
    (asess-with-agents '(("claude" . t) ("pi" . t))
      (make-directory arc-session-directory t)
      (with-temp-file (arc-session--agents-file) (insert text))
      (should-not (arc-session--agents))
      (should (equal (asess-agent-model (asess-start)) '("claude" "opus")))
      (with-temp-file (arc-session--agents-file) (insert text))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest _) "pi · default"))
                ((symbol-function 'read-directory-name)
                 (lambda (_prompt dir &rest _) dir)))
        (should (equal (asess-agent-model (asess-start '(4))) '("pi" "opus")))))))

(ert-deftest asess-an-unwritable-cache-directory-still-starts ()
  (asess-with-agents '(("claude" . t))
    (set-file-modes arc-session-directory #o555)
    (unwind-protect
        (let ((session (asess-start)))
          (should (equal (asess-agent-model session) '("claude" "opus")))
          (should-not (file-exists-p (arc-session--agents-file))))
      (set-file-modes arc-session-directory #o755))))

(ert-deftest asess-two-writers-keep-each-others-keys ()
  (asess-with-agents '(("claude" . t))
    (arc-session--agents-put :models '(("claude" "opus")))
    ;; Another Emacs writes :last between this one's reads.
    (with-temp-file (arc-session--agents-file)
      (prin1 '(:models (("claude" "opus")) :last ("pi" . "x")) (current-buffer)))
    (arc-session--agents-put :models '(("claude" "opus" "sonnet")))
    (should (equal (arc-session--agents)
                   '(:models (("claude" "opus" "sonnet")) :last ("pi" . "x"))))))

(ert-deftest asess-the-cache-hook-needs-only-arc-session ()
  (should (memq #'arc-session--note-agent
                (default-value 'arc-session-events-functions)))
  (should (equal (symbol-file 'arc-session--note-agent 'defun)
                 (symbol-file 'arc-session-create 'defun))))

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
    (should (equal (asp-ids) '(new new-home "/p/" "b" "c" "a" "/r/" "e" "/q/" "d")))))

(ert-deftest asp-rows-group-by-project ()
  (asp-with-sessions ((a "/p/" idle 1.0) (b "/q/" idle 2.0) (c "/p" done 3.0))
    (should (equal (asp-ids) '(new new-home "/p/" "c" "a" "/q/" "b")))
    (let ((row (nth 3 (arc-sessions--rows))))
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
              (forward-line 2)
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

(ert-deftest asp-showing-the-pane-selects-its-first-row ()
  (asp-with-sessions ((a "/p/" idle 1.0))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (let ((main (selected-window)))
            (arc-sessions)
            (should (eq (window-buffer (selected-window))
                        (get-buffer arc-sessions--buffer-name)))
            (should (eq (tabulated-list-get-id) 'new))
            ;; Shown but not selected: the key selects it, it does not hide.
            (select-window main)
            (arc-sessions)
            (should (eq (window-buffer (selected-window))
                        (get-buffer arc-sessions--buffer-name)))))
      (when (get-buffer arc-sessions--buffer-name)
        (kill-buffer arc-sessions--buffer-name)))))

(ert-deftest asp-the-start-rows-start-sessions ()
  (asp-with-sessions ((a "/p/" idle 1.0))
    (let (calls)
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (arc-sessions)
            (cl-letf (((symbol-function 'arc-session-new)
                       (lambda (&rest args) (push args calls) nil)))
              (with-current-buffer arc-sessions--buffer-name
                (goto-char (point-min))
                (arc-sessions-open))
              (with-current-buffer arc-sessions--buffer-name
                (goto-char (point-min))
                (forward-line 1)
                (should (eq (tabulated-list-get-id) 'new-home))
                (arc-sessions-open '(4))))
            (should (equal (nreverse calls) '((nil nil nil) ((4) nil "~/")))))
        (when (get-buffer arc-sessions--buffer-name)
          (kill-buffer arc-sessions--buffer-name))))))

(ert-deftest asp-a-start-row-uses-the-window-you-came-from ()
  ;; Two main windows: the session starts in the right one's project and
  ;; its chat buffer replaces the right one's buffer, though the left one
  ;; comes first in `window-list'.
  (asp-with-sessions ((a "/p/" idle 1.0))
    (let ((left-buf (generate-new-buffer "asp-left"))
          (right-buf (generate-new-buffer "asp-right"))
          (chat (generate-new-buffer "asp-chat"))
          offered)
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (with-current-buffer left-buf (setq default-directory "/left/"))
            (with-current-buffer right-buf (setq default-directory "/right/"))
            (switch-to-buffer left-buf)
            (let ((right (split-window-right)))
              (set-window-buffer right right-buf)
              (select-window right)
              (arc-sessions)
              (cl-letf (((symbol-function 'project-current) (lambda (&rest _) nil))
                        ((symbol-function 'arc-session-new)
                         (lambda (&rest _)
                           (setq offered (arc-session--project-to-offer))
                           (pop-to-buffer chat))))
                (with-current-buffer arc-sessions--buffer-name
                  (goto-char (point-min))
                  (arc-sessions-open)))
              (should (equal offered "/right/"))
              (should (eq (window-buffer right) chat))
              (should (eq (selected-window) right))))
        (when (get-buffer arc-sessions--buffer-name)
          (kill-buffer arc-sessions--buffer-name))
        (mapc #'kill-buffer (list left-buf right-buf chat))))))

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
        (gone (expand-file-name "asn-no-such-dir/" temporary-file-directory)))
    (should (string-match-p "asn-no-such-dir"
                            (error-message-string
                             (should-error (arc-session-new nil "pi" gone)
                                           :type 'user-error))))
    (should-not (arc-session-all))))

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
            (forward-line 3)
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

(ert-deftest asp-c-in-the-pane-uses-the-project-at-point ()
  (should (eq 'arc-session-new (lookup-key arc-sessions-mode-map "c")))
  (asp-with-sessions ((a "/p/" idle 1.0) (b "/q/" idle 2.0))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (arc-sessions)
          (cl-letf (((symbol-function 'project-current) (lambda (&rest _) nil))
                    ((symbol-function 'read-directory-name)
                     (lambda (&rest _) (error "Asked for a directory"))))
            (with-current-buffer arc-sessions--buffer-name
              (setq default-directory "/elsewhere/")
              (goto-char (point-min))
              (while (not (eq (tabulated-list-get-id) a)) (forward-line 1))
              (should (equal (arc-session--project-to-offer) "/p/")))))
      (when (get-buffer arc-sessions--buffer-name)
        (kill-buffer arc-sessions--buffer-name)))))

(ert-deftest asp-the-columns-fit-the-pane ()
  (should (<= (+ 1 (apply #'+ (mapcar (lambda (c) (1+ (nth 1 c)))
                                      (with-temp-buffer (arc-sessions-mode)
                                                        tabulated-list-format))))
              30)))

(provide 'test-arc-sessions)
;;; test-arc-sessions.el ends here
