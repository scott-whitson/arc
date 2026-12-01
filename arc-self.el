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
;; Nothing here waits on a process: git, the gates and emacsclient run
;; through `arc-loop--start'.  An applied proposal takes effect by `load',
;; and a file it deletes goes again by `unload-feature'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'xdg)
(require 'server)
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

(defcustom arc-self-daemon-command '("emacsclient" "-s" "arc" "--timeout=120" "--eval")
  "The command that evaluates a form in the `arc' daemon; the form is appended.
The timeout makes a hung daemon a failed reload, which reverts the commit."
  :type '(repeat string)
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
          (backend (arc-session-make-backend (arc-session--choose-backend repo ask-backend)))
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
  "Session id to (:running BOOL :pending DIFF :last DIFF :taking BOOL :again BOOL
:applying BOOL).
:last is the diff most recently gated, and :pending the newest diff
waiting for the running gate to finish.  :taking is set while git takes
the candidate, and :again when a turn ended meanwhile, so the takes of
one worktree never overlap and the newest state is always taken last.
:applying is set while `arc-self-apply' runs.")

(defun arc-self--state (session)
  "Return SESSION's gate state, which callers change with `plist-put'."
  (let ((id (arc-session-id session)))
    ;; `plist-put' appends a missing key in place, so one key is enough.
    (or (gethash id arc-self--gates)
        (puthash id (list :running nil) arc-self--gates))))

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
      (arc-self--worktree-diff (arc-session-project session)
                               (lambda (diff) (arc-self--taken session diff))
                               (lambda (text) (arc-self--failed session text))))))

(defun arc-self--worktree-diff (wt ok fail)
  "Stage worktree WT and call OK with its diff against HEAD, or FAIL with an error."
  (arc-self--git
   wt '("add" "-A")
   (lambda (_)
     ;; The flags pin the output against a user's diff config, because
     ;; the guardrails read its headers.
     (arc-self--git
      wt '("diff" "--cached" "--no-renames" "--no-color" "--no-ext-diff"
           "--src-prefix=a/" "--dst-prefix=b/" "HEAD")
      (lambda (diff)
        ;; stderr shares the output, so anything but a diff is a failure.
        (if (or (string-empty-p diff) (string-prefix-p "diff --git " diff))
            (funcall ok diff)
          (funcall fail (format "git diff printed no diff: %s" (string-trim diff)))))
      fail))
   fail))

(defun arc-self--git (dir args ok fail)
  "Run git ARGS in DIR; call OK with its output, or FAIL with an error message."
  (arc-loop--start
   "self-git" (append (list "git" "-C" dir) args)
   (lambda (exit output)
     (if (zerop exit)
         ;; A signal in a sentinel is only a message, so it goes to FAIL.
         (condition-case err (funcall ok output)
           (error (funcall fail (error-message-string err))))
       (funcall fail (format "git %s failed: %s" (car args) (string-trim output)))))))

(defun arc-self--notice (session text)
  "Add a notice with TEXT to SESSION."
  (arc-session-add-entry session (list :type 'notice :text text)))

(defun arc-self--failed (session text)
  "Tell SESSION that this turn was not gated, because of TEXT.
The take ends even if the notice signals, so the session is gated again."
  (unwind-protect
      (arc-self--notice session (concat "This turn's changes were not gated: " text))
    (arc-self--taken session nil)))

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
         (let ((pending (plist-get state :pending)))
           (plist-put state :running nil)
           (plist-put state :pending nil)
           (when pending (arc-self--gate session pending))))))))

;;;; Applying a proposal

(defun arc-self-apply (session entry-id)
  "Apply SESSION's proposal ENTRY-ID to the live checkout, commit it and reload it.
Each git step runs as a process and starts the next from its callback.
A failed commit unapplies the patch, and a failed reload reverts the commit."
  (let* ((entry (arc-session--entry session entry-id))
         (state (arc-self--state session))
         (repo (arc-self-repository))
         (files (plist-get entry :files))
         (journal (plist-get (plist-get entry :verdict) :journal))
         (patch nil)
         (finished nil)
         (finish
          ;; Once only: a signal after it, caught by `arc-self--git', is
          ;; only a message, so an applied proposal is never marked failed.
          (lambda (status note text)
            (if finished
                (message "arc-self: after the apply: %s" note)
              (setq finished t)
              (plist-put state :applying nil)
              (ignore-errors (delete-file patch))
              (when (and status journal) (arc-loop-journal-set-status journal status note))
              (arc-self--notice session text))))
         (fail (lambda (text) (funcall finish "apply-failed" text (concat "Not applied: " text))))
         (msg nil)
         (undo
          ;; By path, so files Scott staged stay staged and out of the
          ;; revert, and never over a commit or an edit made since.
          (lambda (sha text daemon)
            (let ((by-hand (lambda (why) (funcall fail (format "%s.  %s; revert %s by hand"
                                                               text why sha))))
                  (done (lambda (err)
                          (funcall fail (concat text ".  The commit was reverted"
                                                (and err (format ", but the arc daemon did not \
reload the previous files (%s); restart the arc daemon" err)))))))
              (arc-self--git
               repo '("rev-parse" "HEAD")
               (lambda (head)
                 (if (not (equal (string-trim head) sha))
                     (funcall by-hand "HEAD moved since the commit")
                   (arc-self--git
                    repo (append '("status" "--porcelain" "--") files)
                    (lambda (dirty)
                      (if (not (string-empty-p dirty))
                          (funcall by-hand "The files have uncommitted edits")
                        (arc-self--git
                         repo (append (list "restore" (concat "--source=" sha "^")
                                            "--staged" "--worktree" "--")
                                      files)
                         (lambda (_)
                           (arc-self--git
                            repo (append (list "commit" "-q" "-m"
                                               (format "Revert \"%s\"" (car (split-string msg "\n")))
                                               "-m" (format "This reverts commit %s: %s." sha text)
                                               "--")
                                         files)
                            (lambda (_)
                              (arc-self--reload files)
                              (if daemon
                                  (arc-self--reload-daemon files (lambda (err _) (funcall done err)))
                                (funcall done nil)))
                            by-hand))
                         by-hand)))
                    by-hand)))
               by-hand)))))
    (when (or (memq (arc-session-status session) '(working needs-you))
              (plist-get state :taking) (plist-get state :applying))
      (user-error "Wait until the session is idle before applying"))
    (unless (arc-chat--proposal-applicable-p entry)
      (user-error "This proposal cannot be applied"))
    ;; Built first, so nothing that can signal runs between staging and committing.
    (setq msg (arc-self--commit-message session entry))
    (plist-put state :applying t)
    (setq patch (make-temp-file "arc-self-" nil ".patch" (plist-get entry :diff)))
    (arc-self--git
     repo '("rev-parse" "HEAD")
     (lambda (head)
       (if (not (equal (string-trim head) (plist-get (plist-get entry :verdict) :head)))
           ;; The verdict holds only for the checkout it was gated on, so
           ;; forgetting the gated diff makes the next idle turn gate it again.
           (progn (plist-put state :last nil)
                  (funcall finish nil nil "The checkout moved since this proposal was gated; \
end another turn to gate it again"))
         (arc-self--git
          repo (append '("status" "--porcelain" "--") files)
          (lambda (dirty)
            (if (not (string-empty-p dirty))
                (funcall finish nil nil (format "Not applied: %s has uncommitted changes to %s"
                                                repo (string-join files ", ")))
              (arc-self--git
               repo (list "apply" "--index" patch)
               (lambda (_)
                 (arc-self--git
                  repo (append (list "commit" "-q" "-m" msg "--")
                               files)
                  (lambda (_)
                    (arc-self--git
                     repo '("rev-parse" "HEAD")
                     (lambda (out)
                       (let* ((sha (string-trim out))
                              (err (arc-self--reload files)))
                         (if err
                             (funcall undo sha err nil)
                           (arc-self--reload-daemon
                            files
                            (lambda (err notice)
                              (if err
                                  (funcall undo sha err t)
                                (arc-session-update-entry session entry-id (list :applied sha))
                                (funcall finish "applied" (concat "sha " sha)
                                         (format "Applied as %s and reloaded: %s"
                                                 sha (string-join files ", ")))
                                (when notice (arc-self--notice session notice))
                                (arc-self--reset-worktree session entry sha)))))))
                     fail))
                  (lambda (err)
                    (arc-self--git repo (list "apply" "-R" "--index" patch)
                                   (lambda (_) (funcall fail err))
                                   (lambda (e) (funcall fail (format "%s; undoing the patch: %s" err e)))))))
               fail)))
          fail)))
     fail)))

