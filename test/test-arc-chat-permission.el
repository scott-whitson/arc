;;; test-arc-chat-permission.el --- ARC's permission menu -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; The menu itself is a Transient; these tests stub `transient-setup' and
;; record what it was asked to open, then call the menu's suffixes as its
;; keys would.  The window checks run where batch Emacs has windows: the
;; initial frame, split in two.

;;; Code:

(require 'ert)
(add-to-list 'load-path (expand-file-name ".." (file-name-directory
                                                (or load-file-name buffer-file-name))))
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'cl-lib)
(require 'arc-chat)
(require 'arc-chat-permission)
(require 'arc-test-helpers)
(require 'arc-chat-parity)

(defvar achat-perm--shell-root (make-temp-file "arc-chat-perm-shell" t)
  "Scratch `arc-shell-root-path', so no input ring reaches the real one.")

(defvar achat-perm--opened nil
  "The requests the stubbed menu opened for, newest first.")

(defun achat-perm--flush ()
  "Run the timers the menu's checks were deferred to."
  (accept-process-output nil 0.01))

(defmacro achat-perm--with (mode sessions &rest body)
  "Run BODY with `arc-chat-permission-mode' MODE and SESSIONS chat buffers.
SESSIONS is a list of (SESSION BACKEND BUFFER) variable triples.  The
selected window shows none of the buffers; `transient-setup' is stubbed."
  (declare (indent 2))
  `(let* ((arc-session-events-functions nil)
          (window-selection-change-functions nil)
          (transient-exit-hook nil)
          (arc-shell-root-path achat-perm--shell-root)
          (arc-chat--stream-render-interval nil)
          (arc-chat-permission--queue nil)
          (achat-perm--opened nil)
          ,@(apply #'append
                   (mapcar (lambda (vars)
                             `((,(cadr vars) (make-arc-test-backend))
                               (,(car vars) (let ((s (arc-session-create ,(cadr vars) "/proj" "t")))
                                              (setf (arc-session-status s) 'working)
                                              s))
                               (,(caddr vars) (arc-chat-open ,(car vars)))))
                           sessions)))
     (cl-letf (((symbol-function 'transient-setup)
                (lambda (&rest _) (push arc-chat-permission--current achat-perm--opened))))
       (save-window-excursion
         (delete-other-windows)
         (switch-to-buffer (get-buffer-create "*achat-perm-other*"))
         (unwind-protect
             (progn (arc-chat-permission-mode ,(if mode 1 -1)) ,@body)
           (arc-chat-permission-mode -1)
           ,@(mapcar (lambda (vars) `(when (buffer-live-p ,(caddr vars))
                                       (kill-buffer ,(caddr vars))))
                     sessions))))))

(defconst achat-perm--options
  [(:optionId "allow" :name "Allow" :kind "allow_once")
   (:optionId "reject" :name "Reject" :kind "reject_once")
   (:optionId "always" :name "Always allow" :kind "allow_always")])

(defun achat-perm--ask (session &optional title)
  "Ask SESSION's permission to run ls, titled TITLE."
  (arc-session-request-permission
   session (list :request 'r1 :title (or title "Run ls") :options achat-perm--options
                 :toolCall `(:toolCallId ,(or title "t1") :title ,(or title "Run ls")
                             :kind "execute" :rawInput (:command "ls")))))

(defun achat-perm--answers (backend)
  "Return BACKEND's answers, oldest first."
  (mapcar (lambda (args) (nth 2 args)) (arc-test-backend-methods backend 'answer)))

(defun achat-perm--reminders (buffer)
  "Return the after-strings of BUFFER's reminder overlays."
  (with-current-buffer buffer
    (delq nil (mapcar (lambda (o) (and (overlay-get o 'arc-chat-permission)
                                       (overlay-get o 'after-string)))
                      (overlays-in (point-min) (point-max))))))

(defun achat-perm--select (buffer)
  "Show BUFFER in a new window, select it and run the selection hook."
  (select-window (split-window))
  (switch-to-buffer buffer)
  (run-hook-with-args 'window-selection-change-functions (selected-frame))
  (achat-perm--flush))

(ert-deftest achat-perm-menu-not-unselected ()
  ;; Review Focus 5: a request whose buffer shows only in another window
  ;; opens nothing and moves no focus.
  (achat-perm--with t ((s b buf))
    (let ((selected (selected-window))
          (other (split-window)))
      (set-window-buffer other buf)
      (achat-perm--ask s)
      (achat-perm--flush)
      (run-hook-with-args 'window-selection-change-functions (selected-frame))
      (run-hooks 'transient-exit-hook)
      (achat-perm--flush)
      (should-not achat-perm--opened)
      (should (eq (selected-window) selected))
      (should (equal (length arc-chat-permission--queue) 1)))))

(ert-deftest achat-perm-opens-on-select ()
  (achat-perm--with t ((s b buf))
    (achat-perm--ask s)
    (achat-perm--flush)
    (should-not achat-perm--opened)
    (achat-perm--select buf)
    (should (equal (length achat-perm--opened) 1))
    (should (eq (car achat-perm--opened) (car arc-chat-permission--queue)))
    (should (equal (arc-chat-permission--summary (car achat-perm--opened))
                   "Run ls (execute): ls"))
    ;; The card is drawn without its buttons, with its frame and title.
    (with-current-buffer buf
      (let ((text (buffer-substring-no-properties (point-min) (point-max))))
        (should (string-match-p "⚠ Tool Permission ⚠" text))
        (should-not (string-match-p "Allow (y)" text))))
    ;; y answers once, through the session.
    (arc-chat-permission-allow)
    (should (equal (achat-perm--answers b) '(allow)))
    (should-not arc-chat-permission--queue)))

(ert-deftest achat-perm-queue-order ()
  (achat-perm--with t ((s1 b1 buf1) (s2 b2 buf2))
    (achat-perm--ask s1 "First")
    (achat-perm--ask s2 "Second")
    (should (equal (mapcar #'arc-chat-permission--item-session arc-chat-permission--queue)
                   (list s1 s2)))
    ;; Answering anywhere, here through the session, leaves the queue.
    (with-current-buffer buf1 (arc-chat-allow))
    (should (equal (mapcar #'arc-chat-permission--item-session arc-chat-permission--queue)
                   (list s2)))
    ;; A session's next request joins the end of the queue.
    (achat-perm--ask s1 "Third")
    (should (equal (mapcar #'arc-chat-permission--item-session arc-chat-permission--queue)
                   (list s2 s1)))
    ;; A session that ends drops its requests.
    (arc-session-end s2)
    (should (equal (mapcar #'arc-chat-permission--item-session arc-chat-permission--queue)
                   (list s1)))
    (achat-perm--select buf1)
    (should (equal (arc-chat-permission--summary (car achat-perm--opened))
                   "Third (execute): ls"))))

(ert-deftest achat-perm-defer-overlay ()
  (achat-perm--with t ((s b buf))
    (achat-perm--ask s)
    (achat-perm--select buf)
    (should (equal (length achat-perm--opened) 1))
    (arc-chat-permission-defer)
    ;; The transient's exit re-checks; a deferred request stays closed.
    (run-hooks 'transient-exit-hook)
    (achat-perm--flush)
    (should (equal (length achat-perm--opened) 1))
    (let ((reminders (achat-perm--reminders buf)))
      (should (equal (length reminders) 1))
      (should (string-match-p "C-c C-p" (car reminders)))
      (should-not (string-match-p "\n." (string-trim (car reminders)))))
    ;; The reminder survives a redraw of the card.
    (arc-session-add-entry s '(:type tool :toolCallId "t1" :title "Run ls" :kind "execute"
                               :status "pending"))
    (should (equal (length (achat-perm--reminders buf)) 1))
    ;; C-c C-p reopens it; answering removes the reminder.
    (with-current-buffer buf
      (should (eq (key-binding (kbd "C-c C-p")) #'arc-chat-permission-menu-open))
      (call-interactively #'arc-chat-permission-menu-open))
    (should (equal (length achat-perm--opened) 2))
    (arc-chat-permission-always)
    (should (equal (achat-perm--answers b) '(always)))
    (should-not (achat-perm--reminders buf))
    (should-not arc-chat-permission--queue)))

(ert-deftest achat-perm-inline-answer-clears-reminder ()
  (achat-perm--with t ((s b buf))
    (achat-perm--ask s)
    (achat-perm--select buf)
    (arc-chat-permission-defer)
    (should (achat-perm--reminders buf))
    (with-current-buffer buf (arc-chat-allow))
    (should-not (achat-perm--reminders buf))
    (should-not arc-chat-permission--queue)))

(ert-deftest achat-perm-reject-cancels ()
  (achat-perm--with t ((s b buf))
    (achat-perm--ask s)
    (achat-perm--select buf)
    (arc-chat-permission-reject)
    (should (equal (achat-perm--answers b) '(deny)))
    (should (arc-test-backend-methods b 'cancel))
    (should-not arc-chat-permission--queue)))

(ert-deftest achat-perm-menu-keys ()
  (dolist (key '("y" "!" "n" "v" "q"))
    (should (transient-get-suffix 'arc-chat-permission-menu key))))

(ert-deftest achat-perm-view-only-with-diffs ()
  (achat-perm--with t ((s b buf))
    (achat-perm--ask s)
    (achat-perm--select buf)
    (should-not (arc-chat-permission--diffs-p))
    (arc-chat-permission-allow)
    (arc-session-request-permission
     s (list :request 'r2 :title "Write a.el" :options achat-perm--options
             :toolCall '(:toolCallId "w1" :title "Write a.el" :kind "edit"
                         :content [(:type "diff" :path "/proj/a.el"
                                    :oldText "old\n" :newText "new\n")])))
    (achat-perm--flush)
    (should (equal (arc-chat-permission--summary (car achat-perm--opened))
                   "Write a.el (edit)"))
    (should (arc-chat-permission--diffs-p))
    (arc-chat-permission-view)
    (with-current-buffer (window-buffer (selected-window))
      (unwind-protect
          (should (derived-mode-p 'arc-diff-mode))
        (arc-diff-kill-buffer (current-buffer))))))

;;;; Ruling R10: point goes to the buttons when the menu is off

(ert-deftest achat-perm-off-jumps-to-buttons ()
  (achat-perm--with nil ((s b buf))
    (select-window (split-window))
    (switch-to-buffer buf)
    (goto-char (point-min))
    (achat-perm--ask s)
    ;; On the first button's own character, as agent-shell's jump.
    (should (looking-back (regexp-quote "[ Allow (") (line-beginning-position)))
    (should (eq (window-point) (point)))
    (should-not achat-perm--opened)
    ;; After the answer, with no buttons left, point goes to the end.
    (goto-char (point-min))
    (arc-chat-allow)
    (should (equal (point) (point-max)))))

(ert-deftest achat-perm-off-no-jump-unselected ()
  (achat-perm--with nil ((s b buf))
    (let ((selected (selected-window))
          (other (split-window)))
      (set-window-buffer other buf)
      (set-window-point other 1)
      (achat-perm--ask s)
      (should (eq (selected-window) selected))
      (should (equal (window-point other) 1)))))

(ert-deftest achat-perm-on-no-jump ()
  (achat-perm--with t ((s b buf))
    (select-window (split-window))
    (switch-to-buffer buf)
    (goto-char (point-min))
    (achat-perm--ask s)
    (should (equal (point) (point-min)))))

;;;; The card without its buttons

(defun achat-perm--golden-file ()
  (expand-file-name "golden/chat/permission-menu-pending.eld"
                    (file-name-directory (locate-library "arc-chat-parity"))))

(defun achat-perm--capture ()
  "Return ARC's pending permission card, drawn with the menu on."
  (let ((arc-chat-permission-mode t))
    (arc-chat-parity-arc "permission-pending")))

(defun achat-perm-write-golden ()
  "Write ARC's golden of the card drawn with the menu on.
agent-shell has no such state, so the golden is ARC's own."
  (with-temp-file (achat-perm--golden-file)
    (let ((print-length nil) (print-level nil) (print-escape-newlines nil))
      (insert ";; Generated by `achat-perm-write-golden' from ARC.  Do not edit.\n")
      (pp (map-delete (achat-perm--capture) :visible-markers) (current-buffer)))))

(ert-deftest achat-perm-card-matches-golden ()
  (let ((golden (with-temp-buffer
                  (insert-file-contents (achat-perm--golden-file))
                  (read (current-buffer))))
        (actual (achat-perm--capture)))
    (should-not (plist-get actual :visible-markers))
    (dolist (key '(:text :header :faces :invisible))
      (should (equal (plist-get actual key) (plist-get golden key))))
    ;; Against agent-shell's own card, only the row of buttons is gone.
    (should (equal (plist-get golden :text)
                   (replace-regexp-in-string
                    "\n\n\n    \\[ View (v) \\][^\n]*" ""
                    (plist-get (arc-chat-parity-read-golden "permission-pending") :text))))))

(provide 'test-arc-chat-permission)
;;; test-arc-chat-permission.el ends here
