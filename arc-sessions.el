;;; arc-sessions.el --- start and manage agent sessions from Emacs -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; The commands a person types.  `arc-session-new' makes a session, starts
;; its agent and shows its chat buffer.  It lives apart from `arc-session'
;; because it must know the ACP backend, which the session model must not.
;;
;; A backend is chosen by name.  `arc-session-backends' maps a name to a
;; command, and this file is the one place that turns the pair into an
;; `arc-acp-backend'.  A project can pin its backend in
;; `arc-session-project-backends'; a prefix argument overrides both and
;; asks.
;;
;; `arc-sessions' shows a side pane of every session, grouped by project.
;; The pane is a view: it reads sessions through `arc-session-all' and
;; subscribes to `arc-session-events-functions', and never touches a
;; session's private state.  A session needing the person's answer sorts
;; first, so the pane doubles as an inbox.  Events arrive in bursts (one
;; per streamed chunk), so the subscriber only arms a short idle timer and
;; the redraw happens once.  An event does not say that a status changed,
;; only that something might have, so the redraw reads every status afresh.

;;; Code:

(require 'arc-session)
(require 'arc-acp)
(require 'arc-chat)
(require 'project)
(require 'cl-lib)
(require 'subr-x)

(defun arc-session--root (dir)
  "Return DIR as an absolute directory name with a trailing slash."
  (file-name-as-directory (expand-file-name dir)))

(defun arc-session-backend-for (project)
  "Return the name of the backend PROJECT's sessions use.
That is the entry of `arc-session-project-backends' for PROJECT's root,
else `arc-session-default-backend'."
  (let ((root (arc-session--root project)))
    (or (cdr (cl-find root arc-session-project-backends
                      :key (lambda (cell) (arc-session--root (car cell)))
                      :test #'equal))
        arc-session-default-backend)))

(defun arc-session--choose-backend (project ask)
  "Return a backend name for PROJECT, asking when ASK is non-nil."
  (if ask
      (completing-read "Backend: " arc-session-backends nil t nil nil
                       (arc-session-backend-for project))
    (arc-session-backend-for project)))

;; The pane buffer's `default-directory' is that of whichever buffer first
;; made the pane, so it says nothing about where the person is working.
(defun arc-session--project-to-offer ()
  "Return the project for a new session, or read one from the minibuffer.
In the sessions pane that is the project of the row at point (a heading's
directory, or a session's project), else of the buffer in the selected
non-side window.  Elsewhere it is the current buffer's project."
  (let* ((in-pane (derived-mode-p 'arc-sessions-mode))
         (row (and in-pane (tabulated-list-get-id)))
         (row-project (cond ((arc-session-p row) (arc-session-project row))
                            ((stringp row) row)))
         (window (and in-pane
                      (cl-find-if-not (lambda (w) (window-parameter w 'window-side))
                                      (window-list nil 'no-minibuffer))))
         (dir (cond (row-project)
                    (window (buffer-local-value 'default-directory
                                                (window-buffer window)))
                    (t default-directory))))
    (or (and (not row-project)
             (let ((default-directory dir))
               (when-let* ((current (project-current)))
                 (project-root current))))
        (read-directory-name "Project: " dir))))

;;;###autoload
(defun arc-session-new (&optional ask-backend backend project)
  "Start an agent session in a project and show its chat buffer.
The project is PROJECT, else the current one, else a directory read from
the minibuffer.  With prefix argument ASK-BACKEND, choose the backend
instead of using the project's.  BACKEND, a name in
`arc-session-backends', overrides both; given it, the session takes the
project's directory name as its title without asking.  Return the chat
buffer."
  (interactive "P")
  (let* ((project (or project (arc-session--project-to-offer)))
         (_ (unless (file-directory-p project)
              (user-error "No such project directory: %s" project)))
         (default-title (file-name-nondirectory
                         (directory-file-name (expand-file-name project))))
         (title (if backend default-title (read-string "Title: " default-title)))
         (backend (arc-session-make-backend
                   (or backend (arc-session--choose-backend project ask-backend))))
         (session (arc-session-create backend project title)))
    (arc-backend-start backend session)
    (let ((buffer (arc-chat-open session)))
      (pop-to-buffer buffer)
      buffer)))

(setq arc-session-backend-resolver #'arc-session-make-backend)

;; The one-key commands work like agent-shell's: the session starts in the
;; current project's root, else in `default-directory', with no questions;
;; C-u asks for a directory first.
(defun arc-session--new-with (name elsewhere)
  "Start a session on backend NAME, asking for a directory when ELSEWHERE.
Refuse before asking anything when NAME's program is not installed, so a
host without it gets an error and no broken session."
  (let ((program (cadr (assoc name arc-session-backends))))
    (unless (and program (executable-find program))
      (user-error "Cannot start %s: `%s' is not on PATH (see `arc-session-backends')"
                  name program)))
  (let ((default-directory
         (file-name-as-directory
          (expand-file-name
           (if elsewhere
               (read-directory-name (format "Start %s in: " name) nil nil t)
             default-directory)))))
    (arc-session-new nil name (if-let* ((current (project-current)))
                                  (project-root current)
                                default-directory))))

;;;###autoload
(defun arc-session-new-claude (&optional elsewhere)
  "Start a Claude session here; with prefix argument ELSEWHERE, ask where."
  (interactive "P")
  (arc-session--new-with "claude" elsewhere))

;;;###autoload
(defun arc-session-new-pi (&optional elsewhere)
  "Start a pi session here; with prefix argument ELSEWHERE, ask where."
  (interactive "P")
  (arc-session--new-with "pi" elsewhere))

;;;; The sessions pane

(defconst arc-sessions--buffer-name "*ARC sessions*")

(defconst arc-sessions--marks
  '((working . "●") (needs-you . "◐") (idle . "○")
    (done . "✓") (failed . "✗") (starting . "…"))
  "The mark column for each session status.")

(defvar arc-sessions--loaded nil
  "Non-nil once the stored sessions have been registered in this Emacs.")

(defvar arc-sessions--timer nil
  "The pending idle timer that will redraw the pane, or nil.")

(autoload 'arc-self-new "arc-self" nil t)

(defvar arc-sessions-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map tabulated-list-mode-map)
    (define-key map "c" #'arc-session-new)
    (define-key map (kbd "RET") #'arc-sessions-open)
    (define-key map "k" #'arc-sessions-end)
    (define-key map "I" #'arc-self-new)
    map)
  "Keymap for `arc-sessions-mode'; `g' comes from `tabulated-list-mode'.")

(define-derived-mode arc-sessions-mode tabulated-list-mode "ARC sessions"
  "Major mode listing every agent session, grouped by project."
  (setq tabulated-list-format [("" 1 nil) ("Session" 16 nil) ("Backend" 8 nil)]
        tabulated-list-padding 1
        tabulated-list-entries #'arc-sessions--rows)
  (tabulated-list-init-header)
  (add-hook 'kill-buffer-hook #'arc-sessions--unsubscribe nil t))

(defun arc-sessions--needs-you-p (session)
  "Return non-nil when SESSION is waiting for the person."
  (eq (arc-session-status session) 'needs-you))

(defun arc-sessions--newer-p (a b)
  "Return non-nil when session A was created after session B."
  (> (arc-session-created a) (arc-session-created b)))

(defun arc-sessions--newest (sessions)
  "Return the creation time of the newest of SESSIONS."
  (apply #'max (mapcar #'arc-session-created sessions)))

(defun arc-sessions--sort-group (sessions)
  "Return SESSIONS, a project's group, with `needs-you' first, then newest first."
  (sort (sort (copy-sequence sessions) #'arc-sessions--newer-p)
        (lambda (a b) (and (arc-sessions--needs-you-p a)
                           (not (arc-sessions--needs-you-p b))))))

(defun arc-sessions--row (session)
  "Return the `tabulated-list-entries' entry for SESSION."
  (list session
        (vector (alist-get (arc-session-status session) arc-sessions--marks "?")
                (arc-session-title session)
                (arc-backend-name (arc-session-backend session)))))

(defun arc-sessions--rows ()
  "Return the pane's entries: a heading row per project, then its sessions.
A heading's id is the project directory, a session row's id the session.
Projects with a `needs-you' session come first, then the others by their
newest session; inside a project `needs-you' comes first, then newest."
  (let ((groups (make-hash-table :test #'equal)) projects rows)
    (dolist (session (arc-session-all))
      (push session (gethash (arc-session--root (arc-session-project session))
                             groups)))
    (dolist (project (hash-table-keys groups))
      (push (cons project (gethash project groups)) projects))
    ;; Stable sorts: newest group first, then lift the `needs-you' groups.
    (setq projects
          (sort (sort projects
                      (lambda (a b) (> (arc-sessions--newest (cdr a))
                                       (arc-sessions--newest (cdr b)))))
                (lambda (a b)
                  (and (cl-some #'arc-sessions--needs-you-p (cdr a))
                       (not (cl-some #'arc-sessions--needs-you-p (cdr b)))))))
    (setq projects (mapcar (lambda (g) (cons (car g) (arc-sessions--sort-group (cdr g))))
                           projects))
    (dolist (group projects)
      (push (list (car group)
                  (vector "" (propertize (abbreviate-file-name (car group))
                                         'face 'bold)
                          ""))
            rows)
      (dolist (session (cdr group))
        (push (arc-sessions--row session) rows)))
    (nreverse rows)))

(defun arc-sessions--refresh ()
  "Redraw the pane now, if it still exists."
  (setq arc-sessions--timer nil)
  (when-let* ((buffer (get-buffer arc-sessions--buffer-name)))
    (with-current-buffer buffer
      (tabulated-list-print t))))

(defun arc-sessions--on-event (_session _event _entry)
  "Hook function: arm one redraw, however many events arrive meanwhile."
  (condition-case err
      (unless arc-sessions--timer
        (setq arc-sessions--timer
              (run-with-idle-timer 0.1 nil #'arc-sessions--refresh)))
    (error (message "arc-sessions: %s" (error-message-string err)))))

(defun arc-sessions--unsubscribe ()
  "Stop listening for events once the pane is killed."
  (remove-hook 'arc-session-events-functions #'arc-sessions--on-event)
  (when arc-sessions--timer
    (cancel-timer arc-sessions--timer)
    (setq arc-sessions--timer nil)))

(defun arc-sessions--session-at-point ()
  "Return the session on this line, or nil on a project heading."
  (let ((id (tabulated-list-get-id)))
    (and (arc-session-p id) id)))

(defun arc-session--resume (session)
  "Resume SESSION, or fail it with a notice when its backend cannot start."
  ;; A resumed session on ARC itself must be gated, and the gate's hook is
  ;; installed when arc-self.el loads.  Required here, not at top level,
  ;; because arc-self.el requires this file.
  (require 'arc-self)
  (condition-case err
      (arc-backend-resume (arc-session-backend session) session)
    (error (arc-session-add-entry
            session (list :type 'notice :text (error-message-string err)))
           (arc-session-set-status session 'failed))))

(defun arc-sessions-open ()
  "Show the chat buffer of the session at point in the main window."
  (interactive)
  (when-let* ((session (arc-sessions--session-at-point)))
    ;; A `done' session has no agent.  Resuming rebuilds its entries, so a
    ;; chat buffer drawn from the old ones is closed first.
    (when (eq (arc-session-status session) 'done)
      (when-let* ((old (arc-chat-buffer session)))
        (kill-buffer old))
      (arc-session--resume session))
    (let ((buffer (arc-chat-open session))
          (window (cl-find-if-not (lambda (w) (window-parameter w 'window-side))
                                  (window-list nil 'no-minibuffer))))
      (if window
          (progn (set-window-buffer window buffer) (select-window window))
        (pop-to-buffer buffer)))))

(defun arc-sessions-end ()
  "End the session at point, after confirming."
  (interactive)
  (when-let* ((session (arc-sessions--session-at-point)))
    (when (y-or-n-p (format "End session %s? " (arc-session-title session)))
      (arc-session-end session))))

;;;###autoload
(defun arc-sessions ()
  "Show the sessions pane on the left, or hide it if it is already shown."
  (interactive)
  (if-let* ((window (get-buffer-window arc-sessions--buffer-name)))
      (delete-window window)
    (let ((buffer (get-buffer-create arc-sessions--buffer-name)))
      (require 'arc-self)              ; see `arc-session--resume'
      ;; A failure is reported and the pane drawn anyway; `--loaded' stays
      ;; nil so the next call tries again.
      (unless arc-sessions--loaded
        (condition-case err
            (progn (arc-session-load-stored)
                   (setq arc-sessions--loaded t))
          (error (message "arc-sessions: could not load stored sessions: %s"
                          (error-message-string err)))))
      (with-current-buffer buffer
        (unless (derived-mode-p 'arc-sessions-mode) (arc-sessions-mode))
        (tabulated-list-print t))
      (add-hook 'arc-session-events-functions #'arc-sessions--on-event)
      (display-buffer-in-side-window
       buffer '((side . left) (window-width . 30)
                (preserve-size . (t . nil))
                (window-parameters . ((no-delete-other-windows . t))))))))

(provide 'arc-sessions)
;;; arc-sessions.el ends here
