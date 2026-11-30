;;; arc-self.el --- ARC changes itself, one gated proposal at a time -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; `arc-self-new' starts an agent session on ARC's own source.  The session
;; does not work in the checkout Emacs loaded ARC from: it works in a git
;; worktree of it under `arc-self-worktree-directory', made with
;; `git worktree add --detach', so no branch is left behind.  The worktree
;; keeps the live checkout from being the agent's working copy.  It does
;; not confine the agent, which can still write anywhere its backend lets
;; it; what keeps a change out of the running Emacs is the gate and the
;; person who presses `A'.
;;
;; A session is a self-improvement session when its project lies under
;; `arc-self-worktree-directory'.  Nothing else is stored, so a session
;; resumed after a restart is still one.
;;
;; Each time such a session goes idle, its worktree's changes are the
;; candidate, taken one at a time per session: `git add -A' (so new files count), then
;; `git diff --cached --no-renames HEAD'.  A non-empty diff that differs
;; from the last one gated goes to `arc-loop-gate-proposal', and a
;; `proposal' entry in the session shows its verdict as the gate runs.  One
;; gate runs per session at a time; a turn that ends meanwhile leaves its
;; diff pending, and only the newest pending diff is gated next.  A
;; proposal never changes the session's status, so the person can keep
;; talking to the agent while it is gated.
;;
;; Three Emacs parts carry this file:
;;
;; - git runs as a process, through `arc-loop--start', which wraps
;;   `make-process' and calls back from the sentinel.  Nothing here waits
;;   on a process, so Emacs stays responsive while git and the gates run.
;; - `load' evaluates a file's top-level forms in the running Emacs.
;;   Loading a changed file redefines its functions in place, which is how
;;   an applied proposal takes effect without a restart.
;; - `unload-feature' removes a feature's definitions and hooks.  It is the
;;   way back when a file an applied proposal added must go again.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'xdg)
(require 'arc-config)
(require 'arc-session)
(require 'arc-sessions)
(require 'arc-loop)

(defcustom arc-self-repository nil
  "The git checkout ARC changes itself in, or nil for the one it was loaded from."
  :type '(choice (const :tag "Where ARC was loaded from" nil) directory)
  :group 'arc)

(defcustom arc-self-worktree-directory
  (expand-file-name "arc/self/" (xdg-cache-home))
  "The directory under which each self-improvement session gets its worktree."
  :type 'directory
  :group 'arc)

(defun arc-self-repository ()
  "Return the root of the checkout ARC changes itself in, with a trailing slash."
  (file-name-as-directory (expand-file-name (or arc-self-repository
                                                (arc-loop--repo-root)))))

(defun arc-self-session-p (session)
  "Non-nil when SESSION works in a worktree under `arc-self-worktree-directory'."
  (string-prefix-p (file-name-as-directory (expand-file-name arc-self-worktree-directory))
                   (file-name-as-directory (arc-session-project session))))

(defun arc-self--worktree-path ()
  "Return an unused path for a new worktree under `arc-self-worktree-directory'."
  (let* ((base (expand-file-name (format-time-string "self-%Y%m%d-%H%M%S")
                                 arc-self-worktree-directory))
         (path base)
         (n 1))
    (while (file-exists-p path)
      (setq path (format "%s-%d" base (cl-incf n))))
    path))

;;;###autoload
(defun arc-self-new (&optional ask-backend)
  "Start an agent session that changes ARC, in a worktree of its checkout.
With prefix argument ASK-BACKEND, choose the backend."
  (interactive "P")
  (let ((repo (arc-self-repository)))
    (unless (file-exists-p (expand-file-name ".git" repo))
      (user-error "ARC is not loaded from a git checkout (%s); see the self-improvement section of the README"
                  repo))
    (let ((title (read-string "Change to ARC: "))
          (backend (arc-session--backend (arc-session--choose-backend repo ask-backend)))
          (wt (arc-self--worktree-path)))
      (make-directory arc-self-worktree-directory t)
      (arc-loop--start
       "self-worktree" (list "git" "-C" repo "worktree" "add" "--detach" wt "HEAD")
       (lambda (exit output)
         (if (not (zerop exit))
             (message "arc-self: git worktree add failed: %s" (string-trim output))
           (let ((session (arc-session-create backend wt (concat "self: " title))))
             (arc-backend-start backend session)
             (pop-to-buffer (arc-chat-open session)))))))))

;;;; Candidates and their gate

