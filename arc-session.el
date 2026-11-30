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
;; because the agent takes one prompt per turn.  Steering ("do this
;; instead") uses the backend's own steer when it has one.  When it does
;; not, the text goes to the front of the queue and the turn is cancelled,
;; so the steer is the next prompt sent, before the agent acts again.
;;
;; Only the head of `permissions' is shown, so the person answers one
;; question at a time and the oldest first.

;;; Code:

(require 'cl-lib)
(require 'arc-config)

(cl-defstruct (arc-session (:constructor arc-session--make))
  id backend backend-id project title status entries queue permissions state created)

(defvar arc-session-events-functions nil
  "Abnormal hook run as (SESSION EVENT ENTRY) when a session changes.
EVENT is `created', `entry-added', `entry-updated', `status-changed' or
`ended'.  ENTRY is the entry for the two entry events and nil otherwise.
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
  "Make, register and announce a session on BACKEND for PROJECT named TITLE."
  (let* ((now (float-time))
         (session (arc-session--make
                   :id (format "s%d%d" (floor (* now 1000))
                               (cl-incf arc-session--counter))
                   :backend backend :project project :title title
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
    (arc-session-add-entry session (list :type 'user :text text))
    (arc-session-set-status session 'working)
    (arc-backend-prompt (arc-session-backend session) session text)))

(defun arc-session-steer (session text)
  "Redirect SESSION's running turn with TEXT.
Without backend support the turn is cancelled and TEXT is queued first."
  (cond
   ((not (memq (arc-session-status session) '(working needs-you)))
    (arc-session-send session text))
   ((arc-backend-steer (arc-session-backend session) session text)
    (arc-session-add-entry session (list :type 'user :text text)))
   (t
    (push text (arc-session-queue session))
    (arc-session-cancel session))))

(defun arc-session-turn-ended (session stop-reason)
  "Record that SESSION's turn ended with STOP-REASON, then run the queue.
Does nothing once the session is `done' or `failed': a backend's late
callback, such as a prompt reply arriving after `arc-session-end', must
not bring a finished session back to `idle' or send its queue.
Permission requests still pending are marked `cancelled' and dropped."
  (unless (memq (arc-session-status session) '(done failed))
    (when (equal stop-reason "refusal")
      (arc-session-add-entry
       session (list :type 'notice :text "The agent refused this request.")))
    ;; A request still pending when the turn is over cannot be answered
    ;; any more, so it must not outlive the turn.
    (dolist (request (arc-session-permissions session))
      (when-let* ((id (plist-get request :entry-id)))
        (arc-session-update-entry session id '(:answer cancelled))))
    (setf (arc-session-permissions session) nil)
    (arc-session-set-status session 'idle)
    (when (arc-session-queue session)
      (arc-session-send session (pop (arc-session-queue session))))))

(defun arc-session-cancel (session)
  "Cancel SESSION's turn, denying every pending permission request.
The backend's cancel covers the requests, so none is answered one by one."
  (dolist (request (arc-session-permissions session))
    (when-let* ((id (plist-get request :entry-id)))
      (arc-session-update-entry session id '(:answer deny))))
  (setf (arc-session-permissions session) nil)
  (when (eq (arc-session-status session) 'needs-you)
    (arc-session-set-status session 'working))
  (arc-backend-cancel (arc-session-backend session) session))

(defun arc-session-end (session)
  "End SESSION: stop its backend, mark it done and announce `ended'."
  (arc-backend-stop (arc-session-backend session) session)
  (arc-session-set-status session 'done)
  (arc-session--run session 'ended))

;;;; Permissions

(defun arc-session--show-permission (session request)
  "Add the entry for REQUEST, the head of SESSION's permissions."
  (let ((entry (arc-session-add-entry
                session (list :type 'permission
                              :request (plist-get request :request)
                              :title (plist-get request :title)
                              :options (plist-get request :options)))))
    (plist-put request :entry-id (plist-get entry :id))))

(defun arc-session-request-permission (session plist)
  "Queue the permission request PLIST on SESSION, and set `needs-you'.
PLIST has `:request' (opaque, handed back to the backend), `:title' and
`:options'.  Only the head is shown; later requests wait their turn."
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
      (arc-session-set-status session 'working))))

(provide 'arc-session)
;;; arc-session.el ends here
