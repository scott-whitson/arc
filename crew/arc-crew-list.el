;;; arc-crew-list.el --- One view of a crew: members, status and work -*- lexical-binding: t; -*-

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

;; `arc-crew-list' shows a project's crew in one buffer: every
;; member with its live session status (from `agent-shell-status', the
;; same source agent-shell uses) next to the items it owns and their
;; state, plus items waiting on the human.  RET goes to a member's
;; session, d answers a parked item, n creates one, o opens the queue
;; file, g refreshes.  It refreshes itself when the queue changes or a
;; member's status may have changed -- no timer.

;;; Code:

(require 'seq)
(require 'subr-x)
(require 'tabulated-list)
(require 'arc-crew)

(defconst arc-crew-list--status-labels
  '((working "◐" "working")
    (blocked "◉" "blocked")
    (stuck "◌" "stuck")
    (ready "●" "ready")
    (not-running "○" "not running"))
  "Icon and label for each member status.")

(defvar-local arc-crew-list--root nil
  "The project root this list shows.")

(defun arc-crew-list--member-status (member root)
  "Return MEMBER's status in ROOT's crew as a symbol."
  (let ((buffer (arc-crew--member-buffer member root)))
    (cond
     ((not buffer) 'not-running)
     ((arc-crew--member-stuck buffer) 'stuck)
     (t
      (pcase (condition-case nil (agent-shell-status :shell-buffer buffer) (error nil))
        ('busy 'working)
        ('blocked 'blocked)
        (_ 'ready))))))

(defun arc-crew-list--open-p (item)
  "Non-nil when ITEM still needs someone."
  (member (plist-get item :state) '("PENDING" "ACTIVE" "PARKED")))

(defun arc-crew-list--rows (root &optional all-items)
  "Return the rows for ROOT's crew as plists (:member :status :item).
One row per open item, and one for each member who owns none; the
human's items last.  Items owned by a name that is no longer a role are
kept, so nothing open is hidden.  ALL-ITEMS, when given, is ROOT's
queue as already read, so a caller on a timer need not reread it."
  (let* ((items (seq-filter #'arc-crew-list--open-p
                            (or all-items (arc-crew-queue-list root))))
         (members (append (remove "human" (arc-crew-members root)) (list "human")))
         rows)
    (dolist (member members)
      (let ((status (unless (equal member "human")
                      (arc-crew-list--member-status member root)))
            (owned (seq-filter (lambda (item) (equal (plist-get item :owner) member)) items)))
        (if owned
            (dolist (item owned) (push (list :member member :status status :item item) rows))
          (unless (equal member "human")
            (push (list :member member :status status :item nil) rows)))))
    (dolist (item items)
      (unless (member (plist-get item :owner) members)
        (push (list :member (plist-get item :owner) :status nil :item item) rows)))
    (nreverse rows)))

(defun arc-crew-list--closed-count (root)
  "Return how many of ROOT's items are closed."
  (seq-count (lambda (item) (not (arc-crew-list--open-p item)))
             (arc-crew-queue-list root)))

(defun arc-crew-list--entry (row)
  "Return the `tabulated-list-entries' element for ROW."
  (let* ((item (plist-get row :item))
         (state (plist-get item :state))
         (label (assq (plist-get row :status) arc-crew-list--status-labels))
         (urgent (or (equal state "PARKED") (eq (plist-get row :status) 'blocked))))
    (list row
          (vector (or (nth 1 label) " ")
                  (plist-get row :member)
                  (let ((text (or (nth 2 label) "")))
                    (if (eq (plist-get row :status) 'blocked) (propertize text 'face 'warning) text))
                  (if state (propertize state 'face (if urgent 'warning 'default)) "—")
                  (concat (or (plist-get item :title) "")
                          (if (equal state "PARKED") (propertize "  ← decide" 'face 'warning) ""))
                  (or (plist-get item :id) "")))))

(defun arc-crew-list--refresh ()
  "Recompute the current list's rows."
  (when arc-crew-list--root
    (setq tabulated-list-entries
          (mapcar #'arc-crew-list--entry (arc-crew-list--rows arc-crew-list--root)))
    (setq mode-line-process
          (format " %d closed" (arc-crew-list--closed-count arc-crew-list--root)))))

(defvar-keymap arc-crew-list-mode-map
  :parent tabulated-list-mode-map
  "RET" #'arc-crew-list-goto
  "d" #'arc-crew-list-decide
  "n" #'arc-crew-list-new
  "o" #'arc-crew-list-open)

(define-derived-mode arc-crew-list-mode tabulated-list-mode "Crew"
  "Major mode listing a crew's members, their status and their work.
\\{arc-crew-list-mode-map}"
  (setq tabulated-list-format
        [("" 1 nil) ("Member" 26 t) ("Status" 12 t) ("State" 8 t) ("Item" 44 nil) ("Id" 20 nil)])
  (setq tabulated-list-padding 1)
  (add-hook 'tabulated-list-revert-hook #'arc-crew-list--refresh nil t)
  (tabulated-list-init-header))

;;;###autoload
(defun arc-crew-list (root)
  "Show the crew of the project at ROOT: members, status and work.
Returns the list buffer."
  (interactive (list (arc-crew--read-root "Crew: ")))
  (let* ((root (arc-crew--normal-root root))
         (buffer (get-buffer-create (format "*crew: %s*" (arc-crew-project-name root)))))
    (with-current-buffer buffer
      (unless (derived-mode-p 'arc-crew-list-mode) (arc-crew-list-mode))
      (setq arc-crew-list--root root)
      (arc-crew-list--refresh)
      (tabulated-list-print t))
    (when (called-interactively-p 'interactive) (pop-to-buffer buffer))
    buffer))

(defun arc-crew-list--row-at-point ()
  "Return the row at point, or fail."
  (or (tabulated-list-get-id) (user-error "No crew row here")))

(defun arc-crew-list-goto ()
  "Go to the session of the member on this row."
  (interactive)
  (let* ((row (arc-crew-list--row-at-point))
         (member (plist-get row :member))
         (buffer (and (not (equal member "human"))
                      (arc-crew--member-buffer member arc-crew-list--root))))
    (if buffer
        (pop-to-buffer buffer)
      (user-error "%s has no running session; M-x arc-crew-start" member))))

(defun arc-crew-list-decide ()
  "Answer the parked item on this row."
  (interactive)
  (let ((item (plist-get (arc-crew-list--row-at-point) :item)))
    (unless (equal (plist-get item :state) "PARKED")
      (user-error "Nothing on this row is waiting for a decision"))
    (arc-crew-decide-item arc-crew-list--root (plist-get item :id))))

(defun arc-crew-list-new ()
  "Create an item for this list's crew."
  (interactive)
  (let ((default-directory arc-crew-list--root))
    (call-interactively #'arc-crew-new)))

(defun arc-crew-list-open ()
  "Open this list's queue file."
  (interactive)
  (arc-crew-open arc-crew-list--root))

(defun arc-crew-list--refresh-root (root &rest _)
  "Refresh every crew list showing ROOT."
  (let ((root (arc-crew--normal-root root)))
    (dolist (buffer (buffer-list))
      (when (and (eq (buffer-local-value 'major-mode buffer) 'arc-crew-list-mode)
                 (equal (buffer-local-value 'arc-crew-list--root buffer) root))
        (with-current-buffer buffer
          (arc-crew-list--refresh)
          (tabulated-list-print t))))))

(add-hook 'arc-crew-changed-hook #'arc-crew-list--refresh-root)
(add-hook 'arc-crew-session-changed-hook #'arc-crew-list--refresh-root)

;;; Health: one dot for the whole crew

(defface arc-crew-health-working '((t :foreground "#4caf50"))
  "Face of the health dot when the crew is working and nothing is stuck."
  :group 'arc-crew)

(defface arc-crew-health-attention '((t :inherit warning))
  "Face of the health dot when something waits on you."
  :group 'arc-crew)

(defface arc-crew-health-stalled '((t :inherit error))
  "Face of the health dot when open work is not moving."
  :group 'arc-crew)

(defface arc-crew-health-idle '((t :inherit shadow))
  "Face of the health dot when the crew is running and has nothing open."
  :group 'arc-crew)

(defconst arc-crew--health-rank '(stalled attention working idle)
  "Health states, worst first.")

(defcustom arc-crew-run-regexp "scripts/check\\.sh"
  "Regexp matching the command line of a long run a member waits on.
A member that starts a gate run and goes idle until it finishes is not
stuck: while a process matching this regexp runs in the member's working
directory, the member counts as working."
  :type 'regexp
  :group 'arc-crew)

(defcustom arc-crew-run-claim-regexp "\\bgate running\\b"
  "Regexp an item's checkpoint matches when its owner waits on a run.
When the owner is idle, no run is alive in its directory, and the
checkpoint still matches, the run died without a result: the crew is
stalled, and the health says which item."
  :type 'regexp
  :group 'arc-crew)

(defvar arc-crew-runs-function #'arc-crew--live-runs
  "Function of ROOT returning live runs as an alist (MEMBER . DESCRIPTION).")

(defun arc-crew--process-cwd (pid)
  "The working directory of process PID, or nil where it cannot be read."
  (ignore-errors (file-name-as-directory (file-truename (format "/proc/%d/cwd" pid)))))

(defun arc-crew--live-runs (root)
  "Live runs in ROOT's members' directories, as (MEMBER . DESCRIPTION).
A run is a process whose command line matches `arc-crew-run-regexp'
and whose working directory is the member's own, or below it."
  (let ((dirs (delq nil (mapcar (lambda (buffer)
                                  (let ((dir (buffer-local-value 'default-directory buffer)))
                                    (and dir (cons (buffer-local-value 'arc-crew--member buffer)
                                                   (file-name-as-directory (file-truename dir))))))
                                (arc-crew--member-buffers root))))
        runs)
    (when dirs
      (dolist (pid (list-system-processes))
        (let* ((attrs (process-attributes pid))
               (args (alist-get 'args attrs)))
          (when (and args (string-match-p arc-crew-run-regexp args))
            (let* ((cwd (arc-crew--process-cwd pid))
                   (owner (and cwd (seq-find (lambda (d) (string-prefix-p (cdr d) cwd)) dirs))))
              (when (and owner (not (assoc (car owner) runs)))
                (let ((etime (alist-get 'etime attrs)))
                  (push (cons (car owner)
                              (format "run in progress, %d min"
                                      (if etime (/ (truncate (float-time etime)) 60) 0)))
                        runs))))))))
    runs))

(defvar arc-crew-waiting-function nil
  "Function of ROOT returning the (REF . STAGE) pairs waiting on the human.
Set by `arc-crew-board' when it loads; nil means no stages.")

(defun arc-crew-health (root &optional all-items)
  "Return the health of ROOT's crew as (STATE . REASON).
STATE is, worst first:
  `stalled'   a member is stuck (see `arc-crew--member-stuck'),
              an open item's owner is not running, an item's checkpoint
              says a run is in progress and none is alive, or there is
              open work, no member is working and no run is alive;
  `attention' something waits on the human: a parked item, an item the
              human owns, a member blocked on a prompt, or -- when no
              member is working -- merged work at a stage the human owns;
  `working'   at least one member is working, or a member's run (see
              `arc-crew-run-regexp') is alive, and nothing above
              holds;
  `idle'      members are running and nothing is open.
REASON is one line saying why.  ALL-ITEMS is as for
`arc-crew-list--rows'."
  (let* ((rows (arc-crew-list--rows root all-items))
         (stuck (seq-filter (lambda (r) (eq (plist-get r :status) 'stuck)) rows))
         (open (seq-filter (lambda (r) (plist-get r :item)) rows))
         (member-rows (seq-remove (lambda (r) (equal (plist-get r :member) "human")) rows))
         (status-of (lambda (name)
                      (plist-get (seq-find (lambda (r) (equal (plist-get r :member) name)) member-rows)
                                 :status)))
         (working (delete-dups (mapcar (lambda (r) (plist-get r :member))
                                       (seq-filter (lambda (r) (eq (plist-get r :status) 'working))
                                                   member-rows))))
         (blocked (delete-dups (mapcar (lambda (r) (plist-get r :member))
                                       (seq-filter (lambda (r) (eq (plist-get r :status) 'blocked))
                                                   member-rows))))
         (orphaned (seq-filter (lambda (r)
                                 (let ((owner (plist-get r :member)))
                                   (and (not (equal owner "human"))
                                        (memq (funcall status-of owner) '(not-running nil)))))
                               open))
         (yours (seq-filter (lambda (r)
                              (or (equal (plist-get (plist-get r :item) :state) "PARKED")
                                  (equal (plist-get r :member) "human")))
                            open))
         (crew-work (seq-remove (lambda (r) (equal (plist-get r :member) "human")) open))
         (title (lambda (r) (plist-get (plist-get r :item) :title)))
         (runs (ignore-errors (funcall arc-crew-runs-function root)))
         (running (seq-remove (lambda (run) (member (car run) working)) runs))
         (dead-run (seq-find (lambda (r)
                               (let ((owner (plist-get r :member))
                                     (checkpoint (plist-get (plist-get r :item) :checkpoint)))
                                 (and checkpoint
                                      (string-match-p arc-crew-run-claim-regexp checkpoint)
                                      (not (member owner working))
                                      (not (assoc owner runs)))))
                             crew-work))
         (at-stage (and arc-crew-waiting-function
                        (ignore-errors (funcall arc-crew-waiting-function root)))))
    (cond
     (stuck
      (let* ((name (plist-get (car stuck) :member))
             (buffer (arc-crew--member-buffer name root)))
        (cons 'stalled (format "%s %s" name (or (and buffer (arc-crew--member-stuck buffer))
                                                 "is stuck")))))
     (orphaned
      (cons 'stalled (format "%s is owned by %s, which is not running"
                             (funcall title (car orphaned)) (plist-get (car orphaned) :member))))
     (dead-run
      (cons 'stalled (format "%s: %s says a run is in progress, but none is alive"
                             (funcall title dead-run) (plist-get dead-run :member))))
     ((and crew-work (not working) (not running) (not blocked) (not yours))
      (cons 'stalled (format "%d open item%s and no member is working"
                             (length crew-work) (if (cdr crew-work) "s" ""))))
     ((or yours blocked)
      (cons 'attention
            (string-join
             (delq nil (list (and yours (format "%d waiting on you" (length yours)))
                             (and blocked (format "%s blocked" (string-join blocked ", ")))))
             "; ")))
     ((and at-stage (not working) (not running))
      (cons 'attention
            (format "%d waiting on you at a stage: %s"
                    (length at-stage)
                    (mapconcat (lambda (w) (format "%s %s" (car w) (cdr w))) at-stage ", "))))
     ((or working running)
      (cons 'working
            (string-join
             (append (and working (list (format "%s working" (string-join working ", "))))
                     (mapcar (lambda (run) (format "%s %s" (car run) (cdr run))) running))
             "; ")))
     (t (cons 'idle "running, nothing open")))))

(defvar arc-crew--health-cache nil
  "Alist of (ROOT MTIME . ITEMS): each queue as last read, by file time.")

(defun arc-crew--cached-items (root)
  "ROOT's queue items, reread only when its file has changed."
  (let* ((file (arc-crew-queue-file root))
         (mtime (file-attribute-modification-time (file-attributes file)))
         (hit (assoc root arc-crew--health-cache)))
    (if (and hit (equal (cadr hit) mtime))
        (cddr hit)
      (let ((items (and mtime (arc-crew-queue-list root))))
        (setf (alist-get root arc-crew--health-cache nil nil #'equal)
              (cons mtime items))
        items))))

(declare-function arc-crew-board "arc-crew-board")

(defun arc-crew--open-board (root)
  "Open the board for ROOT's crew: the overview the dot stands for."
  (require 'arc-crew-board)
  (arc-crew-board root))

;;;###autoload
(defun arc-crew-status-segment ()
  "Return a dot for every running crew's worst health, or nil if none is running.
For a status bar: the queue is reread only when its file changes, so
calling this every few seconds costs a stat per crew.  Hovering names
the reason; clicking opens the board.  Never signals."
  (condition-case nil
      (when-let* ((roots (arc-crew--running-roots)))
        (let* ((healths (mapcar (lambda (root)
                                  (cons root (arc-crew-health
                                              root (arc-crew--cached-items root))))
                                roots))
               (worst (car (seq-sort-by (lambda (h) (seq-position arc-crew--health-rank
                                                                   (cadr h)))
                                        #'< healths)))
               (state (cadr worst))
               (map (make-sparse-keymap)))
          (define-key map [tab-bar mouse-1]
                      (lambda () (interactive) (arc-crew--open-board (car worst))))
          (define-key map [mode-line mouse-1]
                      (lambda () (interactive) (arc-crew--open-board (car worst))))
          (propertize "●"
                      'face (intern (format "arc-crew-health-%s" state))
                      'help-echo (mapconcat (lambda (h)
                                              (format "crew %s: %s"
                                                      (arc-crew-project-name (car h))
                                                      (cddr h)))
                                            healths "\n")
                      'local-map map
                      'mouse-face 'highlight)))
    (error nil)))

(provide 'arc-crew-list)
;;; arc-crew-list.el ends here
