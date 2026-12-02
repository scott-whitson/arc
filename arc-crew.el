;;; arc-crew.el --- A crew of ARC sessions sharing a work queue -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Whitson

;; Author: Scott Whitson <scott@scottwhitson.com>
;; Keywords: tools, convenience
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; A small crew of ARC sessions -- a lead, a builder, a checker -- sharing
;; a work queue.  Every item has one owner, hand-offs are recorded, and
;; anything that needs a human decision is parked, with its evidence, for
;; `arc-crew-decide'.  See crew/docs/design.md.
;;
;; A member is an ordinary `arc-session' titled MEMBER@PROJECT.  The crew
;; learns what its members do only through `arc-session-events-functions'
;; and the sessions' public slots, and keeps its own state per session in
;; `arc-crew--members'.

;;; Code:

(require 'cl-lib)
(require 'project)
(require 'seq)
(require 'subr-x)
(require 'server)
(require 'arc-session)
(require 'arc-acp)
(require 'arc-chat)
(require 'arc-crew-queue)
(require 'arc-crew-rpc)

(defconst arc-crew--package-dir
  (file-name-directory (or load-file-name buffer-file-name default-directory))
  "Where this package is installed.")

(defcustom arc-crew-roles
  (mapcar (lambda (role)
            (list role
                  :brief (expand-file-name (format "crew/briefs/%s.md" role) arc-crew--package-dir)
                  :backend "claude"))
          '("lead" "owner" "check"))
  "Crew roles.
Each element is (ROLE . PLIST).  PLIST has :brief, a file name or the
brief text itself; :backend, the name in `arc-session-backends' of the
agent a member runs (default `arc-session-default-backend'); and
optionally :model, the model id its session asks the agent for."
  :type '(alist :key-type string :value-type plist)
  :group 'arc-crew)

(defcustom arc-crew-protocol
  (expand-file-name "crew/briefs/protocol.md" arc-crew--package-dir)
  "How every member hands off, checkpoints and reaches the others.
A file name or the text itself, sent after each member's brief, so the
briefs need not repeat it; nil sends none.  Seven briefs once carried
their own copies, and the copies drifted apart."
  :type '(choice (const :tag "None" nil) file string)
  :group 'arc-crew)

(defcustom arc-crew-profiles nil
  "Named crews whose members work in their own directories.
Each element is (NAME . PLIST).  PLIST has :root, the crew's project
root (it names the queue and the @PROJECT of every member), and
:members, a list of member plists: :role, and optionally :name
\(default: the role), :directory (default: the root) and :brief (a file
name or the brief text, overriding the role's).  :fresh-per-item t, on
the profile or a member (the member's wins), gives that member a new
session after each item it closes; see `arc-crew--maybe-refresh'."
  :type '(alist :key-type string :value-type plist)
  :group 'arc-crew)

(defun arc-crew--profiles-for-root (root)
  "Return every profile (NAME . PLIST) whose root is ROOT."
  (let ((root (arc-crew--normal-root root)))
    (seq-filter (lambda (profile)
                  (when-let* ((r (plist-get (cdr profile) :root)))
                    (equal (arc-crew--normal-root r) root)))
                arc-crew-profiles)))

(defun arc-crew--spec-name (spec)
  "Return the member name of profile member SPEC, without @PROJECT."
  (or (plist-get spec :name) (plist-get spec :role)))

(defcustom arc-crew-ack-turns 2
  "Turns a member may end without touching an item it was told about.
Past that, while it is idle and has no other item ACTIVE, it counts as
stuck.  Delivering a nudge does not prove the member acted on it; a
crew_* call naming the item does.  Nil never checks."
  :type '(choice (const :tag "Never" nil) natnum)
  :group 'arc-crew)

(defcustom arc-crew-log-permissions t
  "When non-nil, each permission a member answers is logged on its item.
The line names the tool and the answer, so an item's log shows what its
owner was allowed to do.  The member's ACTIVE item most recently touched
gets it; a member with none logs nothing."
  :type 'boolean
  :group 'arc-crew)

(defvar arc-crew-session-changed-hook nil
  "Hook run when a crew session's status may have changed.
Each function is called with the member's project root.  Runs when a
member's session changes status or ends, and when it is first heard from.")

;;; Member sessions

(defvar arc-crew--members (make-hash-table :test #'equal)
  "Session id to the crew's state for that member's session, a plist.
:member   the member name, MEMBER@PROJECT.
:root     the crew's project root.
:spec     how it was started, so it can be started again the same way:
          a plist of :role, :name, :directory, :brief, :socket and :fresh.
:pending  nudges held until the session is idle, then sent as one prompt.
:urgent   non-nil when a held nudge asked to be steered into the turn.
:refresh  non-nil once it closed an item and is due a fresh session.
:heard    non-nil once its crew MCP program has been heard from.  A
          member whose tools never load looks just like one with
          nothing to do; see `arc-crew--member-stuck'.
:turns    how many turns it has finished.
:expected alist of (ID . TURNS): items it was told about and has not
          named since.  TURNS is how many turns have ended since the
          nudge was submitted, nil until it is: a nudge held behind a
          busy turn has not been seen yet.
:cost-baseline  the session's cost when it last closed an item.
:last-activity  when an entry of the session was last added or changed.
An `ended' event removes the session's entry.  A `failed' session's
entry stays, so the nudges it held go to the member's next session.")

(defun arc-crew--get (session key)
  "Return KEY of the crew's state for SESSION."
  (plist-get (gethash (arc-session-id session) arc-crew--members) key))

(defun arc-crew-session-member (session)
  "Return the crew member name (MEMBER@PROJECT) of SESSION, or nil.
Nil for a session that is not a crew member's."
  (arc-crew--get session :member))

(defun arc-crew--put (session key value)
  "Set KEY of the crew's state for SESSION to VALUE."
  (let ((id (arc-session-id session)))
    (puthash id (plist-put (gethash id arc-crew--members) key value) arc-crew--members)))

(defun arc-crew--live-p (session)
  "Non-nil while SESSION has not ended or failed."
  (not (memq (arc-session-status session) '(done failed))))

(defun arc-crew--busy-p (session)
  "Non-nil while SESSION runs a turn, waiting at a permission prompt included."
  (memq (arc-session-status session) '(working needs-you)))

(defun arc-crew--member-sessions (&optional root)
  "Every running member session, of ROOT's crew when ROOT is non-nil.
The most recently started comes first."
  (let ((root (and root (arc-crew--normal-root root)))
        sessions)
    (maphash (lambda (id state)
               (let ((session (arc-session-get id)))
                 (when (and session (arc-crew--live-p session)
                            (or (null root) (equal (plist-get state :root) root)))
                   (push session sessions))))
             arc-crew--members)
    sessions))

(defun arc-crew-member-session (member &optional root)
  "Return the running session of crew MEMBER, of the project at ROOT if given.
Nil when MEMBER has none.  Two projects in folders with the same name
have members with the same name; ROOT tells them apart."
  (seq-find (lambda (session) (equal (arc-crew--get session :member) member))
            (arc-crew--member-sessions root)))

(defun arc-crew--take-dead-pending (member root)
  "Forget MEMBER of ROOT's sessions that failed, and return what they held."
  (let ((root (arc-crew--normal-root root)) dead held)
    (maphash (lambda (id state)
               (let ((session (arc-session-get id)))
                 (when (and (equal (plist-get state :member) member)
                            (equal (plist-get state :root) root)
                            (not (and session (arc-crew--live-p session))))
                   (push id dead)
                   (setq held (append held (plist-get state :pending))))))
             arc-crew--members)
    (dolist (id dead) (remhash id arc-crew--members))
    held))

(defun arc-crew-member-name (role root)
  "Return the member name for ROLE in the project at ROOT."
  (format "%s@%s" role (arc-crew-project-name root)))

(defun arc-crew--normal-root (root)
  "Return ROOT as an absolute directory name."
  (file-name-as-directory (expand-file-name root)))

(defun arc-crew-members (root)
  "Return every name that may own items in ROOT's crew.
A profiled crew's members come from every profile with that root -- a
small profile is often a subset of a full one -- and any other crew's
from `arc-crew-roles'."
  (cons "human"
        (if-let* ((profiles (arc-crew--profiles-for-root root)))
            (delete-dups
             (mapcar (lambda (spec) (arc-crew-member-name (arc-crew--spec-name spec) root))
                     (mapcan (lambda (profile) (copy-sequence (plist-get (cdr profile) :members)))
                             profiles)))
          (mapcar (lambda (role) (arc-crew-member-name (car role) root))
                  arc-crew-roles))))

(defun arc-crew-member-status (member root)
  "Return MEMBER's status in ROOT's crew.
One of `working', `needs-you' (at a permission prompt), `idle', `stuck'
\(see `arc-crew--member-stuck') or `not-running'.  A session still
starting is `idle': nudges wait for it either way."
  (let ((session (arc-crew-member-session member root)))
    (cond ((not session) 'not-running)
          ((arc-crew--member-stuck session) 'stuck)
          (t (pcase (arc-session-status session)
               ('working 'working)
               ('needs-you 'needs-you)
               (_ 'idle))))))

(defun arc-crew--server-socket ()
  "Return the Emacs server socket, starting the server when needed."
  (when server-use-tcp
    (user-error "Crew sessions need a local-socket Emacs server; `server-use-tcp' is set"))
  (unless (server-running-p) (server-start))
  (expand-file-name server-name server-socket-dir))

(defun arc-crew--mcp-server (member root socket)
  "Return the crew MCP server entry for MEMBER of ROOT, reaching SOCKET.
It runs this checkout's `bin/arc', so the tool server always matches
the Lisp that answers it."
  (list :name "crew"
        :command (expand-file-name "bin/arc" arc-crew--package-dir)
        :args '("crew-mcp")
        :env `(("CREW_AGENT" . ,member)
               ("CREW_PROJECT" . ,(arc-crew--normal-root root))
               ("CREW_EMACS_SOCKET" . ,(or socket "")))))

(defun arc-crew--role (role)
  "Return ROLE's plist from `arc-crew-roles', or nil."
  (cdr (assoc role arc-crew-roles)))

(defun arc-crew--text (text)
  "Return TEXT, or the contents of the file it names when it is one."
  (let ((file (and (file-name-absolute-p text) (expand-file-name text))))
    (if (and file (file-readable-p file))
        (with-temp-buffer (insert-file-contents file) (string-trim (buffer-string)))
      text)))

(defun arc-crew--brief (role &optional override)
  "Return the brief text for ROLE, or OVERRIDE when non-nil.
Either may be an absolute file name or the text itself; no brief at
all is the empty string."
  (arc-crew--text (or override (plist-get (arc-crew--role role) :brief) "")))

(defun arc-crew--intro (role member root &optional brief)
  "Return the first prompt for MEMBER, who has ROLE in ROOT's crew.
BRIEF overrides ROLE's brief."
  (let ((owned (seq-filter (lambda (item) (member (plist-get item :state) '("PENDING" "ACTIVE" "PARKED")))
                           (arc-crew-queue-list root member))))
    (concat (format "You are %s, the %s in this project's crew.  Your crew identity is %s; the crew_* tools act as you.\n\n"
                    member role member)
            (arc-crew--brief role brief)
            (if arc-crew-protocol
                (concat "\n\n" (arc-crew--text arc-crew-protocol))
              "")
            (if owned
                (format "\n\nYou already own: %s.  Start with crew_mine."
                        (mapconcat (lambda (item)
                                     (let ((cp (plist-get item :checkpoint)))
                                       (if cp (format "%s (checkpoint: %s)" (plist-get item :id) cp)
                                         (plist-get item :id))))
                                   owned "; "))
              ""))))

(defun arc-crew--introduce (session)
  "Send SESSION's member its intro, now that its agent has started.
Not when the session is created: the intro lists the items the member
owns, and an item created while the agent starts must be on it.  It
goes ahead of any prompt queued while the agent started, unlike the
crew's other nudges: the member needs its brief before anything else."
  (let ((spec (arc-crew--get session :spec)))
    (arc-session-send session (arc-crew--intro (plist-get spec :role)
                                               (arc-crew--get session :member)
                                               (arc-crew--get session :root)
                                               (plist-get spec :brief)))))

;;; Delivering nudges

(defun arc-crew--steer (session texts)
  "Steer TEXTS, SESSION's held nudges and the new one, into its running turn.
`arc-session-steer' uses the agent's own steer when it has one.  When
it does not, it cancels the turn and sends the text first, so it still
arrives before the agent acts again."
  (arc-crew--put session :pending nil)
  (arc-crew--put session :urgent nil)
  (arc-session-steer session (arc-crew--combine texts)))

(defun arc-crew--deliver (session text &optional urgent)
  "Send TEXT to SESSION without disturbing it.
Held while the session is starting or busy.  URGENT non-nil steers TEXT,
with whatever SESSION holds, into the turn already running (see
`arc-crew--steer').  Used for \"stop work on this\": on 2026-10-07 a
rule change reached two members only after they had built what it
forbade.  A member at a permission prompt holds TEXT instead, because
steering it there would deny the permission; it is steered in once the
prompt is answered (see `arc-crew--steer-held')."
  (if (and urgent (eq (arc-session-status session) 'working))
      (arc-crew--steer session (append (arc-crew--get session :pending) (list text)))
    (arc-crew--send session text urgent)))

(defun arc-crew--send (session text &optional urgent)
  "Send TEXT to SESSION if it is idle, else hold it until its turn ends.
URGENT marks TEXT held at a permission prompt as one to steer in.  Held
nudges go as one prompt (see `arc-crew--flush').  Without that, each
nudge would wait in the session's queue; the queue now goes out as one
prompt at turn end, but a queue the person held stays until resumed or
removed, and nudges queued behind it would wait too."
  (if (eq (arc-session-status session) 'idle)
      (arc-session-send session text)
    (arc-crew--put session :pending (append (arc-crew--get session :pending) (list text)))
    ;; Only a permission prompt holds an urgent TEXT back.  One that came
    ;; while the agent started is an ordinary nudge after the intro: the
    ;; intro's own send must not steer it into a turn not yet prompted.
    (when (and urgent (eq (arc-session-status session) 'needs-you))
      (arc-crew--put session :urgent t))))

(defun arc-crew--combine (texts)
  "Return TEXTS, a list of nudges, as one prompt."
  (if (cdr texts)
      (format "%d crew messages arrived while you worked:\n\n%s"
              (length texts) (mapconcat #'identity texts "\n\n---\n\n"))
    (car texts)))

(defun arc-crew--flush (session)
  "Deliver the nudges SESSION was holding, as one prompt.
Not while SESSION's own queue holds a prompt: the session sends all its
queued prompts together when the turn ends, and the crew's nudges must
not go ahead of them.  A queue the person held stays until resumed or
removed, so crew nudges wait behind it too.  The next turn end flushes
them.  An urgent batch, held at a permission
prompt, is the exception: it goes now, ahead of the queue, so it arrives
before the agent acts again."
  (when-let* ((texts (arc-crew--get session :pending))
              ((or (arc-crew--get session :urgent)
                   (null (arc-session-queue session)))))
    (let ((urgent (arc-crew--get session :urgent)))
      (arc-crew--put session :pending nil)
      (arc-crew--put session :urgent nil)
      (arc-crew--deliver session (arc-crew--combine texts) urgent))))

(defun arc-crew--steer-held (session)
  "Steer SESSION's held nudges into its turn when one of them is urgent.
For a member that was at a permission prompt when an urgent one came,
and is `working' again now the prompt is answered."
  (when-let* (((arc-crew--get session :urgent))
              (texts (arc-crew--get session :pending))
              ((eq (arc-session-status session) 'working)))
    (arc-crew--steer session texts)))

(defun arc-crew--turn-ended (session)
  "Refresh SESSION if due now its turn has ended, else deliver its held nudges.
A refresh carries the held nudges into the new session, so new work
starts in a fresh context rather than at the end of the old one."
  (arc-crew--count-turn session)
  (unless (arc-crew--maybe-refresh session)
    (arc-crew--flush session)))

;;; Heard from, and acted on

(defun arc-crew--count-turn (session)
  "Count a finished turn of SESSION, and against each item it was told about."
  (arc-crew--put session :turns (1+ (or (arc-crew--get session :turns) 0)))
  (dolist (entry (arc-crew--get session :expected))
    (when (cdr entry) (setcdr entry (1+ (cdr entry))))))

(defun arc-crew--input-submitted (session)
  "Start counting turns for each item SESSION was told about but had not seen."
  (dolist (entry (arc-crew--get session :expected))
    (unless (cdr entry) (setcdr entry 0))))

(defun arc-crew--expect (member root id)
  "Expect MEMBER of ROOT's crew to act on item ID it is about to be told about."
  (when-let* ((session (arc-crew-member-session member root)))
    (arc-crew--put session :expected
                   (cons (cons id nil) (assoc-delete-all id (arc-crew--get session :expected))))))

(defun arc-crew--heard (actor root id)
  "Note a request from ACTOR of ROOT's crew, naming item ID or nil.
Any request shows ACTOR's crew tools work; one naming an item it was
told about shows it acted on it."
  (when-let* ((session (arc-crew-member-session actor root)))
    (let ((first (not (arc-crew--get session :heard))))
      (arc-crew--put session :heard t)
      (when id
        (arc-crew--put session :expected (assoc-delete-all id (arc-crew--get session :expected))))
      (when first
        (arc-crew--session-changed (arc-crew--get session :root))))))

(defun arc-crew--unacted (session)
  "The (ID . TURNS) SESSION's member was told about and has left alone, or nil.
Only past `arc-crew-ack-turns', and only while the member has no
other item ACTIVE: one working an item through several turns may leave
the next untouched.  Forgets items that closed or changed owner."
  (let ((late (lambda (entry) (and (cdr entry) (>= (cdr entry) arc-crew-ack-turns)))))
    (when (and arc-crew-ack-turns
               (seq-find late (arc-crew--get session :expected)))
      (let* ((owned (seq-filter (lambda (item) (member (plist-get item :state)
                                                       arc-crew--open-states))
                                (arc-crew-queue-list (arc-crew--get session :root)
                                                     (arc-crew--get session :member))))
             (owned-ids (mapcar (lambda (item) (plist-get item :id)) owned))
             (expected (seq-filter (lambda (entry) (member (car entry) owned-ids))
                                   (arc-crew--get session :expected))))
        (arc-crew--put session :expected expected)
        (unless (seq-find (lambda (item)
                            (and (equal (plist-get item :state) "ACTIVE")
                                 (not (assoc (plist-get item :id) expected))))
                          owned)
          (seq-find late expected))))))

(defun arc-crew--working-item (root member)
  "MEMBER's ACTIVE item in ROOT's queue that was touched last, or nil."
  (car (seq-sort-by (lambda (item)
                      (float-time (or (arc-crew--item-last-time item) 0)))
                    #'>
                    (seq-filter (lambda (item) (equal (plist-get item :state) "ACTIVE"))
                                (arc-crew-queue-list root member)))))

(defun arc-crew--permission-answered (session entry)
  "Log SESSION's permission ENTRY, which has just been answered.
See `arc-crew-log-permissions'."
  (when arc-crew-log-permissions
    (when-let* ((member (arc-crew--get session :member))
                (root (arc-crew--get session :root))
                (item (arc-crew--working-item root member)))
      (arc-crew-queue-record-permission
       root (plist-get item :id) member
       (plist-get entry :title) (format "%s" (plist-get entry :answer))))))

(defun arc-crew--held (session)
  "How many messages SESSION's member has waiting: the crew's and the session's."
  (+ (length (arc-crew--get session :pending))
     (length (arc-session-queue session))))

;;; Stuck members

(defcustom arc-crew-stall-minutes 10
  "Minutes a member may read busy with no activity before it counts as stuck.
A turn whose end never arrives leaves it busy forever, and every nudge
sent to it waits behind that turn.  Seen 2026-09-30: a gate held two of
the human's decisions for an hour behind a turn that had ended."
  :type 'number
  :group 'arc-crew)

(defconst arc-crew--limit-re
  (concat "hit your [a-z ]*limit[^\n]*?resets[^0-9\n]*"
          "\\([0-9]\\{1,2\\}\\)\\(?::\\([0-9]\\{2\\}\\)\\)? ?\\([ap]m\\)"
          ;; and the time zone, which is not output that came after it.
          "\\(?: ([^)\n]*)\\)?")
  "Matches the agent's usage-limit error, capturing its reset time of day.")

(defun arc-crew--limit-reset (tail &optional now)
  "The reset time in TAIL's last usage-limit error, or nil when TAIL has none.
TAIL is the end of a member's output.  Only the LAST error counts, and
only when nothing but the prompt follows it: a session that has run
since is not limited.  The time is today's at NOW (default: the current
time), so a reset earlier today is in the past."
  (let ((start nil) (pos 0))
    (while (string-match arc-crew--limit-re tail pos)
      (setq start (match-beginning 0) pos (match-end 0)))
    (when (and start
               (string-match arc-crew--limit-re tail start)
               ;; After the error: its "Details" fold, box lines and the prompt.
               (not (string-match-p "[[:alnum:]]\\{4,\\}"
                                    (replace-regexp-in-string
                                     "Details\\|Claude>" "" (substring tail (match-end 0))))))
      (let* ((hour (string-to-number (match-string 1 tail)))
             (minute (if (match-string 2 tail) (string-to-number (match-string 2 tail)) 0))
             (pm (equal (match-string 3 tail) "pm"))
             (hour24 (+ (mod hour 12) (if pm 12 0)))
             (d (decode-time (or now (current-time)))))
        (encode-time (list 0 minute hour24 (nth 3 d) (nth 4 d) (nth 5 d)
                           nil -1 (nth 8 d)))))))

(defvar arc-crew--limit-nudged nil
  "Alist of (SESSION-ID . TIME): when a limited member was last told to resume.")

(defun arc-crew--limited (session)
  "Non-nil when SESSION stopped at a usage limit that has since reset.
The error is the agent's last answer, or the notice of its failed
prompt, and counts only while nobody has said anything since."
  (when-let* ((entry (seq-find (lambda (e) (memq (plist-get e :type) '(user agent notice)))
                               (reverse (arc-session-entries session))))
              ((memq (plist-get entry :type) '(agent notice)))
              (reset (arc-crew--limit-reset (or (plist-get entry :text) ""))))
    (and (time-less-p reset nil) reset)))

(defun arc-crew--member-stuck (session)
  "Why the member SESSION is stuck, or nil when it is not.
Two ways that recovery handles: busy with no activity for
`arc-crew-stall-minutes'; or idle after a usage-limit error whose reset
time has passed -- the turn was cut off and nothing restarts it, as on
2026-10-01, when the whole crew sat idle for 40 minutes after the reset.
Two more need no recovery, only the human: a turn ended and its crew MCP
program was never heard from, so it has no crew tools; or it left an item
it was told about untouched (see `arc-crew--unacted').
Never signals."
  (condition-case nil
      (let* ((busy (arc-crew--busy-p session))
             (last (arc-crew--get session :last-activity))
             (quiet (and last (/ (float-time (time-subtract nil last)) 60.0)))
             (held (arc-crew--held session))
             (waiting (if (> held 0)
                          (format " (%d message%s waiting)" held (if (= held 1) "" "s"))
                        "")))
        (cond
         ((and (not busy) (arc-crew--limited session))
          "stopped at a usage limit that has since reset; tell it to resume")
         ((and busy quiet (>= quiet arc-crew-stall-minutes))
          (format "busy with no activity for %d min%s; cancel its turn with C-c C-c in its session"
                  (round quiet) waiting))
         ((and (not busy) (not (arc-crew--get session :heard))
               (> (or (arc-crew--get session :turns) 0) 0))
          "its crew tools never answered: no crew_* call or tool list from its MCP program \
since it started; check its MCP servers, then restart it")
         ((and (not busy) (zerop held))
          (when-let* ((late (arc-crew--unacted session)))
            (format "has not touched item %s in %d turn%s since it was told about it"
                    (car late) (cdr late) (if (= (cdr late) 1) "" "s"))))))
    (error nil)))

(defvar arc-crew--watch-timer nil
  "The timer `arc-crew-watch-mode' runs.")

(defvar arc-crew--warned nil
  "Ids of member sessions already warned about for their current stuck episode.")

(defcustom arc-crew-auto-recover nil
  "When non-nil, `arc-crew-watch-mode' recovers a stuck member itself.
Only a member with messages waiting: one that reads busy and silent past
`arc-crew-stall-minutes' has its turn cancelled.  A member waiting at a
permission prompt is never touched, because a cancel denies the prompt.
It can still cancel a member genuinely silent in a long step, which is
why it needs messages waiting and why it is off by default."
  :type 'boolean
  :group 'arc-crew)

(defconst arc-crew--interrupted-text
  (concat "Your last turn was interrupted by the crew's stall recovery, so its last "
          "action may not have finished. Check git status and your checkpoint before "
          "you carry on, and re-run anything that was cut off.")
  "Sent to a member that recovery interrupted.
Without it, a member can take an interrupted commit or test run as done.")

(defun arc-crew--recover (session)
  "Unstick the member SESSION; return what was done, or nil."
  (let* ((held (arc-crew--held session))
         (id (arc-session-id session))
         (nudged (alist-get id arc-crew--limit-nudged nil nil #'equal)))
    (cond
     ;; Cut off by a usage limit: nothing to resume, so say so.  At most
     ;; every 30 minutes, because a limit that is still on (a weekly one
     ;; read as today's time) answers the nudge with the same error.
     ((and (not (arc-crew--busy-p session)) (arc-crew--limited session))
      (unless (and nudged (< (float-time (time-subtract nil nudged)) 1800))
        (setf (alist-get id arc-crew--limit-nudged nil nil #'equal) (current-time))
        (arc-crew--deliver
         session (concat "The usage limit that stopped your last turn has reset. Resume: "
                         "check your open items and carry on from where you stopped, "
                         "re-running anything that was cut off."))
        "told it to resume"))
     ((zerop held) nil)
     ((eq (arc-session-status session) 'needs-you) nil)
     ((eq (arc-session-status session) 'working)
      ;; `arc-session-cancel' drops the session's own queue, so it moves
      ;; to the crew's first and nothing waiting is lost.
      (arc-crew--put session :pending (append (arc-session-queue session)
                                              (arc-crew--get session :pending)))
      (arc-session-cancel session)
      ;; Held with the rest, so it arrives with them when the turn ends.
      (arc-crew--deliver session arc-crew--interrupted-text)
      "cancelled its turn; what it holds goes when the turn ends")
     (t
      (arc-crew--flush session)
      (format "delivered %d held message%s" held (if (= held 1) "" "s"))))))

(defun arc-crew--say (text)
  "Tell the human TEXT where they will see it: a warning and the echo area."
  (display-warning 'arc-crew text :warning)
  (message "%s" text))

(defun arc-crew--deliver-stranded (session)
  "Deliver what SESSION holds if it is idle.
The backstop for a turn end the crew missed.  A queue the session holds
after a turn that stopped short (`arc-session-queue-held-p') is sent
first, as the crew once recovered with agent-shell's prompt-queue
resume: no person is there to resume it.  Then held nudges go, once
nothing is running."
  (when (arc-session-queue-held-p session)
    (arc-session-send-queue session))
  (when (and (arc-crew--get session :pending)
             (eq (arc-session-status session) 'idle))
    (arc-crew--flush session)))

(defun arc-crew--watch ()
  "Warn once about each member that has become stuck, recovering it if allowed.
First delivers nudges held by an idle member whose turn end was missed."
  (let ((sessions (arc-crew--member-sessions)))
    (dolist (session sessions)
      (condition-case nil (arc-crew--deliver-stranded session) (error nil))
      (let ((why (arc-crew--member-stuck session))
            (id (arc-session-id session))
            (name (arc-crew--get session :member)))
        (cond
         (why
          (let ((done (and arc-crew-auto-recover
                           (condition-case err (arc-crew--recover session)
                             (error (format "recovery failed: %s" (error-message-string err)))))))
            (cond
             (done (arc-crew--say (format "%s was stuck (%s); %s" name why done)))
             ((not (member id arc-crew--warned))
              (push id arc-crew--warned)
              (arc-crew--say (format "%s looks stuck: %s" name why))))))
         (t
          (setq arc-crew--warned (delete id arc-crew--warned))))))
    (setq arc-crew--warned
          (seq-filter (lambda (id) (seq-find (lambda (s) (equal (arc-session-id s) id)) sessions))
                      arc-crew--warned)))
  (arc-crew--archive-daily))

;;;###autoload
(define-minor-mode arc-crew-watch-mode
  "Check every crew member each minute, and warn once when one is stuck.
Also archives each running crew's long-closed items once a day; see
`arc-crew-archive-days'."
  :global t
  :group 'arc-crew
  (when arc-crew--watch-timer
    (cancel-timer arc-crew--watch-timer)
    (setq arc-crew--watch-timer nil))
  (when arc-crew-watch-mode
    (setq arc-crew--watch-timer
          (run-with-timer 60 60 #'arc-crew--watch))))

(defun arc-crew--notify (member root text &optional urgent)
  "Tell crew MEMBER of the project at ROOT TEXT if its session is running.
URGENT is as for `arc-crew--deliver'."
  (when-let* ((session (arc-crew-member-session member root)))
    (arc-crew--deliver session text urgent)))

;;; Session events

(defun arc-crew--session-changed (root)
  "Run `arc-crew-session-changed-hook' with ROOT.  Never signals."
  (condition-case nil
      (run-hook-with-args 'arc-crew-session-changed-hook root)
    (error nil)))

(defun arc-crew--on-event (session event entry)
  "Hook function: follow member SESSION through EVENT with ENTRY.
The first `idle' ends startup and sends the intro; each later one ends a
turn.  An urgent nudge held at a permission prompt is steered in once
the turn runs again.  Every entry added or changed is activity, a user
entry is input submitted, and an answered permission is logged."
  (when (gethash (arc-session-id session) arc-crew--members)
    (let ((root (arc-crew--get session :root)))
      (condition-case err
          (pcase event
            ((or 'entry-added 'entry-updated)
             (arc-crew--put session :last-activity (current-time))
             (pcase (plist-get entry :type)
               ('user (when (eq event 'entry-added) (arc-crew--input-submitted session)))
               ('permission (when (and (eq event 'entry-updated) (plist-get entry :answer))
                              (arc-crew--permission-answered session entry)))))
            ('status-changed
             (pcase (arc-session-status session)
               ('idle (if (arc-session-last-entry session 'user)
                          (arc-crew--turn-ended session)
                        (arc-crew--introduce session)))
               ('working (arc-crew--steer-held session)))
             (arc-crew--session-changed root))
            ('ended
             (remhash (arc-session-id session) arc-crew--members)
             (arc-crew--session-changed root)))
        (error (message "arc-crew: %s: %s" (arc-session-title session)
                        (error-message-string err)))))))

(add-hook 'arc-session-events-functions #'arc-crew--on-event)

(defun arc-crew--running-roots ()
  "Return the roots of every crew with a running member, most recent first."
  (delete-dups (mapcar (lambda (session) (arc-crew--get session :root))
                       (arc-crew--member-sessions))))

(defun arc-crew--read-root (prompt)
  "Return a crew root, asking with PROMPT only when it is not obvious.
Inside a member's session buffer, its crew; with one crew running, that
one; with several, a choice among them; with none, a directory."
  (let ((here (seq-find (lambda (session) (eq (arc-chat-buffer session) (current-buffer)))
                        (arc-crew--member-sessions)))
        (roots (arc-crew--running-roots)))
    (cond (here (arc-crew--get here :root))
          ((null roots) (read-directory-name prompt (arc-crew--default-root)))
          ((null (cdr roots)) (car roots))
          (t (completing-read prompt roots nil t nil nil (car roots))))))

(defun arc-crew--default-root ()
  "Return the current project root, or `default-directory'."
  (if-let* ((project (project-current))) (project-root project) default-directory))

(cl-defun arc-crew--start-member (root role &key name directory brief socket fresh)
  "Start crew member NAME (default ROLE) of ROOT's crew and return its session.
The session runs in DIRECTORY (default ROOT) but acts on ROOT's queue.
BRIEF overrides ROLE's brief.  SOCKET is the Emacs server to reach.
FRESH non-nil gives the member a new session after each item it closes;
see `arc-crew--maybe-refresh'.  Nudges a failed session of the member
was holding go to the new one.  Returns nil when the member is already
running."
  (let* ((root (arc-crew--normal-root root))
         (member (arc-crew-member-name (or name role) root)))
    (if (arc-crew-member-session member root)
        (progn (message "%s is already running" member) nil)
      (let* ((held (arc-crew--take-dead-pending member root))
             (plist (arc-crew--role role))
             (session (arc-session-create
                       (arc-session-make-backend
                        (or (plist-get plist :backend) arc-session-default-backend))
                       (arc-crew--normal-root (or directory root))
                       member)))
        (puthash (arc-session-id session)
                 (list :member member :root root
                       :spec (list :role role :name name :directory directory
                                   :brief brief :socket socket :fresh fresh)
                       :pending held :urgent nil :refresh nil :heard nil :turns 0
                       :expected nil :cost-baseline 0 :last-activity (current-time))
                 arc-crew--members)
        (setf (arc-session-mcp-servers session)
              (append arc-session-mcp-servers (list (arc-crew--mcp-server member root socket))))
        (setf (arc-session-model session) (plist-get plist :model))
        (arc-backend-start (arc-session-backend session) session)
        session))))

;;; A fresh context per item

(defun arc-crew--brief-fingerprint (spec)
  "A short fingerprint of the brief and protocol a member with SPEC is given.
It changes when either text changes, so a report can tell versions apart."
  (when spec
    (substring (sha1 (concat (arc-crew--brief (plist-get spec :role) (plist-get spec :brief))
                             "\n" (if arc-crew-protocol
                                      (arc-crew--text arc-crew-protocol)
                                    "")))
               0 8)))

(defun arc-crew--item-closed (member root id)
  "MEMBER of ROOT's crew closed or handed off item ID.
Records on ID what the member's session spent since its last close (see
`arc-crew-queue-record-usage') and which brief and model did the
work (see `arc-crew-queue-record-run'), then marks the member due
a fresh context (see `arc-crew--fresh-due')."
  (when-let* ((session (arc-crew-member-session member root)))
    ;; The agent's usage: `used' is the context in tokens, 0 when the
    ;; agent sent none, and `cost' the session's cost so far.
    (let* ((usage (arc-session-usage-summary session))
           (used (plist-get usage :used))
           (cost (or (plist-get usage :cost) 0))
           (spent (max 0 (- cost (or (arc-crew--get session :cost-baseline) 0)))))
      (arc-crew--put session :cost-baseline cost)
      (when (> spent 0)
        (condition-case err
            (arc-crew-queue-record-usage root id spent (and (> used 0) used))
          (error (message "arc-crew: usage for %s not recorded: %s"
                          id (error-message-string err)))))
      (condition-case err
          (arc-crew-queue-record-run
           root id (arc-crew--brief-fingerprint (arc-crew--get session :spec))
           (arc-session-model session))
        (error (message "arc-crew: brief and model for %s not recorded: %s"
                        id (error-message-string err))))))
  (arc-crew--fresh-due member root))

(defun arc-crew--fresh-due (member root)
  "Note that MEMBER of ROOT's crew closed an item.
A member started with :fresh-per-item gets a new session once its turn
ends.  Every call re-reads the whole session, so a member that has done
twenty items carries all twenty into the twenty-first: on 2026-10-07 the
pearl crew re-read 1.47 billion tokens, at 258k to 814k per call."
  (when-let* ((session (arc-crew-member-session member root))
              ((plist-get (arc-crew--get session :spec) :fresh)))
    (arc-crew--put session :refresh t)))

(defun arc-crew--refresh-blocker (session)
  "Why SESSION cannot be given a fresh session now, or nil when it can.
Never while it works, waits at a permission prompt, holds a human's draft
in its session buffer or has prompts queued, which a new session would
lose."
  (pcase (arc-session-status session)
    ('needs-you "at a permission prompt")
    ((or 'starting 'working) "busy")
    (_ (cond ((arc-chat-draft-p session) "a draft in its input")
             ((arc-session-queue session) "queued messages")))))

(defun arc-crew--maybe-refresh (session)
  "Give SESSION's member a new session if it is due one and nothing blocks it.
The new session gets the brief and, through `arc-crew--intro', the
items the member still owns with their checkpoints: Pi's reset to a
handoff note.  Nudges SESSION was holding move to the new session.  When
something blocks it, it stays due and the next turn end tries again.
Returns the new session, or nil."
  (when (and (arc-crew--get session :refresh)
             (arc-crew--live-p session)
             (not (arc-crew--refresh-blocker session)))
    (let ((spec (arc-crew--get session :spec))
          (root (arc-crew--get session :root))
          (held (arc-crew--get session :pending)))
      (arc-session-end session)
      (when-let* ((new (arc-crew--start-member
                        root (plist-get spec :role)
                        :name (plist-get spec :name) :directory (plist-get spec :directory)
                        :brief (plist-get spec :brief) :socket (plist-get spec :socket)
                        :fresh t)))
        (arc-crew--put new :pending held)
        new))))

;;;###autoload
(defun arc-crew-start (root roles)
  "Start crew ROLES as ARC sessions in the directory ROOT; return the sessions.
Interactively, read ROOT and a comma-separated list of ROLES."
  (interactive
   (list (read-directory-name "Crew for directory: " (arc-crew--default-root))
         (completing-read-multiple "Roles: " (mapcar #'car arc-crew-roles)
                                   nil t nil nil "owner,check")))
  (let ((root (arc-crew--normal-root root)))
    (dolist (role roles)
      (unless (arc-crew--role role) (user-error "Unknown crew role: %s" role)))
    (let ((socket (arc-crew--server-socket)))
      (delq nil (mapcar (lambda (role) (arc-crew--start-member root role :socket socket))
                        roles)))))

;;;###autoload
(defun arc-crew-archive (root)
  "Move the crew at ROOT's long-closed items into its archive file.
See `arc-crew-queue-archive'.  The board still shows them."
  (interactive (list (arc-crew--read-root "Archive crew: ")))
  (let ((n (arc-crew-queue-archive root)))
    (when (called-interactively-p 'interactive)
      (message "Archived %d item%s" n (if (= n 1) "" "s")))
    n))

(defvar arc-crew--last-archive nil
  "When `arc-crew-watch-mode' last archived, or nil.")

(defun arc-crew--archive-daily ()
  "Archive every running crew once a day.  Never signals."
  (when (and arc-crew-archive-days
             (or (not arc-crew--last-archive)
                 (> (float-time (time-subtract nil arc-crew--last-archive)) 86400)))
    (setq arc-crew--last-archive (current-time))
    (dolist (root (arc-crew--running-roots))
      (condition-case err (arc-crew-queue-archive root)
        (error (message "arc-crew: archiving %s failed: %s" root (error-message-string err)))))))

;;; Stopping a crew

(defun arc-crew--stop-blockers (root)
  "Why stopping ROOT's crew now would lose work, as a list of strings.
A member mid-turn, at a permission prompt or holding queued messages loses
them; an item still ACTIVE loses the session that was doing it."
  (let (reasons)
    (dolist (session (arc-crew--member-sessions root))
      (let ((name (arc-crew--get session :member))
            (held (arc-crew--held session)))
        (pcase (arc-session-status session)
          ('needs-you (push (format "%s is at a permission prompt" name) reasons))
          ('working (push (format "%s is working" name) reasons)))
        (when (> held 0)
          (push (format "%s has %d queued message%s" name held (if (= held 1) "" "s")) reasons))))
    (dolist (item (arc-crew-queue-list root))
      (when (and (equal (plist-get item :state) "ACTIVE")
                 (not (equal (plist-get item :owner) "human")))
        (push (format "%s is ACTIVE for %s" (plist-get item :id) (plist-get item :owner)) reasons)))
    (nreverse reasons)))

;;;###autoload
(defun arc-crew-stop (root &optional force)
  "End every member session of the crew at ROOT; return how many ended.
Refuses while stopping would lose work -- a member working, at a prompt or
holding messages, or an item still ACTIVE -- and says which.  FORCE, the
prefix argument, stops anyway.  The queue is untouched: a restarted crew
picks up where its items say.  The ended sessions stay listed, and
searchable, like any past session."
  (interactive (list (arc-crew--read-root "Stop crew: ") current-prefix-arg))
  (let ((blockers (arc-crew--stop-blockers root))
        (sessions (arc-crew--member-sessions root)))
    (when (and blockers (not force))
      (user-error "Not stopping the crew: %s (C-u to stop anyway)" (string-join blockers "; ")))
    (mapc #'arc-session-end sessions)
    (arc-crew--session-changed (arc-crew--normal-root root))
    (when (called-interactively-p 'interactive)
      (message "Stopped %d crew member%s" (length sessions) (if (= (length sessions) 1) "" "s")))
    (length sessions)))

;;;###autoload
(defun arc-crew-restart-profile (name &optional force)
  "Stop the crew of profile NAME, then start it again.
For after a change members only see at startup: a brief, the MCP tool's
schema, or a member's directory.  Refuses as `arc-crew-stop' does,
unless FORCE (the prefix argument)."
  (interactive
   (list (completing-read "Restart crew profile: " (mapcar #'car arc-crew-profiles) nil t)
         current-prefix-arg))
  (let* ((profile (or (assoc name arc-crew-profiles)
                      (user-error "No crew profile named %s" name)))
         (root (or (plist-get (cdr profile) :root)
                   (user-error "Crew profile %s has no :root" name))))
    (arc-crew-stop root force)
    (arc-crew-start-profile name)))

;;;###autoload
(defun arc-crew-start-profile (name)
  "Start every member of crew profile NAME that is not already running.
See `arc-crew-profiles'.  The whole profile is checked first:
a missing directory, a missing or unreadable brief, or a member name
used twice starts nothing.  Returns the sessions started."
  (interactive
   (list (completing-read "Crew profile: " (mapcar #'car arc-crew-profiles) nil t)))
  (let* ((profile (or (assoc name arc-crew-profiles)
                      (user-error "No crew profile named %s" name)))
         (root (arc-crew--normal-root
                (or (plist-get (cdr profile) :root)
                    (user-error "Crew profile %s has no :root" name))))
         (specs (plist-get (cdr profile) :members)))
    (let ((seen nil))
      (dolist (spec specs)
        (let ((member (arc-crew--spec-name spec))
              (dir (plist-get spec :directory))
              (brief (or (plist-get spec :brief)
                         (plist-get (arc-crew--role (plist-get spec :role)) :brief))))
          (when (member member seen)
            (user-error "Crew profile %s names %s twice; give each a :name" name member))
          (push member seen)
          (when (and dir (not (file-directory-p dir)))
            (user-error "Crew member %s: no directory %s" member dir))
          (unless brief
            (user-error "Crew member %s: role %s has no brief" member (plist-get spec :role)))
          ;; A brief that looks like a file name but cannot be read would
          ;; otherwise be sent as the brief text itself.
          (when (and (file-name-absolute-p brief) (not (file-readable-p brief)))
            (user-error "Crew member %s: cannot read brief file %s" member brief)))))
    (let ((socket (arc-crew--server-socket)))
      (delq nil (mapcar (lambda (spec)
                          (arc-crew--start-member
                           root (plist-get spec :role)
                           :name (plist-get spec :name)
                           :directory (plist-get spec :directory)
                           :brief (plist-get spec :brief)
                           :socket socket
                           :fresh (if (plist-member spec :fresh-per-item)
                                      (plist-get spec :fresh-per-item)
                                    (plist-get (cdr profile) :fresh-per-item))))
                        specs)))))

(defun arc-crew--owner-candidates (root)
  "Return the members of ROOT's crew who can own an item, running ones first.
The first is the default, so pressing RET never picks a member with no
session."
  (let* ((members (remove "human" (arc-crew-members root)))
         (running (seq-filter (lambda (m) (arc-crew-member-session m root)) members)))
    (append running (seq-difference members running))))

(defconst arc-crew--type-own "Type my own decision…"
  "The choice that opens a free-text prompt in place of a listed option.
A completion UI such as vertico submits the highlighted candidate on RET,
so text that matches no option was never reachable without it.")

(defun arc-crew--last-list-start (question)
  "Return the start of the last \"(1)\" in QUESTION, or nil."
  (let ((pos 0) start)
    (while (string-match "(1)" question pos)
      (setq start (match-beginning 0) pos (match-end 0)))
    start))

(defun arc-crew--decide-prompt (root item question options)
  "The text above the decision prompt for ITEM of ROOT's crew.
A header naming the item, then QUESTION filled to the frame's width.
When OPTIONS were read from QUESTION, its list is cut: the options are
the candidates below, and shown twice they made the question one block."
  (with-temp-buffer
    (insert (string-trim (if options
                             (substring question 0 (arc-crew--last-list-start question))
                           question)))
    (let ((fill-column (- (frame-width) 2)))
      (fill-region (point-min) (point-max)))
    (format "[%s] %s (%s)\n\n%s\n" (arc-crew-project-name root)
            (plist-get item :title) (plist-get item :id) (buffer-string))))

(defun arc-crew--options (question)
  "Return the numbered options written inline in QUESTION.
Options look like \"(1) first; (2) second\".  Only the LAST list counts:
it starts at the last \"(1)\" and runs while the numbers go up by one.
A \"(1)\" earlier in the text -- \"Decision (1) is recorded, so ...\" --
is prose, and reading it as an option recorded the wrong answer once."
  (let ((start (arc-crew--last-list-start question)) (want 1) options)
    (when start
      (while (and (string-match
                   "(\\([0-9]+\\))[ \t]*\\(.+?\\)[ \t]*\\(?:;\\|\\. \\|(\\([0-9]+\\))\\|\\.?\\'\\)"
                   question start)
                  (= (string-to-number (match-string 1 question)) want))
        (push (format "%s — %s" (match-string 1 question) (match-string 2 question)) options)
        (setq want (1+ want)
              start (if (match-beginning 3) (1- (match-beginning 3)) (match-end 0)))))
    (nreverse options)))

;;;###autoload
(defun arc-crew-new (root owner title brief &optional evidence)
  "Create an item in ROOT's crew for OWNER with TITLE, BRIEF and EVIDENCE.
Returns the new item's id."
  (interactive
   ;; The crew's root, asked for only when it is not obvious: picking a
   ;; directory by hand invites a member's worktree, which is a queue
   ;; nobody reads.
   (let* ((root (file-name-as-directory
                 (expand-file-name (arc-crew--read-root "Crew: "))))
          (candidates (arc-crew--owner-candidates root))
          (owner (completing-read (format "For (default %s): " (car candidates))
                                  candidates nil t nil nil (car candidates)))
          (title (read-string "Title: "))
          (brief (read-string "Brief: "))
          (evidence (read-string "Evidence file (optional): ")))
     (list root owner title brief (unless (string-empty-p evidence) evidence))))
  (let ((id (arc-crew-queue-create root "human" :title title :brief brief
                                           :owner owner :evidence evidence)))
    (arc-crew--notify owner root (arc-crew--nudge-text root id))
    (message "Created %s for %s" id owner)
    id))

;;;###autoload
(defun arc-crew-decide ()
  "Answer a crew item that is parked on you.
Pick among every parked item in every project; see
`arc-crew-decide-item'."
  (interactive)
  (let* ((parked (or (arc-crew-parked) (user-error "Nothing is waiting on you")))
         (table (mapcar (lambda (pair)
                          (cons (format "[%s] %s (%s) — %s"
                                        (arc-crew-project-name (car pair))
                                        (plist-get (cdr pair) :title) (plist-get (cdr pair) :id)
                                        (truncate-string-to-width
                                         (or (plist-get (cdr pair) :question) "") 80 nil nil "…"))
                                pair))
                        parked))
         (choice (if (cdr table)
                     (cdr (assoc (completing-read "Decide: " table nil t) table))
                   (cdar table))))
    (arc-crew-decide-item (car choice) (plist-get (cdr choice) :id))))

(defun arc-crew-decide-item (root id)
  "Answer crew item ID of the project at ROOT, which is parked on you.
Opens the item's evidence alongside, offers its numbered options, and
tells the owner."
  (let* ((item (arc-crew-queue-get root id))
         (question (or (plist-get item :question) ""))
         (evidence (plist-get item :evidence)))
    (unless (equal (plist-get item :state) "PARKED")
      (user-error "%s is %s, not waiting on you" id (plist-get item :state)))
    (when evidence
      (let ((file (expand-file-name evidence root)))
        (when (file-readable-p file)
          (display-buffer (find-file-noselect file) '(nil (inhibit-same-window . t))))))
    (let* ((options (arc-crew--options question))
           (shown (arc-crew--decide-prompt root item question options))
           ;; A question runs to ten lines; at the default quarter of the
           ;; frame the minibuffer cut it off or crowded out the options.
           (max-mini-window-height 0.5)
           (picked (completing-read (concat shown "Decision: ")
                                    (if options
                                        (append options (list arc-crew--type-own))
                                      options)))
           (decision (string-trim
                      (if (equal picked arc-crew--type-own)
                          (read-string (concat shown "Your decision: "))
                        picked))))
      (when (string-empty-p decision) (user-error "No decision given; nothing recorded"))
      (let ((owner (arc-crew-queue-decide root id decision)))
        (arc-crew--expect owner root id)
        (arc-crew--notify
         owner root (arc-crew--decision-text root id decision))
        (message "Decided %s" id)))))

;;;###autoload
(defun arc-crew-open (root)
  "Open the crew queue file for the project at ROOT."
  (interactive (list (arc-crew--read-root "Crew: ")))
  (find-file (arc-crew-queue-file root)))

(defvar arc-crew--parked-count 0
  "How many crew items wait on the human, as last counted.")

(declare-function arc-crew-status-segment "arc-crew-list")

(defun arc-crew--mode-line-text ()
  "The health dot of every running crew, then how many items wait on you."
  (let ((dot (and (featurep 'arc-crew-list) (arc-crew-status-segment))))
    (concat (if dot (concat " " dot) "")
            (if (> arc-crew--parked-count 0)
                (format " crew:%d" arc-crew--parked-count)
              ""))))

(defconst arc-crew--mode-line
  '(:eval (arc-crew--mode-line-text))
  "The mode-line construct `arc-crew-mode-line-mode' adds.")

(defun arc-crew--refresh-count (&rest _)
  "Recount parked items and redraw mode lines."
  (setq arc-crew--parked-count (length (arc-crew-parked)))
  (force-mode-line-update t))

;;;###autoload
(define-minor-mode arc-crew-mode-line-mode
  "Show in the mode line each crew's health dot and how many items wait on you.
The dot needs `arc-crew-list' loaded; see `arc-crew-health'."
  :global t
  :group 'arc-crew
  (if arc-crew-mode-line-mode
      (progn
        (unless (listp global-mode-string)
          (setq global-mode-string (list global-mode-string)))
        (add-to-list 'global-mode-string arc-crew--mode-line t)
        (add-hook 'arc-crew-changed-hook #'arc-crew--refresh-count)
        (arc-crew--refresh-count))
    (setq global-mode-string (delete arc-crew--mode-line global-mode-string))
    (remove-hook 'arc-crew-changed-hook #'arc-crew--refresh-count)))

(setq arc-crew-rpc-members-function #'arc-crew-members
      arc-crew-rpc-notify-function #'arc-crew--notify
      arc-crew-rpc-closed-function #'arc-crew--item-closed
      arc-crew-rpc-heard-function #'arc-crew--heard
      arc-crew-rpc-expect-function #'arc-crew--expect)

(provide 'arc-crew)
;;; arc-crew.el ends here