(defvar arc-self--gates (make-hash-table :test #'equal)
  "Session id to (:running BOOL :pending DIFF :last DIFF :taking BOOL :again BOOL).
:last is the diff most recently gated, and :pending the newest diff
waiting for the running gate to finish.  :taking is set while git takes
the candidate, and :again when a turn ended meanwhile, so the takes of
one worktree never overlap and the newest state is always taken last.")

(defun arc-self--state (session)
  "Return SESSION's gate state, which callers change with `plist-put'."
  (let ((id (arc-session-id session)))
    (or (gethash id arc-self--gates)
        (puthash id (list :running nil :pending nil :last nil :taking nil :again nil)
                 arc-self--gates))))

(defun arc-self--on-event (session event _entry)
  "Take SESSION's candidate when EVENT leaves a self-improvement session idle."
  (when (and (eq event 'status-changed)
             (eq (arc-session-status session) 'idle)
             (arc-self-session-p session))
    (arc-self--take-candidate session)))

(add-hook 'arc-session-events-functions #'arc-self--on-event)

(defun arc-self--take-candidate (session)
  "Stage SESSION's worktree, diff it against HEAD, and offer the diff.
While a take runs, only note that another is wanted."
  (let ((state (arc-self--state session)))
    (if (plist-get state :taking)
        (plist-put state :again t)
      (plist-put state :taking t)
      (arc-self--git
       session '("add" "-A")
       (lambda (_)
         ;; The flags pin the output against a user's diff config, because
         ;; the guardrails read its headers.
         (arc-self--git
          session '("diff" "--cached" "--no-renames" "--no-color" "--no-ext-diff"
                    "--src-prefix=a/" "--dst-prefix=b/" "HEAD")
          (lambda (diff)
            ;; stderr shares the output, so anything but a diff is a failure.
            (if (or (string-empty-p diff) (string-prefix-p "diff --git " diff))
                (arc-self--taken session diff)
              (arc-self--failed session (format "git diff printed no diff: %s"
                                                (string-trim diff)))))))))))

(defun arc-self--git (session args callback)
  "Run git ARGS in SESSION's worktree; call CALLBACK with its output on success."
  (arc-loop--start
   "self-git" (append (list "git" "-C" (arc-session-project session)) args)
   (lambda (exit output)
     (if (zerop exit)
         (funcall callback output)
       (arc-self--failed session (format "git %s failed: %s" (car args)
                                         (string-trim output)))))))

(defun arc-self--failed (session text)
  "Tell SESSION that this turn was not gated, because of TEXT."
  (arc-session-add-entry
   session (list :type 'notice :text (concat "This turn's changes were not gated: " text)))
  (arc-self--taken session nil))

(defun arc-self--taken (session diff)
  "End SESSION's take with DIFF, nil on failure, and take again if wanted."
  (let ((state (arc-self--state session)))
    (plist-put state :taking nil)
    (when diff (arc-self--offer session diff))
    (when (plist-get state :again)
      (plist-put state :again nil)
      (arc-self--take-candidate session))))

(defun arc-self--offer (session diff)
  "Gate DIFF for SESSION now, or keep it pending while a gate runs.
The newest turn wins: an empty diff, or one equal to the last gated,
clears what was pending."
  (let ((state (arc-self--state session)))
    (cond ((or (string-empty-p diff) (equal diff (plist-get state :last)))
           (plist-put state :pending nil))
          ((plist-get state :running) (plist-put state :pending diff))
          (t (arc-self--gate session diff)))))

(defun arc-self--gate (session diff)
  "Add a proposal entry for DIFF to SESSION and gate it."
  (let ((state (arc-self--state session))
        (previous (arc-session-last-entry session 'proposal))
        entry-id)
    (plist-put state :running t)
    (plist-put state :pending nil)
    (plist-put state :last diff)
    (when previous
      (arc-session-update-entry session (plist-get previous :id) '(:superseded t)))
    (setq entry-id
          (plist-get (arc-session-add-entry
                      session
                      (list :type 'proposal :diff diff
                            :files (arc-loop-proposal-files diff)
                            :verdict (list :status "gating")
                            :approved nil :applied nil :superseded nil
                            :act (lambda (action) (arc-self--act session entry-id action))))
                     :id))
    (arc-loop-gate-proposal
     (arc-self-repository) diff
     (lambda (verdict)
       (arc-session-update-entry session entry-id (list :verdict verdict))
       (unless (equal (plist-get verdict :status) "gating")
         (arc-self--gate-done session))))))

(defun arc-self--gate-done (session)
  "Mark SESSION's gate finished, and gate the pending diff if there is one."
  (let* ((state (arc-self--state session))
         (pending (plist-get state :pending)))
    (plist-put state :running nil)
    (plist-put state :pending nil)
    (when pending (arc-self--gate session pending))))

;;;; Acting on a proposal

(defun arc-self--act (session entry-id action)
  "Do ACTION, one of `diff', `approve' or `apply', on SESSION's ENTRY-ID."
  (let ((entry (arc-session--entry session entry-id)))
    (pcase action
      ('diff (arc-self--show-diff session entry))
      ('approve
       (unless (equal "needs-you" (plist-get (plist-get entry :verdict) :status))
         (user-error "Only a needs-you proposal can be approved"))
       (when (yes-or-no-p "This proposal changes an existing test. Approve it? ")
         (arc-session-update-entry session entry-id '(:approved t))))
      ('apply (user-error "not yet"))
      (_ (error "Unknown proposal action: %S" action)))))

(defun arc-self--show-diff (session entry)
  "Show ENTRY's diff read-only, with SESSION's worktree as the directory."
  (with-current-buffer (get-buffer-create
                        (format "*arc proposal %s/%s*"
                                (arc-session-id session) (plist-get entry :id)))
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert (plist-get entry :diff)))
    (diff-mode)
    (setq default-directory (file-name-as-directory (arc-session-project session))
          buffer-read-only t)
    (goto-char (point-min))
    (pop-to-buffer (current-buffer))))

(provide 'arc-self)
;;; arc-self.el ends here