(defun arc-self--commit-message (session entry)
  "The commit message for SESSION's proposal ENTRY, which carries its verdict."
  (let* ((v (plist-get entry :verdict))
         (before (plist-get v :before))
         (after (plist-get v :after)))
    (concat "self: " (string-remove-prefix "self: " (arc-session-title session)) "\n\n"
            (format "Proposal from ARC session %s, journal row %s.\n"
                    (arc-session-id session) (plist-get v :journal))
            (format "Gate: static %s, test %s, score %s.\n"
                    (plist-get v :static) (plist-get v :test)
                    (if (and before after)
                        (format "%s -> %s" (arc-loop--primary before) (arc-loop--primary after))
                      "n/a"))
            (and (equal (plist-get v :status) "needs-you")
                 "Approved by hand: it changes an existing test.\n"))))

(defun arc-self--reload-form (file)
  "The form that loads FILE from the checkout, or unloads its feature when deleted."
  (let ((path (expand-file-name file (arc-self-repository)))
        (feature (intern (file-name-sans-extension file))))
    (if (file-exists-p path)
        `(load ,path nil t t)
      `(when (featurep ',feature) (unload-feature ',feature t)))))

(defun arc-self--reload (files)
  "Reload the root-level `.el' FILES in this Emacs.
Return nil, or the first error message; an error does not stop the rest."
  (let (first)
    (dolist (file files first)
      (when (string-match-p "\\`[^/]+\\.el\\'" file)
        (condition-case err
            (eval (arc-self--reload-form file) t)
          (error (setq first (or first (format "%s: %s" file (error-message-string err))))))))))

