;;; arc-crew.el --- A crew of agent-shell sessions sharing a work queue -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Whitson

;; Author: Scott Whitson <scott@scottwhitson.com>
;; URL: https://github.com/scott-whitson/arc-crew
;; Version: 0.2.0
;; Package-Requires: ((emacs "29.1") (agent-shell "0.81.1"))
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

;; A small crew of agent-shell sessions -- a lead, a builder, a checker --
;; sharing a work queue.  Every item has one owner, hand-offs are recorded,
;; and anything that needs a human decision is parked, with its evidence,
;; for `arc-crew-decide'.  See docs/design.md.

;;; Code:

(require 'cl-lib)
(require 'map)
(require 'project)
(require 'seq)
(require 'subr-x)
(require 'server)
(require 'agent-shell)
(require 'arc-crew-queue)
(require 'arc-crew-rpc)

(declare-function agent-shell-anthropic-make-claude-code-config "agent-shell-anthropic")

(defconst arc-crew--package-dir
  (file-name-directory (or load-file-name buffer-file-name default-directory))
  "Where this package is installed.")

(defcustom arc-crew-roles
  (mapcar (lambda (role)
            (list role
                  :brief (expand-file-name (format "briefs/%s.md" role) arc-crew--package-dir)
                  :config-maker #'agent-shell-anthropic-make-claude-code-config))
          '("lead" "owner" "check"))
  "Crew roles.
Each element is (ROLE . PLIST).  PLIST has :brief, a file name or the
brief text itself, and :config-maker, a function returning an
agent-shell config (see `agent-shell-make-agent-config')."
  :type '(alist :key-type string :value-type plist)
  :group 'arc-crew)

