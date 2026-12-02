;;; arc-chat-completion.el --- Completion support for arc-chat. -*- lexical-binding: t; -*-

;; Copyright (C) 2024 Alvaro Ramirez

;; Author: Alvaro Ramirez https://xenodium.com
;; URL: https://github.com/xenodium/agent-shell

;; This package is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation; either version 3, or (at your option)
;; any later version.

;; This package is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with GNU Emacs.  If not, see <https://www.gnu.org/licenses/>.
;; Copied into ARC from agent-shell 20261120.1305, agent-shell-completion.el, and renamed.

;;; Commentary:
;;
;; Report issues at https://github.com/xenodium/agent-shell/issues
;;
;; ✨ Please support this work https://github.com/sponsors/xenodium ✨

;;; Code:

(require 'comint)
(require 'map)
(require 'arc-session)

(declare-function arc-chat--file-mention "arc-chat")
(declare-function arc-chat--live-prompt-p "arc-chat")
(declare-function arc--project-files "arc-chat")

(defvar arc-chat--session)
(defvar arc-chat-queue-setup-minibuffer-functions)

(defcustom arc-file-completion-enabled t
  "Non-nil pops project file completion as @ is typed.

@ completion is available via \\[completion-at-point] either way.  This
only decides whether typing @ pops it up automatically, which can be
slow in large projects."
  :type 'boolean
  :group 'arc)

(defcustom arc-command-completion-enabled t
  "Non-nil pops agent command completion as / is typed.

/ only pops at the start of the input, where agents recognize commands.
/ completion is available via \\[completion-at-point] either way."
  :type 'boolean
  :group 'arc)

(defun arc--completion-bounds (char-class trigger-char)
  "Find completion bounds for CHAR-CLASS, if TRIGGER-CHAR precedes them.
Returns alist with :start and :end if TRIGGER-CHAR is found before
the word, nil otherwise."
  (save-excursion
    (when-let* ((end (progn (skip-chars-forward char-class) (point)))
                (start (progn (skip-chars-backward char-class) (point)))
                ((eq (char-before start) trigger-char))
                ((or (= start (1+ (line-beginning-position)))
                     (memq (char-before (1- start)) '(?\s ?\t ?\n)))))
      `((:start . ,start) (:end . ,end)))))

(defun arc-chat-completion--input-start ()
  "Return the position where the prompt input being composed begins.
Handles the shell's live comint prompt, the viewport's compose buffer
and the minibuffer reading a queued prompt.  Falls back to `point-min',
which includes a stale prompt with agent output streaming below it.

With the shell buffer ending in `Claude> hello', where the prompt
`Claude> ' ends at position 30 and the typed `hello' occupies 30 to 35,
returns 30."
  (cond
   ((minibufferp)
    (minibuffer-prompt-end))
   ((derived-mode-p 'arc-viewport-edit-mode)
    (point-min))
   ((and (derived-mode-p 'comint-mode)
         comint-last-prompt
         (arc-chat--live-prompt-p)
         (>= (point) (cdr comint-last-prompt)))
    (marker-position (cdr comint-last-prompt)))
   (t
    (point-min))))

(defun arc-chat-completion--command-start-p (position)
  "Non-nil when a / typed at POSITION starts a slash command.
Agents only recognize a slash command as the very first character of a
message, so nothing at all may precede POSITION in the input being
composed.

With the shell buffer ending in `Claude> hello ', where the typed input
occupies 30 to 36: a / typed right after the prompt (POSITION 30)
returns non-nil, while one typed after `hello ' (POSITION 36) returns
nil."
  (= position (arc-chat-completion--input-start)))

(defun arc--capf-exit-with-space (_string status)
  "Insert space after completion, if STATUS is `finished'.

Other statuses mean the user may keep typing (`sole' and `exact' arrive
from UIs like Corfu and Company while candidates still match)."
  (when (eq status 'finished)
    (insert " ")))

(defun arc--capf-exit-with-file-mention (string status)
  "Rewrite the completed file STRING as an @ mention, then insert a space.

Completion inserts the candidate bare, so a path holding whitespace would
be read as a mention ending at its first space.  Rewriting through
`arc-chat--file-mention' quotes those paths.

Only acts when STATUS is `finished', as with
`arc--capf-exit-with-space'.

For example, completing at the end of a buffer holding

  \"@src/main.el\"    => \"@src/main.el \"
  \"@My Design.png\"  => \"@\\\"My Design.png\\\" \""
  (when-let* (((eq status 'finished))
              (start (- (point) (length string) 1))
              ((eq (char-after start) ?@)))
    (delete-region start (point))
    (insert (arc-chat--file-mention string)))
  (arc--capf-exit-with-space string status))

(defvar-local arc--project-files-cache nil
  "Session-scoped cache for project files completion.")

(defvar-local arc-chat-completion--shell-buffer nil
  "Override shell buffer to source completion data from.
When non-nil, file and command CAPFs read project files and
available commands from this buffer instead of the current one.
Set in non-shell buffers (e.g. the minibuffer) that want to offer
@ and / completion against a specific shell.")

(defun arc-chat-completion--source-buffer ()
  "Return the buffer to source completion data from.
Returns the override buffer when set and live, otherwise the current
buffer.  Returns nil if the override is set but its buffer is dead."
  (cond
   ((null arc-chat-completion--shell-buffer)
    (current-buffer))
   ((buffer-live-p arc-chat-completion--shell-buffer)
    arc-chat-completion--shell-buffer)))

(defun arc--clear-project-files-cache ()
  "Clear project files cache when completion session ends."
  (unless completion-in-region-mode
    (setq arc--project-files-cache nil)
    (remove-hook 'completion-in-region-mode-hook
                 #'arc--clear-project-files-cache t)))

(defun arc--file-completion-at-point ()
  "Complete project files after @."
  (when-let* ((source (arc-chat-completion--source-buffer))
              (bounds (arc--completion-bounds "[:alnum:]/_.-" ?@)))
    (with-current-buffer source
      (unless arc--project-files-cache
        (setq arc--project-files-cache (arc--project-files))
        (add-hook 'completion-in-region-mode-hook
                  #'arc--clear-project-files-cache nil t)))
    (list (map-elt bounds :start) (map-elt bounds :end)
          (buffer-local-value 'arc--project-files-cache source)
          :exclusive 'no
          ;; Typing @ alone is enough for Company to pop candidates.
          :company-prefix-length t
          :company-kind (lambda (f) (if (string-suffix-p "/" f) 'folder 'file))
          :exit-function #'arc--capf-exit-with-file-mention)))

(defun arc--command-completion-at-point ()
  "Complete available commands after /."
  (when-let* ((bounds (arc--completion-bounds "[:alnum:]_-" ?/))
              ;; Bounds start after /, so the / itself sits one char back.
              ((arc-chat-completion--command-start-p (1- (map-elt bounds :start))))
              (source (or (and (buffer-live-p arc-chat-completion--shell-buffer)
                               arc-chat-completion--shell-buffer)
                          (and (derived-mode-p 'arc-chat-mode) (current-buffer))))
              (session (buffer-local-value 'arc-chat--session source))
              (commands (arc-session-commands session))
              (descriptions (mapcar (lambda (c)
                                      (cons (map-elt c :name)
                                            (map-elt c :description)))
                                    commands)))
    (list (map-elt bounds :start) (map-elt bounds :end)
          (mapcar #'car descriptions)
          :exclusive t
          ;; Typing / alone is enough for Company to pop candidates.
          :company-prefix-length t
          :annotation-function
          (lambda (name)
            (when-let* ((desc (map-elt descriptions name)))
              (concat "  " desc)))
          :company-kind (lambda (_) 'function)
          :exit-function #'arc--capf-exit-with-space)))

(defun arc--trigger-completion-at-point ()
  "Trigger completion when @ or / is typed at a word boundary.
Each pops only when `arc-file-completion-enabled' or
`arc-command-completion-enabled' respectively allows it.
Only triggers when the character is at line start or after whitespace,
preventing spurious completions mid-word or in paths.  / additionally
requires being at the start of the input, where agents recognize
commands."
  (when (and (memq (char-before) '(?@ ?/))
             (or (= (point) (1+ (line-beginning-position)))
                 (memq (char-before (1- (point))) '(?\s ?\t ?\n))))
    (cond
     ((and (eq (char-before) ?@)
           arc-file-completion-enabled)
      (completion-at-point))
     ((and (eq (char-before) ?/)
           arc-command-completion-enabled
           (arc--command-completion-at-point))
      (completion-at-point)))))

(defun arc-chat-completion--setup ()
  "Offer @ and / completion via `completion-at-point' in the current buffer.

Also offers it while reading queued prompts.  Popping completion as @
or / are typed is left to `arc-chat-completion-mode', enabled here
unless `arc-file-completion-enabled' and
`arc-command-completion-enabled' are both nil."
  (add-hook 'completion-at-point-functions #'arc--file-completion-at-point nil t)
  (add-hook 'completion-at-point-functions #'arc--command-completion-at-point nil t)
  (add-hook 'arc-chat-queue-setup-minibuffer-functions
            #'arc-chat-completion--setup-queued-prompt)
  (when (or arc-file-completion-enabled
            arc-command-completion-enabled)
    (arc-chat-completion-mode +1)))

(defun arc-chat-completion--setup-minibuffer (shell-buffer)
  "Enable @ and / completion in the current minibuffer for SHELL-BUFFER.

@ always completes project files.  / completes available agent commands
when SHELL-BUFFER has received them via ACP; if not, / is a no-op.

Completion pops as they are typed only when SHELL-BUFFER has
`arc-chat-completion-mode' enabled, so user preference set in the
shell carries over."
  (when (buffer-live-p shell-buffer)
    (setq-local arc-chat-completion--shell-buffer shell-buffer)
    (add-hook 'completion-at-point-functions
              #'arc--file-completion-at-point nil t)
    (add-hook 'completion-at-point-functions
              #'arc--command-completion-at-point nil t)
    (when (buffer-local-value 'arc-chat-completion-mode shell-buffer)
      (add-hook 'post-self-insert-hook
                #'arc--trigger-completion-at-point nil t))
    (add-hook 'minibuffer-exit-hook
              #'arc-chat-completion--cleanup-minibuffer nil t)))

(defun arc-chat-completion--cleanup-minibuffer ()
  "Remove `arc-chat' completion hooks from the minibuffer."
  (kill-local-variable 'arc-chat-completion--shell-buffer)
  (remove-hook 'completion-at-point-functions
               #'arc--file-completion-at-point t)
  (remove-hook 'completion-at-point-functions
               #'arc--command-completion-at-point t)
  (remove-hook 'post-self-insert-hook
               #'arc--trigger-completion-at-point t)
  (remove-hook 'minibuffer-exit-hook
               #'arc-chat-completion--cleanup-minibuffer t))

(defun arc-chat-completion--setup-queued-prompt (event)
  "Enable completion in the minibuffer reading EVENT\\='s queued prompt.

Runs from `arc-chat-queue-setup-minibuffer-functions', so the
queue need not know completion exists.

EVENT is an alist as that hook documents, for example:

  \\='((:shell-buffer . #<buffer *arc: t*>))"
  (when-let* ((shell-buffer (map-elt event :shell-buffer)))
    (arc-chat-completion--setup-minibuffer shell-buffer)))

(define-minor-mode arc-chat-completion-mode
  "Toggle popping completion as @ or / are typed.

With the mode off, \\[completion-at-point] still completes them."
  :lighter " @/Compl"
  (if arc-chat-completion-mode
      (add-hook 'post-self-insert-hook #'arc--trigger-completion-at-point nil t)
    (remove-hook 'post-self-insert-hook #'arc--trigger-completion-at-point t)))

(provide 'arc-chat-completion)

;;; arc-chat-completion.el ends here
