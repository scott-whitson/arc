;;; arc-session.el --- what an agent session is, independent of its backend -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; A session is one conversation with one coding agent.  This file holds
;; everything about a session that does not depend on how the agent is
;; reached: its entries (what the chat buffer shows), its status, the queue
;; of prompts waiting for the agent to be free, steering with its fallback,
;; and permission requests.  The ACP backend (arc-acp.el) and any later
;; native agent loop implement the `arc-backend-*' generics below and call
;; back into the functions here; nothing in this file knows about ACP.
;;
;; The hook is the only window.  `arc-session-events-functions' is called
;; with (SESSION EVENT ENTRY) for every change, and it is the one way the
;; chat buffer, the sessions pane and the crew learn what happened.  They
;; may read a session's public slots, but they never reach into `state'.
;; That slot belongs to the backend alone: agent-shell-crew read
;; `agent-shell--state' directly, and every change to agent-shell's
;; internals broke it.  Keeping the window narrow keeps both sides free
;; to change.
;;
;; Prompts that arrive while the agent is busy are queued, not sent,
;; because the agent takes one prompt per turn.  When a turn finishes, every
;; queued prompt goes out as one, joined by blank lines; as in agent-shell,
;; a turn stopped short (max_tokens, refusal, an error) keeps the queue
;; until it is resumed (`arc-session-send-queue') or emptied.  Steering ("do
;; this instead") uses the backend's own steer when it has one.  When it
;; does not, the text goes to the front of the queue and the turn is
;; cancelled, so the steer text opens the next prompt, before the agent
;; acts again.
;;
;; A session outlives Emacs in two forms.  A row in the `sessions' table
;; is what Emacs lists and resumes from.  A markdown transcript, one file
;; per session in `arc-session-directory', is what the indexer reads, so
;; past conversations are searchable like any other collection.  Both are
;; written when a turn ends or the session does, never while it streams,
;; and both writes are idempotent, so saving twice is harmless.
;;
;; Entries are plists, and every backend writes the same shapes, a future
;; native one included.  The shapes are ACP's own wire payloads, kept
;; as they arrive (JSON arrays are vectors) so nothing is translated twice.
;; Every entry has `:id' and `:type', both set here and never by a backend:
;;
;;   user, agent, thought, notice   :text
;;                A notice for a failed prompt also has :error, the
;;                JSON-RPC error (:code :message).
;;                A user entry replayed by `session/load' has :replayed t,
;;                one sent from the queue :queued t.
;;                A chunked entry (user, agent, thought) also has :messageId
;;                when the agent sends one, and :content once a block that
;;                is not text arrives: every block in arrival order, text
;;                chunks joined, so an image keeps its place in the text.
;;   tool         :toolCallId :title :kind :status :locations :content :rawInput
;;                :locations is a sequence of (:path PATH).  :content items
;;                are (:type "content" :content (:type "text" :text TEXT))
;;                or (:type "diff" :path PATH :oldText OLD :newText NEW).
;;   plan         :entries, a sequence of (:content TEXT :status STATUS)
;;   permission   :request :title :options :answer :toolCall
;;                :toolCall is the request's whole `toolCall' plist.
;;   conflict     :path :incoming :answer :resolve
;;   proposal     :diff :files :verdict :approved :applied :superseded :act
;;
;; Only the head of `permissions' is shown, so the person answers one
;; question at a time and the oldest first.

;;; Code:

(require 'cl-lib)
(require 'arc-config)
(require 'arc-db)
(require 'subr-x)

;; STALE is non-nil while ENTRIES do not hold the whole conversation: a
;; session registered from the store has none, and one being replayed has
;; had them cleared.  Saving then would overwrite the transcript with less
;; than it holds, so `arc-session-save' leaves the file alone.
;;
;; While STALE, `arc-session-save' appends instead: APPENDED is how many
;; of ENTRIES are already in the file, so each is written once.  It is nil
;; while ENTRIES are a replay in progress, which are not the session's own
;; and must not be appended.
(cl-defstruct (arc-session (:constructor arc-session--make))
  ;; MCP-SERVERS is a list of plists in the `arc-session-mcp-servers'
  ;; format, nil meaning that defcustom.  MODEL is the agent's model id
  ;; or nil, and USAGE the `usage_update' payloads merged, newest field
  ;; winning.  MODES is the agent's `modes' object (:currentModeId
  ;; :availableModes), CONFIG-OPTIONS its list of `configOptions',
  ;; MODELS its legacy `models' object (:currentModelId :availableModels)
  ;; and COMMANDS its slash commands, the `availableCommands' array.
  ;; STOP-REASON is the `stopReason' the last turn ended with, nil while
  ;; a turn runs or when the turn ended without one.  STARTUP is what the
  ;; backend did to start the session, a list of steps in order, for a
  ;; display to show: see `arc-session-startup-step'.  HOLD-QUEUE is
  ;; non-nil from a person's cancel that keeps the queue unsent until the
  ;; turn is over (see `arc-session-cancel').
  id backend backend-id project title status entries queue permissions state created
  stale appended
  mcp-servers model usage modes config-options models commands stop-reason
  startup hold-queue)

