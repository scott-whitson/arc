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

;;; Code:

(require 'arc-session)
(require 'arc-acp)
(require 'arc-chat)
(require 'project)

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

(defun arc-session--backend (name)
  "Return the `arc-acp-backend' that `arc-session-backends' calls NAME."
  (let ((cell (assoc name arc-session-backends)))
    (unless cell
      (user-error "No session backend named %s (see `arc-session-backends')" name))
    (make-arc-acp-backend :name name :command (cdr cell))))

;;;###autoload
(defun arc-session-new (&optional ask-backend)
  "Start an agent session in a project and show its chat buffer.
The project is the current one, or a directory read from the minibuffer.
With prefix argument ASK-BACKEND, choose the backend instead of using the
project's.  Return the chat buffer."
  (interactive "P")
  (let* ((project (if-let* ((current (project-current)))
                      (project-root current)
                    (read-directory-name "Project: ")))
         (backend (arc-session--backend
                   (arc-session--choose-backend project ask-backend)))
         (title (read-string "Title: "
                             (file-name-nondirectory
                              (directory-file-name (expand-file-name project)))))
         (session (arc-session-create backend project title)))
    (arc-backend-start backend session)
    (let ((buffer (arc-chat-open session)))
      (pop-to-buffer buffer)
      buffer)))

(provide 'arc-sessions)
;;; arc-sessions.el ends here
