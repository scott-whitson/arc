;;; arc-crew-queue.el --- The crew work queue, stored in Org -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Whitson

;; Author: Scott Whitson <scott@scottwhitson.com>
;; URL: https://github.com/scott-whitson/arc-crew
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is part of arc-crew.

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

;; One Org file per project holds the crew's work queue.  Each item is a
;; top-level heading whose TODO keyword is its state, whose properties say
;; who owns it, and whose "Log" child grows by one line per transition.
;; Only Emacs writes these files; agents reach them through
;; `arc-crew-rpc'.

;;; Code:

(require 'cl-lib)
(require 'org)
(require 'seq)
(require 'subr-x)

(defgroup arc-crew nil
  "A crew of agent-shell sessions sharing a work queue."
  :group 'tools
  :prefix "arc-crew-")

(defcustom arc-crew-directory (locate-user-emacs-file "arc-crew/")
  "Directory holding one crew queue file per project."
  :type 'directory)

(defvar arc-crew-changed-hook nil
  "Hook run after every queue change.
Each function is called with three arguments: the project root, the
item id, and the verb, a symbol such as `create' or `handoff'.")

(define-error 'arc-crew-error "arc-crew")

(defconst arc-crew--todo-line
  "#+TODO: PENDING ACTIVE PARKED | DONE HANDED CANCELED"
  "The TODO keyword line every queue file starts with.")

(defun arc-crew--fail (format-string &rest args)
  "Signal `arc-crew-error' with FORMAT-STRING and ARGS."
  (signal 'arc-crew-error (list (apply #'format format-string args))))

(defun arc-crew-project-name (root)
  "Return the project name for ROOT, a directory."
  (file-name-nondirectory (directory-file-name (expand-file-name root))))