(defvar arc-session-events-functions nil
  "Abnormal hook run as (SESSION EVENT ENTRY) when a session changes.
EVENT is `created', `entry-added', `entry-updated', `status-changed',
`info-changed' or `ended'.  `info-changed' means a session's mode, commands,
model, usage or other display information changed, and its status did not.
ENTRY is the entry for the two entry events.  For `info-changed' it is
`mode' when the agent switched mode (see `arc-session-info-changed'),
and nil otherwise.  For the other events it is nil.
This is the only way other code learns of session changes.")

(defvar arc-session--registry (make-hash-table :test #'equal)
  "All sessions of this Emacs, keyed by id.")

(defvar arc-session--counter 0
  "Count of sessions made, to keep ids unique within one millisecond.")

;;;; Choosing a backend
;;
;; Which agents exist and which one a project uses are settings, not code,
;; so they are defcustoms the config file can set.  They live here, after
;; `(require 'arc-config)', because the file only supplies a variable that
;; is still unbound when its `defcustom' is evaluated.

(defcustom arc-session-backends
  '(("pi" "pi-bolt" "--acp") ("claude" "claude-agent-acp"))
  "Agents a session can run, as an alist of NAME to the command that starts it.
The command is a list: the program, then its arguments.  Each agent must
speak ACP on its standard input and output."
  :type '(alist :key-type string :value-type (repeat string))
  :group 'arc)

(defcustom arc-session-default-backend "pi"
  "Name, in `arc-session-backends', of the agent a new session uses.
`arc-session-project-backends' overrides it per project."
  :type 'string
  :group 'arc)

(defcustom arc-session-default-modes nil
  "Alist of backend name to the mode id a new session of it starts in.
The mode is asked for once the agent has opened the session, before the
first prompt.  Resuming applies it again, over the mode the agent stored."
  :type '(alist :key-type string :value-type string)
  :group 'arc)

(declare-function make-arc-acp-backend "arc-acp")

(defun arc-session-make-backend (name)
  "Return the `arc-acp-backend' that `arc-session-backends' calls NAME."
  (let ((cell (assoc name arc-session-backends)))
    (unless cell
      (user-error "No session backend named %s (see `arc-session-backends')" name))
    (make-arc-acp-backend :name name :command (cdr cell))))

(defvar arc-session-backend-resolver nil
  "Function from a backend name to a backend, used for stored sessions.
`arc-session-load-stored' has only the name the row kept.  The file that
knows how to build a backend sets this, so this file need not know ACP.")

(defcustom arc-session-project-backends nil
  "Alist of project root to the backend name that project's sessions use.
A root matches however it is written (`~/x', `/home/me/x/'): both sides are
expanded and given a trailing slash before they are compared."
  :type '(alist :key-type directory :value-type string)
  :group 'arc)

;;;; Backend interface

(cl-defgeneric arc-backend-name (backend)
  "Return BACKEND's display name as a string.")
(cl-defgeneric arc-backend-start (backend session)
  "Start the agent for SESSION.")
(cl-defgeneric arc-backend-prompt (backend session text)
  "Send TEXT to the agent as the next prompt of SESSION.")
(cl-defgeneric arc-backend-cancel (backend session)
  "Cancel SESSION's running turn, and any permission request in it.")
(cl-defgeneric arc-backend-answer (backend session request choice)
  "Answer REQUEST, opaque to the model, with CHOICE: allow, always or deny.")
(cl-defgeneric arc-backend-stop (backend session)
  "Shut down SESSION's agent.")
(cl-defgeneric arc-backend-mode (backend session)
  "Return SESSION's current agent mode as a string, or nil when it has none."
  (ignore backend session)
  nil)
(cl-defgeneric arc-backend-resume (backend session)
  "Reattach SESSION to an agent that already ran it."
  (ignore session)
  (user-error "%s cannot resume sessions" (arc-backend-name backend)))
(cl-defgeneric arc-backend-set-mode (backend session mode-id &optional then)
  "Ask SESSION's agent to switch to MODE-ID.
THEN, when non-nil, is called with no argument once the agent answers,
whether it agreed or not."
  (ignore session mode-id then)
  (user-error "%s cannot set modes" (arc-backend-name backend)))
(cl-defgeneric arc-backend-set-model (backend session model-id &optional then)
  "Ask SESSION's agent to switch to MODEL-ID.
THEN is as for `arc-backend-set-mode'."
  (ignore session model-id then)
  (user-error "%s cannot set models" (arc-backend-name backend)))
(cl-defgeneric arc-backend-set-config-option (backend session id value &optional then)
  "Ask SESSION's agent to set its config option ID to VALUE.
THEN is as for `arc-backend-set-mode'."
  (ignore session id value then)
  (user-error "%s cannot set config options" (arc-backend-name backend)))
(cl-defgeneric arc-backend-steer (backend session text)
  "Redirect SESSION's running turn with TEXT and return non-nil.
Return nil when BACKEND cannot, so the session cancels and requeues."
  (ignore backend session text)
  nil)

;;;; Registry and events

(defun arc-session--run (session event &optional entry)
  "Run `arc-session-events-functions' for SESSION, EVENT and ENTRY."
  (run-hook-with-args 'arc-session-events-functions session event entry))

(defun arc-session-create (backend project title)
  "Make, register and announce a session on BACKEND for PROJECT named TITLE.
PROJECT is made absolute here, once: it goes to the agent as its working
directory, which ACP requires to be an absolute path."
  (let* ((now (float-time))
         (session (arc-session--make
                   :id (format "s%d%d" (floor (* now 1000))
                               (cl-incf arc-session--counter))
                   :backend backend :project (expand-file-name project) :title title
                   :status 'starting :created now)))
    (puthash (arc-session-id session) session arc-session--registry)
    (arc-session--run session 'created)
    session))

(defun arc-session-get (id)
  "Return the session with ID, or nil."
  (gethash id arc-session--registry))

(defun arc-session-all ()
  "Return every session, in no particular order."
  (hash-table-values arc-session--registry))

;;;; Entries and status

(defun arc-session-add-entry (session plist)
  "Append PLIST to SESSION's entries with a fresh `:id', and return it."
  (let ((entry (plist-put (copy-sequence plist) :id
                          (1+ (length (arc-session-entries session))))))
    (setf (arc-session-entries session)
          (append (arc-session-entries session) (list entry)))
    (arc-session--run session 'entry-added entry)
    entry))

(defun arc-session--entry (session id)
  "Return SESSION's entry with ID."
  (cl-find id (arc-session-entries session)
           :key (lambda (e) (plist-get e :id))))

(defun arc-session-update-entry (session id plist)
  "Merge PLIST into SESSION's entry ID, and return the entry.
The entry is changed in place, so a reader holding it sees the update."
  (let ((entry (arc-session--entry session id)))
    (cl-loop for (key value) on plist by #'cddr
             do (plist-put entry key value))
    (arc-session--run session 'entry-updated entry)
    entry))

(defun arc-session-last-entry (session type)
  "Return the newest entry of TYPE in SESSION, or nil."
  (cl-find type (reverse (arc-session-entries session))
           :key (lambda (e) (plist-get e :type))))

(defun arc-session-startup-step (session step)
  "Add STEP to what SESSION's backend did to start it, and say so.
STEP is a plist, one of
  (:step TEXT)                    a startup step, such as \"Initializing...\"
  (:capabilities PLIST)           the agent's `agentCapabilities'
  (:resumed ID)                   a stored session ID was loaded
  (:ready t)                      the session is ready
  (:setting WHAT :value V)        a default WHAT, \"model\" or \"session
                                  mode\", is being set to V
  (:set WHAT)                     ... and the agent applied it
  (:unapplied WHAT :value V :message M)  ... or refused it with M.
A backend that reports no steps is shown as one that started at once."
  (setf (arc-session-startup session)
        (append (arc-session-startup session) (list step)))
  (arc-session-info-changed session))

(defun arc-session-info-changed (session &optional what)
  "Run `info-changed' for SESSION: its display information changed.
The status did not, so nothing is saved.  WHAT, passed as the event's
ENTRY, is `mode' when the agent switched mode, by itself or because it
was asked, and nil otherwise."
  (arc-session--run session 'info-changed what))

(defun arc-session-set-status (session status)
  "Set SESSION's STATUS, and run `status-changed' only if it differs."
  (unless (eq status (arc-session-status session))
    (setf (arc-session-status session) status)
    (arc-session--run session 'status-changed)))

;;;; Prompts

(defun arc-session-send (session text)
  "Prompt SESSION with TEXT, or queue it while the agent is not free."
  (if (memq (arc-session-status session) '(starting working needs-you))
      (setf (arc-session-queue session)
            (append (arc-session-queue session) (list text)))
    (arc-session--prompt session text nil)))

(defun arc-session--prompt (session text props)
  "Prompt SESSION with TEXT now; PROPS go on its user entry."
  (setf (arc-session-stop-reason session) nil)
  (arc-session-add-entry session (append (list :type 'user :text text) props))
  (arc-session-set-status session 'working)
  (arc-backend-prompt (arc-session-backend session) session text))

(defun arc-session-send-queue (session &optional count)
  "Send the first COUNT of SESSION's queued prompts, or all, as one prompt.
They are joined by blank lines, and the user entry has :queued t.  Does
nothing unless SESSION is `idle' and has a queue."
  (when-let* ((queue (arc-session-queue session))
              ((eq (arc-session-status session) 'idle)))
    (let ((n (min (or count (length queue)) (length queue))))
      (setf (arc-session-queue session) (nthcdr n queue))
      (arc-session--prompt session (string-join (take n queue) "\n\n")
                           '(:queued t)))))

(defun arc-session-steer (session text)
  "Redirect SESSION's running turn with TEXT.
Without backend support the turn is cancelled and TEXT is queued first,
ahead of the prompts already queued, which are kept."
  (cond
   ((not (memq (arc-session-status session) '(working needs-you)))
    (arc-session-send session text))
   ((arc-backend-steer (arc-session-backend session) session text)
    (arc-session-add-entry session (list :type 'user :text text)))
   (t
    (push text (arc-session-queue session))
    (arc-session--cancel-turn session))))

(defun arc-session-turn-ended (session stop-reason)
  "Record that SESSION's turn ended with STOP-REASON, then run the queue.
Does nothing once the session is `done' or `failed': a backend's late
callback, such as a prompt reply arriving after `arc-session-end', must
not bring a finished session back to `idle' or send its queue.
STOP-REASON is kept as the session's `stop-reason'.  Permission
requests still pending are marked `cancelled' and dropped.  Every
queued prompt is sent, as one prompt joined by blank lines, when the
turn finished (`end_turn'), when there was no turn (nil: the session
became ready) or when it was cancelled (a person's cancel empties the
queue, so only a steer's fallback leaves one).  As in agent-shell, any
other stop reason keeps the queue for the person to resume or remove."
  (unless (memq (arc-session-status session) '(done failed))
    (setf (arc-session-stop-reason session) stop-reason)
    ;; A request still pending when the turn is over cannot be answered
    ;; any more, so it must not outlive the turn.
    (dolist (request (arc-session-permissions session))
      (when-let* ((id (plist-get request :entry-id)))
        (arc-session-update-entry session id '(:answer cancelled))))
    (setf (arc-session-permissions session) nil)
    (arc-session-set-status session 'idle)
    (unless (arc-session-queue-held-p session)
      (arc-session-send-queue session))
    ;; Held once, for this turn end: the next turn that finishes sends it.
    (setf (arc-session-hold-queue session) nil)))

(defun arc-session-queue-held-p (session)
  "Return non-nil when SESSION's queue waits for the person to resume it.
That is when it is `idle' with prompts queued and its last turn stopped
short, as `arc-session-turn-ended' describes, or while the turn end a
person's cancel asked to hold the queue for is being handled."
  (and (arc-session-queue session)
       (eq (arc-session-status session) 'idle)
       (or (arc-session-hold-queue session)
           (not (member (arc-session-stop-reason session)
                        '(nil "end_turn" "cancelled"))))))

(defun arc-session--cancel-turn (session)
  "Cancel SESSION's turn, denying every pending permission request.
The backend's cancel covers the requests, so none is answered one by one.
The queue is kept: steering uses this, and its text is the queue's head."
  (dolist (request (arc-session-permissions session))
    (when-let* ((id (plist-get request :entry-id)))
      (arc-session-update-entry session id '(:answer deny))))
  (setf (arc-session-permissions session) nil)
  (when (eq (arc-session-status session) 'needs-you)
    (arc-session-set-status session 'working))
  (arc-backend-cancel (arc-session-backend session) session))

(defun arc-session-cancel (session &optional queue)
  "Cancel SESSION's turn on the person's say-so; QUEUE says what of its queue.
Nil drops the queued prompts: someone who cancels does not want what was
waiting behind the turn sent next.  `continue' keeps them, sent as one
prompt when the turn ends.  `hold' keeps them unsent at the turn end,
for the next turn that finishes or a resume.  Steering keeps the queue:
see `arc-session--cancel-turn'."
  (pcase queue
    ('nil (setf (arc-session-queue session) nil))
    ('hold (setf (arc-session-hold-queue session) t)))
  (arc-session--cancel-turn session))

(defun arc-session-end (session)
  "End SESSION: stop its backend, mark it done and announce `ended'."
  (arc-backend-stop (arc-session-backend session) session)
  (arc-session-set-status session 'done)
  (arc-session--run session 'ended))

;;;; Modes, models and usage

(defun arc-session-set-mode (session mode-id &optional then)
  "Ask SESSION's agent to switch to MODE-ID.
THEN, when non-nil, is called with no argument once the agent answers,
whether it agreed or not."
  (arc-backend-set-mode (arc-session-backend session) session mode-id then))

(defun arc-session-set-model (session model-id &optional then)
  "Ask SESSION's agent to switch to MODEL-ID.
THEN is as for `arc-session-set-mode'."
  (arc-backend-set-model (arc-session-backend session) session model-id then))

(defun arc-session-set-config-option (session id value &optional then)
  "Ask SESSION's agent to set its config option ID to VALUE.
THEN is as for `arc-session-set-mode'."
  (arc-backend-set-config-option (arc-session-backend session) session id value then))

(defun arc-session-set-thought-level (session value)
  "Ask SESSION's agent to set its thought level to VALUE.
The thought level is the config option whose category is `thought_level'."
  (let ((option (cl-find "thought_level" (arc-session-config-options session)
                         :key (lambda (o) (plist-get o :category)) :test #'equal)))
    (unless option
      (user-error "This agent has no thought level"))
    (arc-session-set-config-option session (plist-get option :id) value)))

(defun arc-session-usage-summary (session)
  "Return SESSION's usage as (:used N :size N :cost FLOAT-OR-NIL :currency C).
By agent-shell-usage's rules: `used' is the context tokens in use and
`size' the context window, each 0 when the agent sent none.  The cost is
the `amount' of the payload's `cost' object and C its `currency', a
string or nil.  This is the one
place ARC reads a usage payload."
  (let ((usage (arc-session-usage session)))
    (list :used (or (plist-get usage :used) 0)
          :size (or (plist-get usage :size) 0)
          :cost (plist-get (plist-get usage :cost) :amount)
          :currency (plist-get (plist-get usage :cost) :currency))))

;;;; Permissions

(defun arc-session--show-permission (session request)
  "Add the entry for REQUEST, the head of SESSION's permissions."
  (let ((entry (arc-session-add-entry
                session (list :type 'permission
                              :request (plist-get request :request)
                              :title (plist-get request :title)
                              :options (plist-get request :options)
                              :toolCall (plist-get request :toolCall)))))
    (plist-put request :entry-id (plist-get entry :id))))

(defun arc-session-request-permission (session plist)
  "Queue the permission request PLIST on SESSION, and set `needs-you'.
PLIST has `:request' (opaque, handed back to the backend), `:title',
`:options' and `:toolCall', the tool call asking.  Only the head is
shown; later requests wait their turn."
  (let ((request (copy-sequence plist)))
    (setf (arc-session-permissions session)
          (append (arc-session-permissions session) (list request)))
    (when (eq request (car (arc-session-permissions session)))
      (arc-session--show-permission session request))
    (arc-session-set-status session 'needs-you)))

(defun arc-session-answer (session choice)
  "Answer SESSION's head permission request with CHOICE.
CHOICE is `allow', `always' or `deny'.  The next request is then shown,
or the session goes back to `working'.  With no request pending, as when
a cancel already cleared them, this does nothing."
  (when-let* ((request (pop (arc-session-permissions session))))
    (arc-session-update-entry session (plist-get request :entry-id)
                              (list :answer choice))
    (arc-backend-answer (arc-session-backend session) session
                        (plist-get request :request) choice)
    (if-let* ((next (car (arc-session-permissions session))))
        (arc-session--show-permission session next)
      (arc-session--settle session))))

;;;; Conflicts

;; A conflict is an agent's write to a file whose buffer has unsaved
;; edits.  Its entry (:type conflict :path :incoming :answer :resolve) is
;; kept here only as far as the backend needs: the person picks, and the
;; entry's own `:resolve' function, set by whoever raised it, does the
;; rest.  A conflict makes the session `needs-you' just as a permission
;; does, so both are counted before the session goes back to `working'.

(defun arc-session-pending-conflicts (session)
  "Return SESSION's `conflict' entries nobody has answered yet."
  (cl-remove-if-not (lambda (e) (and (eq (plist-get e :type) 'conflict)
                                     (null (plist-get e :answer))))
                    (arc-session-entries session)))

(defun arc-session--settle (session)
  "Set SESSION `working' unless a permission or a conflict still waits."
  (unless (or (arc-session-permissions session)
              (arc-session-pending-conflicts session))
    (arc-session-set-status session 'working)))

(defun arc-session-resolve-conflict (session entry-id choice)
  "Resolve SESSION's conflict ENTRY-ID with CHOICE: `keep', `take' or `diff'.
Does nothing for an entry already answered, as when a cancel got there
first.  `diff' leaves the conflict pending."
  (when-let* ((entry (arc-session--entry session entry-id))
              ((eq (plist-get entry :type) 'conflict))
              ((null (plist-get entry :answer))))
    (funcall (plist-get entry :resolve) choice)
    (unless (eq choice 'diff)
      (arc-session--settle session))))

;;;; Persistence

(defun arc-session-file (session)
  "Return the path of SESSION's transcript."
  (expand-file-name (concat (arc-session-id session) ".md") arc-session-directory))

(defun arc-session--entry-text (entry)
  "Return ENTRY as transcript markdown, or the empty string if it has none."
  (or (pcase (plist-get entry :type)
        ('user (format "## You\n\n%s\n\n" (plist-get entry :text)))
        ('agent (format "## Agent\n\n%s\n\n" (plist-get entry :text)))
        ('tool (format "- Tool: %s\n\n" (or (plist-get entry :title) "untitled"))))
      ""))

(defun arc-session--transcript (session)
  "Return SESSION's transcript as markdown.
Thoughts are left out: they are the agent's scratch work, and would
drown the answers in search results.  A tool call is listed by title."
  (concat
   (format "# %s\n\n%s, %s, started %s\n\n"
           (arc-session-title session) (arc-session-project session)
           (arc-backend-name (arc-session-backend session))
           (format-time-string "%F %R" (arc-session-created session)))
   (mapconcat #'arc-session--entry-text (arc-session-entries session) "")))

(defun arc-session--append-transcript (session)
  "Append SESSION's entries not yet in its transcript file to it.
Used while the session is stale: the file holds the earlier conversation,
which memory does not, so it is added to and never rewritten."
  (let* ((entries (arc-session-entries session))
         (new (nthcdr (arc-session-appended session) entries))
         (coding-system-for-write 'utf-8-unix))
    (when new
      (write-region (mapconcat #'arc-session--entry-text new "") nil
                    (arc-session-file session) t 'silent)
      (setf (arc-session-appended session) (length entries)))))

(defun arc-session--write-transcript (session)
  "Write SESSION's transcript whole, so a crash never leaves half of one.
The text goes to a dotted temporary file in the same directory, which the
indexer ignores, and is then renamed over the target: a rename within one
directory is atomic."
  (let ((file (arc-session-file session))
        (coding-system-for-write 'utf-8-unix))
    (make-directory arc-session-directory t)
    (let ((tmp (make-temp-file (expand-file-name ".transcript-" arc-session-directory)
                               nil ".tmp")))
      (condition-case err
          (progn (write-region (arc-session--transcript session) nil tmp nil 'silent)
                 (rename-file tmp file t))
        (error (ignore-errors (delete-file tmp)) (signal (car err) (cdr err)))))))

(defun arc-session-save (session)
  "Upsert SESSION's row and rewrite its transcript.
`created' is kept on an update; everything else is current.  The
transcript is not rewritten while the session is `stale': the file then
holds more than memory does, so only the session's new entries are added."
  (sqlite-execute
   (arc-db)
   (format "INSERT INTO sessions (id, backend, backend_id, project, title, status, created, updated)
VALUES (%s, %s, %s, %s, %s, %s, %s, %s)
ON CONFLICT (id) DO UPDATE SET backend = excluded.backend,
                               backend_id = excluded.backend_id,
                               project = excluded.project,
                               title = excluded.title,
                               status = excluded.status,
                               updated = excluded.updated;"
           (arc--sql-quote (arc-session-id session))
           (arc--sql-quote (arc-backend-name (arc-session-backend session)))
           (arc--sql-quote (arc-session-backend-id session))
           (arc--sql-quote (arc-session-project session))
           (arc--sql-quote (arc-session-title session))
           (arc--sql-quote (arc-session-status session))
           (arc-session-created session) (float-time)))
  (cond ((not (arc-session-stale session))
         (arc-session--write-transcript session))
        ((and (arc-session-appended session)
              (file-exists-p (arc-session-file session)))
         (arc-session--append-transcript session))))

(defun arc-session--persist (session event _entry)
  "Hook function: save SESSION when EVENT leaves it at rest.
A failed save is reported and swallowed, so a full disk cannot break the
session itself."
  (when (and (eq event 'status-changed)
             (memq (arc-session-status session) '(idle done failed)))
    (condition-case err
        (arc-session-save session)
      (error (message "arc-session: could not save %s: %s"
                      (arc-session-id session) (error-message-string err))))))

(add-hook 'arc-session-events-functions #'arc-session--persist)

;;;; The agent cache
;;
;; An agent names its models only once a session of it has started, so
;; every session that reports them, crew and self ones too, adds them to a
;; cache that `arc-session-new''s C-u picker offers.  The cache also holds
;; the agent and model used last, which a plain `arc-session-new' repeats.
;; It lives here, not in arc-sessions.el, so that an Emacs running only
;; the crew still feeds it.  It is one plist in `arc-session--agents-file':
;;
;;   (:models ((AGENT MODEL ...) ...) :last (AGENT . MODEL-OR-NIL))
;;
;; Two Emacs processes (a desktop and the ARC daemon) share the file, so
;; nothing is kept in memory: each read goes to the file, and each write
;; re-reads it and changes one key.  The cache is a convenience, so a bad
;; file reads as empty and a failed write is only a message.

(defvar arc-session--started (make-hash-table :test #'eq :weakness 'key)
  "Sessions `arc-session-new' started, each to the model it last had.
Only these set the last-used agent: crew and resumed sessions do not.")

(defvar arc-session--agents-warned nil
  "Non-nil once a malformed agent cache has been reported.")

(defun arc-session--agents-file ()
  "Return the agent cache's file.
It is dotted, so the indexer of `arc-session-directory' skips it."
  (expand-file-name ".agents.eld" arc-session-directory))

(defun arc-session--strings-p (x)
  "Return non-nil when X is a proper list of strings."
  (and (proper-list-p x) (cl-every #'stringp x)))

(defun arc-session--agents-valid-p (agents)
  "Return non-nil when AGENTS has the agent cache's shape."
  (and (proper-list-p agents)
       (cl-evenp (length agents))
       (cl-loop for (key value) on agents by #'cddr
                always (pcase key
                         (:last (and (consp value) (stringp (car value))
                                     (or (null (cdr value)) (stringp (cdr value)))))
                         (:models (and (proper-list-p value)
                                       (cl-every (lambda (cell)
                                                   (and (consp cell) (stringp (car cell))
                                                        (arc-session--strings-p (cdr cell))))
                                                 value)))
                         (_ t)))))

(defun arc-session--agents ()
  "Return the agent cache, read from its file.
A missing, unreadable or malformed file is an empty cache; a malformed
one is reported once."
  (let ((agents (ignore-errors
                  (with-temp-buffer
                    (insert-file-contents (arc-session--agents-file))
                    (read (current-buffer))))))
    (if (arc-session--agents-valid-p agents)
        agents
      (unless arc-session--agents-warned
        (setq arc-session--agents-warned t)
        (message "arc-session: ignoring malformed %s" (arc-session--agents-file)))
      nil)))

(defun arc-session--agents-put (key value)
  "Set KEY of the agent cache's file to VALUE, keeping its other keys.
The file is read afresh, so another Emacs's keys survive, and written to
a temporary file renamed over it, so a crash never leaves half of one.
A failed write is reported and swallowed."
  (with-demoted-errors "arc-session: could not write the agent cache: %S"
    (let ((agents (arc-session--agents)))
      (unless (equal (plist-get agents key) value)
        (make-directory arc-session-directory t)
        (let ((tmp (make-temp-file (expand-file-name ".agents-" arc-session-directory)
                                   nil ".tmp"))
              (print-length nil) (print-level nil))
          (condition-case err
              (progn (with-temp-file tmp
                       (prin1 (plist-put (copy-sequence agents) key value) (current-buffer)))
                     (rename-file tmp (arc-session--agents-file) t))
            (error (ignore-errors (delete-file tmp)) (signal (car err) (cdr err)))))))))

(defun arc-session--model-values (session)
  "Return the model ids SESSION's agent offers.
They come from the config option whose category is \"model\", else whose
id is \"model\", with groups flattened; an agent without one may send the
legacy `models' object instead."
  (let* ((options (arc-session-config-options session))
         (option (or (cl-find "model" options :key (lambda (o) (plist-get o :category))
                              :test #'equal)
                     (cl-find "model" options :key (lambda (o) (plist-get o :id))
                              :test #'equal))))
    (delq nil
          (if option
              (apply #'append
                     (mapcar (lambda (entry)
                               (if (plist-get entry :group)
                                   (mapcar (lambda (v) (plist-get v :value))
                                           (plist-get entry :options))
                                 (list (plist-get entry :value))))
                             (plist-get option :options)))
            (mapcar (lambda (m) (plist-get m :modelId))
                    (plist-get (arc-session-models session) :availableModels))))))

(defun arc-session--note-agent (session event _entry)
  "Cache the models SESSION's agent offers, on its `info-changed' EVENT.
When `arc-session-new' started SESSION and its model changed, that agent
and model become the last used."
  (when (eq event 'info-changed)
    (with-demoted-errors "arc-session: agent cache: %S"
      (let ((name (arc-backend-name (arc-session-backend session)))
            (models (arc-session--model-values session))
            (model (arc-session-model session)))
        (when (and models (cl-every #'stringp models))
          (let ((cache (plist-get (arc-session--agents) :models)))
            (unless (equal (cdr (assoc name cache)) models)
              (arc-session--agents-put
               :models (cons (cons name models)
                             (cl-remove name cache :key #'car :test #'equal))))))
        (let ((seen (gethash session arc-session--started :absent)))
          (unless (or (eq seen :absent) (equal seen model))
            (puthash session model arc-session--started)
            (when (or (null model) (stringp model))
              (arc-session--agents-put :last (cons name model)))))))))

(add-hook 'arc-session-events-functions #'arc-session--note-agent)

(defun arc-session-load-stored ()
  "Register every stored session that is not registered yet.
Each is `done' and has no process: it is a record until it is resumed
with `arc-backend-resume'.  A row whose backend is no longer configured
is skipped."
  (pcase-dolist (`(,id ,backend ,backend-id ,project ,title ,created)
                 (sqlite-select (arc-db) "SELECT id, backend, backend_id, project, title, created
FROM sessions;"))
    (unless (arc-session-get id)
      (condition-case err
          (let ((session (arc-session--make
                          :id id :backend (funcall arc-session-backend-resolver backend)
                          :backend-id backend-id :project project :title title
                          :status 'done :created created :stale t :appended 0)))
            (puthash id session arc-session--registry)
            (arc-session--run session 'created))
        (error (message "arc-session: skipping stored session %s: %s"
                        id (error-message-string err)))))))

(provide 'arc-session)
;;; arc-session.el ends here