(defun arc-self--reload-daemon (files callback)
  "Reload the retrieval files among FILES in the `arc' daemon.
Call CALLBACK with an error message or nil, and a notice or nil."
  (let ((retrieval (cl-remove-if-not (lambda (f) (arc-loop-retrieval-p (list f))) files)))
    (cond
     ((null retrieval) (funcall callback nil nil))
     ((not (server-running-p "arc"))
      (funcall callback nil "The arc daemon is not running; it loads the checkout when it starts"))
     (t
      (arc-loop--start
       "self-daemon"
       (append arc-self-daemon-command
               (list (prin1-to-string
                      `(progn ,@(mapcar #'arc-self--reload-form retrieval) t))))
       (lambda (exit output)
         (funcall callback
                  (unless (zerop exit)
                    (format "the arc daemon's reload exited %d: %s" exit (string-trim output)))
                  nil)))))))

(defun arc-self--reset-worktree (session entry sha)
  "Reset SESSION's worktree to SHA, unless it changed since ENTRY was proposed."
  (let ((state (arc-self--state session))
        (wt (arc-session-project session))
        (left (lambda (why)
                (arc-self--taken session nil)
                (arc-self--notice session (concat why "; the worktree was left as is")))))
    (if (plist-get state :taking)
        (arc-self--notice session "The worktree is being read; it was left as is")
      ;; Held as a take, so a turn that ends meanwhile waits for it.
      (plist-put state :taking t)
      (arc-self--worktree-diff
       wt
       (lambda (diff)
         (if (not (equal diff (plist-get entry :diff)))
             (funcall left "The worktree has newer changes")
           (arc-self--git wt (list "reset" "-q" "--hard" sha)
                          (lambda (_) (arc-self--taken session nil))
                          left)))
       left))))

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
      ('apply (arc-self-apply session entry-id))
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