(defun arc-crew-queue-file (root)
  "Return the queue file for the project at ROOT.
Named after the project and a short hash of its full path, so two
projects in folders with the same name never share a queue."
  (let ((dir (file-name-as-directory (expand-file-name root))))
    (expand-file-name (format "%s-%s.org" (arc-crew-project-name dir)
                              (substring (secure-hash 'sha1 dir) 0 6))
                      arc-crew-directory)))

(defun arc-crew--ensure-header (root)
  "Give the current, empty buffer the queue header for ROOT."
  (when (= (buffer-size) 0)
    (insert (format "#+TITLE: crew: %s\n#+CREW_ROOT: %s\n%s\n\n"
                    (arc-crew-project-name root)
                    (file-name-as-directory (expand-file-name root))
                    arc-crew--todo-line))
    (org-mode-restart)))

(defun arc-crew--sync-with-disk ()
  "Make the current queue buffer match its file, or refuse."
  (when (and (buffer-file-name) (not (verify-visited-file-modtime)))
    (if (buffer-modified-p)
        (arc-crew--fail "%s has unsaved edits and changed on disk; save or revert it first"
                                (buffer-file-name))
      (revert-buffer t t t))))

(defun arc-crew--discard-changes ()
  "Throw away what is unsaved in the current queue buffer.
Called when a write fails part-way, so a half-written item is never
saved and never mistaken for a human's unsaved edit."
  (if (and (buffer-file-name) (file-exists-p (buffer-file-name)))
      (revert-buffer t t t)
    (erase-buffer)
    (set-buffer-modified-p nil)))

(defun arc-crew--quiet-org ()
  "Turn off Org's element cache in the current buffer.
The crew writes this buffer by inserting and deleting text, often while
the human has it open, and the cache falls out of step with edits made
that way: \"org-element--cache: Added org-data parent to non-headline
element\", nine times in one morning on a live queue.  Nothing here reads
the cache, so it is only ever a source of those warnings."
  (setq-local org-element-use-cache nil)
  (when (fboundp 'org-element-cache-reset) (org-element-cache-reset)))

(defmacro arc-crew--with-queue (root &rest body)
  "Run BODY in the queue buffer for ROOT, then save it.
Creates the file and its header when missing.  Refuses when the buffer
has unsaved edits, so a hand edit is never silently written over."
  (declare (indent 1) (debug t))
  `(let ((file (arc-crew-queue-file ,root)))
     (make-directory (file-name-directory file) t)
     (with-current-buffer (let ((find-file-hook nil)) (find-file-noselect file t))
       (arc-crew--sync-with-disk)
       (when (buffer-modified-p)
         (arc-crew--fail "%s has unsaved edits; save or revert it first" file))
       (unless (derived-mode-p 'org-mode) (org-mode))
       (arc-crew--quiet-org)
       (arc-crew--ensure-header ,root)
       (prog1 (condition-case err
                  (save-excursion (save-restriction (widen) ,@body))
                (error (arc-crew--discard-changes)
                       (signal (car err) (cdr err))))
         (when (buffer-modified-p)
           (let ((save-silently t)) (save-buffer)))))))

(defun arc-crew--changed (root id verb)
  "Run `arc-crew-changed-hook' for ROOT, ID and VERB.
The write is already saved, so a failing hook function is reported and
never turned into an error for the caller."
  (condition-case err
      (run-hook-with-args 'arc-crew-changed-hook root id verb)
    (error (message "arc-crew: changed-hook failed: %s" (error-message-string err)))))

(defun arc-crew--new-id ()
  "Return a fresh item id."
  (format "c-%s-%04x" (format-time-string "%m%d-%H%M%S") (random 65536)))

(defun arc-crew--now ()
  "Return an inactive Org timestamp for now."
  (format-time-string "[%Y-%m-%d %a %H:%M]"))

(defun arc-crew--goto (id)
  "Move to the heading of item ID in the current buffer."
  (let ((pos (org-find-property "CREW_ID" id)))
    (unless pos (arc-crew--fail "No crew item %s" id))
    (goto-char pos)
    (org-back-to-heading t)))

(defun arc-crew--log (format-string &rest args)
  "Append a timestamped log line built from FORMAT-STRING and ARGS.
Point must be inside the item; the Log child is its last child.
Point does not move, so the item can still be read afterwards."
  (save-excursion
    (org-back-to-heading t)
    (org-end-of-subtree t t)
    (unless (bolp) (insert "\n"))
    (insert (format "- %s %s\n" (arc-crew--now) (apply #'format format-string args)))))

(defun arc-crew--clean-line (text)
  "Collapse TEXT onto one trimmed line."
  (string-trim (replace-regexp-in-string "[\n\r\t ]+" " " (or text ""))))

(defun arc-crew--escape-body (text)
  "Keep TEXT inside an item: indent every line beginning with a star."
  (replace-regexp-in-string "^\\*" " *" (string-trim-right text)))

(defun arc-crew--put-outcome (status branch)
  "Record STATUS and BRANCH on the item at point when they are non-blank.
STATUS is one sentence on where the work stands and whether it worked;
BRANCH is its git branch.  Blank values leave what was there."
  (unless (arc-crew--blank-p status)
    (org-entry-put nil "STATUS" (arc-crew--clean-line status)))
  (unless (arc-crew--blank-p branch)
    (org-entry-put nil "BRANCH" (arc-crew--clean-line branch))))

(defun arc-crew--blank-p (value)
  "Non-nil when VALUE is nil or a blank string."
  (or (null value) (and (stringp value) (string-empty-p (string-trim value)))))

(defun arc-crew-queue-find-request (root actor request)
  "Return the id of the item ACTOR created in ROOT's queue with REQUEST.
nil when REQUEST is blank or no such item exists.  A call that timed out
on the way back may still have landed; retried with the same request id,
it finds that item instead of making a second one."
  (unless (arc-crew--blank-p request)
    (arc-crew--with-queue root
      (let (found)
        (org-map-entries
         (lambda ()
           (when (and (not found)
                      (equal (org-entry-get nil "REQUEST") request)
                      (equal (org-entry-get nil "FROM") actor))
             (setq found (org-entry-get nil "CREW_ID"))))
         "LEVEL=1")
        found))))

(cl-defun arc-crew-queue-create (root actor &key title brief owner evidence ref parent
                                              status branch request)
  "Create an item in ROOT's queue on behalf of ACTOR and return its id.
TITLE and OWNER are required.  BRIEF, EVIDENCE, REF, PARENT, STATUS,
BRANCH and REQUEST are optional strings.  REQUEST is the caller's id for
this call; see `arc-crew-queue-find-request'."
  (when (arc-crew--blank-p title) (arc-crew--fail "An item needs a title"))
  (when (arc-crew--blank-p owner) (arc-crew--fail "An item needs an owner"))
  (let (id)
    (arc-crew--with-queue root
      ;; The suffix is random, so a clash within one second is possible;
      ;; this buffer is the only writer, so checking here makes it unique.
      (setq id (arc-crew--new-id))
      (while (org-find-property "CREW_ID" id)
        (setq id (arc-crew--new-id)))
      (goto-char (point-max))
      (unless (bolp) (insert "\n"))
      (insert (format "* PENDING %s :crew:\n" (arc-crew--clean-line title)))
      (forward-line -1)
      (org-entry-put nil "CREW_ID" id)
      (org-entry-put nil "OWNER" owner)
      (org-entry-put nil "FROM" actor)
      (unless (arc-crew--blank-p parent) (org-entry-put nil "PARENT" parent))
      (unless (arc-crew--blank-p request)
        (org-entry-put nil "REQUEST" (arc-crew--clean-line request)))
      (unless (arc-crew--blank-p evidence)
        (org-entry-put nil "EVIDENCE" (arc-crew--clean-line evidence)))
      (unless (arc-crew--blank-p ref)
        (org-entry-put nil "REF" (arc-crew--clean-line ref)))
      (arc-crew--put-outcome status branch)
      (org-end-of-subtree t t)
      (unless (bolp) (insert "\n"))
      (unless (arc-crew--blank-p brief)
        (insert (arc-crew--escape-body brief) "\n"))
      (insert "** Log\n")
      (arc-crew--goto id)
      (arc-crew--log "created by %s for %s" actor owner))
    (arc-crew--changed root id 'create)
    id))

(defun arc-crew--read-item ()
  "Return the item at point as a plist."
  (org-back-to-heading t)
  (let* ((end (save-excursion (org-end-of-subtree t t) (point)))
         (log-heading (save-excursion
                        (when (re-search-forward "^\\*\\* Log[ \t]*$" end t)
                          (line-beginning-position))))
         (body-start (save-excursion (org-end-of-meta-data t) (point)))
         (body-end (or log-heading end))
         (log (when log-heading
                (save-excursion
                  (goto-char log-heading)
                  (forward-line 1)
                  (let (lines)
                    (while (re-search-forward "^- \\(.*\\)$" end t)
                      (push (match-string-no-properties 1) lines))
                    (nreverse lines))))))
    (list :id (org-entry-get nil "CREW_ID")
          :title (org-get-heading t t t t)
          :state (org-get-todo-state)
          :owner (org-entry-get nil "OWNER")
          :from (org-entry-get nil "FROM")
          :parent (org-entry-get nil "PARENT")
          :evidence (org-entry-get nil "EVIDENCE")
          :ref (org-entry-get nil "REF")
          :status (org-entry-get nil "STATUS")
          :branch (org-entry-get nil "BRANCH")
          :checkpoint (org-entry-get nil "CHECKPOINT")
          :cost (when-let* ((c (org-entry-get nil "COST"))) (string-to-number c))
          :brief-version (org-entry-get nil "BRIEF_VERSION")
          :model (org-entry-get nil "MODEL")
          :question (org-entry-get nil "QUESTION")
          :decision (org-entry-get nil "DECISION")
          :brief (string-trim (buffer-substring-no-properties
                               (min body-start body-end) body-end))
          :log log)))

(defun arc-crew-queue-get (root id)
  "Return item ID from ROOT's queue as a plist."
  (arc-crew--with-queue root
    (arc-crew--goto id)
    (arc-crew--read-item)))

(defun arc-crew-queue-list (root &optional owner)
  "Return ROOT's items in file order, only OWNER's when OWNER is non-nil."
  (let ((items (arc-crew--with-queue root
                 (let (acc)
                   (org-map-entries
                    (lambda ()
                      (when (org-entry-get nil "CREW_ID")
                        (push (arc-crew--read-item) acc)))
                    "LEVEL=1")
                   (nreverse acc)))))
    (if owner
        (seq-filter (lambda (item) (equal (plist-get item :owner) owner)) items)
      items)))

(defmacro arc-crew--mutate (root id verb &rest body)
  "Run BODY at item ID in ROOT's queue, then run the hook with VERB."
  (declare (indent 3) (debug t))
  `(prog1 (arc-crew--with-queue ,root
            (arc-crew--goto ,id)
            ,@body)
     (arc-crew--changed ,root ,id ,verb)))

(defun arc-crew--require-owner (actor)
  "Fail unless ACTOR owns the item at point."
  (let ((owner (org-entry-get nil "OWNER")))
    (unless (equal owner actor)
      (arc-crew--fail "%s does not own %s (owner: %s)"
                              actor (org-entry-get nil "CREW_ID") owner))))

(defun arc-crew--require-state (&rest states)
  "Fail unless the item at point is in one of STATES."
  (let ((state (org-get-todo-state)))
    (unless (member state states)
      (arc-crew--fail "%s is %s; this needs %s"
                              (org-entry-get nil "CREW_ID") state
                              (string-join states " or ")))))

(defun arc-crew--set-state (state)
  "Set the item at point to STATE without the user's TODO side effects."
  (org-back-to-heading t)
  (let ((org-loop-over-headlines-in-active-region nil)
        (mark-active nil)
        (org-inhibit-logging t)
        (org-todo-log-states nil)
        (org-log-done nil)
        (org-after-todo-state-change-hook nil)
        (org-trigger-hook nil)
        (org-blocker-hook nil))
    (org-todo state)))

(defun arc-crew-queue-claim (root actor id)
  "ACTOR claims item ID in ROOT's queue: PENDING to ACTIVE."
  (arc-crew--mutate root id 'claim
    (arc-crew--require-owner actor)
    (arc-crew--require-state "PENDING")
    (arc-crew--set-state "ACTIVE")
    (arc-crew--log "claimed by %s" actor)))

(defun arc-crew-queue-note (root actor id text)
  "Append TEXT to item ID's log in ROOT's queue on behalf of ACTOR.
Only the owner or the human may add notes."
  (when (arc-crew--blank-p text) (arc-crew--fail "A note needs text"))
  (arc-crew--mutate root id 'note
    (unless (equal actor "human") (arc-crew--require-owner actor))
    (arc-crew--log "note by %s: %s" actor (arc-crew--clean-line text))))

(defun arc-crew-queue-set-status (root actor id status)
  "ACTOR rewrites the one-sentence STATUS of item ID in ROOT's queue.
Only the owner or the human may; the change is logged with the old text."
  (when (arc-crew--blank-p status) (arc-crew--fail "A status needs text"))
  (arc-crew--mutate root id 'status
    (unless (equal actor "human") (arc-crew--require-owner actor))
    (arc-crew--log "status by %s: %s" actor (arc-crew--clean-line status))
    (arc-crew--put-outcome status nil)))

(defun arc-crew-queue-stage (root actor id stage evidence &optional status)
  "ACTOR records that item ID in ROOT's queue has reached STAGE.
EVIDENCE says how it is known; STATUS is as for
`arc-crew--put-outcome'.  Only the owner or the human may: a
member records what it did, the human records what they saw.  Works in
any state, since stages such as \"deployed\" come after an item closes."
  (when (arc-crew--blank-p stage) (arc-crew--fail "A stage needs a name"))
  (when (arc-crew--blank-p evidence) (arc-crew--fail "A stage needs evidence"))
  (arc-crew--mutate root id 'stage
    (unless (equal actor "human") (arc-crew--require-owner actor))
    (arc-crew--log "stage %s by %s: %s" (arc-crew--clean-line stage) actor
                           (arc-crew--clean-line evidence))
    (arc-crew--put-outcome status nil)))

(defun arc-crew-queue-set-branch (root actor id branch)
  "ACTOR records BRANCH as the git branch of item ID in ROOT's queue.
Only the owner or the human may."
  (when (arc-crew--blank-p branch) (arc-crew--fail "A branch needs a name"))
  (arc-crew--mutate root id 'branch
    (unless (equal actor "human") (arc-crew--require-owner actor))
    (arc-crew--log "branch by %s: %s" actor (arc-crew--clean-line branch))
    (arc-crew--put-outcome nil branch)))

(defun arc-crew-queue-checkpoint (root actor id text)
  "ACTOR records TEXT as the checkpoint of item ID in ROOT's queue.
One line: the phase reached and what is next.  It replaces the previous
checkpoint and is logged, so a member restarted with a fresh context
\(or after a usage limit) resumes from it.  Owner only."
  (when (arc-crew--blank-p text) (arc-crew--fail "A checkpoint needs text"))
  (arc-crew--mutate root id 'checkpoint
    (arc-crew--require-owner actor)
    (org-entry-put nil "CHECKPOINT" (arc-crew--clean-line text))
    (arc-crew--log "checkpoint by %s: %s" actor (arc-crew--clean-line text))))

(defun arc-crew-queue-record-usage (root id cost &optional context)
  "Add COST, in the agent's currency, to item ID's `:COST:' in ROOT's queue.
CONTEXT, when a number, is the session's context size in tokens at the
time, and is logged.  Written by the crew itself, not on any member's
behalf, so it works on a closed item and needs no owner."
  (arc-crew--mutate root id 'usage
    (let ((total (+ cost (string-to-number (or (org-entry-get nil "COST") "0")))))
      (org-entry-put nil "COST" (format "%.2f" total)))
    (arc-crew--log "usage: %.2f%s" cost
                           (if (numberp context) (format ", context %dk" (round context 1000)) ""))))

(defun arc-crew-queue-record-run (root id brief model)
  "Record on item ID in ROOT's queue what did the work: BRIEF and MODEL.
BRIEF is a short fingerprint of the brief text the member started with,
MODEL the agent's model id; either may be nil.  Written by the crew
itself, like `arc-crew-queue-record-usage', so outcomes can be
compared per brief version and model."
  (arc-crew--mutate root id 'run
    (unless (arc-crew--blank-p brief)
      (org-entry-put nil "BRIEF_VERSION" (arc-crew--clean-line brief)))
    (unless (arc-crew--blank-p model)
      (org-entry-put nil "MODEL" (arc-crew--clean-line model)))))

(defun arc-crew-queue-record-permission (root id member tool outcome)
  "Log on item ID in ROOT's queue that MEMBER was asked about TOOL: OUTCOME.
OUTCOME is the option picked, such as \"allow\", or \"cancelled\".
Written by the crew itself, like `arc-crew-queue-record-usage',
so each item keeps an audit of what its owner was allowed to do."
  (arc-crew--mutate root id 'permission
    (arc-crew--log "permission for %s: %s -> %s" member
                           (arc-crew--clean-line (or tool "a tool call"))
                           (arc-crew--clean-line (or outcome "unknown")))))

(defun arc-crew-queue-park (root actor id question &optional evidence status)
  "ACTOR parks item ID in ROOT's queue on the human with QUESTION.
EVIDENCE, when non-blank, replaces the item's evidence.  STATUS is as for
`arc-crew--put-outcome'.  Parking an item that is already parked
replaces its question: once the situation changes the old question is a
wrong question, and a note under it is not what the decision prompt shows."
  (when (arc-crew--blank-p question) (arc-crew--fail "Parking needs a question"))
  (arc-crew--mutate root id 'park
    (arc-crew--require-owner actor)
    (arc-crew--require-state "ACTIVE" "PARKED")
    (let ((reparked (equal (org-get-todo-state) "PARKED")))
      (org-entry-put nil "QUESTION" (arc-crew--clean-line question))
      (arc-crew--put-outcome status nil)
      (unless (arc-crew--blank-p evidence)
        (org-entry-put nil "EVIDENCE" (arc-crew--clean-line evidence)))
      (arc-crew--set-state "PARKED")
      (arc-crew--log "%s by %s: %s" (if reparked "re-parked on human" "parked on human")
                             actor (arc-crew--clean-line question)))))

(defun arc-crew-queue-decide (root id decision)
  "Record the human's DECISION on parked item ID in ROOT's queue.
Returns the item's owner, who should be told."
  (when (arc-crew--blank-p decision) (arc-crew--fail "A decision needs text"))
  (arc-crew--mutate root id 'decide
    (arc-crew--require-state "PARKED")
    (org-entry-put nil "DECISION" (arc-crew--clean-line decision))
    (arc-crew--set-state "ACTIVE")
    (arc-crew--log "decided by human: %s" (arc-crew--clean-line decision))
    (org-entry-get nil "OWNER")))

(defconst arc-crew--open-states '("PENDING" "ACTIVE" "PARKED")
  "The states of an item that is not closed.")

(defun arc-crew--open-descendants (id)
  "The open items below ID by `:PARENT:', deepest first, as (ID . OWNER).
Read from the current queue buffer."
  (let (links)
    (org-map-entries
     (lambda ()
       (when-let* ((parent (org-entry-get nil "PARENT")))
         (push (list parent (org-entry-get nil "CREW_ID") (org-get-todo-state)
                     (org-entry-get nil "OWNER"))
               links)))
     "LEVEL=1")
    (let ((frontier (list id)) (seen (list id)) (found nil))
      (while frontier
        (let ((next nil))
          (dolist (link links)
            (when (and (member (nth 0 link) frontier) (not (member (nth 1 link) seen)))
              (push (nth 1 link) seen)
              (push (nth 1 link) next)
              (when (member (nth 2 link) arc-crew--open-states)
                (push (cons (nth 1 link) (nth 3 link)) found))))
          (setq frontier next)))
      ;; `found' was pushed shallowest first, so it already reads deepest first.
      found)))

(defun arc-crew-queue-done (root actor id reason &optional canceled status branch)
  "ACTOR closes item ID in ROOT's queue for REASON.
The item becomes CANCELED when CANCELED is non-nil, DONE otherwise.
STATUS and BRANCH are as for `arc-crew--put-outcome'.

Closing as DONE is the owner's alone.  Cancelling is also allowed to the
item's creator (its FROM) and the human, so a lead can withdraw work it
slated, and it reaches a PARKED item too.  A cancel cascades: every open
item below ID by `:PARENT:' is cancelled first, deepest first, each
logged.  Returns those as (ID . OWNER), so their owners can be told."
  (let (cascaded)
    (arc-crew--mutate root id 'done
      (if (and canceled
               (or (equal actor "human") (equal actor (org-entry-get nil "FROM"))))
          (arc-crew--require-state "PENDING" "ACTIVE" "PARKED")
        (arc-crew--require-owner actor)
        (arc-crew--require-state "PENDING" "ACTIVE"))
      (when canceled
        (setq cascaded (arc-crew--open-descendants id))
        (dolist (child cascaded)
          (arc-crew--goto (car child))
          (arc-crew--set-state "CANCELED")
          (arc-crew--log "canceled with parent %s by %s" id actor))
        (arc-crew--goto id))
      (arc-crew--set-state (if canceled "CANCELED" "DONE"))
      (arc-crew--put-outcome status branch)
      (arc-crew--log "%s by %s: %s" (if canceled "canceled" "done") actor
                             (if (arc-crew--blank-p reason) "-"
                               (arc-crew--clean-line reason))))
    (dolist (child cascaded) (arc-crew--changed root (car child) 'done))
    cascaded))

(defun arc-crew-queue-handoff (root actor id to summary &optional brief status branch
                                            request)
  "ACTOR hands item ID in ROOT's queue to TO with SUMMARY and BRIEF.
Closes ID as HANDED and returns the id of the new item TO owns, which
inherits the ref, the branch and the status.  STATUS and BRANCH are as
for `arc-crew--put-outcome'.  REQUEST is stored on the new item;
see `arc-crew-queue-find-request'."
  (when (arc-crew--blank-p to) (arc-crew--fail "A hand-off needs a recipient"))
  (when (equal to actor) (arc-crew--fail "%s cannot hand off to itself" actor))
  (when (arc-crew--blank-p summary) (arc-crew--fail "A hand-off needs a summary"))
  (let ((source (arc-crew--mutate root id 'handoff
                  (arc-crew--require-owner actor)
                  (arc-crew--require-state "ACTIVE")
                  (arc-crew--set-state "HANDED")
                  (arc-crew--put-outcome status branch)
                  (arc-crew--log "handed to %s: %s" to (arc-crew--clean-line summary))
                  (arc-crew--read-item))))
    (arc-crew-queue-create
     root actor
     :title (plist-get source :title)
     :owner to
     :parent id
     :evidence (plist-get source :evidence)
     :ref (plist-get source :ref)
     :status (plist-get source :status)
     :branch (plist-get source :branch)
     :request request
     :brief (concat "Handed off by " actor ": " summary
                    (if (arc-crew--blank-p brief) "" (concat "\n\n" brief))))))

(defun arc-crew--file-root (file)
  "Return the project root recorded in queue FILE, or nil."
  (with-temp-buffer
    (insert-file-contents file nil 0 4096)
    (goto-char (point-min))
    (when (re-search-forward "^#\\+CREW_ROOT: \\(.+\\)$" nil t)
      (match-string-no-properties 1))))

(defun arc-crew--queue-file-root (file)
  "Return FILE's project root when FILE is that project's queue, else nil.
Lock files, sync-conflict copies and anything else in the directory
fail this test, so they are never counted as queues."
  (condition-case nil
      (when (and (file-regular-p file)
                 (not (string-prefix-p ".#" (file-name-nondirectory file))))
        (when-let* ((root (arc-crew--file-root file))
                    ((equal (expand-file-name file) (arc-crew-queue-file root))))
          root))
    (error nil)))

(defun arc-crew--file-items (file)
  "Return the items in queue FILE, read from disk without visiting it."
  (with-temp-buffer
    (insert-file-contents file)
    (let ((org-inhibit-startup t) (org-mode-hook nil)) (org-mode))
    (arc-crew--quiet-org)
    (let (acc)
      (org-map-entries
       (lambda () (when (org-entry-get nil "CREW_ID") (push (arc-crew--read-item) acc)))
       "LEVEL=1")
      (nreverse acc))))

(defun arc-crew-parked ()
  "Return every PARKED item in every project as (ROOT . ITEM) pairs.
Reads the files on disk, so an unsaved hand edit in any queue buffer
never breaks it."
  (when (file-directory-p arc-crew-directory)
    (apply #'append
           (mapcar
            (lambda (file)
              (when-let* ((root (arc-crew--queue-file-root file)))
                (mapcar (lambda (item) (cons root item))
                        (seq-filter (lambda (item) (equal (plist-get item :state) "PARKED"))
                                    (arc-crew--file-items file)))))
            (directory-files arc-crew-directory t "\\.org\\'")))))

;;; Archive

(defcustom arc-crew-archive-days 7
  "Days a closed item stays in the queue before it is archived.
See `arc-crew-queue-archive'.  nil never archives."
  :type '(choice (const :tag "Never" nil) number)
  :group 'arc-crew)

(defun arc-crew-archive-file (root)
  "Return the archive file beside ROOT's queue file."
  (concat (file-name-sans-extension (arc-crew-queue-file root)) "-archive.org"))

(defun arc-crew-archive-list (root)
  "Return the items archived from ROOT's queue, oldest first.
nil when nothing has been archived."
  (let ((file (arc-crew-archive-file root)))
    (and (file-readable-p file) (arc-crew--file-items file))))

(defun arc-crew--item-last-time (item)
  "The time of ITEM's latest log line, or nil."
  (when-let* ((line (car (last (plist-get item :log))))
              ((string-match "\\`\\[\\([^]]+\\)\\]" line)))
    (ignore-errors (org-time-string-to-time (match-string 1 line)))))

(defun arc-crew--archivable (items days)
  "The ids among ITEMS to archive.
An item qualifies when it closed more than DAYS ago and no open item
shares its ref."
  (let* ((cutoff (time-subtract nil (* days 86400)))
         (open-keys (delq nil (mapcar (lambda (i)
                                        (and (member (plist-get i :state) '("PENDING" "ACTIVE" "PARKED"))
                                             (or (plist-get i :ref) (plist-get i :id))))
                                      items))))
    (delq nil
          (mapcar (lambda (i)
                    (let ((time (arc-crew--item-last-time i)))
                      (and (member (plist-get i :state) '("DONE" "HANDED" "CANCELED"))
                           time (time-less-p time cutoff)
                           (not (member (or (plist-get i :ref) (plist-get i :id)) open-keys))
                           (plist-get i :id))))
                  items))))

(defun arc-crew-queue-archive (root &optional days)
  "Move ROOT's items closed more than DAYS ago into its archive file.
DAYS defaults to `arc-crew-archive-days'.  An item whose ref still
has open work stays, so a hand-off chain in progress keeps its history.
The archive is written before the queue is cut: a failure between the two
leaves an item in both files, never in neither.  Returns how many moved."
  (let ((days (or days arc-crew-archive-days)))
    (if (not days)
        0
      (let* ((ids (arc-crew--archivable (arc-crew-queue-list root) days))
             (texts (when ids
                      (arc-crew--with-queue root
                        (mapcar (lambda (id)
                                  (arc-crew--goto id)
                                  (buffer-substring-no-properties
                                   (point) (save-excursion (org-end-of-subtree t t) (point))))
                                ids)))))
        (when ids
          (let ((file (arc-crew-archive-file root)))
            (with-current-buffer (let ((find-file-hook nil)) (find-file-noselect file t))
              (arc-crew--sync-with-disk)
              (when (buffer-modified-p)
                (arc-crew--fail "%s has unsaved edits; save or revert it first" file))
              (unless (derived-mode-p 'org-mode) (org-mode))
              (arc-crew--quiet-org)
              (save-restriction
                (widen)
                (when (= (buffer-size) 0)
                  (insert (format "#+TITLE: crew archive: %s\n#+CREW_ROOT: %s\n%s\n\n"
                                  (arc-crew-project-name root)
                                  (file-name-as-directory (expand-file-name root))
                                  arc-crew--todo-line)))
                (goto-char (point-max))
                (unless (bolp) (insert "\n"))
                (dolist (text texts)
                  (insert text)
                  (unless (bolp) (insert "\n"))))
              (let ((save-silently t)) (save-buffer))))
          (arc-crew--with-queue root
            (dolist (id ids)
              (arc-crew--goto id)
              (delete-region (point) (save-excursion (org-end-of-subtree t t) (point)))))
          (arc-crew--changed root nil 'archive))
        (length ids)))))

(provide 'arc-crew-queue)
;;; arc-crew-queue.el ends here
