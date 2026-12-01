;;; arc-crew-rpc.el --- The entry point for the crew MCP program -*- lexical-binding: t; -*-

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

;; `arc-crew-rpc' is the only function the MCP program calls.  Its
;; single argument is a base64-encoded JSON request, so no Lisp is ever
;; built from text; it always returns base64-encoded JSON and never signals.

;;; Code:

(require 'json)
(require 'seq)
(require 'arc-crew-queue)

(defvar arc-crew-rpc-notify-function nil
  "Function called with MEMBER, ROOT and TEXT to tell a member about work.
Nil means nobody is told; items still wait in the queue.")

(defvar arc-crew-rpc-members-function nil
  "Function called with ROOT that returns the names allowed as owners.
Nil accepts any name.")

(defvar arc-crew-rpc-closed-function nil
  "Function called with ACTOR, ROOT and ID after ACTOR closes or hands off ID.
Nil does nothing.  The session side records what the item cost and gives
the member a fresh context; see `arc-crew--item-closed'.")

(defvar arc-crew-rpc-heard-function nil
  "Function called with ACTOR, ROOT and ID on every request from ACTOR.
ID is the item the request names, or nil.  Hearing at all shows ACTOR's
crew tools work; naming an item shows ACTOR acted on it.  Nil does
nothing.  See `arc-crew--heard'.")

(defvar arc-crew-rpc-expect-function nil
  "Function called with MEMBER, ROOT and ID before MEMBER is told about ID.
Called first, so the nudge's own submission is seen as its start.  Nil
does nothing.  See `arc-crew--expect'.")

(defun arc-crew--rpc-call (function &rest args)
  "Call FUNCTION with ARGS when it is non-nil.  Never signals."
  (when function
    (condition-case nil (apply function args) (error nil))))

(defun arc-crew--rpc-closed (actor root id)
  "Run `arc-crew-rpc-closed-function' for ACTOR, ROOT and ID.
Never signals."
  (when arc-crew-rpc-closed-function
    (condition-case nil (funcall arc-crew-rpc-closed-function actor root id)
      (error nil))))

(defun arc-crew--rpc-encode (object)
  "Return OBJECT as base64-encoded JSON."
  (base64-encode-string (encode-coding-string (json-encode object) 'utf-8) t))

(defvar arc-crew-nudge-max-chars 4000
  "How much of an item's brief a nudge carries.
A longer brief is cut there, and the nudge says to call crew_show for the
rest.  Carrying the brief spares the member a crew_show call per item.")

(defvar arc-crew-handoff-format
  "\\`ITEM [^ |\n]+ | [A-Z]+ |[^\n]*\\'"
  "Regexp a hand-off summary to another member must match, or nil.
The protocol's line of fields (see `arc-crew-protocol').  A
summary for the human is never checked: the human reads prose.")

(defun arc-crew--rpc-check-summary (to summary)
  "Fail when SUMMARY, handed to TO, is not in `arc-crew-handoff-format'.
The refusal shows the shape, so the agent can send it again in it."
  (when (and arc-crew-handoff-format (stringp summary) (not (equal to "human"))
             (not (string-match-p arc-crew-handoff-format (string-trim summary))))
    (arc-crew--fail
     "Hand-off refused: a summary for another member is ONE line of fields, \
ITEM <id> | <DONE|HANDED|PARKED> | branch <b> | sha <s> | tests <n>p/<n>f | next: <who/what> \
\(add \"| why: ...\" if needed; put detail in `brief').  Yours began: %S.  Nothing was handed \
off; send it again in that shape"
     (truncate-string-to-width (car (split-string summary "\n")) 60 nil nil "..."))))

(defvar arc-crew-max-returns 4
  "Times one branch may come back to the same member before the human decides.
A hand-off that would give a member a branch it has already held more
than this many times since the human last decided on it is refused, and
the member is told to park instead.  Nil never checks.  OpenBot caps bot
hand-off chains the same way; in pearl's queue 8 of 459 branches went
back to their owner 5 or more times, one 11 times (2026-11-02).  Only
the queue counts, not the archive, and only work with a branch.")

(defun arc-crew--line-time (line)
  "The time stamped at the start of log LINE, or nil."
  (when (string-match "\\`\\[\\([^]]+\\)\\]" line)
    (ignore-errors (org-time-string-to-time (match-string 1 line)))))

(defun arc-crew--returns (root to branch)
  "How often TO has held BRANCH in ROOT's queue since the human decided on it.
Each item TO owned on BRANCH counts once, by when it was created; a
decision on any item on BRANCH starts the count again from the next
minute."
  (let* ((items (seq-filter (lambda (item) (equal (plist-get item :branch) branch))
                            (arc-crew-queue-list root)))
         (decided (car (sort (delq nil (mapcan
                                        (lambda (item)
                                          (mapcar (lambda (line)
                                                    (and (string-match-p "\\] decided by human: " line)
                                                         (arc-crew--line-time line)))
                                                  (plist-get item :log)))
                                        items))
                             (lambda (a b) (time-less-p b a))))))
    (seq-count (lambda (item)
                 (and (equal (plist-get item :owner) to)
                      (let ((created (arc-crew--line-time
                                      (or (car (plist-get item :log)) ""))))
                        (or (null decided)
                            ;; Log times are to the minute: an item from the
                            ;; decision's own minute is not counted, so the
                            ;; count errs low and never refuses wrongly.
                            (and created (time-less-p decided created))))))
               items)))

(defun arc-crew--rpc-check-returns (root id to branch)
  "Fail when handing ID in ROOT to TO would pass `arc-crew-max-returns'.
BRANCH is the hand-off's branch, or nil for the item's own.  A hand-off
to the human is never checked: that is where a loop should go."
  (when (and arc-crew-max-returns (not (equal to "human")))
    (let ((branch (if (arc-crew--blank-p branch)
                      (plist-get (arc-crew-queue-get root id) :branch)
                    branch)))
      (unless (arc-crew--blank-p branch)
        (let ((held (arc-crew--returns root to branch)))
          (when (> held arc-crew-max-returns)
            (arc-crew--fail
             "Hand-off refused: %s has already had branch %s %d times since the human last \
decided on it (limit %d), so this work is going round in a loop.  Nothing was handed off.  \
Park item %s on the human with crew_park instead: say what keeps failing, and end the \
question with its options"
             to branch held arc-crew-max-returns id)))))))

(defun arc-crew--nudge-body (id body)
  "Return BODY for item ID, cut at `arc-crew-nudge-max-chars'.
Empty when BODY is nil or blank."
  (let ((body (string-trim (or body ""))))
    (cond ((string-empty-p body) "")
          ((> (length body) arc-crew-nudge-max-chars)
           (format "\n\n%s\n[cut at %d characters] Call crew_show with id %s for the rest."
                   (substring body 0 arc-crew-nudge-max-chars)
                   arc-crew-nudge-max-chars id))
          (t (concat "\n\n" body)))))

(defun arc-crew--nudge-text (root id)
  "Return the nudge for new item ID in ROOT: its title, brief and checkpoint."
  (let* ((item (arc-crew-queue-get root id))
         (checkpoint (plist-get item :checkpoint)))
    (concat (format "New crew item %s for you: %s." id (plist-get item :title))
            (arc-crew--nudge-body
             id (concat (plist-get item :brief)
                        (when checkpoint (concat "\n\nCheckpoint: " checkpoint)))))))

(defun arc-crew--decision-text (root id decision)
  "Return the nudge for DECISION on item ID in ROOT, with its question."
  (concat (format "Decision on crew item %s: %s." id decision)
          (arc-crew--nudge-body
           id (when-let* ((q (plist-get (arc-crew-queue-get root id) :question)))
                (concat "It answers: " q)))))

(defun arc-crew--item-json (item)
  "Return ITEM, a plist, as an alist for `json-encode'."
  `((id . ,(plist-get item :id))
    (title . ,(plist-get item :title))
    (state . ,(plist-get item :state))
    (owner . ,(plist-get item :owner))
    (from . ,(plist-get item :from))
    (parent . ,(plist-get item :parent))
    (evidence . ,(plist-get item :evidence))
    (ref . ,(plist-get item :ref))
    (status . ,(plist-get item :status))
    (branch . ,(plist-get item :branch))
    (checkpoint . ,(plist-get item :checkpoint))
    (question . ,(plist-get item :question))
    (decision . ,(plist-get item :decision))
    (brief . ,(plist-get item :brief))
    (log . ,(vconcat (plist-get item :log)))))

(defun arc-crew--open-summaries (items)
  "Return the open ITEMS as a vector of summaries, without brief or log.
Every item ever, with its log, ran to megabytes and broke the reply
\(2026-10-12); `show' still returns the whole item."
  (vconcat
   (mapcar (lambda (item)
             (seq-remove (lambda (pair) (memq (car pair) '(brief log evidence)))
                         (arc-crew--item-json item)))
           (seq-filter (lambda (item)
                         (member (plist-get item :state) arc-crew--open-states))
                       items))))

(defun arc-crew--rpc-arg (args key &optional required)
  "Return KEY from ARGS, failing when REQUIRED and blank."
  (let ((value (alist-get key args)))
    (when (and required (arc-crew--blank-p value))
      (arc-crew--fail "Missing argument: %s" key))
    value))

(defun arc-crew--rpc-check-member (root name)
  "Fail unless NAME may own items in ROOT."
  (when arc-crew-rpc-members-function
    (let ((members (funcall arc-crew-rpc-members-function root)))
      (unless (member name members)
        (arc-crew--fail "%s is not a member of this crew (members: %s)"
                                name (string-join members ", "))))))

(defun arc-crew--rpc-check-ref (root ref parent allow)
  "Fail when an open item in ROOT already carries REF.
Not when REF is blank, ALLOW is non-nil, or that item is PARENT: a lead
splitting its own item.  A retried call is caught by its request id; this
catches a second item for the same work, as package 29 was claimed twice
on 2026-09-28."
  (unless (or allow (arc-crew--blank-p ref))
    (when-let* ((open (seq-find (lambda (item)
                                  (and (equal (plist-get item :ref) ref)
                                       (member (plist-get item :state) arc-crew--open-states)
                                       (not (equal (plist-get item :id) parent))))
                                (arc-crew-queue-list root))))
      (arc-crew--fail
       "Item %s (%s, owned by %s) already carries ref %s; no second item was made. \
Hand off or add to that one, or pass allow_duplicate_ref if this really is separate work"
       (plist-get open :id) (plist-get open :state) (plist-get open :owner) ref))))

(defun arc-crew--rpc-notify (member root text &optional urgent id)
  "Tell MEMBER of ROOT's crew TEXT, unless MEMBER is the human.
URGENT non-nil asks for the text to be steered into a running turn.  ID,
when non-nil, is the item MEMBER is expected to act on; see
`arc-crew-rpc-expect-function'."
  (when (and arc-crew-rpc-notify-function (not (equal member "human")))
    (when id
      (arc-crew--rpc-call arc-crew-rpc-expect-function member root id))
    (condition-case nil
        (if urgent
            (funcall arc-crew-rpc-notify-function member root text t)
          (funcall arc-crew-rpc-notify-function member root text))
      (error nil))))

(defun arc-crew--rpc-dispatch (actor root verb args)
  "Run VERB with ARGS in ROOT's queue on behalf of ACTOR."
  (let ((arg (lambda (key &optional required) (arc-crew--rpc-arg args key required))))
    (pcase verb
      ;; Sent by the MCP program once its tools are listed, before the
      ;; member has called any of them.
      ("hello" '((done . t)))
      ("mine"(arc-crew--open-summaries (arc-crew-queue-list root actor)))
      ("list" (arc-crew--open-summaries (arc-crew-queue-list root)))
      ("show" (arc-crew--item-json (arc-crew-queue-get root (funcall arg 'id t))))
      ("create"
       (let ((owner (funcall arg 'owner t)) (title (funcall arg 'title t))
             (request (funcall arg 'request_id)))
         (if-let* ((old (arc-crew-queue-find-request root actor request)))
             `((id . ,old) (duplicate . t))
           (arc-crew--rpc-check-member root owner)
           (arc-crew--rpc-check-ref root (funcall arg 'ref) (funcall arg 'parent)
                                            (eq (funcall arg 'allow_duplicate_ref) t))
           (let ((id (arc-crew-queue-create root actor :title title :owner owner
                                                    :brief (funcall arg 'brief)
                                                    :evidence (funcall arg 'evidence)
                                                    :ref (funcall arg 'ref)
                                                    :parent (funcall arg 'parent)
                                                    :status (funcall arg 'status)
                                                    :branch (funcall arg 'branch)
                                                    :request request)))
             (arc-crew--rpc-notify owner root (arc-crew--nudge-text root id)
                                           (eq (funcall arg 'urgent) t) id)
             `((id . ,id))))))
      ("claim" (arc-crew-queue-claim root actor (funcall arg 'id t)) '((done . t)))
      ("note" (arc-crew-queue-note root actor (funcall arg 'id t) (funcall arg 'text t))
              '((done . t)))
      ("handoff"
       (let ((to (funcall arg 'to t)) (request (funcall arg 'request_id)))
         (if-let* ((old (arc-crew-queue-find-request root actor request)))
             `((id . ,old) (duplicate . t))
           (arc-crew--rpc-check-member root to)
           (arc-crew--rpc-check-summary to (funcall arg 'summary t))
           (arc-crew--rpc-check-returns root (funcall arg 'id t) to (funcall arg 'branch))
           (let* ((new (arc-crew-queue-handoff root actor (funcall arg 'id t) to
                                                       (funcall arg 'summary t) (funcall arg 'brief)
                                                       (funcall arg 'status) (funcall arg 'branch)
                                                       request)))
             (arc-crew--rpc-notify to root (arc-crew--nudge-text root new) nil new)
             (arc-crew--rpc-closed actor root (funcall arg 'id t))
             `((id . ,new))))))
      ("checkpoint" (arc-crew-queue-checkpoint root actor (funcall arg 'id t)
                                                       (funcall arg 'text t))
                    '((done . t)))
      ("stage" (arc-crew-queue-stage root actor (funcall arg 'id t) (funcall arg 'stage t)
                                             (funcall arg 'evidence t) (funcall arg 'status))
               '((done . t)))
      ("park" (arc-crew-queue-park root actor (funcall arg 'id t) (funcall arg 'question t)
                                           (funcall arg 'evidence) (funcall arg 'status))
              '((done . t)))
      ("done"
       (let* ((id (funcall arg 'id t))
              (owner (plist-get (arc-crew-queue-get root id) :owner))
              (cascaded (arc-crew-queue-done root actor id (funcall arg 'reason)
                                                     (eq (funcall arg 'canceled) t)
                                                     (funcall arg 'status) (funcall arg 'branch))))
         ;; Whoever loses work they own is told: the owner, when someone else
         ;; cancelled it, and every owner of an item the cancel cascaded to.
         (dolist (lost (cons (cons id owner) cascaded))
           (unless (equal (cdr lost) actor)
             (arc-crew--rpc-notify
              (cdr lost) root
              (format "Crew item %s was canceled by %s. Stop work on it." (car lost) actor)
              t)))
         (when (equal owner actor) (arc-crew--rpc-closed actor root id))
         `((done . t) (canceled_children . ,(vconcat (mapcar #'car cascaded))))))
      (_ (arc-crew--fail "Unknown verb: %s" verb)))))

;;;###autoload
(defun arc-crew-rpc (payload)
  "Handle one request from the crew MCP program.
PAYLOAD is base64-encoded JSON with keys actor, project, verb and args.
Returns base64-encoded JSON, {\"ok\": true, \"result\": ...} or
{\"ok\": false, \"error\": ...}.  Never signals."
  (arc-crew--rpc-encode
   (condition-case err
       (let* ((request (json-parse-string
                        (decode-coding-string (base64-decode-string payload) 'utf-8)
                        :object-type 'alist :null-object nil :false-object nil))
              (actor (alist-get 'actor request))
              (root (alist-get 'project request))
              (verb (alist-get 'verb request))
              (args (alist-get 'args request)))
         (unless (and (stringp actor) (not (string-empty-p actor)))
           (arc-crew--fail "Request has no actor"))
         (unless (and (stringp root) (file-directory-p root))
           (arc-crew--fail "Request has no valid project"))
         (unless (stringp verb) (arc-crew--fail "Request has no verb"))
         (arc-crew--rpc-call arc-crew-rpc-heard-function actor root
                                     (let ((id (alist-get 'id args)))
                                       (and (stringp id) (not (string-empty-p id)) id)))
         `((ok . t) (result . ,(arc-crew--rpc-dispatch actor root verb args))))
     (arc-crew-error `((ok . :json-false) (error . ,(cadr err))))
     (error `((ok . :json-false)
              (error . ,(format "Malformed request: %s" (error-message-string err))))))))

(provide 'arc-crew-rpc)
;;; arc-crew-rpc.el ends here
