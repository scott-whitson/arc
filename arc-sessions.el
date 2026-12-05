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
;; `arc-acp-backend'.  A plain `arc-session-new' asks nothing: it repeats
;; the agent and model used last, and before any uses the project's backend
;; (`arc-session-project-backends', else `arc-session-default-backend').
;; A prefix argument picks an agent and model, then a directory.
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
  "Return a backend name for PROJECT, asking when ASK is non-nil.
`arc-self-new' uses it; `arc-session-new' picks an agent and model."
  (if ask
      (completing-read "Backend: " arc-session-backends nil t nil nil
                       (arc-session-backend-for project))
    (arc-session-backend-for project)))

;; The pane buffer's `default-directory' is that of whichever buffer first
;; made the pane, so it says nothing about where the person is working.
(defun arc-session--project-to-offer ()
  "Return the project directory a new session starts in.
In the sessions pane that is the project of the row at point (a heading's
directory, or a session's project), else of the buffer in the selected
non-side window.  Elsewhere it is the current buffer's.  The project is
the directory's project root, else the directory itself."
  (let* ((in-pane (derived-mode-p 'arc-sessions-mode))
         (row (and in-pane (tabulated-list-get-id)))
         (row-project (cond ((arc-session-p row) (arc-session-project row))
                            ((stringp row) row)))
         (window (and in-pane (arc-sessions--main-window)))
         (dir (if window
                  (buffer-local-value 'default-directory (window-buffer window))
                default-directory)))
    (or row-project (arc-session--project-of dir))))

(defun arc-session--project-of (dir)
  "Return DIR's project root, else DIR, as an absolute directory name."
  (arc-session--root (let ((default-directory (arc-session--root dir)))
                       (if-let* ((current (project-current)))
                           (project-root current)
                         default-directory))))

;;;;; Agents and their models
;;
;; The agent cache (`arc-session--agents', in arc-session.el) holds each
;; agent's models and the agent and model used last.  The C-u picker offers
;; the cached pairs; a plain `arc-session-new' repeats the last one.

(defun arc-session--installed-p (name)
  "Return non-nil when agent NAME is configured and its program is on PATH."
  (let ((program (cadr (assoc name arc-session-backends))))
    (and program (executable-find program))))

(defun arc-session--pick-agent ()
  "Read an agent and model, and return (NAME . MODEL), MODEL nil for default.
The choices are every installed agent's default and its cached models."
  (let* ((cache (plist-get (arc-session--agents) :models))
         (choices
          (cl-loop for (name) in arc-session-backends
                   when (arc-session--installed-p name)
                   collect (cons (format "%s · default" name) (cons name nil))
                   and append (mapcar (lambda (model)
                                        (cons (format "%s · %s" name model)
                                              (cons name model)))
                                      (cdr (assoc name cache)))))
         (last (plist-get (arc-session--agents) :last))
         (default (car (rassoc last choices))))
    (unless choices
      (user-error "No agent in `arc-session-backends' is on PATH"))
    (cdr (assoc (completing-read "Agent: " choices nil t nil nil default)
                choices))))

;;;###autoload
(defun arc-session-new (&optional pick backend project model)
  "Start an agent session and show its chat buffer.
It starts at once, in the current project, with the agent and model
used last; before any, with the project's backend (see
`arc-session-backend-for') and that agent's default model.
With prefix argument PICK, choose an agent and model, then a directory.
BACKEND, a name in `arc-session-backends', with MODEL, a model id or nil
for the agent's default, and PROJECT, a directory, override the choices.
The title is the project's directory name until the agent names the
session.  Return the chat buffer."
  (interactive "P")
  (let* ((choice (cond (backend (cons backend model))
                       (pick (arc-session--pick-agent))))
         (project (cond (project)
                        (pick (arc-session--project-of
                               (read-directory-name
                                (format "Start %s in: " (car choice))
                                (arc-session--project-to-offer) nil t)))
                        (t (arc-session--project-to-offer))))
         (_ (unless (file-directory-p project)
              (user-error "No such project directory: %s" project)))
         (last (plist-get (arc-session--agents) :last))
         (choice (or choice
                     (and (arc-session--installed-p (car last)) last)
                     (list (arc-session-backend-for project))))
         (name (car choice))
         (backend (arc-session-make-backend name))
         (_ (unless (arc-session--installed-p name)
              (user-error "Cannot start %s: `%s' is not on PATH (see `arc-session-backends')"
                          name (cadr (assoc name arc-session-backends)))))
         (session (arc-session-create
                   backend project
                   (file-name-nondirectory
                    (directory-file-name (expand-file-name project))))))
    (setf (arc-session-model session) (cdr choice))
    (puthash session (cdr choice) arc-session--started)
    (arc-backend-start backend session)
    ;; After the start, which a failed write must not prevent.  An agent
    ;; that never reports a model would otherwise leave no last-used.
    (arc-session--agents-put :last choice)
    (let ((buffer (arc-chat-open session)))
      (pop-to-buffer buffer)
      buffer)))

(setq arc-session-backend-resolver #'arc-session-make-backend)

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

;; The pane is the one door to sessions, so its first two rows start them:
;; one in the project `arc-session-new' offers, one in the home directory.
(defconst arc-sessions--actions
  (list (list 'new (vector "+" (propertize "New session" 'face 'link) ""))
        (list 'new-home (vector "+" (propertize "New home session" 'face 'link) "")))
  "The pane's start rows, as `tabulated-list-entries' entries.")

(defun arc-sessions--rows ()
  "Return the pane's entries: the two start rows, then a heading row per
project followed by its sessions.  A start row's id is `new' or
`new-home', a heading's id is the project directory, a session row's id
the session.
Projects with a `needs-you' session come first, then the others by their
newest session; inside a project `needs-you' comes first, then newest."
  (let ((groups (make-hash-table :test #'equal)) projects
        (rows (reverse arc-sessions--actions)))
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

;; `window-use-time' rather than `window-list' order: with two main windows,
;; the first in the list is not the one the person left for the pane.
(defun arc-sessions--main-window ()
  "Return the most recently used window that is not a side window, or nil."
  (car (sort (cl-remove-if (lambda (w) (window-parameter w 'window-side))
                           (window-list nil 'no-minibuffer))
             (lambda (a b) (> (window-use-time a) (window-use-time b))))))

(defun arc-sessions-open (&optional pick)
  "Show the chat buffer of the session at point in the main window.
On a start row, start a session instead: \"New session\" in the project
`arc-session-new' offers, \"New home session\" in `~/'.  With prefix
argument PICK, choose the agent and model first, as `arc-session-new' does."
  (interactive "P")
  (let ((id (tabulated-list-get-id))
        (window (arc-sessions--main-window)))
    (pcase id
      ((or 'new 'new-home)
       ;; From the main window, so the session starts in its project and
       ;; the chat buffer replaces what it shows.
       (when window (select-window window))
       (let ((display-buffer-overriding-action '(display-buffer-same-window)))
         (arc-session-new pick nil (and (eq id 'new-home) "~/"))))
      ((pred arc-session-p)
       ;; A `done' session has no agent.  Resuming rebuilds its entries, so
       ;; a chat buffer drawn from the old ones is closed first.
       (when (eq (arc-session-status id) 'done)
         (when-let* ((old (arc-chat-buffer id)))
           (kill-buffer old))
         (arc-session--resume id))
       (let ((buffer (arc-chat-open id)))
         (if window
             (progn (set-window-buffer window buffer) (select-window window))
           (pop-to-buffer buffer)))))))

(defun arc-sessions-end ()
  "End the session at point, after confirming."
  (interactive)
  (when-let* ((session (arc-sessions--session-at-point)))
    (when (y-or-n-p (format "End session %s? " (arc-session-title session)))
      (arc-session-end session))))

;;;###autoload
(defun arc-sessions ()
  "Show the sessions pane on the left and select it, on its first row.
If the pane is shown but not selected, select it.  If it is selected,
hide it."
  (interactive)
  (if-let* ((window (get-buffer-window arc-sessions--buffer-name)))
      (if (eq window (selected-window))
          (delete-window window)
        (select-window window))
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
        (tabulated-list-print t)
        (goto-char (point-min)))
      (add-hook 'arc-session-events-functions #'arc-sessions--on-event)
      (when-let* ((window (display-buffer-in-side-window
                           buffer '((side . left) (window-width . 30)
                                    (preserve-size . (t . nil))
                                    (window-parameters . ((no-delete-other-windows . t)))))))
        (select-window window)))))

(provide 'arc-sessions)
;;; arc-sessions.el ends here
