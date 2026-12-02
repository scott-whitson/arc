;;; test-arc-acp.el --- the ACP session backend, against the fake agent -*- lexical-binding: t; -*-
(require 'ert)
(defvar aac-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path aac-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'cl-lib)
(require 'arc-acp)
(require 'arc-test-helpers)

(defvar aac--log nil "Log file of the running test's fake agent.")
(defvar aac--sessions nil "Sessions started by the running test.")

(defun aac--scenario (plist)
  "Write PLIST to a temp file and return its name."
  (let ((f (make-temp-file "aac-scenario")))
    (with-temp-file f (prin1 plist (current-buffer)))
    f))

(defvar aac--setup nil "Function called with each new session before it starts.")

(defun aac--start (scenario)
  "Start a session against the fake agent running SCENARIO, and return it."
  (let* ((backend (make-arc-acp-backend
                   :name "fake"
                   :command (arc-test-fake-agent (aac--scenario scenario) aac--log)))
         (session (arc-session-create backend "/tmp" "t")))
    (push session aac--sessions)
    (when aac--setup (funcall aac--setup session))
    (arc-backend-start backend session)
    session))

(defmacro aac--with-session (spec &rest body)
  "Run BODY with the variable of SPEC bound to a session on the fake agent.
SPEC is (VAR SCENARIO).  The agent is stopped afterwards."
  (declare (indent 2))
  `(let* ((aac--log (make-temp-file "aac-log"))
          (aac--sessions nil)
          (arc-session-events-functions nil)
          (,(car spec) (aac--start ,(cadr spec))))
     (unwind-protect (progn ,@body)
       (dolist (s aac--sessions)
         (ignore-errors
           (when-let* ((p (plist-get (arc-session-state s) :process)))
             (set-process-sentinel p #'ignore)
             (delete-process p)))))))

(defun aac--wait-status (session status)
  "Wait until SESSION has STATUS."
  (arc-test-wait-until (lambda () (eq (arc-session-status session) status))))

(defun aac--methods ()
  "Return the methods the fake agent has received, in order."
  (delq nil (mapcar (lambda (m) (plist-get m :method)) (arc-test-fake-log aac--log))))

(defun aac--replies ()
  "Return the replies the fake agent has received from the client."
  (cl-remove-if (lambda (m) (plist-get m :method)) (arc-test-fake-log aac--log)))

(defun aac--entries (session type)
  "Return SESSION's entries of TYPE."
  (cl-remove-if-not (lambda (e) (eq (plist-get e :type) type))
                    (arc-session-entries session)))

(defun aac--update (kind &rest plist)
  "Return a scenario step for a session/update of KIND with PLIST."
  (list :update (append (list :sessionUpdate kind) plist)))

(defun aac--chunk (kind text)
  "Return a step sending a TEXT chunk of KIND."
  (aac--update kind :content (list :type "text" :text text)))

(defun aac--permission-line (id option-id kind &optional second)
  "Return a raw JSON request line asking permission, with request ID.
The options are OPTION-ID of KIND and, when SECOND, a last option \"no\".
SECOND is that option's kind, or t for `reject_once'."
  (json-serialize
   `(:jsonrpc "2.0" :id ,id :method "session/request_permission"
              :params (:sessionId "fake-1"
                       :toolCall (:toolCallId ,(format "t%d" id) :title ,(format "run %d" id))
                       :options ,(vconcat
                                  (list (list :optionId option-id :name "x" :kind kind))
                                  (when second
                                    (list (list :optionId "no" :name "n"
                                                :kind (if (stringp second) second "reject_once")))))))))

(defun aac--buffers-of (session)
  "Return the names of live buffers whose name contains SESSION's id."
  (cl-remove-if-not (lambda (n) (string-search (arc-session-id session) n))
                    (mapcar #'buffer-name (buffer-list))))

(defun aac--prompt (session &optional text)
  "Send TEXT to SESSION once it is idle."
  (aac--wait-status session 'idle)
  (arc-session-send session (or text "go")))

(ert-deftest aac-start-initializes-and-opens-a-session ()
  (aac--with-session (s '(:turns nil))
    (aac--wait-status s 'idle)
    (should (equal (aac--methods) '("initialize" "session/new")))
    (should (equal (plist-get (plist-get (nth 1 (arc-test-fake-log aac--log)) :params)
                              :cwd)
                   "/tmp"))
    (should (equal (arc-session-backend-id s) "fake-1"))))

(ert-deftest aac-a-home-relative-project-reaches-the-agent-absolute ()
  (aac--with-session (s '(:turns nil))
    (aac--wait-status s 'idle)
    (let* ((backend (arc-session-backend s))
           (s2 (arc-session-create backend "~/x/" "t")))
      (push s2 aac--sessions)
      (should (equal (arc-session-project s2) (expand-file-name "~/x/")))
      (should (file-name-absolute-p (arc-session-project s2)))
      (arc-backend-start backend s2)
      (aac--wait-status s2 'idle)
      (let ((cwds (delq nil (mapcar (lambda (m) (plist-get (plist-get m :params) :cwd))
                                    (arc-test-fake-log aac--log)))))
        (should (equal (car (last cwds)) (expand-file-name "~/x/")))
        (should (cl-every #'file-name-absolute-p cwds))))))

(ert-deftest aac-initialize-sends-the-client-capabilities ()
  (aac--with-session (s '(:capabilities (:loadSession t)))
    (aac--wait-status s 'idle)
    (let ((params (plist-get (car (arc-test-fake-log aac--log)) :params)))
      (should (equal (plist-get params :protocolVersion) 1))
      (should (equal (plist-get params :clientCapabilities)
                     '(:fs (:readTextFile t :writeTextFile t) :terminal :json-false)))
      (should (equal (plist-get (plist-get params :clientInfo) :name) "arc")))
    (should (equal (arc-acp-capabilities s) '(:loadSession t)))))

(ert-deftest aac-passes-the-mcp-servers ()
  (aac--with-session (s '(:turns nil))
    (aac--wait-status s 'idle)
    (let ((servers (plist-get (plist-get (nth 1 (arc-test-fake-log aac--log)) :params)
                              :mcpServers)))
      (should (= 1 (length servers)))
      (should (equal (aref servers 0)
                     '(:name "arc" :command "arc" :args ["mcp"]
                             :env [(:name "ARC_SOCKET" :value "arc")]))))))

(ert-deftest aac-chunks-coalesce-into-one-agent-entry ()
  (aac--with-session (s `(:turns ((,(aac--chunk "agent_message_chunk" "Hel")
                                   ,(aac--chunk "agent_message_chunk" "lo, ")
                                   ,(aac--chunk "agent_message_chunk" "world")))))
    (aac--prompt s)
    (arc-test-wait-until (lambda () (and (eq (arc-session-status s) 'idle)
                                         (aac--entries s 'agent))))
    (let ((agents (aac--entries s 'agent)))
      (should (= 1 (length agents)))
      (should (equal (plist-get (car agents) :text) "Hello, world")))))

(ert-deftest aac-thought-and-agent-chunks-are-separate-entries ()
  (aac--with-session (s `(:turns ((,(aac--chunk "agent_thought_chunk" "hm")
                                   ,(aac--chunk "agent_message_chunk" "ok")))))
    (aac--prompt s)
    (arc-test-wait-until (lambda () (aac--entries s 'agent)))
    (should (equal (plist-get (car (aac--entries s 'thought)) :text) "hm"))
    (should (equal (plist-get (car (aac--entries s 'agent)) :text) "ok"))))

(ert-deftest aac-a-tool-call-update-merges ()
  (aac--with-session (s `(:turns ((,(aac--update "tool_call" :toolCallId "c1"
                                                 :title "Read" :status "pending")
                                   ,(aac--update "tool_call_update" :toolCallId "c1"
                                                 :status "completed")))))
    (aac--prompt s)
    (aac--wait-status s 'working)
    (aac--wait-status s 'idle)
    (let ((tools (aac--entries s 'tool)))
      (should (= 1 (length tools)))
      (should (equal (plist-get (car tools) :status) "completed"))
      (should (equal (plist-get (car tools) :title) "Read")))))

(ert-deftest aac-a-plan-replaces-the-previous-plan ()
  (aac--with-session (s `(:turns ((,(aac--update "plan" :entries [(:content "a")])
                                   ,(aac--update "plan" :entries [(:content "b")])))))
    (aac--prompt s)
    (arc-test-wait-until (lambda () (aac--entries s 'plan)))
    (aac--wait-status s 'idle)
    (should (= 1 (length (aac--entries s 'plan))))
    (should (equal (plist-get (car (aac--entries s 'plan)) :entries)
                   [(:content "b")]))))

(defun aac--json-update (json)
  "Apply the session/update JSON text to a fresh session, and return the session."
  (let* ((arc-session-events-functions nil)
         (s (arc-session-create (make-arc-test-backend) "/tmp" "t")))
    (arc-acp--update s (json-parse-string json :object-type 'plist))
    s))

(ert-deftest aac-a-tool-call-from-json-keeps-the-acp-names ()
  (let* ((s (aac--json-update
             "{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"c1\",\"title\":\"Edit\",
\"kind\":\"edit\",\"status\":\"in_progress\",\"locations\":[{\"path\":\"/a\"}],
\"content\":[{\"type\":\"diff\",\"path\":\"/a\",\"oldText\":\"x\",\"newText\":\"y\"}],
\"rawInput\":{\"path\":\"/a\"}}"))
         (e (arc-session-last-entry s 'tool)))
    (should (equal (plist-get e :toolCallId) "c1"))
    (should (equal (plist-get (aref (plist-get e :locations) 0) :path) "/a"))
    (should (equal (plist-get (aref (plist-get e :content) 0) :type) "diff"))
    (should (plist-get e :rawInput))))

(ert-deftest aac-an-update-cannot-rewrite-the-entry-id-or-type ()
  (let* ((s (aac--json-update
             "{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"c1\",\"status\":\"in_progress\"}"))
         (before (arc-session-last-entry s 'tool))
         (id (plist-get before :id)))
    (arc-acp--update
     s (json-parse-string "{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"c1\",
\"id\":99,\"type\":\"notice\",\"title\":\"renamed\"}" :object-type 'plist))
    (let ((e (arc-session-last-entry s 'tool)))
      (should (eq (plist-get e :id) id))
      (should (eq (plist-get e :type) 'tool))
      (should (equal (plist-get e :title) "renamed"))
      (should (= 1 (length (arc-session-entries s)))))))

(ert-deftest aac-a-plan-from-json-keeps-its-entries ()
  (let* ((s (aac--json-update
             "{\"sessionUpdate\":\"plan\",\"entries\":[{\"content\":\"a\",\"status\":\"pending\"}]}"))
         (e (arc-session-last-entry s 'plan)))
    (should (equal (plist-get (aref (plist-get e :entries) 0) :content) "a"))))

(ert-deftest aac-commands-and-mode-are-kept ()
  (aac--with-session (s `(:turns ((,(aac--update "available_commands_update"
                                                 :availableCommands [(:name "x")])
                                   ,(aac--update "current_mode_update"
                                                 :currentModeId "plan")
                                   ,(aac--update "something_new" :x 1)))))
    (aac--prompt s)
    (aac--wait-status s 'working)
    (aac--wait-status s 'idle)
    (should (equal (arc-session-commands s) [(:name "x")]))
    (should (equal (arc-backend-mode (arc-session-backend s) s) "plan"))))

(ert-deftest aac-a-mode-update-runs-info-changed-and-does-not-save ()
  (let* ((seen nil) (saves 0)
         (arc-session-events-functions
          (list (lambda (_s event _entry) (push event seen))
                #'arc-session--persist))
         (s (arc-session-create (make-arc-test-backend) "/tmp" "t")))
    (setf (arc-session-status s) 'idle)
    (setq seen nil)
    (cl-letf (((symbol-function 'arc-session-save) (lambda (_s) (cl-incf saves))))
      (arc-acp--update s '(:sessionUpdate "current_mode_update" :currentModeId "plan")))
    (should (equal seen '(info-changed)))
    (should (= saves 0))))

(ert-deftest aac-permission-allow-replies-with-the-allow-option ()
  (aac--with-session (s `(:turns (((:request "session/request_permission"
                                             (:sessionId "fake-1"
                                              :toolCall (:toolCallId "t1" :title "Run ls")
                                              :options [(:optionId "ok" :name "Allow"
                                                         :kind "allow_once")
                                                        (:optionId "no" :name "Deny"
                                                         :kind "reject_once")]))))))
    (aac--prompt s)
    (aac--wait-status s 'needs-you)
    (should (equal (plist-get (car (aac--entries s 'permission)) :title) "Run ls"))
    (arc-session-answer s 'allow)
    (aac--wait-status s 'idle)
    (should (equal (plist-get (car (aac--replies)) :result)
                   '(:outcome (:outcome "selected" :optionId "ok"))))))

(ert-deftest aac-answer-falls-back-when-no-option-has-the-kind ()
  (aac--with-session (s `(:turns (((:raw ,(aac--permission-line 901 "first" "weird" t))
                                   (:raw ,(aac--permission-line 902 "first" "weird" "other"))
                                   (:raw ,(aac--permission-line 903 "only" "weird"))
                                   (:sleep 30)))))
    (aac--prompt s)
    (arc-test-wait-until (lambda () (= 3 (length (arc-session-permissions s)))))
    (arc-session-answer s 'always)      ; no allow_always: the first
    (arc-session-answer s 'deny)        ; no reject_once at all: the last
    (arc-session-answer s 'deny)        ; a single option is both
    (arc-test-wait-until (lambda () (= 3 (length (aac--replies)))))
    (should (equal (mapcar (lambda (r) (plist-get (plist-get (plist-get r :result)
                                                             :outcome)
                                                  :optionId))
                           (aac--replies))
                   '("first" "no" "only")))))

(ert-deftest aac-a-second-permission-waits-its-turn ()
  (aac--with-session (s `(:turns (((:raw ,(aac--permission-line 901 "ok" "allow_once" t))
                                   (:raw ,(aac--permission-line 902 "ok" "allow_once" t))
                                   (:sleep 30)))))
    (aac--prompt s)
    (arc-test-wait-until (lambda () (= 2 (length (arc-session-permissions s)))))
    (should (= 1 (length (aac--entries s 'permission))))
    (should-not (aac--replies))
    (arc-session-answer s 'allow)
    (arc-test-wait-until (lambda () (= 1 (length (aac--replies)))))
    (should (equal (plist-get (car (aac--replies)) :id) 901))
    (should (= 2 (length (aac--entries s 'permission))))
    (should (eq (arc-session-status s) 'needs-you))
    (arc-session-answer s 'deny)
    (arc-test-wait-until (lambda () (= 2 (length (aac--replies)))))
    (should (equal (plist-get (cadr (aac--replies)) :id) 902))
    (should (equal (plist-get (plist-get (plist-get (cadr (aac--replies)) :result)
                                         :outcome)
                              :optionId)
                   "no"))
    (should (eq (arc-session-status s) 'working))))

(ert-deftest aac-cancel-sends-cancel-and-answers-permissions-cancelled ()
  (aac--with-session (s `(:turns (((:raw ,(aac--permission-line 901 "ok" "allow_once"))
                                   (:raw ,(aac--permission-line 902 "ok" "allow_once"))
                                   (:sleep 30)))))
    (aac--prompt s)
    (arc-test-wait-until (lambda () (= 2 (length (arc-session-permissions s)))))
    (arc-session-cancel s)
    (aac--wait-status s 'idle)
    (should (= 2 (length (aac--replies))))
    (dolist (r (aac--replies))
      (should (equal (plist-get r :result) '(:outcome (:outcome "cancelled")))))
    (should (member "session/cancel" (aac--methods)))
    (should (equal (plist-get (car (last (arc-test-fake-log aac--log))) :method)
                   "session/cancel"))))

;; The agent ends its turn with a request unanswered.  The request must not
;; stay pending in an idle session, and the agent gets exactly one reply.
(ert-deftest aac-a-request-left-over-at-turn-end-is-cancelled ()
  (aac--with-session (s `(:turns (((:raw ,(aac--permission-line 901 "ok" "allow_once"))
                                   (:stop "cancelled")))))
    (aac--prompt s)
    (arc-test-wait-until (lambda () (aac--replies)))
    (aac--wait-status s 'idle)
    (should-not (arc-session-permissions s))
    (should (eq (plist-get (car (aac--entries s 'permission)) :answer) 'cancelled))
    (accept-process-output nil 0.3)
    (should (equal (mapcar (lambda (r) (plist-get r :id)) (aac--replies)) '(901)))
    (should (equal (plist-get (car (aac--replies)) :result)
                   '(:outcome (:outcome "cancelled"))))))

(ert-deftest aac-a-prompt-before-the-session-exists-is-queued ()
  (aac--with-session (s '(:turns nil))
    (should (eq (arc-session-status s) 'starting))
    (arc-session-send s "early")
    (should (equal (arc-session-queue s) '("early")))
    (arc-test-wait-until (lambda () (member "session/prompt" (aac--methods))))
    (should (equal (aac--methods) '("initialize" "session/new" "session/prompt")))
    (should (equal (plist-get (plist-get (nth 2 (arc-test-fake-log aac--log)) :params)
                              :prompt)
                   [(:type "text" :text "early")]))
    (aac--wait-status s 'idle)
    (should-not (arc-session-queue s))))

(ert-deftest aac-a-dead-agent-fails-the-session ()
  (aac--with-session (s '(:turns (((:exit 3)))))
    (aac--prompt s "one")
    (arc-session-send s "two")
    (aac--wait-status s 'failed)
    (should (cl-some (lambda (e) (string-match-p "exit status 3" (plist-get e :text)))
                     (aac--entries s 'notice)))
    (should (equal (arc-session-queue s) '("two")))))

(ert-deftest aac-junk-on-stdout-becomes-a-truncated-notice ()
  (aac--with-session (s `(:turns (((:raw ,(make-string 300 ?x))))))
    (aac--prompt s)
    (arc-test-wait-until (lambda () (aac--entries s 'notice)))
    (let ((text (plist-get (car (aac--entries s 'notice)) :text)))
      (should (string-match-p (make-string 200 ?x) text))
      (should-not (string-match-p (make-string 201 ?x) text)))
    (aac--wait-status s 'idle)))

(ert-deftest aac-an-unknown-client-method-is-refused ()
  (aac--with-session (s '(:turns (((:request "terminal/create"
                                             (:sessionId "fake-1" :command "ls"))))))
    (aac--prompt s)
    (aac--wait-status s 'idle)
    (should (equal (plist-get (plist-get (car (aac--replies)) :error) :code) -32601))))

(ert-deftest aac-start-failure-fails-the-session-with-a-notice ()
  (let* ((arc-session-events-functions nil) ; no save: this test has no database
         (s (arc-session-create
             (make-arc-acp-backend :name "none" :command '("false")) "/tmp" "t")))
    (arc-backend-start (arc-session-backend s) s)
    (aac--wait-status s 'failed)
    (should (aac--entries s 'notice))))

(ert-deftest aac-end-kills-the-process ()
  (aac--with-session (s '(:turns nil))
    (aac--wait-status s 'idle)
    (let ((proc (plist-get (arc-session-state s) :process)))
      (should (process-live-p proc))
      (arc-session-end s)
      (arc-test-wait-until (lambda () (not (process-live-p proc))))
      (accept-process-output nil 0.2)
      (should (eq (arc-session-status s) 'done))
      (should-not (aac--entries s 'notice))
      (arc-test-wait-until (lambda () (not (aac--buffers-of s)))))))

(ert-deftest aac-a-dead-agent-keeps-only-its-stderr-buffer ()
  (aac--with-session (s '(:turns (((:exit 3)))))
    (aac--prompt s)
    (aac--wait-status s 'failed)
    (arc-test-wait-until
     (lambda () (equal (aac--buffers-of s)
                       (list (format " *arc-acp %s stderr*" (arc-session-id s))))))
    (arc-session-end s)
    (should-not (aac--buffers-of s))))

(ert-deftest aac-ending-a-failed-session-saves-it-as-done ()
  (let* ((seen nil) (saved nil)
         (arc-session-events-functions
          (list (lambda (_s event _entry) (push event seen))
                #'arc-session--persist))
         (s (arc-session-create
             (make-arc-acp-backend :name "none" :command '("false")) "/tmp" "t")))
    (setf (arc-session-status s) 'failed)
    (setq seen nil)
    (cl-letf (((symbol-function 'arc-session-save)
               (lambda (s) (push (arc-session-status s) saved))))
      (arc-session-end s))
    (should (equal (reverse seen) '(status-changed ended)))
    (should (equal saved '(done)))))

(ert-deftest aac-a-failed-spawn-leaves-no-buffer ()
  (let* ((arc-session-events-functions nil) ; no save: this test has no database
         (s (arc-session-create
            (make-arc-acp-backend :name "none" :command '("/nonexistent/agent"))
            "/tmp" "t")))
    (arc-backend-start (arc-session-backend s) s)
    (should (eq (arc-session-status s) 'failed))
    (should-not (aac--buffers-of s))))

;;; test-arc-acp.el ends here

;;;; Per-session MCP servers, model and usage

(defun aac--new-params ()
  "Return the params of the `session/new' the fake agent received."
  (plist-get (cl-find "session/new" (arc-test-fake-log aac--log)
                      :key (lambda (m) (plist-get m :method)) :test #'equal)
             :params))

(ert-deftest aacp-session-mcp-servers-override ()
  (let ((aac--setup (lambda (s) (setf (arc-session-mcp-servers s)
                                      '((:name "only" :command "x"))))))
    (aac--with-session (s '(:turns nil))
      (aac--wait-status s 'idle)
      (let ((servers (plist-get (aac--new-params) :mcpServers)))
        (should (= 1 (length servers)))
        (should (equal (plist-get (aref servers 0) :name) "only")))))
  ;; nil falls back to the defcustom, which the test above covers.
  (aac--with-session (s '(:turns nil))
    (aac--wait-status s 'idle)
    (should (equal (plist-get (aref (plist-get (aac--new-params) :mcpServers) 0) :name)
                   "arc"))))

(ert-deftest aacp-session-mcp-servers-override-on-load ()
  (let* ((aac--log (make-temp-file "aac-log"))
         (aac--sessions nil)
         (arc-session-events-functions nil)
         (backend (make-arc-acp-backend
                   :name "fake"
                   :command (arc-test-fake-agent
                             (aac--scenario '(:capabilities (:loadSession t))) aac--log)))
         (s (arc-session-create backend "/tmp" "t")))
    (push s aac--sessions)
    (setf (arc-session-backend-id s) "fake-1"
          (arc-session-status s) 'done
          (arc-session-mcp-servers s) '((:name "only" :command "x")))
    (unwind-protect
        (progn
          (arc-backend-resume backend s)
          (aac--wait-status s 'idle)
          (let* ((load (cl-find "session/load" (arc-test-fake-log aac--log)
                                :key (lambda (m) (plist-get m :method)) :test #'equal))
                 (servers (plist-get (plist-get load :params) :mcpServers)))
            (should (= 1 (length servers)))
            (should (equal (plist-get (aref servers 0) :name) "only"))))
      (when-let* ((p (plist-get (arc-session-state s) :process)))
        (set-process-sentinel p #'ignore)
        (delete-process p)))))

(ert-deftest aacp-model-set-after-new ()
  (let ((aac--setup (lambda (s) (setf (arc-session-model s) "m1"))))
    (aac--with-session (s '(:turns nil
                            :config-result (:configOptions [(:id "model" :currentValue "m1")])))
      (aac--wait-status s 'idle)
      (let ((methods (aac--methods)))
        (should (< (cl-position "session/new" methods :test #'equal)
                   (cl-position "session/set_config_option" methods :test #'equal))))
      (let ((set (cl-find "session/set_config_option" (arc-test-fake-log aac--log)
                          :key (lambda (m) (plist-get m :method)) :test #'equal)))
        (should (equal (plist-get set :params)
                       '(:sessionId "fake-1" :configId "model" :value "m1"))))
      (should (equal (arc-session-model s) "m1")))))

(ert-deftest aacp-model-recorded-from-new ()
  (aac--with-session (s '(:turns nil
                          :new-result (:sessionId "fake-1"
                                       :configOptions [(:id "mode" :currentValue "x")
                                                       (:id "model" :currentValue "m0")])))
    (aac--wait-status s 'idle)
    (should (equal (arc-session-model s) "m0"))
    (should-not (member "session/set_config_option" (aac--methods)))))

(ert-deftest aacp-model-recorded-from-set-config-result ()
  (let ((aac--setup (lambda (s) (setf (arc-session-model s) "m1"))))
    (aac--with-session (s '(:turns nil
                            :new-result (:sessionId "fake-1"
                                         :configOptions [(:id "model" :currentValue "m0")])
                            :config-result (:configOptions [(:id "model" :currentValue "m1x")])))
      (aac--wait-status s 'idle)
      (should (equal (arc-session-model s) "m1x")))))

(ert-deftest aacp-usage-update-stored ()
  (let* ((seen nil)
         (arc-session-events-functions (list (lambda (_s event _e) (push event seen))))
         (s (arc-session-create (make-arc-test-backend) "/tmp" "t")))
    (setq seen nil)
    (arc-acp--update s '(:sessionUpdate "usage_update" :used 5 :size 100))
    (should (equal (arc-session-usage s) '(:sessionUpdate "usage_update" :used 5 :size 100)))
    (should (equal seen '(info-changed)))))

(ert-deftest aacp-set-model-failure-is-a-startup-step ()
  ;; As agent-shell: a refused default is shown in the bootstrap block,
  ;; and the session starts on what the agent chose.
  (let ((aac--setup (lambda (s) (setf (arc-session-model s) "m1"))))
    (aac--with-session (s '(:turns nil :config-error t))
      (aac--wait-status s 'idle)
      (should-not (aac--entries s 'notice))
      (should (member '(:setting "model" :value "m1") (arc-session-startup s)))
      (should (member '(:unapplied "model" :value "m1" :message "bad model")
                      (arc-session-startup s)))
      (should-not (member '(:set "model") (arc-session-startup s))))))

(ert-deftest aacp-a-new-session-reports-its-steps ()
  (aac--with-session (s '(:turns nil :capabilities (:loadSession t)))
    (aac--wait-status s 'idle)
    (should (equal (arc-session-startup s)
                   '((:step "Creating client...") (:step "Subscribing...")
                     (:step "Initializing...") (:capabilities (:loadSession t))
                     (:step "Creating session...") (:ready t))))))

(ert-deftest aacp-a-failed-start-stops-at-its-step ()
  (aac--with-session (s '(:turns nil :new-error (-32603 "nope")))
    (aac--wait-status s 'failed)
    (should (equal (car (last (arc-session-startup s))) '(:step "Creating session...")))
    (should (equal (plist-get (car (aac--entries s 'notice)) :error)
                   '(:code -32603 :message "nope")))))

;;;; Data agent-shell renders

(defmacro aac--with-unit (spec &rest body)
  "Run BODY with (SESSION EVENTS) of SPEC bound to a test-backend session.
EVENTS names a variable holding the events seen, newest first."
  (declare (indent 1))
  `(let* ((,(cadr spec) nil)
          (arc-session-events-functions
           (list (lambda (_s event _e) (push event ,(cadr spec)))))
          (,(car spec) (arc-session-create (make-arc-test-backend) "/tmp" "t")))
     (setq ,(cadr spec) nil)
     ,@body))

(ert-deftest aacp-message-id-splits ()
  (aac--with-unit (s seen)
    (arc-acp--update s '(:sessionUpdate "agent_message_chunk" :messageId "m1"
                         :content (:type "text" :text "a")))
    (arc-acp--update s '(:sessionUpdate "agent_message_chunk" :messageId "m2"
                         :content (:type "text" :text "b")))
    (arc-acp--update s '(:sessionUpdate "agent_message_chunk" :messageId "m2"
                         :content (:type "text" :text "c")))
    (let ((agents (aac--entries s 'agent)))
      (should (equal (mapcar (lambda (e) (plist-get e :text)) agents) '("a" "bc")))
      (should (equal (mapcar (lambda (e) (plist-get e :messageId)) agents) '("m1" "m2"))))))

(ert-deftest aacp-image-content-kept ()
  (aac--with-unit (s seen)
    (let ((image '(:type "image" :mimeType "image/png" :data "iVBO")))
      (arc-acp--update s '(:sessionUpdate "agent_message_chunk"
                           :content (:type "text" :text "a")))
      (arc-acp--update s `(:sessionUpdate "agent_message_chunk" :content ,image))
      (arc-acp--update s '(:sessionUpdate "agent_message_chunk"
                           :content (:type "text" :text "b")))
      (let ((agents (aac--entries s 'agent)))
        (should (= 1 (length agents)))
        (should (equal (plist-get (car agents) :text) "ab"))
        (should (equal (plist-get (car agents) :content)
                       `((:type "text" :text "a") ,image (:type "text" :text "b"))))))))

(ert-deftest aacp-permission-keeps-tool-call ()
  (aac--with-unit (s seen)
    (arc-acp--hold-permission
     s 7 '(:sessionId "fake-1"
           :toolCall (:toolCallId "t1" :title "Edit /a" :kind "edit"
                      :rawInput (:path "/a")
                      :content [(:type "diff" :path "/a" :oldText "x" :newText "y")])
           :options [(:optionId "ok" :name "Allow" :kind "allow_once")]))
    (let* ((entry (arc-session-last-entry s 'permission))
           (call (plist-get entry :toolCall)))
      (should (equal (plist-get entry :title) "Edit /a"))
      (should (equal (plist-get call :kind) "edit"))
      (should (equal (plist-get (aref (plist-get call :content) 0) :newText) "y")))))

(ert-deftest aacp-session-info-title ()
  (aac--with-unit (s seen)
    (arc-acp--update s '(:sessionUpdate "session_info_update" :title "Fix the parser"))
    (should (equal (arc-session-title s) "Fix the parser"))
    (should (equal seen '(info-changed)))))

(ert-deftest aacp-empty-title-kept ()
  (aac--with-unit (s seen)
    (arc-acp--update s '(:sessionUpdate "session_info_update" :title ""))
    (should (equal (arc-session-title s) "t"))
    (arc-acp--update s '(:sessionUpdate "tool_call" :toolCallId "c1" :title "Read /a"))
    (arc-acp--update s '(:sessionUpdate "tool_call_update" :toolCallId "c1" :title ""
                         :status "in_progress"))
    (let ((tool (arc-session-last-entry s 'tool)))
      (should (equal (plist-get tool :title) "Read /a"))
      (should (equal (plist-get tool :status) "in_progress")))))

(ert-deftest aacp-config-option-update ()
  (aac--with-unit (s seen)
    (arc-acp--update s '(:sessionUpdate "config_option_update"
                         :configOptions [(:id "model" :category "model" :currentValue "m2")
                                         (:id "effort" :category "thought_level"
                                          :currentValue "low")]))
    (should (equal (mapcar (lambda (o) (plist-get o :id)) (arc-session-config-options s))
                   '("model" "effort")))
    (should (equal (arc-session-model s) "m2"))
    (should (memq 'info-changed seen))))

(defconst aac--modes
  '(:currentModeId "default"
    :availableModes [(:id "default" :name "Default") (:id "auto" :name "Auto")])
  "A `modes' object as `session/new' sends it.")

(ert-deftest aacp-modes-kept ()
  (aac--with-session (s `(:turns nil :new-result (:sessionId "fake-1" :modes ,aac--modes)))
    (aac--wait-status s 'idle)
    (should (equal (arc-session-modes s) aac--modes))
    (should (equal (arc-backend-mode (arc-session-backend s) s) "default"))
    (arc-acp--update s '(:sessionUpdate "current_mode_update" :currentModeId "auto"))
    (should (equal (plist-get (arc-session-modes s) :currentModeId) "auto")))
  ;; `session/load' keeps them too.
  (let* ((aac--log (make-temp-file "aac-log"))
         (arc-session-events-functions nil)
         (backend (make-arc-acp-backend
                   :name "fake"
                   :command (arc-test-fake-agent
                             (aac--scenario `(:capabilities (:loadSession t)
                                              :load-result (:modes ,aac--modes)))
                             aac--log)))
         (s (arc-session-create backend "/tmp" "t")))
    (setf (arc-session-backend-id s) "fake-1"
          (arc-session-status s) 'done)
    (unwind-protect
        (progn
          (arc-backend-resume backend s)
          (aac--wait-status s 'idle)
          (should (equal (arc-session-modes s) aac--modes)))
      (when-let* ((p (plist-get (arc-session-state s) :process)))
        (set-process-sentinel p #'ignore)
        (delete-process p)))))

(defun aac--sent (method)
  "Return the params of the last METHOD request the fake agent received."
  (plist-get (cl-find method (reverse (arc-test-fake-log aac--log))
                      :key (lambda (m) (plist-get m :method)) :test #'equal)
             :params))

(ert-deftest aacp-set-mode-sends ()
  (aac--with-session (s `(:turns nil :new-result (:sessionId "fake-1" :modes ,aac--modes)))
    (aac--wait-status s 'idle)
    (arc-session-set-mode s "auto")
    (arc-test-wait-until (lambda () (equal (arc-backend-mode (arc-session-backend s) s) "auto")))
    (should (equal (aac--sent "session/set_mode") '(:sessionId "fake-1" :modeId "auto")))))

(ert-deftest aacp-set-thought-level-sends ()
  (aac--with-session (s '(:turns nil
                          :new-result (:sessionId "fake-1"
                                       :configOptions [(:id "effort" :category "thought_level"
                                                        :currentValue "low")])
                          :config-result (:configOptions [(:id "effort" :category "thought_level"
                                                           :currentValue "high")])))
    (aac--wait-status s 'idle)
    (arc-session-set-thought-level s "high")
    (arc-test-wait-until
     (lambda () (equal (plist-get (car (arc-session-config-options s)) :currentValue) "high")))
    (should (equal (aac--sent "session/set_config_option")
                   '(:sessionId "fake-1" :configId "effort" :value "high")))))

(ert-deftest aacp-default-mode-applied ()
  (let* ((arc-session-default-modes '(("claude" . "auto")))
         (aac--log (make-temp-file "aac-log"))
         (arc-session-events-functions nil)
         (backend (make-arc-acp-backend
                   :name "claude"
                   :command (arc-test-fake-agent
                             (aac--scenario `(:turns nil :new-result (:sessionId "fake-1"
                                                                      :modes ,aac--modes)))
                             aac--log)))
         (s (arc-session-create backend "/tmp" "t")))
    (unwind-protect
        (progn
          (arc-backend-start backend s)
          (aac--wait-status s 'idle)
          (should (equal (aac--methods) '("initialize" "session/new" "session/set_mode")))
          (should (equal (aac--sent "session/set_mode") '(:sessionId "fake-1" :modeId "auto")))
          (should (equal (arc-backend-mode backend s) "auto"))
          (should (equal (last (arc-session-startup s) 2)
                         '((:setting "session mode" :value "auto") (:set "session mode")))))
      (when-let* ((p (plist-get (arc-session-state s) :process)))
        (set-process-sentinel p #'ignore)
        (delete-process p)))))

(ert-deftest aacp-default-mode-sent-when-current ()
  ;; As agent-shell, which asks for its default mode whatever the agent is in.
  (let* ((arc-session-default-modes '(("claude" . "plan")))
         (aac--log (make-temp-file "aac-log"))
         (arc-session-events-functions nil)
         (backend (make-arc-acp-backend
                   :name "claude"
                   :command (arc-test-fake-agent
                             (aac--scenario '(:turns nil :new-result
                                                     (:sessionId "fake-1"
                                                      :modes (:currentModeId "plan"
                                                              :availableModes [(:id "plan")]))))
                             aac--log)))
         (s (arc-session-create backend "/tmp" "t")))
    (unwind-protect
        (progn
          (arc-backend-start backend s)
          (aac--wait-status s 'idle)
          (should (member "session/set_mode" (aac--methods))))
      (when-let* ((p (plist-get (arc-session-state s) :process)))
        (set-process-sentinel p #'ignore)
        (delete-process p)))))

(ert-deftest aacp-default-mode-applied-on-resume ()
  ;; As agent-shell, which sets its defaults after a load too.
  (let* ((arc-session-default-modes '(("claude" . "plan")))
         (aac--log (make-temp-file "aac-log"))
         (arc-session-events-functions nil)
         (backend (make-arc-acp-backend
                   :name "claude"
                   :command (arc-test-fake-agent
                             (aac--scenario '(:capabilities (:loadSession t)))
                             aac--log)))
         (s (arc-session-create backend "/tmp" "t")))
    (setf (arc-session-backend-id s) "fake-1"
          (arc-session-status s) 'done)
    (unwind-protect
        (progn
          (arc-backend-resume backend s)
          (aac--wait-status s 'idle)
          (should (equal (aac--methods) '("initialize" "session/load" "session/set_mode")))
          (should (member '(:set "session mode") (arc-session-startup s))))
      (when-let* ((p (plist-get (arc-session-state s) :process)))
        (set-process-sentinel p #'ignore)
        (delete-process p)))))

(ert-deftest aacp-model-found-by-category ()
  (aac--with-unit (s seen)
    (arc-acp--update s '(:sessionUpdate "config_option_update"
                         :configOptions [(:id "effort" :category "thought_level"
                                          :currentValue "low")
                                         (:id "llm" :category "model" :currentValue "m3")]))
    (should (equal (arc-session-model s) "m3"))
    (should (equal (arc-acp--model-id s) "llm"))))

(ert-deftest aacp-model-found-by-id-without-category ()
  (aac--with-unit (s seen)
    (arc-acp--update s '(:sessionUpdate "config_option_update"
                         :configOptions [(:id "mode" :currentValue "x")
                                         (:id "model" :currentValue "m4")]))
    (should (equal (arc-session-model s) "m4"))
    (should (equal (arc-acp--model-id s) "model"))))

(ert-deftest aacp-set-model-uses-the-category-option ()
  (aac--with-session (s '(:turns nil
                          :new-result (:sessionId "fake-1"
                                       :configOptions [(:id "llm" :category "model"
                                                        :currentValue "m0")])
                          :config-result (:configOptions [(:id "llm" :category "model"
                                                           :currentValue "m1")])))
    (aac--wait-status s 'idle)
    (arc-session-set-model s "m1")
    (arc-test-wait-until (lambda () (equal (arc-session-model s) "m1")))
    (should (equal (aac--sent "session/set_config_option")
                   '(:sessionId "fake-1" :configId "llm" :value "m1")))))
