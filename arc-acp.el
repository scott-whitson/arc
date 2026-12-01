;;; arc-acp.el --- run coding agents for a session over ACP -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; The ACP backend for `arc-session'.  ACP, the Agent Client Protocol, is
;; how an editor drives a coding agent: the agent runs as a child process
;; and the two exchange JSON-RPC over its stdin and stdout
;; (see `arc-acp-connection').  This file turns that conversation into the
;; session model's terms, and nothing in the session model knows ACP.
;;
;; Everything the backend keeps for a session is in the session's `state'
;; plist: `:conn' and `:process' (the connection and the agent), `:held'
;; (ids of permission requests whose reply is still owed), `:ended' (we
;; stopped the agent ourselves, so its exit is not a failure),
;; `:capabilities', `:commands' and `:mode'.
;;
;; A permission request, and a file write that would overwrite unsaved
;; edits (see `arc-acp-fs'), are the places an agent waits on the person,
;; so their replies are held until the person answers.  `jsonrpc.el' always replies to
;; a request with whatever its dispatcher returns, so a reply cannot be
;; put off from there.  An :around method on `arc-acp-connection-receive'
;; takes that one request before the dispatcher sees it.
;;
;; All agent I/O is asynchronous.  Nothing here blocks Emacs waiting for
;; the agent, so a slow or hung agent costs a status, never a frozen editor.

;;; Code:

