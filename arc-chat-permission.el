;;; arc-chat-permission.el --- Answer permission requests from a menu -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; ARC's own replacement for agent-shell-permission-transient, written
;; from its documented behaviour.  Its code is not used here.
;;
;; With `arc-chat-permission-mode' on, the permission requests of every
;; session join one queue, oldest first, and a chat buffer draws its
;; permission card without buttons.  When the selected window shows a
;; requesting session's chat buffer, `arc-chat-permission-menu' opens for
;; that request: y allows once, ! always, n rejects and cancels the turn,
;; v shows the diff and q defers.  The menu never opens for, nor selects,
;; a window that is not selected: it is checked again whenever the
;; selected window changes and whenever a Transient exits.
;;
;; A deferred request, or one whose menu was quit, leaves a one-line
;; reminder under its card naming the key that reopens the menu, C-c C-p
;; (`arc-chat-permission-menu-open').  Answering it anywhere removes the
;; request from the queue and its reminder, and a session that ends drops
;; its requests.  Answers go through the chat buffer's commands, which
;; call `arc-session-answer'.
;;
;; A session shows one request at a time (`arc-session-answer' shows the
;; next), so a queued request is the shown head of its session, and the
;; queue's order is the order the requests were shown in.

;;; Code:

(require 'map)
(require 'seq)
(require 'subr-x)
(require 'text-property-search)
(require 'transient)
(require 'arc-session)

(declare-function arc-chat-buffer "arc-chat")
(declare-function arc-chat-allow "arc-chat")
(declare-function arc-chat-always "arc-chat")
(declare-function arc-chat-deny "arc-chat")
(declare-function arc-chat-diff-view "arc-chat")
(declare-function arc-chat--diff-infos "arc-chat")
(declare-function arc-chat--raw-input-command "arc-chat")
(declare-function arc-chat--raw-input-file-path "arc-chat")
(defvar arc-chat--session)
(defvar arc-chat-mode-map)

(cl-defstruct (arc-chat-permission--item
               (:constructor arc-chat-permission--item-make (session entry)))
  "A permission request: SESSION's `permission' ENTRY.
OVERLAY is the reminder of a deferred request."
  session entry overlay)

(defvar arc-chat-permission--queue nil
  "The requests waiting for an answer, oldest first.")

(defvar arc-chat-permission--current nil
  "The request the menu was last opened for.")

(defvar arc-chat-permission--timer nil
  "The pending check for a menu to open, or nil.")

;;;; The queue

(defun arc-chat-permission--live-p (item)
  "Return non-nil while ITEM is its session's unanswered request."
  (when-let* ((head (car (arc-session-permissions (arc-chat-permission--item-session item)))))
    (eql (plist-get head :entry-id)
         (plist-get (arc-chat-permission--item-entry item) :id))))

(defun arc-chat-permission--drop (pred)
  "Remove the queued requests PRED holds for, with their reminders."
  (dolist (item (seq-filter pred arc-chat-permission--queue))
    (arc-chat-permission--unremind item))
  (setq arc-chat-permission--queue (seq-remove pred arc-chat-permission--queue)))

(defun arc-chat-permission--on-event (session event entry)
  "Keep the queue in step with SESSION's EVENT on ENTRY."
  (pcase event
    ((or 'entry-added 'entry-updated)
     (when (eq (plist-get entry :type) 'permission)
       (if (plist-get entry :answer)
           (arc-chat-permission--drop
            (lambda (item) (eq (arc-chat-permission--item-entry item) entry)))
         (when (eq event 'entry-added)
           (setq arc-chat-permission--queue
                 (append arc-chat-permission--queue
                         (list (arc-chat-permission--item-make session entry))))
           (arc-chat-permission--schedule)))))
    ('ended
     (arc-chat-permission--drop
      (lambda (item) (eq (arc-chat-permission--item-session item) session)))))
  ;; The chat buffer may have redrawn a card under its reminder.
  (dolist (item arc-chat-permission--queue)
    (when (and (eq (arc-chat-permission--item-session item) session)
               (arc-chat-permission--item-overlay item))
      (arc-chat-permission--remind item))))

;;;; Reminders

(defun arc-chat-permission--card-end (item)
  "Return where ITEM's card ends in its chat buffer, which is current."
  (let* ((tool (plist-get (arc-chat-permission--item-entry item) :toolCall))
         (suffix (format "-permission-%s"
                         (or (plist-get tool :toolCallId)
                             (format "entry-%s"
                                     (plist-get (arc-chat-permission--item-entry item) :id))))))
    (save-excursion
      (goto-char (point-max))
      (when-let* ((match (text-property-search-backward
                          'arc-ui-state suffix
                          (lambda (suffix state)
                            (string-suffix-p suffix (or (map-elt state :qualified-id) ""))))))
        (prop-match-end match)))))

(defun arc-chat-permission--remind (item)
  "Draw, or redraw, the reminder of deferred ITEM under its card."
  (arc-chat-permission--unremind item)
  (when-let* ((buffer (arc-chat-buffer (arc-chat-permission--item-session item))))
    (with-current-buffer buffer
      (when-let* ((end (arc-chat-permission--card-end item)))
        (let ((overlay (make-overlay end end)))
          (overlay-put overlay 'arc-chat-permission t)
          (overlay-put overlay 'after-string
                       (concat "\n    "
                               (propertize
                                (substitute-command-keys
                                 "Permission request deferred: \\<arc-chat-mode-map>\\[arc-chat-permission-menu-open] answers it")
                                'face 'arc-warning)))
          (setf (arc-chat-permission--item-overlay item) overlay))))))

(defun arc-chat-permission--unremind (item)
  "Remove ITEM's reminder, if it has one."
  (when-let* ((overlay (arc-chat-permission--item-overlay item)))
    (delete-overlay overlay)
    (setf (arc-chat-permission--item-overlay item) nil)))

;;;; Opening the menu

(defun arc-chat-permission--schedule (&rest _)
  "Check soon, outside any hook or process filter, for a menu to open."
  (unless arc-chat-permission--timer
    (setq arc-chat-permission--timer
          (run-at-time 0 nil #'arc-chat-permission--check))))

(defun arc-chat-permission--check ()
  "Open the menu for the oldest request the selected window's buffer shows.
A deferred request waits for C-c C-p."
  (setq arc-chat-permission--timer nil)
  (unless (transient-active-prefix)
    (let ((buffer (window-buffer (selected-window))))
      (when-let* ((item (seq-find (lambda (item)
                                    (and (not (arc-chat-permission--item-overlay item))
                                         (eq (arc-chat-buffer (arc-chat-permission--item-session item))
                                             buffer)))
                                  arc-chat-permission--queue)))
        (arc-chat-permission--open item)))))

(defun arc-chat-permission--open (item)
  "Open the menu for ITEM."
  (arc-chat-permission--unremind item)
  (setq arc-chat-permission--current item)
  (transient-setup 'arc-chat-permission-menu))

(defun arc-chat-permission--on-exit ()
  "After a Transient exits: defer a request left unanswered, then check.
Leaving the menu without an answer, by q or by quitting, defers it, so
it does not reopen at once."
  (when-let* ((item arc-chat-permission--current))
    (setq arc-chat-permission--current nil)
    (when (and (memq item arc-chat-permission--queue)
               (not (arc-chat-permission--item-overlay item)))
      (arc-chat-permission--remind item)))
  (arc-chat-permission--schedule))

(defun arc-chat-permission-menu-open ()
  "Open the permission menu for this chat buffer's pending request."
  (interactive)
  (let ((head (car (arc-session-permissions arc-chat--session))))
    (unless head
      (user-error "No permission request is pending"))
    (arc-chat-permission--open
     (or (seq-find (lambda (item) (eq (arc-chat-permission--item-session item) arc-chat--session))
                   arc-chat-permission--queue)
         (arc-chat-permission--item-make
          arc-chat--session
          (seq-find (lambda (e) (eql (plist-get e :id) (plist-get head :entry-id)))
                    (arc-session-entries arc-chat--session)))))))

;;;; The menu

(defun arc-chat-permission--summary (item)
  "Return ITEM's one-line summary: tool title, kind, and command or file."
  (let* ((entry (arc-chat-permission--item-entry item))
         (tool (plist-get entry :toolCall))
         (raw (plist-get tool :rawInput))
         (kind (plist-get tool :kind))
         (detail (or (arc-chat--raw-input-command raw) (arc-chat--raw-input-file-path raw))))
    (string-replace "\n" " "
                    (concat (or (plist-get tool :title) (plist-get entry :title) "Tool call")
                            (when kind (format " (%s)" kind))
                            (when detail (concat ": " detail))))))

(defun arc-chat-permission--description ()
  "Return the menu's heading: the current request's summary."
  (if arc-chat-permission--current
      (arc-chat-permission--summary arc-chat-permission--current)
    "Permission"))

(defun arc-chat-permission--diffs-p ()
  "Return non-nil when the current request's tool call has diffs."
  (and arc-chat-permission--current
       (arc-chat--diff-infos
        (plist-get (arc-chat-permission--item-entry arc-chat-permission--current) :toolCall))))

(defun arc-chat-permission--in-buffer (fn)
  "Call FN in the current request's chat buffer, at its card."
  (let ((item arc-chat-permission--current))
    (unless (and item (arc-chat-permission--live-p item))
      (user-error "That permission request is no longer pending"))
    (with-current-buffer (or (arc-chat-buffer (arc-chat-permission--item-session item))
                             (user-error "The session has no chat buffer"))
      (save-excursion
        (when-let* ((end (arc-chat-permission--card-end item)))
          (goto-char (1- end)))
        (funcall fn)))))

(defun arc-chat-permission-allow ()
  "Allow the menu's request once."
  (interactive)
  (arc-chat-permission--in-buffer #'arc-chat-allow))

(defun arc-chat-permission-always ()
  "Allow the menu's request from now on."
  (interactive)
  (arc-chat-permission--in-buffer #'arc-chat-always))

(defun arc-chat-permission-reject ()
  "Reject the menu's request and cancel the turn."
  (interactive)
  (arc-chat-permission--in-buffer #'arc-chat-deny))

(defun arc-chat-permission-view ()
  "Show the diff of the menu's request."
  (interactive)
  (arc-chat-permission--in-buffer #'arc-chat-diff-view))

(defun arc-chat-permission-defer ()
  "Leave the menu's request for later, with a reminder in its buffer."
  (interactive)
  (when-let* ((item arc-chat-permission--current)
              ((memq item arc-chat-permission--queue)))
    (arc-chat-permission--remind item)))

(transient-define-prefix arc-chat-permission-menu ()
  "Answer a pending permission request."
  [:description arc-chat-permission--description
   ("y" "Allow once" arc-chat-permission-allow)
   ("!" "Allow always" arc-chat-permission-always)
   ("n" "Reject" arc-chat-permission-reject)
   ("v" "View diff" arc-chat-permission-view :if arc-chat-permission--diffs-p)
   ("q" "Defer" arc-chat-permission-defer)])

;;;; The mode

;;;###autoload
(define-minor-mode arc-chat-permission-mode
  "Answer permission requests from `arc-chat-permission-menu'.
While on, requests from every session queue globally, permission cards
are drawn without buttons, and the menu opens for a request when the
selected window shows its session's chat buffer."
  :global t
  :group 'arc
  (arc-chat-permission--drop #'always)
  (setq arc-chat-permission--current nil)
  (if arc-chat-permission-mode
      (progn
        ;; After the chat buffers' own subscribers, so a card is drawn
        ;; before its reminder looks for it.
        (add-hook 'arc-session-events-functions #'arc-chat-permission--on-event 90)
        (add-hook 'window-selection-change-functions #'arc-chat-permission--schedule)
        (add-hook 'transient-exit-hook #'arc-chat-permission--on-exit))
    (remove-hook 'arc-session-events-functions #'arc-chat-permission--on-event)
    (remove-hook 'window-selection-change-functions #'arc-chat-permission--schedule)
    (remove-hook 'transient-exit-hook #'arc-chat-permission--on-exit)))

(provide 'arc-chat-permission)
;;; arc-chat-permission.el ends here