(defcustom arc-crew-protocol
  (expand-file-name "briefs/protocol.md" arc-crew--package-dir)
  "How every member hands off, checkpoints and reaches the others.
A file name or the text itself, sent after each member's brief, so the
briefs need not repeat it; nil sends none.  Seven briefs once carried
their own copies, and the copies drifted apart."
  :type '(choice (const :tag "None" nil) file string)
  :group 'arc-crew)

(defcustom arc-crew-mcp-program
  (expand-file-name "bin/arc-crew-mcp" arc-crew--package-dir)
  "The crew MCP program each session starts."
  :type 'file
  :group 'arc-crew)

(defcustom arc-crew-python "python3"
  "Python interpreter that runs `arc-crew-mcp-program'."
  :type 'string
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

(defvar-local arc-crew--member nil
  "The crew member name of this agent-shell buffer, or nil.")
(put 'arc-crew--member 'permanent-local t)

(defvar-local arc-crew--pending nil
  "Nudges waiting until this session is ready and its input is empty.")
(put 'arc-crew--pending 'permanent-local t)

(defvar-local arc-crew--root nil
  "The project root of this crew member's session, or nil.")
(put 'arc-crew--root 'permanent-local t)

(defvar-local arc-crew--ready t
  "Nil while a crew session is still starting up.
Nudges wait until it is ready, so none is lost and none arrives before
the member's brief.")
(put 'arc-crew--ready 'permanent-local t)

(defvar-local arc-crew--spec nil
  "How this member was started, so it can be started again the same way.
A plist of :role, :name, :directory, :brief, :socket and :fresh.  Nil
for a session crew did not start.")
(put 'arc-crew--spec 'permanent-local t)

(defvar-local arc-crew--refresh nil
  "Non-nil once this member has closed an item and is due a fresh context.")
(put 'arc-crew--refresh 'permanent-local t)

(defvar-local arc-crew--heard t
  "Nil until this session's crew MCP program has been heard from.
Set nil when crew adopts a session, so a session from before this
variable existed counts as heard.  A member whose tools never load looks
just like one with nothing to do; see `arc-crew--member-stuck'.")
(put 'arc-crew--heard 'permanent-local t)

(defvar-local arc-crew--turns 0
  "How many turns this session has finished since crew adopted it.")
(put 'arc-crew--turns 'permanent-local t)

(defvar-local arc-crew--expected nil
  "Alist of (ID . TURNS): items this member was told about and has not named since.
TURNS is how many turns have ended since the nudge was submitted, nil
until it is: a nudge held behind a busy turn has not been seen yet.")
(put 'arc-crew--expected 'permanent-local t)

(defcustom arc-crew-ack-turns 2
  "Turns a member may end without touching an item it was told about.
Past that, while it is idle and has no other item ACTIVE, it counts as
stuck.  Delivering a nudge does not prove the member acted on it; a
crew_* call naming the item does.  Nil never checks."
  :type '(choice (const :tag "Never" nil) natnum)
  :group 'arc-crew)

(defcustom arc-crew-log-permissions t
  "When non-nil, each permission a member answers is logged on its item.
The line names the tool and the option picked, so an item's log shows
what its owner was allowed to do.  The member's ACTIVE item most recently
touched gets it; a member with none logs nothing."
  :type 'boolean
  :group 'arc-crew)

(defvar arc-crew-session-changed-hook nil
  "Hook run when a crew session's status may have changed.
Each function is called with the member's project root.  Runs when a
member submits input, finishes a turn, or asks for or gets permission.")

(defvar arc-crew--starting nil
  "Non-nil while `arc-crew-start' is creating a session.")

(defvar agent-shell-session-strategy)
(defvar agent-shell-buffer-name-format)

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

(defun arc-crew--server-socket ()
  "Return the Emacs server socket, starting the server when needed."
  (unless (server-running-p) (server-start))
  (when server-use-tcp
    (user-error "Crew sessions need a local-socket Emacs server; `server-use-tcp' is set"))
  (expand-file-name server-name server-socket-dir))

(defun arc-crew--mcp-server (member root socket)
  "Return the crew MCP server entry for MEMBER of ROOT, reaching SOCKET."
  `((name . "arc-crew")
    (command . ,arc-crew-python)
    (args . (,arc-crew-mcp-program))
    (env . (((name . "CREW_AGENT") (value . ,member))
            ((name . "CREW_PROJECT") (value . ,(file-name-as-directory (expand-file-name root))))
            ((name . "CREW_EMACS_SOCKET") (value . ,socket))))))

(defun arc-crew--role (role)
  "Return ROLE's plist from `arc-crew-roles', or nil."
  (cdr (assoc role arc-crew-roles)))

(defun arc-crew--session-config (role root socket &optional name)
  "Return the agent-shell config for ROLE in ROOT, reaching SOCKET.
NAME, when non-nil, is the member's name instead of ROLE."
  (let* ((maker (or (plist-get (arc-crew--role role) :config-maker)
                    #'agent-shell-anthropic-make-claude-code-config))
         (member (arc-crew-member-name (or name role) root))
         (config (progn
                   (unless (fboundp maker) (require 'agent-shell-anthropic nil t))
                   (copy-alist (funcall maker)))))
    (setf (alist-get :buffer-name config) member)
    (setf (alist-get :mcp-servers config)
          (append (or (alist-get :mcp-servers config) agent-shell-mcp-servers)
                  (list (arc-crew--mcp-server member root socket))))
    config))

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

(defun arc-crew--member-buffer (member &optional root)
  "Return the live buffer of crew MEMBER, of the project at ROOT if given.
Two projects in folders with the same name have members with the same
name; ROOT tells them apart."
  (let ((root (and root (arc-crew--normal-root root))))
    (seq-find (lambda (buffer)
                (and (equal (buffer-local-value 'arc-crew--member buffer) member)
                     (or (null root)
                         (equal (buffer-local-value 'arc-crew--root buffer) root))))
              (buffer-list))))

(defun arc-crew--input-empty-p (buffer)
  "Non-nil when BUFFER's shell input is empty.
Anything uncertain counts as not empty, so a draft is never submitted."
  (with-current-buffer buffer
    (condition-case nil
        (string-empty-p
         (string-trim (buffer-substring-no-properties
                       (process-mark (get-buffer-process buffer)) (point-max))))
      (error nil))))

(defun arc-crew--steerable-p (buffer)
  "Non-nil when TEXT can be steered into the turn BUFFER is running.
Only a ready, busy session whose agent supports steering, and never one
waiting on a permission answer: a declined steer interrupts the turn,
which would reject that permission with it."
  (with-current-buffer buffer
    (and arc-crew--ready
         (shell-maker-busy)
         (fboundp 'agent-shell-prompt-steer)
         (condition-case nil (agent-shell-steering-supported-p :shell-buffer buffer) (error nil))
         (not (eq (condition-case nil (agent-shell-status :shell-buffer buffer) (error nil))
                  'blocked)))))

(defun arc-crew--deliver (buffer text &optional urgent)
  "Send TEXT to the session in BUFFER without disturbing it.
Held back while the session is starting up.  URGENT non-nil steers TEXT
into the turn already running instead of queueing it behind that turn,
when `arc-crew--steerable-p' allows; otherwise it is delivered
as usual.  Used for \"stop work on this\": on 2026-10-07 a rule change
reached two members only after they had built what it forbade.  Steering
may interrupt the turn if the agent declines it, so it is kept for
messages where stopping is the point."
  (if (and urgent (arc-crew--steerable-p buffer)
           (condition-case nil
               (progn (with-current-buffer buffer (agent-shell-prompt-steer text)) t)
             (error nil)))
      nil
    (arc-crew--deliver-1 buffer text)))

(defun arc-crew--deliver-1 (buffer text)
  "Deliver TEXT to BUFFER as a normal nudge."
  (if (buffer-local-value 'arc-crew--ready buffer)
      (arc-crew--send buffer text)
    (with-current-buffer buffer
      (setq arc-crew--pending (append arc-crew--pending (list text))))))

(defun arc-crew--send (buffer text)
  "Send TEXT to the ready session in BUFFER without disturbing it.
A busy session holds TEXT until its turn ends, when everything it holds
goes as one prompt (see `arc-crew--flush').  agent-shell's own
busy queue would make each nudge a turn of its own: a gate that claims
every ready item at once spent the rest of a bundle's nudges on turns
that found nothing, each re-reading its whole context."
  (with-current-buffer buffer
    (if (and (not (shell-maker-busy)) (arc-crew--input-empty-p buffer))
        (agent-shell-insert :text text :submit t :no-focus t :shell-buffer buffer)
      (setq arc-crew--pending (append arc-crew--pending (list text))))))

(defun arc-crew--combine (texts)
  "Return TEXTS, a list of nudges, as one prompt."
  (if (cdr texts)
      (format "%d crew messages arrived while you worked:\n\n%s"
              (length texts) (mapconcat #'identity texts "\n\n---\n\n"))
    (car texts)))

(defun arc-crew--flush (buffer)
  "Deliver the nudges BUFFER was holding, as one prompt."
  (when (buffer-live-p buffer)
    (let ((texts (buffer-local-value 'arc-crew--pending buffer)))
      (when texts
        (with-current-buffer buffer (setq arc-crew--pending nil))
        (arc-crew--deliver buffer (arc-crew--combine texts))))))

(defun arc-crew--turn-ended (buffer)
  "Refresh BUFFER if due now its turn has ended, else deliver its held nudges.
A refresh carries the held nudges into the new session, so new work
starts in a fresh context rather than at the end of the old one."
  (when (buffer-live-p buffer)
    (arc-crew--count-turn buffer))
  (unless (arc-crew--maybe-refresh buffer)
    (arc-crew--flush buffer)))

;;; Heard from, and acted on

(defun arc-crew--count-turn (buffer)
  "Count a finished turn in BUFFER, and against each item it was told about."
  (with-current-buffer buffer
    (setq arc-crew--turns (1+ arc-crew--turns))
    (dolist (entry arc-crew--expected)
      (when (cdr entry) (setcdr entry (1+ (cdr entry)))))))

(defun arc-crew--input-submitted (buffer)
  "Start counting turns for each item BUFFER was told about but had not seen."
  (with-current-buffer buffer
    (dolist (entry arc-crew--expected)
      (unless (cdr entry) (setcdr entry 0)))))

(defun arc-crew--expect (member root id)
  "Expect MEMBER of ROOT's crew to act on item ID it is about to be told about."
  (when-let* ((buffer (arc-crew--member-buffer member root)))
    (with-current-buffer buffer
      (setq arc-crew--expected
            (cons (cons id nil) (assoc-delete-all id arc-crew--expected))))))

(defun arc-crew--heard (actor root id)
  "Note a request from ACTOR of ROOT's crew, naming item ID or nil.
Any request shows ACTOR's crew tools work; one naming an item it was
told about shows it acted on it."
  (when-let* ((buffer (arc-crew--member-buffer actor root)))
    (let ((first (not (buffer-local-value 'arc-crew--heard buffer))))
      (with-current-buffer buffer
        (setq arc-crew--heard t)
        (when id
          (setq arc-crew--expected (assoc-delete-all id arc-crew--expected))))
      (when first
        (run-hook-with-args 'arc-crew-session-changed-hook
                            (buffer-local-value 'arc-crew--root buffer))))))

(defun arc-crew--unacted (buffer)
  "The (ID . TURNS) BUFFER's member was told about and has left alone, or nil.
Only past `arc-crew-ack-turns', and only while the member has no
other item ACTIVE: one working an item through several turns may leave
the next untouched.  Forgets items that closed or changed owner."
  (with-current-buffer buffer
    (when (and arc-crew-ack-turns
               (seq-find (lambda (entry) (and (cdr entry) (>= (cdr entry) arc-crew-ack-turns)))
                         arc-crew--expected))
      (let* ((owned (seq-filter (lambda (item) (member (plist-get item :state)
                                                       arc-crew--open-states))
                                (arc-crew-queue-list arc-crew--root
                                                             arc-crew--member)))
             (owned-ids (mapcar (lambda (item) (plist-get item :id)) owned)))
        (setq arc-crew--expected
              (seq-filter (lambda (entry) (member (car entry) owned-ids)) arc-crew--expected))
        (unless (seq-find (lambda (item)
                            (and (equal (plist-get item :state) "ACTIVE")
                                 (not (assoc (plist-get item :id) arc-crew--expected))))
                          owned)
          (seq-find (lambda (entry) (and (cdr entry) (>= (cdr entry) arc-crew-ack-turns)))
                    arc-crew--expected))))))

(defun arc-crew--working-item (root member)
  "MEMBER's ACTIVE item in ROOT's queue that was touched last, or nil."
  (car (seq-sort-by (lambda (item)
                      (float-time (or (arc-crew--item-last-time item) 0)))
                    #'>
                    (seq-filter (lambda (item) (equal (plist-get item :state) "ACTIVE"))
                                (arc-crew-queue-list root member)))))

(defun arc-crew--permission-answered (buffer data)
  "Log the permission answered in BUFFER, described by event DATA.
See `arc-crew-log-permissions'."
  (when arc-crew-log-permissions
    (with-current-buffer buffer
      (when-let* ((member arc-crew--member)
                  (root arc-crew--root)
                  (item (arc-crew--working-item root member)))
        (let ((call (map-nested-elt (bound-and-true-p agent-shell--state)
                                    (list :tool-calls (map-elt data :tool-call-id)))))
          (arc-crew-queue-record-permission
           root (plist-get item :id) member
           (or (map-elt call :title) (map-elt call :kind))
           (if (map-elt data :cancelled) "cancelled" (map-elt data :option-id))))))))

(defun arc-crew--held (buffer)
  "How many messages BUFFER's member has waiting: the crew's and agent-shell's."
  (with-current-buffer buffer
    (+ (length arc-crew--pending)
       (length (map-elt (bound-and-true-p agent-shell--state) :pending-prompts)))))

;;; Stuck members

(defcustom arc-crew-stall-minutes 10
  "Minutes a member may read busy with no activity before it counts as stuck.
A turn whose end never reaches the buffer leaves it busy forever, and every
nudge sent to it waits behind that turn.  Seen 2026-09-30: a gate held two
of the human's decisions for an hour behind a turn that had ended."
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
TAIL is the end of a member's buffer.  Only the LAST error counts, and only
when nothing but the prompt follows it: a session that has run since is not
limited.  The time is today's at NOW (default: the current time), so a reset
earlier today is in the past."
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
  "Alist of (BUFFER . TIME): when a limited member was last told to resume.")

(defun arc-crew--limited (buffer)
  "Non-nil when BUFFER's session stopped at a usage limit that has since reset."
  (with-current-buffer buffer
    (let ((reset (arc-crew--limit-reset
                  (buffer-substring-no-properties (max (point-min) (- (point-max) 600))
                                                  (point-max)))))
      (and reset (time-less-p reset nil) reset))))

(defun arc-crew--member-stuck (buffer)
  "Why the member session in BUFFER is stuck, or nil when it is not.
Three ways: busy with no activity for `arc-crew-stall-minutes';
idle with prompts still queued -- agent-shell pauses its queue after an
interrupt, and nothing resumes it; or idle after a usage-limit error whose
reset time has passed -- the turn was cut off and nothing restarts it, as on
2026-10-01, when the whole crew sat idle for 40 minutes after the reset.
Two more need no recovery, only the human: a turn ended and its crew MCP
program was never heard from, so it has no crew tools; or it left an item
it was told about untouched (see `arc-crew--unacted').
Never signals."
  (condition-case nil
      (with-current-buffer buffer
        (let* ((state (bound-and-true-p agent-shell--state))
               (last (map-elt state :last-activity-time))
               (quiet (and last (/ (float-time (time-subtract nil last)) 60.0)))
               (held (arc-crew--held buffer))
               (waiting (if (> held 0)
                            (format " (%d message%s waiting)" held (if (= held 1) "" "s"))
                          "")))
          (cond
           ((and (not (shell-maker-busy)) (arc-crew--limited buffer))
            "stopped at a usage limit that has since reset; tell it to resume")
           ((and (shell-maker-busy) quiet (>= quiet arc-crew-stall-minutes))
            (format "busy with no activity for %d min%s; interrupt it with C-c C-c"
                    (round quiet) waiting))
           ((and (not (shell-maker-busy)) (> (length (map-elt state :pending-prompts)) 0)
                 quiet (>= quiet 1))
            (format "idle with %d queued message%s that are not being sent; \
M-x agent-shell-prompt-queue-resume in its buffer"
                    (length (map-elt state :pending-prompts))
                    (if (= (length (map-elt state :pending-prompts)) 1) "" "s")))
           ((and (not (shell-maker-busy)) arc-crew--ready (not arc-crew--heard)
                 (> arc-crew--turns 0))
            "its crew tools never answered: no crew_* call or tool list from its MCP program \
since it started; check its MCP servers, then restart it")
           ((and (not (shell-maker-busy)) (zerop held))
            (when-let* ((late (arc-crew--unacted buffer)))
              (format "has not touched item %s in %d turn%s since it was told about it"
                      (car late) (cdr late) (if (= (cdr late) 1) "" "s")))))))
    (error nil)))

(defvar arc-crew--watch-timer nil
  "The timer `arc-crew-watch-mode' runs.")

(defvar arc-crew--warned nil
  "Member buffers already warned about for their current stuck episode.")

(defcustom arc-crew-auto-recover nil
  "When non-nil, `arc-crew-watch-mode' recovers a stuck member itself.
Only a member with messages waiting: one that reads busy and silent past
`arc-crew-stall-minutes' is interrupted, and one left idle with a
paused queue has the queue resumed.  A member waiting at a permission
prompt is never touched, because an interrupt rejects the prompt.  It can
still interrupt a member genuinely silent in a long step, which is why it
needs messages waiting and why it is off by default."
  :type 'boolean
  :group 'arc-crew)

(defconst arc-crew--interrupted-text
  (concat "Your last turn was interrupted by the crew's stall recovery, so its last "
          "action may not have finished. Check git status and your checkpoint before "
          "you carry on, and re-run anything that was cut off.")
  "Sent to a member that recovery interrupted.
Without it, a member can take an interrupted commit or test run as done.")

(defun arc-crew--recover (buffer)
  "Unstick the member session in BUFFER; return what was done, or nil."
  (with-current-buffer buffer
    (let ((held (arc-crew--held buffer))
          (queued (length (map-elt agent-shell--state :pending-prompts)))
          (nudged (alist-get buffer arc-crew--limit-nudged)))
      (cond
       ;; Cut off by a usage limit: no queue to resume, so say so. At most
       ;; every 30 minutes, because a limit that is still on (a weekly one
       ;; read as today's time) answers the nudge with the same error.
       ((and (not (shell-maker-busy)) (arc-crew--limited buffer))
        (unless (and nudged (< (float-time (time-subtract nil nudged)) 1800))
          (setf (alist-get buffer arc-crew--limit-nudged) (current-time))
          (arc-crew--deliver
           buffer (concat "The usage limit that stopped your last turn has reset. Resume: "
                          "check your open items and carry on from where you stopped, "
                          "re-running anything that was cut off."))
          "told it to resume"))
       ((zerop held) nil)
       ((eq (condition-case nil (agent-shell-status :shell-buffer buffer) (error nil)) 'blocked)
        nil)
       ((shell-maker-busy)
        (agent-shell-interrupt t)
        ;; Held with the rest, so it arrives with them when the turn ends.
        (arc-crew--deliver buffer arc-crew--interrupted-text)
        "interrupted it; its queue resumes on the next check")
       ((> queued 0)
        (agent-shell-prompt-queue-resume)
        (format "resumed its queue (%d message%s)" queued (if (= queued 1) "" "s")))
       (t
        (arc-crew--flush buffer)
        (format "delivered %d held message%s" held (if (= held 1) "" "s")))))))

(defun arc-crew--say (text)
  "Tell the human TEXT where they will see it: a warning and the echo area."
  (display-warning 'arc-crew text :warning)
  (message "%s" text))

(defun arc-crew--deliver-stranded (buffer)
  "Deliver BUFFER's held nudges if it is ready, idle and its input is empty.
The backstop for a turn end that never reached the buffer."
  (when (and (buffer-local-value 'arc-crew--pending buffer)
             (buffer-local-value 'arc-crew--ready buffer)
             (not (with-current-buffer buffer (shell-maker-busy)))
             (arc-crew--input-empty-p buffer))
    (arc-crew--flush buffer)))

(defun arc-crew--watch ()
  "Warn once about each member that has become stuck, recovering it if allowed.
First delivers nudges held by an idle member whose turn end was missed."
  (dolist (buffer (buffer-list))
    (when (buffer-local-value 'arc-crew--member buffer)
      (condition-case nil (arc-crew--deliver-stranded buffer) (error nil))
      (let ((why (arc-crew--member-stuck buffer))
            (name (buffer-local-value 'arc-crew--member buffer)))
        (cond
         (why
          (let ((done (and arc-crew-auto-recover
                           (condition-case err (arc-crew--recover buffer)
                             (error (format "recovery failed: %s" (error-message-string err)))))))
            (cond
             (done (arc-crew--say (format "%s was stuck (%s); %s" name why done)))
             ((not (memq buffer arc-crew--warned))
              (push buffer arc-crew--warned)
              (arc-crew--say (format "%s looks stuck: %s" name why))))))
         (t
          (setq arc-crew--warned (delq buffer arc-crew--warned)))))))
  (setq arc-crew--warned (seq-filter #'buffer-live-p arc-crew--warned))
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
  (when-let* ((buffer (arc-crew--member-buffer member root)))
    (arc-crew--deliver buffer text urgent)))

(defun arc-crew--adopt (buffer member role root &optional brief)
  "Make BUFFER crew MEMBER in ROOT.
Once the session is ready, send ROLE's brief -- unless ROLE is nil, as
for a restarted session that already has its conversation -- then any
nudges that arrived meanwhile.  BRIEF overrides ROLE's brief."
  (with-current-buffer buffer
    ;; Never `rename-buffer' here: shell-maker finds the session's process
    ;; by the buffer's ORIGINAL name, so a renamed shell silently stops
    ;; submitting.  The name comes from `--start-new-session' instead.
    (setq arc-crew--member member
          arc-crew--root (arc-crew--normal-root root)
          arc-crew--ready nil
          ;; A new session starts a new MCP program, to be heard from anew.
          arc-crew--heard nil
          arc-crew--turns 0
          arc-crew--expected nil))
  (let ((sent nil))
    (agent-shell-subscribe-to
     ;; Not `prompt-ready': agent-shell emits that BEFORE it sets the model,
     ;; session mode and config options, and a prompt submitted in between
     ;; is lost while the shell stays busy.  `init-finished' ends startup.
     :shell-buffer buffer :event 'init-finished
     :on-event (lambda (_event)
                 (unless sent
                   (setq sent t)
                   (with-current-buffer buffer (setq arc-crew--ready t))
                   (when role
                     (arc-crew--send buffer (arc-crew--intro role member root brief)))
                   (arc-crew--flush buffer))))
    (agent-shell-subscribe-to
     :shell-buffer buffer :event 'turn-complete
     ;; Not inside the event: the refresh kills this buffer, and the
     ;; session may still read busy until the event has run.
     :on-event (lambda (_event) (run-at-time 0 nil #'arc-crew--turn-ended buffer)))
    (agent-shell-subscribe-to
     :shell-buffer buffer :event 'input-submitted
     :on-event (lambda (_event) (arc-crew--input-submitted buffer)))
    (agent-shell-subscribe-to
     :shell-buffer buffer :event 'permission-response
     :on-event (lambda (event)
                 (condition-case err
                     (arc-crew--permission-answered buffer (map-elt event :data))
                   (error (message "arc-crew: permission not logged: %s"
                                   (error-message-string err))))))
    (dolist (event '(input-submitted turn-complete permission-request permission-response))
      (agent-shell-subscribe-to
       :shell-buffer buffer :event event
       :on-event (lambda (_event)
                   (condition-case nil
                       (run-hook-with-args 'arc-crew-session-changed-hook root)
                     (error nil)))))))

(defun arc-crew--running-roots ()
  "Return the roots of every crew with a running member, most recent first."
  (delete-dups
   (delq nil (mapcar (lambda (buffer) (buffer-local-value 'arc-crew--root buffer))
                     (seq-filter (lambda (buffer) (buffer-local-value 'arc-crew--member buffer))
                                 (buffer-list))))))

(defun arc-crew--read-root (prompt)
  "Return a crew root, asking with PROMPT only when it is not obvious.
Inside a member's session, its crew; with one crew running, that one;
with several, a choice among them; with none, a directory."
  (let ((roots (arc-crew--running-roots)))
    (cond (arc-crew--root arc-crew--root)
          ((null roots) (read-directory-name prompt (arc-crew--default-root)))
          ((null (cdr roots)) (car roots))
          (t (completing-read prompt roots nil t nil nil (car roots))))))

(defun arc-crew--default-root ()
  "Return the current project root, or `default-directory'."
  (if-let* ((project (project-current))) (project-root project) default-directory))

(cl-defun arc-crew--start-member (root role &key name directory brief socket fresh)
  "Start crew member NAME (default ROLE) of ROOT's crew and return its buffer.
The session runs in DIRECTORY (default ROOT) but acts on ROOT's queue.
BRIEF overrides ROLE's brief.  SOCKET is the Emacs server to reach.
FRESH non-nil gives the member a new session after each item it closes;
see `arc-crew--maybe-refresh'.  Returns nil when the member is
already running."
  (let ((member (arc-crew-member-name (or name role) root)))
    (if (arc-crew--member-buffer member root)
        (progn (message "%s is already running" member) nil)
      (let ((buffer (arc-crew--start-new-session
                     (arc-crew--normal-root (or directory root))
                     (arc-crew--session-config role root socket name))))
        (arc-crew--adopt buffer member role root brief)
        (with-current-buffer buffer
          (setq arc-crew--spec (list :role role :name name :directory directory
                                             :brief brief :socket socket :fresh fresh)))
        buffer))))

;;; A fresh context per item

(defvar-local arc-crew--cost-baseline 0
  "The session's cost when this member last closed an item.")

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
  (when-let* ((buffer (arc-crew--member-buffer member root)))
    (with-current-buffer buffer
      (let* ((state (bound-and-true-p agent-shell--state))
             (usage (map-elt state :usage))
             (cost (or (map-elt usage :cost-amount) 0))
             (spent (max 0 (- cost arc-crew--cost-baseline))))
        (setq arc-crew--cost-baseline cost)
        (when (> spent 0)
          (condition-case err
              (arc-crew-queue-record-usage root id spent (map-elt usage :context-used))
            (error (message "arc-crew: usage for %s not recorded: %s"
                            id (error-message-string err)))))
        (condition-case err
            (arc-crew-queue-record-run
             root id (arc-crew--brief-fingerprint arc-crew--spec)
             (map-nested-elt state '(:session :model-id)))
          (error (message "arc-crew: brief and model for %s not recorded: %s"
                          id (error-message-string err)))))))
  (arc-crew--fresh-due member root))

(defun arc-crew--fresh-due (member root)
  "Note that MEMBER of ROOT's crew closed an item.
A member started with :fresh-per-item gets a new session once its turn
ends.  Every call re-reads the whole session, so a member that has done
twenty items carries all twenty into the twenty-first: on 2026-10-07 the
pearl crew re-read 1.47 billion tokens, at 258k to 814k per call."
  (when-let* ((buffer (arc-crew--member-buffer member root))
              ((plist-get (buffer-local-value 'arc-crew--spec buffer) :fresh)))
    (with-current-buffer buffer (setq arc-crew--refresh t))))

(defun arc-crew--refresh-blocker (buffer)
  "Why BUFFER cannot be given a fresh session now, or nil when it can.
Never while it works, waits at a permission prompt, holds a human's draft
or has messages queued in agent-shell, which a new session would lose."
  (with-current-buffer buffer
    (cond ((shell-maker-busy) "busy")
          ((eq (condition-case nil (agent-shell-status :shell-buffer buffer) (error nil)) 'blocked)
           "at a permission prompt")
          ((not (arc-crew--input-empty-p buffer)) "a draft in its input")
          ((> (length (map-elt agent-shell--state :pending-prompts)) 0) "queued messages"))))

(defun arc-crew--maybe-refresh (buffer)
  "Give BUFFER's member a new session if it is due one and nothing blocks it.
The new session gets the brief and, through `arc-crew--intro', the
items the member still owns with their checkpoints: Pi's reset to a
handoff note.  Nudges BUFFER was holding move to the new session.  When
something blocks it, it stays due and the next turn end tries again."
  (when (and (buffer-live-p buffer)
             (buffer-local-value 'arc-crew--refresh buffer)
             (not (arc-crew--refresh-blocker buffer)))
    (let ((spec (buffer-local-value 'arc-crew--spec buffer))
          (root (buffer-local-value 'arc-crew--root buffer))
          (held (buffer-local-value 'arc-crew--pending buffer))
          (kill-buffer-query-functions nil))
      (with-current-buffer buffer (set-buffer-modified-p nil))
      (kill-buffer buffer)
      (when-let* ((new (arc-crew--start-member
                        root (plist-get spec :role)
                        :name (plist-get spec :name) :directory (plist-get spec :directory)
                        :brief (plist-get spec :brief) :socket (plist-get spec :socket)
                        :fresh t)))
        (with-current-buffer new (setq arc-crew--pending held))
        new))))

;;;###autoload
(defun arc-crew-start (root roles)
  "Start crew ROLES as agent-shell sessions in the directory ROOT.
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

(defun arc-crew--member-buffers (root)
  "Every running member session of ROOT's crew."
  (let ((root (arc-crew--normal-root root)))
    (seq-filter (lambda (buffer)
                  (and (buffer-local-value 'arc-crew--member buffer)
                       (equal (buffer-local-value 'arc-crew--root buffer) root)))
                (buffer-list))))

(defun arc-crew--stop-blockers (root)
  "Why stopping ROOT's crew now would lose work, as a list of strings.
A member mid-turn, at a permission prompt or holding queued messages loses
them; an item still ACTIVE loses the session that was doing it."
  (let (reasons)
    (dolist (buffer (arc-crew--member-buffers root))
      (let ((name (buffer-local-value 'arc-crew--member buffer))
            (held (arc-crew--held buffer)))
        (with-current-buffer buffer
          (cond ((eq (condition-case nil (agent-shell-status :shell-buffer buffer) (error nil)) 'blocked)
                 (push (format "%s is at a permission prompt" name) reasons))
                ((shell-maker-busy) (push (format "%s is working" name) reasons))))
        (when (> held 0)
          (push (format "%s has %d queued message%s" name held (if (= held 1) "" "s")) reasons))))
    (dolist (item (arc-crew-queue-list root))
      (when (and (equal (plist-get item :state) "ACTIVE")
                 (not (equal (plist-get item :owner) "human")))
        (push (format "%s is ACTIVE for %s" (plist-get item :id) (plist-get item :owner)) reasons)))
    (nreverse reasons)))

;;;###autoload
(defun arc-crew-stop (root &optional force)
  "Stop every member session of the crew at ROOT; return how many stopped.
Refuses while stopping would lose work -- a member working, at a prompt or
holding messages, or an item still ACTIVE -- and says which.  FORCE, the
prefix argument, stops anyway.  The queue is untouched: a restarted crew
picks up where its items say."
  (interactive (list (arc-crew--read-root "Stop crew: ") current-prefix-arg))
  (let ((blockers (arc-crew--stop-blockers root))
        (buffers (arc-crew--member-buffers root)))
    (when (and blockers (not force))
      (user-error "Not stopping the crew: %s (C-u to stop anyway)" (string-join blockers "; ")))
    (let ((kill-buffer-query-functions nil))
      (dolist (buffer buffers)
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer)))
    (run-hook-with-args 'arc-crew-session-changed-hook (arc-crew--normal-root root))
    (when (called-interactively-p 'interactive)
      (message "Stopped %d crew member%s" (length buffers) (if (= (length buffers) 1) "" "s")))
    (length buffers)))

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
used twice starts nothing."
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

(defun arc-crew--start-new-session (directory config)
  "Start a NEW agent-shell session with CONFIG in DIRECTORY; return its buffer.
Bound from a temporary buffer: a caller in an agent-shell buffer has its
own buffer-local `agent-shell-session-strategy', which a plain `let'
would bind instead, leaving the new session to ask which session to
resume.  The buffer is named after the member when it is created."
  (with-temp-buffer
    (let ((default-directory directory)
          (agent-shell-session-strategy 'new)
          (arc-crew--starting t)
          ;; Name the buffer exactly after the member (the config's
          ;; :buffer-name) at creation; it must never be renamed later.
          (agent-shell-buffer-name-format (lambda (agent-name _project) agent-name)))
      ;; agent-shell shows a new session in the selected window before
      ;; returning; a member starting, or refreshed after every item,
      ;; must not take over the window the human is typing in.
      (save-window-excursion (agent-shell-start :config config)))))

(defun arc-crew--config-identity ()
  "Return (MEMBER . ROOT) from this buffer's crew MCP server, or nil."
  (when-let* ((servers (map-nested-elt (bound-and-true-p agent-shell--state)
                                       '(:agent-config :mcp-servers)))
              (crew (seq-find (lambda (s) (equal (alist-get 'name s) "arc-crew"))
                              (append servers nil)))
              (env (alist-get 'env crew))
              (value (lambda (name) (alist-get 'value (seq-find (lambda (e) (equal (alist-get 'name e) name))
                                                               (append env nil)))))
              (member (funcall value "CREW_AGENT"))
              (root (funcall value "CREW_PROJECT")))
    (cons member root)))

(defun arc-crew--maybe-adopt ()
  "Track a session that carries a crew identity but was not started by crew.
agent-shell's restart and fork reuse a member's config.  A restart,
where nobody else holds the identity, is adopted again; a fork, made
while the member is still running, is left untracked, so there is
never a second owner."
  (unless (or arc-crew--starting arc-crew--member)
    (when-let* ((identity (arc-crew--config-identity)))
      (let ((holder (arc-crew--member-buffer (car identity) (cdr identity))))
        (if (and holder (not (eq holder (current-buffer))))
            (message "arc-crew: %s is already running; this copy is not a crew member"
                     (car identity))
          (arc-crew--adopt (current-buffer) (car identity) nil (cdr identity)))))))

(add-hook 'agent-shell-mode-hook #'arc-crew--maybe-adopt)

(defun arc-crew--owner-candidates (root)
  "Return the members of ROOT's crew who can own an item, running ones first.
The first is the default, so pressing RET never picks a member with no
session."
  (let* ((members (remove "human" (arc-crew-members root)))
         (running (seq-filter (lambda (m) (arc-crew--member-buffer m root)) members)))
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