(require 'cl-lib)
(require 'jsonrpc)
(require 'arc-config)
(require 'arc-session)
(require 'arc-acp-connection)
(require 'arc-acp-fs)

(defvar arc-version)                    ; arc.el, which loads this file's callers

(defcustom arc-session-mcp-servers
  '((:name "arc" :command "arc" :args ("mcp") :env (("ARC_SOCKET" . "arc"))))
  "MCP servers every new ACP session offers its agent.
Each element is a plist (:name STRING :command STRING :args (STRING...)
:env ((NAME . VALUE)...)).  The default gives the agent arc's own search
tools; `arc' must be on PATH."
  :type '(repeat (plist :key-type symbol :value-type sexp))
  :group 'arc)

(defconst arc-acp--startup-timeout 60
  "Seconds `initialize' and `session/new' each get before the session fails.")

(cl-defstruct arc-acp-backend
  "An agent reached over ACP.
NAME is its display name; COMMAND is the argument list `make-process' runs."
  name command)

(defvar arc-acp--sessions (make-hash-table :test #'eq :weakness 'key)
  "The session each connection serves, so a callback given only a
connection can find it.")

;;;; State

(defun arc-acp--get (session key)
  "Return KEY from SESSION's backend state."
  (plist-get (arc-session-state session) key))

(defun arc-acp--put (session key value)
  "Set KEY to VALUE in SESSION's backend state."
  (setf (arc-session-state session)
        (plist-put (arc-session-state session) key value)))

(defun arc-acp-capabilities (session)
  "Return the `agentCapabilities' plist SESSION's agent sent at `initialize'."
  (arc-acp--get session :capabilities))

(defun arc-acp--live-p (session)
  "Return non-nil if SESSION's agent process is running."
  (process-live-p (arc-acp--get session :process)))

(defun arc-acp--notice (session text)
  "Add a `notice' entry with TEXT to SESSION."
  (arc-session-add-entry session (list :type 'notice :text text)))

;;;; Starting

(defun arc-acp--mcp-server (server)
  "Return SERVER, a plist of `arc-session-mcp-servers', as ACP wants it."
  (list :name (plist-get server :name)
        :command (plist-get server :command)
        :args (vconcat (plist-get server :args))
        :env (vconcat (mapcar (lambda (kv) (list :name (car kv) :value (cdr kv)))
                              (plist-get server :env)))))

(defun arc-acp--fail (session reason)
  "Fail SESSION for REASON, and stop its agent."
  (arc-acp--notice session reason)
  (arc-session-set-status session 'failed)
  (arc-acp--kill session))

(defun arc-acp--kill (session)
  "Kill SESSION's agent, which its `:on-shutdown' then takes as intended."
  (arc-acp--put session :ended t)
  (when (arc-acp--live-p session)
    (delete-process (arc-acp--get session :process))))

(defun arc-acp--startup-error (session what)
  "Return an error function failing SESSION when WHAT fails.
A -1 code means the agent died, which `arc-acp--shutdown' reports."
  (lambda (err)
    (unless (eql (plist-get err :code) -1)
      (arc-acp--fail session (format "The agent failed at %s: %s" what
                                     (plist-get err :message))))))

(defun arc-acp--startup-timeout-fn (session what)
  "Return a function failing SESSION because WHAT timed out."
  (lambda ()
    (arc-acp--fail session (format "The agent did not answer %s within %d seconds."
                                   what arc-acp--startup-timeout))))

(defun arc-acp--open-session (session)
  "Send `session/new' for SESSION, then free it for prompts."
  (jsonrpc-async-request
   (arc-acp--get session :conn) "session/new"
   (list :cwd (arc-session-project session)
         :mcpServers (vconcat (mapcar #'arc-acp--mcp-server
                                  (or (arc-session-mcp-servers session) arc-session-mcp-servers))))
   :timeout arc-acp--startup-timeout
   :timeout-fn (arc-acp--startup-timeout-fn session "session/new")
   :error-fn (arc-acp--startup-error session "session/new")
   :success-fn
   (lambda (result)
     (setf (arc-session-backend-id session) (plist-get result :sessionId))
     (let ((wanted (arc-session-model session))
           (current (arc-acp--config-model result)))
       (if (null wanted)
           (progn (arc-acp--record-model session current)
                  (arc-acp--ready session))
         (arc-acp--set-model session wanted current))))))

(defun arc-acp--ready (session)
  "Free SESSION for prompts.
Nothing is running, so this is a turn end that sets `idle' and sends any
prompt queued while the session was starting."
  (arc-session-turn-ended session nil))

(defun arc-acp--config-model (result)
  "Return the model's `currentValue' in RESULT's `configOptions', or nil."
  (cl-some (lambda (o) (and (equal (plist-get o :id) "model") (plist-get o :currentValue)))
           (plist-get result :configOptions)))

(defun arc-acp--record-model (session model)
  "Set SESSION's model to MODEL when that is non-nil and new, and say so."
  (when (and model (not (equal model (arc-session-model session))))
    (setf (arc-session-model session) model)
    (arc-session-info-changed session)))

(defun arc-acp--set-model (session wanted current)
  "Ask the agent to switch SESSION to WANTED, then free the session.
CURRENT is the model `session/new' reported.  A refusal is a notice: the
session is usable on CURRENT."
  (jsonrpc-async-request
   (arc-acp--get session :conn) "session/set_config_option"
   (list :sessionId (arc-session-backend-id session) :configId "model" :value wanted)
   :timeout arc-acp--startup-timeout
   :timeout-fn (lambda ()
                 (arc-acp--notice session (format "The agent did not set model %s." wanted))
                 (arc-acp--record-model session current)
                 (arc-acp--ready session))
   :error-fn (lambda (err)
               (arc-acp--notice session (format "The agent refused model %s: %s" wanted
                                                (plist-get err :message)))
               (arc-acp--record-model session current)
               (arc-acp--ready session))
   :success-fn (lambda (result)
                 (arc-acp--record-model session (or (arc-acp--config-model result) wanted))
                 (arc-acp--ready session))))

(cl-defmethod arc-backend-name ((backend arc-acp-backend))
  (arc-acp-backend-name backend))

(cl-defmethod arc-backend-mode ((_backend arc-acp-backend) session)
  (plist-get (arc-acp--get session :mode) :currentModeId))

(defun arc-acp--launch (backend session on-ready)
  "Run BACKEND's agent for SESSION, initialize it, and call ON-READY.
ON-READY is called with SESSION once `initialize' has answered, and the
capabilities are known.  `arc-backend-start' and `arc-backend-resume'
differ only in what they ask the agent next."
  (let* ((project (arc-session-project session))
         (default-directory (if (file-directory-p project)
                                (file-name-as-directory project)
                              default-directory))
         (name (format "arc-acp %s" (arc-session-id session)))
         ;; `jsonrpc.el' finds the agent's stderr by this exact name, so
         ;; it owns the buffer and forwards what the agent prints there to
         ;; its events log.
         (stderr (get-buffer-create (format "*%s stderr*" name)))
         (proc (condition-case err
                   (make-process
                    :name name
                    :command (arc-acp-backend-command backend)
                    :connection-type 'pipe :noquery t
                    :stderr stderr)
                 (error (kill-buffer stderr)
                        (arc-acp--fail session (error-message-string err))
                        nil))))
    (when proc
      (let ((conn (make-instance
                   'arc-acp-connection
                   :name name
                   :process proc
                   :request-dispatcher #'arc-acp--request
                   :notification-dispatcher
                   (lambda (_conn method params)
                     (arc-acp--notification session method params))
                   :on-shutdown (lambda (_conn) (arc-acp--shutdown session)))))
        (puthash conn session arc-acp--sessions)
        ;; A resumed session may have had an agent before, whose exit set
        ;; `:ended'; the new agent's exit must not be taken as intended.
        (arc-acp--put session :ended nil)
        (arc-acp--put session :held nil)
        (arc-acp--put session :conn conn)
        (arc-acp--put session :process proc)
        (jsonrpc-async-request
         conn "initialize"
         (list :protocolVersion 1
               :clientCapabilities '(:fs (:readTextFile t :writeTextFile t)
                                         :terminal :json-false)
               :clientInfo (list :name "arc"
                                 :version (or (bound-and-true-p arc-version) "unknown")))
         :timeout arc-acp--startup-timeout
         :timeout-fn (arc-acp--startup-timeout-fn session "initialize")
         :error-fn (arc-acp--startup-error session "initialize")
         :success-fn
         (lambda (result)
           (arc-acp--put session :capabilities (plist-get result :agentCapabilities))
           (funcall on-ready session)))))))

(cl-defmethod arc-backend-start ((backend arc-acp-backend) session)
  (arc-acp--launch backend session #'arc-acp--open-session))

;;;; Resuming

(defun arc-acp--can-load-p (session)
  "Return non-nil when SESSION's agent can load a stored session.
The advertised value is `:json-false' for an agent that cannot, which is
non-nil in Lisp, so it is compared with `t'."
  (eq (plist-get (arc-acp-capabilities session) :loadSession) t))

(defun arc-acp--show-transcript (session)
  "Open SESSION's stored transcript read-only, for an agent that cannot resume."
  (let ((file (arc-session-file session)))
    (if (file-exists-p file)
        (with-current-buffer (find-file-noselect file)
          (view-mode 1)
          (pop-to-buffer (current-buffer)))
      (arc-acp--notice session "There is no stored transcript either."))))

(defun arc-acp--load-session (session)
  "Ask the agent to replay SESSION's stored conversation, once initialized.
An agent without `loadSession' is stopped and the transcript file is
shown instead.  The replay arrives as ordinary `session/update'
notifications, so it rebuilds the entries by the code that builds them
live."
  (if (not (and (arc-acp--can-load-p session) (arc-session-backend-id session)))
      (progn
        (arc-acp--notice session "This agent cannot resume a session; showing the transcript.")
        (arc-acp--kill session)
        (arc-session-set-status session 'done)
        (arc-acp--show-transcript session))
    ;; Stale until the replay is whole: a save before then would replace
    ;; the stored transcript with the part replayed so far.
    (setf (arc-session-entries session) nil
          (arc-session-stale session) t
          (arc-session-appended session) nil)
    (arc-acp--put session :replaying t)
    (jsonrpc-async-request
     (arc-acp--get session :conn) "session/load"
     (list :sessionId (arc-session-backend-id session)
           :cwd (arc-session-project session)
           :mcpServers (vconcat (mapcar #'arc-acp--mcp-server
                                  (or (arc-session-mcp-servers session) arc-session-mcp-servers))))
     :timeout arc-acp--startup-timeout
     :timeout-fn (arc-acp--startup-timeout-fn session "session/load")
     :error-fn (arc-acp--startup-error session "session/load")
     :success-fn (lambda (_result)
                   (arc-acp--put session :replaying nil)
                   ;; A replay that produced no conversation, notices
                   ;; aside, is no proof the stored transcript is empty:
                   ;; a rewrite would empty it.  The session stays stale,
                   ;; and what it adds from now on is appended.
                   (if (cl-some (lambda (e) (memq (plist-get e :type)
                                                  '(user agent thought tool plan)))
                                (arc-session-entries session))
                       (setf (arc-session-stale session) nil)
                     (setf (arc-session-appended session)
                           (length (arc-session-entries session))))
                   (arc-session-turn-ended session nil)))))

(cl-defmethod arc-backend-resume ((backend arc-acp-backend) session)
  ;; `starting' makes a prompt sent meanwhile wait in the queue.
  (arc-session-set-status session 'starting)
  (arc-acp--launch backend session #'arc-acp--load-session))

(defun arc-acp--kill-buffers (session)
  "Kill the buffers `jsonrpc.el' made for SESSION's agent.
The stderr buffer stays when SESSION has `failed', for diagnosis."
  (when-let* ((conn (arc-acp--get session :conn))
              (proc (arc-acp--get session :process)))
    ;; A kept stderr buffer forwards each line later written to it into
    ;; the events buffer, which would make that buffer again once killed
    ;; (jsonrpc.el 1.0.25, Emacs 30).  Cutting the forwarding hook, which
    ;; is buffer-local, leaves the stderr text itself intact.
    (when-let* ((stderr (process-get proc 'jsonrpc-stderr))
                ((buffer-live-p stderr)))
      (with-current-buffer stderr
        (kill-local-variable 'after-change-functions)))
    ;; The events buffer goes last: killing the others still logs to it.
    (dolist (buffer (list (process-buffer proc)
                          (unless (eq (arc-session-status session) 'failed)
                            (process-get proc 'jsonrpc-stderr))
                          (get-buffer (format "*%s events*" (jsonrpc-name conn)))))
      (when (buffer-live-p buffer)
        (kill-buffer buffer)))))

(defun arc-acp--shutdown (session)
  "Handle SESSION's agent process being gone.
An exit we did not ask for fails the session; the queue is kept, so the
prompts waiting are not lost.  A permission request can no longer be
answered, so the requests are dropped without a reply.  A write waiting
on the person is marked `cancelled', and its reply goes nowhere."
  (let ((proc (arc-acp--get session :process)))
    (unless (arc-acp--get session :ended)
      (arc-acp--notice session (format "The agent exited with exit status %s."
                                       (process-exit-status proc)))
      (arc-session-set-status session 'failed)))
  (setf (arc-session-permissions session) nil)
  (arc-acp--put session :held nil)
  (arc-acp--cancel-conflicts session)
  (arc-acp--kill-buffers session))

;;;; Prompts and cancelling

(cl-defmethod arc-backend-prompt ((_backend arc-acp-backend) session text)
  (if (not (arc-acp--live-p session))
      (progn (arc-acp--notice session "The agent is not running.")
             (arc-session-set-status session 'failed))
    (jsonrpc-async-request
     (arc-acp--get session :conn) "session/prompt"
     (list :sessionId (arc-session-backend-id session)
           :prompt (vector (list :type "text" :text text)))
     ;; A turn can run for as long as the agent likes.
     :timeout nil
     :success-fn (lambda (result)
                   ;; The turn is over, so a request still held will never
                   ;; be answered in time.
                   (arc-acp--cancel-held session)
                   (arc-acp--cancel-conflicts session)
                   (arc-session-turn-ended session (plist-get result :stopReason)))
     :error-fn (lambda (err)
                 (unless (eql (plist-get err :code) -1)
                   (arc-acp--notice session (format "The prompt failed: %s"
                                                    (plist-get err :message)))
                   (arc-session-turn-ended session "error"))))))

(defun arc-acp--reply (session id result)
  "Reply to the agent's request ID on SESSION with RESULT."
  (when (arc-acp--live-p session)
    (jsonrpc-connection-send (arc-acp--get session :conn) :id id :result result)))

(defun arc-acp--reply-error (session id error)
  "Reply to the agent's request ID on SESSION with ERROR, a (:code :message) plist."
  (when (arc-acp--live-p session)
    (jsonrpc-connection-send (arc-acp--get session :conn) :id id :error error)))

(defun arc-acp--cancel-held (session)
  "Reply `cancelled' to every permission request SESSION's agent still waits on."
  (dolist (id (arc-acp--get session :held))
    (arc-acp--reply session id '(:outcome (:outcome "cancelled"))))
  (arc-acp--put session :held nil))

(defun arc-acp--cancel-conflicts (session)
  "Settle every write of SESSION still waiting on the person as `cancelled'.
Each replies to the agent while the connection lives, and touches neither
disk nor buffer."
  (dolist (entry (arc-session-pending-conflicts session))
    (funcall (plist-get entry :resolve) 'cancelled)))

(cl-defmethod arc-backend-cancel ((_backend arc-acp-backend) session)
  ;; The agent waits on each held request, and will not read the cancel
  ;; until they are answered.
  (arc-acp--cancel-held session)
  (arc-acp--cancel-conflicts session)
  (when (and (arc-acp--live-p session) (arc-session-backend-id session))
    (jsonrpc-notify (arc-acp--get session :conn) "session/cancel"
                    (list :sessionId (arc-session-backend-id session)))))

(cl-defmethod arc-backend-stop ((_backend arc-acp-backend) session)
  ;; A live agent's buffers are killed by `arc-acp--shutdown', once the
  ;; process sentinel has logged its last line.  A dead one has no sentinel
  ;; left to run, so its buffers, the stderr buffer a failure kept
  ;; included, go here.
  (let ((live (arc-acp--live-p session)))
    (arc-acp--kill session)
    (unless live
      (arc-session-set-status session 'done)
      (arc-acp--kill-buffers session))))

;;;; Emacs exiting

;; An agent is a child process, and a `:noquery' process dies with Emacs
;; only if the signal reaches it.  A hung or detached agent would outlive
;; the editor, so every live one is killed on the way out.
(defun arc-acp--stop-all ()
  "Kill every live agent process.  Runs from `kill-emacs-hook'."
  (maphash (lambda (_conn session)
             (when (arc-acp--live-p session)
               (arc-acp--kill session)))
           arc-acp--sessions))

(add-hook 'kill-emacs-hook #'arc-acp--stop-all)

;;;; Permissions

(cl-defmethod arc-acp-connection-receive :around ((conn arc-acp-connection) message)
  "Take the requests whose reply may wait for the person out of MESSAGE's dispatch.
These are `session/request_permission' and `fs/write_text_file'; the
dispatcher cannot put a reply off."
  (let ((session (gethash conn arc-acp--sessions))
        (id (plist-get message :id))
        (method (plist-get message :method)))
    (cond
     ((not (and session id)) (cl-call-next-method))
     ((equal method "session/request_permission")
      (arc-acp--hold-permission session id (plist-get message :params)))
     ((equal method "fs/write_text_file")
      (arc-acp--write session id (plist-get message :params)))
     (t (cl-call-next-method)))))

(defun arc-acp--hold-permission (session id params)
  "Hold the agent's permission request ID with PARAMS, and show it on SESSION."
  (let ((options (append (plist-get params :options) nil)))
    (arc-acp--put session :held (append (arc-acp--get session :held) (list id)))
    (arc-session-request-permission
     session (list :request (list :id id :options options)
                   :title (plist-get (plist-get params :toolCall) :title)
                   :options options))))

(cl-defmethod arc-backend-answer ((_backend arc-acp-backend) session request choice)
  (let* ((options (plist-get request :options))
         (kind (pcase choice
                 ('allow "allow_once") ('always "allow_always") (_ "reject_once")))
         ;; An agent may not offer the kind asked for.  Fall back to the
         ;; option nearest in spirit: the first allows, the last denies.
         (option (or (cl-find kind options :test #'equal
                              :key (lambda (o) (plist-get o :kind)))
                     (if (eq choice 'deny) (car (last options)) (car options))))
         (id (plist-get request :id)))
    (arc-acp--put session :held (delq id (arc-acp--get session :held)))
    (arc-acp--reply session id
                    (if option
                        (list :outcome (list :outcome "selected"
                                             :optionId (plist-get option :optionId)))
                      '(:outcome (:outcome "cancelled"))))))

;;;; Agent requests

(defun arc-acp--write (session id params)
  "Serve the agent's `fs/write_text_file' request ID with PARAMS for SESSION.
The reply is sent when `arc-acp-fs-write' calls back, which may be after
the person answers.  A refused path is an error reply, like any other."
  (condition-case err
      (progn
        (arc-acp-fs-check params t)
        (arc-acp-fs-write
         session (plist-put (copy-sequence params) :path
                            (arc-acp-fs-resolve session (plist-get params :path)))
         (lambda (error)
           (if error
               (arc-acp--reply-error session id error)
             ;; The schema's WriteTextFileResponse is an object, and an
             ;; empty hash table is how `json-serialize' writes {}.
             (arc-acp--reply session id (make-hash-table))))))
    (jsonrpc-error
     (arc-acp--reply-error session id
                           (list :code (alist-get 'jsonrpc-error-code (cdr err))
                                 :message (alist-get 'jsonrpc-error-message (cdr err)))))
    ;; An error escaping would leave the agent waiting for ever.
    (error (arc-acp--reply-error session id (list :code -32603
                                                  :message (error-message-string err))))))

(defun arc-acp--request (conn method params)
  "Serve the agent's request METHOD with PARAMS on CONN, or refuse it.
`fs/read_text_file' is answered at once; a `jsonrpc-error' signalled here
is sent back as the error reply.  `fs/write_text_file' never gets here: see
`arc-acp-connection-receive'.  Nothing else is a client method."
  ;; Emacs 30 passes METHOD as a keyword and Emacs 31 as a plain symbol.
  (let ((session (gethash conn arc-acp--sessions)))
    (if (and session (equal (string-remove-prefix ":" (if (symbolp method) (symbol-name method) method))
                            "fs/read_text_file"))
        (progn
          (arc-acp-fs-check params)
          (arc-acp-fs-read
           (plist-put (copy-sequence params) :path
                      (arc-acp-fs-resolve session (plist-get params :path)))))
      (jsonrpc-error :code -32601 :message (format "Method not supported: %s" method)))))

;;;; Updates

(defun arc-acp--payload (update)
  "Return UPDATE as an entry's fields, in ACP's own names.
`:sessionUpdate' is dropped because the entry's `:type' says it.  `:id' and
`:type' are the model's keys, so an agent that sends them cannot rewrite
them."
  (cl-loop for (key value) on update by #'cddr
           unless (memq key '(:sessionUpdate :id :type)) append (list key value)))

(defun arc-acp--chunk (session type update)
  "Add the text of UPDATE to SESSION as entry TYPE.
A chunk extends the newest entry when that is of TYPE, and starts one
otherwise.  After a tool call the text starts a new entry, below the call,
which is where a reader expects it."
  (when-let* ((text (plist-get (plist-get update :content) :text)))
    (let ((last (car (last (arc-session-entries session)))))
      (if (eq (plist-get last :type) type)
          (arc-session-update-entry
           session (plist-get last :id)
           (list :text (concat (plist-get last :text) text)))
        (arc-session-add-entry session (list :type type :text text))))))

(defun arc-acp--tool-entry (session id)
  "Return SESSION's `tool' entry whose `:toolCallId' is ID."
  (cl-find-if (lambda (e) (and (eq (plist-get e :type) 'tool)
                               (equal (plist-get e :toolCallId) id)))
              (arc-session-entries session)))

;; Run once per call, on its first `completed': an agent may repeat the
;; status, and each run could raise a conflict.  Not during a replay, which
;; describes calls of an earlier life whose files have moved on.
(defun arc-acp--tool-settled (session entry)
  "Reconcile the files of the tool ENTRY if it just completed on SESSION."
  (when (and (equal (plist-get entry :status) "completed")
             (not (plist-get entry :reconciled))
             (not (arc-acp--get session :replaying)))
    (arc-session-update-entry session (plist-get entry :id) (list :reconciled t))
    (arc-acp-fs-after-tool session entry)))

(defun arc-acp--update (session update)
  "Apply the `session/update' UPDATE to SESSION."
  (pcase (plist-get update :sessionUpdate)
    ("agent_message_chunk" (arc-acp--chunk session 'agent update))
    ("agent_thought_chunk" (arc-acp--chunk session 'thought update))
    ("user_message_chunk" (arc-acp--chunk session 'user update))
    ("tool_call"
     (arc-acp--tool-settled
      session (arc-session-add-entry session (cons :type (cons 'tool (arc-acp--payload update))))))
    ("tool_call_update"
     (arc-acp--tool-settled
      session
      (if-let* ((entry (arc-acp--tool-entry session (plist-get update :toolCallId))))
          (arc-session-update-entry session (plist-get entry :id)
                                    (arc-acp--payload update))
        ;; An update for a call we never saw is still worth showing.
        (arc-session-add-entry session (cons :type (cons 'tool (arc-acp--payload update)))))))
    ("plan"
     (if-let* ((entry (arc-session-last-entry session 'plan)))
         (arc-session-update-entry session (plist-get entry :id)
                                   (arc-acp--payload update))
       (arc-session-add-entry session (cons :type (cons 'plan (arc-acp--payload update))))))
    ("usage_update"
     (setf (arc-session-usage session) update)
     (arc-session-info-changed session))
    ("available_commands_update" (arc-acp--put session :commands update))
    ("current_mode_update"
     (arc-acp--put session :mode update)
     (arc-session-info-changed session))))

(defun arc-acp--notification (session method params)
  "Handle the agent's notification METHOD with PARAMS for SESSION."
  ;; Emacs 30 passes METHOD as a keyword and Emacs 31 as a plain symbol.
  (when (equal (string-remove-prefix ":" (symbol-name method)) "session/update")
    (arc-acp--update session (plist-get params :update))))

;;;; Output that is not JSON

(defun arc-acp--junk (conn line)
  "Show LINE, which the agent printed on stdout and is not JSON, on CONN's session.
It is cut to 200 characters: a banner is a hint, and a minified blob is not."
  (when-let* ((session (gethash conn arc-acp--sessions)))
    (arc-acp--notice session (format "Ignored non-JSON agent output: %s"
                                     (substring line 0 (min 200 (length line)))))))

(setq arc-acp-connection-junk-function #'arc-acp--junk)

(provide 'arc-acp)
;;; arc-acp.el ends here
