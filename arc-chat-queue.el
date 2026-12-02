;;; arc-chat-queue.el --- Prompt queueing for arc-chat. -*- lexical-binding: t; -*-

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
;; Copied into ARC from agent-shell 20261120.1305, agent-shell-prompt-queue.el, and renamed.

;;; Commentary:
;;
;; Queue prompts while an `arc-chat' session is busy and manage the pending
;; queue (submit, view, resume, remove).
;;
;; ARC keeps the queue on the session, as `arc-session-queue', and the
;; session sends it when a turn ends (`arc-session-turn-ended').  Every
;; read or write of agent-shell's `:pending-prompts' here is one of that
;; slot, of the session the chat buffer shows.
;;
;; Report issues at https://github.com/xenodium/agent-shell/issues
;;
;; ✨ Please support this work https://github.com/sponsors/xenodium ✨

;;; Code:

(require 'map)
(require 'ring)
(require 'seq)
(require 'subr-x)
(require 'arc-faces)
(require 'arc-session)
(require 'arc-shell)
(eval-when-compile (require 'cl-lib))

(declare-function arc-chat--update-fragment "arc-chat")
(declare-function arc--shell-buffer "arc-chat")
(declare-function arc-buffers "arc-chat")
(declare-function arc--echo "arc-chat")
(declare-function arc-chat--submit "arc-chat")
(declare-function arc-steering-supported-p "arc-chat")
(declare-function arc-chat--busy-p "arc-chat")

(defvar arc-chat--session)
(defvar arc-chat--turn)
(defvar comint-input-ring)

(defcustom arc-chat-queue-merge t
  "Whether queued prompts are sent together as a single prompt.

Prompts queued while a turn runs are typically follow-ups to the same
instruction.  When non-nil, they are joined (separated by blank lines)
and sent as one turn.  When nil, they are sent one turn each, in the
order they were queued."
  :type 'boolean
  :group 'arc)

(cl-defun arc-chat--queue-process-next ()
  "Submit the next pending prompt, or all of them merged into one.

Merges every pending prompt into a single prompt when
`arc-chat-queue-merge' is non-nil, otherwise takes just the
first.

For example, given:

  :pending-prompts (\"just the filenames\" \"sorted by size\")

submits:

  just the filenames

  sorted by size

and leaves :pending-prompts empty.  With merging off, submits
\"just the filenames\" and leaves (\"sorted by size\") pending."
  (unless (derived-mode-p 'arc-chat-mode)
    (error "Not in a shell"))
  (when-let* ((pending (arc-session-queue arc-chat--session))
              (count (if arc-chat-queue-merge
                         (seq-length pending)
                       1)))
    ;; The session sends them, joined by blank lines, as it does when a
    ;; turn ends; a draft at the prompt stays where it is.
    (arc-session-send-queue arc-chat--session count)))

(defun arc-chat--queue-summary ()
  "Return the pending prompts as a numbered list, headed by their count.

Each prompt is shown by its first line, truncated to 80 columns.

For example, given:

  :pending-prompts (\"just the filenames\" \"sorted by size\")

returns:

  Pending prompts: 2

    1: \"just the filenames\"
    2: \"sorted by size\""
  (format "Pending prompts: %d

%s"
          (seq-length (arc-session-queue arc-chat--session))
          (mapconcat
           (lambda (idx-prompt)
             (let ((idx (cdr idx-prompt))
                   (first-line (car (split-string
                                     (substring-no-properties (car idx-prompt))
                                     "\n" t))))
               (format "  %d: \"%s\""
                       (1+ idx)
                       (truncate-string-to-width first-line 80 nil nil "..."))))
           (seq-map-indexed #'cons (arc-session-queue arc-chat--session))
           "\n")))

(cl-defun arc-chat--queue-display (&key skip-summary)
  "Display how to manage pending prompts in the shell buffer, if any.

Lists the pending prompts (see `arc-chat--queue-summary') ahead
of the commands to resume or remove them, unless SKIP-SUMMARY is non-nil
because the user has just seen that list elsewhere."
  (unless (derived-mode-p 'arc-chat-mode)
    (error "Not in a shell"))
  (unless (seq-empty-p (arc-session-queue arc-chat--session))
    (arc-chat--update-fragment
     :block-id (format "%s-pending-prompts" arc-chat--turn)
     :body (concat (unless skip-summary
                     (concat (arc-chat--queue-summary) "\n\n"))
                   "Resume: M-x arc-chat-queue-resume
Remove: M-x arc-chat-queue-remove
")
     :create-new t)))

(cl-defun arc-chat--queue-echo (&key active-prompt pending-prompts)
  "Message the in-progress prompt and PENDING-PROMPTS to the echo area.

ACTIVE-PROMPT is the prompt currently running, or nil if none.

PENDING-PROMPTS is a list of pending prompt strings, in the same form as
`arc-session-queue'.

Each prompt is shown on a single line, prefixed by a status column
\(\"active\" or \"queued\"), and truncated to fit the frame width so it
never wraps.

For example, given:

  :active-prompt \"Find that nasty bug\"
  :pending-prompts (\"Next prompt text\" \"Second prompt\")

messages:

  active  Find that nasty bug
  queued  Next prompt text
  queued  Second prompt"
  (if (and (not active-prompt) (seq-empty-p pending-prompts))
      (arc--echo "No pending prompts")
    (let ((available (- (frame-width) 8)))
      (arc--echo
       "%s"
       (mapconcat
        (lambda (row)
          (concat
           (propertize (string-pad (map-elt row :status) 6)
                       'face (map-elt row :face))
           "  "
           (truncate-string-to-width
            (or (car (split-string
                      (substring-no-properties (map-elt row :prompt))
                      "\n" t)) "")
            available nil nil t)))
        (append
         (when active-prompt
           (list `((:status . "active")
                   (:face . success)
                   (:prompt . ,active-prompt))))
         (seq-map (lambda (prompt)
                    `((:status . "queued")
                      (:face . arc-secondary)
                      (:prompt . ,prompt)))
                  pending-prompts))
        "\n")))))

(cl-defun arc-chat--queue-enqueue (&key prompt)
  "Add PROMPT to the pending prompts queue and echo the resulting queue.

The running prompt (the most recent `comint-input-ring' entry) is shown
as \"active\" and the queued prompts, PROMPT included, as \"queued\".

Signals a `user-error' when PROMPT is blank, as there is nothing to send."
  (unless (derived-mode-p 'arc-chat-mode)
    (error "Not in a shell"))
  (when (string-empty-p (string-trim prompt))
    (user-error "No prompt given"))
  (setf (arc-session-queue arc-chat--session)
        (append (arc-session-queue arc-chat--session)
                (list prompt)))
  (arc-chat--queue-echo
   :active-prompt (when (and (bound-and-true-p comint-input-ring)
                             (not (ring-empty-p comint-input-ring)))
                    (ring-ref comint-input-ring 0))
   :pending-prompts (arc-session-queue arc-chat--session)))

(defvar arc-chat-queue-setup-minibuffer-functions nil
  "Abnormal hook run while reading a queued prompt from the minibuffer.

Each function is called with a single alist containing:

  :shell-buffer - the shell the prompt is bound for

and runs with the minibuffer current, so it can decorate or extend the
prompt the way that shell renders its own.  The shell is carried rather
than looked up: it is resolved for the project, so it need not be the
buffer the minibuffer was entered from.")

(cl-defun arc-chat--queue-read (&key initial)
  "Read a queue prompt from the minibuffer.

When INITIAL is non-nil, prefill the minibuffer with it and leave
point at the end (ready to type below the prefill).

While reading, @ completes project files and / completes available
agent commands when the agent has reported them."
  (let ((shell-buffer (current-buffer)))
    (minibuffer-with-setup-hook
        (lambda ()
          (run-hook-with-args 'arc-chat-queue-setup-minibuffer-functions
                              `((:shell-buffer . ,shell-buffer)))
          (when initial
            (insert initial)))
      (read-string (or (arc-shell-prompt arc-shell--config)
                       "Enqueue prompt: ")))))

(defun arc-prompt-steer (&optional prompt)
  "Steer PROMPT into the turn the agent is currently running.

Unlike `arc-chat-queue', the prompt reaches the agent while
it's already working on a submitted prompt, so it can change course
instead of finishing first.  Signals a `user-error' when a turn is running
and the agent cannot steer -- use `arc-chat-queue' for that one.

With no turn running there is nothing to steer into, so PROMPT is simply
submitted and starts the next turn.

Steering is not additive: an agent that interrupts what it is generating
may drop the instruction it was working on, so what the agent was already
doing can be lost.  Whether that happens is the agent's choice, not ours.

When the agent declines the steer, the running turn is interrupted rather
than left to carry on in a direction you believe you already corrected.

Steering a shell awaiting a permission answer asks for confirmation
first: no implementation defines what an agent does with a prompt
injected while a tool sits on that question, and a declined steer
interrupts the turn, which rejects that permission along with it.

While reading, @ completes project files and / completes available agent
commands when the agent has reported them."
  (interactive)
  (with-current-buffer (arc--shell-buffer :no-create t)
    (if (not (arc-chat--busy-p))
        ;; No turn to join, so submit PROMPT as usual.
        (progn
          (setq prompt (or prompt (arc-chat--queue-read)))
          (when (string-empty-p (string-trim prompt))
            (user-error "No prompt given"))
          (arc-chat--submit prompt))
      ;; Refused before reading so it costs no typing.  Support is settled at
      ;; initialize time and cannot change while the prompt is written.
      (unless (arc-steering-supported-p)
        (user-error "This agent does not support steering"))
      (when (eq (arc-session-status arc-chat--session) 'needs-you)
        (unless (y-or-n-p
                 "Shell is pending user action (Steering may cancel work).  Steer anyway?")
          (user-error "Steering cancelled")))
      (setq prompt (or prompt (arc-chat--queue-read)))
      (when (string-empty-p (string-trim prompt))
        (user-error "No prompt given"))
      (arc-session-steer arc-chat--session prompt))))

(defcustom arc-busy-submit-default-function
  #'arc-busy-submit-queue
  "Function deciding what submitting while the agent is working does.

Called with one argument, the prompt string.  Applies wherever a prompt
is submitted mid-turn: the shell prompt and the viewport's compose
buffer alike.

`arc-busy-submit-override-function' is what
\\[arc-submit-override] reaches for instead, so setting one of
these to each function makes both available without choosing."
  :type '(choice (const :tag "Queue until the turn ends" arc-busy-submit-queue)
                 (const :tag "Steer into the running turn" arc-busy-submit-steer)
                 (function :tag "Custom function"))
  :group 'arc)

(defcustom arc-busy-submit-override-function
  #'arc-busy-submit-steer
  "Function \\[arc-submit-override] submits through.

Called with one argument, the prompt string, and only when the agent is
working.  Overrides `arc-busy-submit-default-function' for that
one submission.

Reached from both surfaces: \\[arc-submit-override] at the shell
prompt, and \\[arc-viewport-compose-send-override] in the
viewport's compose buffer, which keeps its own prefix for keeping that
buffer open."
  :type '(choice (const :tag "Queue until the turn ends" arc-busy-submit-queue)
                 (const :tag "Steer into the running turn" arc-busy-submit-steer)
                 (function :tag "Custom function"))
  :group 'arc)

(defun arc-busy-submit-queue (prompt)
  "Queue PROMPT and send it when the running turn ends.

One of the functions `arc-busy-submit-default-function' and
`arc-busy-submit-override-function' choose between."
  (arc-chat--queue-enqueue :prompt prompt))

(defun arc-busy-submit-steer (prompt)
  "Hand PROMPT to the running turn so the agent can change course.

One of the functions `arc-busy-submit-default-function' and
`arc-busy-submit-override-function' choose between.

Queues PROMPT instead when the agent cannot steer, which not all can
\(see `arc-steering-supported-p'), so choosing this does not mean
an error every turn.  `arc-prompt-steer' is the command that
refuses outright.

Steering is not additive: see `arc-prompt-steer' for what the
agent may drop in order to change course."
  (if (arc-steering-supported-p)
      (arc-session-steer arc-chat--session prompt)
    (arc-chat--queue-enqueue :prompt prompt)))

(cl-defun arc--busy-submit (&key prompt override)
  "Submit PROMPT into the running turn, however the user has asked for.

Routes through `arc-busy-submit-override-function' when OVERRIDE,
otherwise `arc-busy-submit-default-function'.  Callers check that
a turn is running: with none, there is nothing to queue behind or steer
into, and the prompt is just submitted.

Signals whatever the chosen function signals, so callers holding text the
user typed can put it back."
  (funcall (if override
               arc-busy-submit-override-function
             arc-busy-submit-default-function)
           prompt))

(defvar arc-busy-submit-reroute-function
  #'arc-busy-submit-reroute-queue-to-steer
  "Function \\[arc-submit-override] calls at an empty prompt mid-turn.

Sends a prompt already submitted while the agent is working some other
way, typically one queued with \\[arc-submit] when a steer was
meant.  Taking a submission back depends on where
`arc-busy-submit-default-function' sent it, and sending it
instead on `arc-busy-submit-override-function', so only a
function written for a given pair of them can do it.

Called with no arguments and the shell buffer current, as the functions
it reroutes between are, and does nothing for a pair it does not handle.
Nil disables rerouting.")

(defun arc-busy-submit-reroute-queue-to-steer ()
  "Steer the most recently queued prompt instead, once confirmed.

Only handles `arc-busy-submit-default-function' queueing and
`arc-busy-submit-override-function' steering, and does nothing
for any other pair, as how other functions submit is unknown here.

For example, given:

  :pending-prompts (\"just the filenames\" \"sorted by size\")

asks:

  Steer \"sorted by size\" instead? (y or n)

and when confirmed, steers it and leaves (\"just the filenames\")
pending.  The prompt is put back in the queue if steering signals.

The default `arc-busy-submit-reroute-function'."
  (when (and (eq arc-busy-submit-default-function
                 #'arc-busy-submit-queue)
             (eq arc-busy-submit-override-function
                 #'arc-busy-submit-steer))
    (let ((prompt (car (last (arc-session-queue arc-chat--session))))
          (sent nil))
      (unless prompt
        (user-error "No queued prompt"))
      ;; `arc-busy-submit-steer' would queue it right back.
      (unless (arc-steering-supported-p)
        (user-error "This agent does not support steering"))
      (unless (y-or-n-p
               (format "Steer \"%s\" instead?"
                       (truncate-string-to-width
                        (car (split-string (substring-no-properties prompt) "\n" t))
                        40 nil nil "...")))
        (user-error "Steering cancelled"))
      ;; The turn may have ended while the question was up, sending the
      ;; queue along with it.
      (unless (eq prompt (car (last (arc-session-queue arc-chat--session))))
        (user-error "Queued prompt already sent"))
      (unless (arc-chat--busy-p)
        (user-error "No running turn to steer into"))
      (setf (arc-session-queue arc-chat--session)
            (butlast (arc-session-queue arc-chat--session)))
      (unwind-protect
          (progn
            (arc-busy-submit-steer prompt)
            (setq sent t))
        (unless sent
          (setf (arc-session-queue arc-chat--session)
                (append (arc-session-queue arc-chat--session)
                        (list prompt))))))))

(defun arc-chat-queue (prompt)
  "Queue or immediately send a prompt depending on shell busy state.

Read PROMPT from the minibuffer and act on the current project's shell,
resolving it via `arc--shell-buffer' so this works even when
invoked outside a shell buffer.  If the shell is busy, add PROMPT to the
pending prompts queue.  Otherwise, submit it immediately.  Queued prompts
are automatically sent when the current prompt completes, merged into a
single prompt unless `arc-chat-queue-merge' is nil.  When it is
cancelled instead, you are asked whether to continue with them.

Always queues, ignoring `arc-busy-submit-default-function'.

To hand PROMPT to the agent mid-turn instead of waiting, see
`arc-prompt-steer'.

While reading, @ completes project files and / completes available agent
commands when the agent has reported them."
  (interactive
   (list (with-current-buffer (arc--shell-buffer :no-create t)
           (arc-chat--queue-read))))
  (when (string-empty-p (string-trim prompt))
    (user-error "No prompt given"))
  (with-current-buffer (arc--shell-buffer :no-create t)
    (if (arc-chat--busy-p)
        (arc-chat--queue-enqueue :prompt prompt)
      (arc-chat--submit prompt))))

(defun arc-chat-queue-resume ()
  "Resume processing pending prompts in the queue.

Acts on the current project's shell, resolving it via
`arc--shell-buffer' so this works even when invoked outside a
shell buffer."
  (interactive)
  (with-current-buffer (arc--shell-buffer :no-create t)
    (when (seq-empty-p (arc-session-queue arc-chat--session))
      (user-error "No pending prompts"))
    (if (arc-chat--busy-p)
        (message "Shell is busy, prompts will auto-resume when ready")
      (arc-chat--queue-process-next))))

(defun arc-chat-queue-remove (&optional remove-index)
  "Remove all pending prompts or a specific prompt by REMOVE-INDEX.

Acts on the current project's shell, resolving it via
`arc--shell-buffer' so this works even when invoked outside a
shell buffer.  When called interactively with pending prompts, prompt to
either remove all or select a specific prompt to remove."
  (interactive
   (with-current-buffer (arc--shell-buffer :no-create t)
     (when (seq-empty-p (arc-session-queue arc-chat--session))
       (user-error "No pending prompts"))
     (let* ((pending (arc-session-queue arc-chat--session))
            (choices (append
                      '(("Remove all" . remove-all))
                      (seq-map-indexed
                       (lambda (prompt idx)
                         (cons (format "%d: %s" (1+ idx)
                                       (truncate-string-to-width
                                        (substring-no-properties prompt) 60 nil nil "..."))
                               idx))
                       pending)))
            (selection (cdr (assoc (completing-read "Remove: " choices nil t) choices))))
       (list (unless (eq selection 'remove-all) selection)))))
  (with-current-buffer (arc--shell-buffer :no-create t)
    (if remove-index
        (when (y-or-n-p (format "Remove \"%s\"?"
                                (nth remove-index
                                     (arc-session-queue arc-chat--session))))
          (let* ((pending (arc-session-queue arc-chat--session))
                 (new-pending (append (seq-take pending remove-index)
                                      (seq-drop pending (1+ remove-index)))))
            (setf (arc-session-queue arc-chat--session) new-pending)
            (message "Removed (%d remaining)"
                     (length new-pending))))
      (when (y-or-n-p (format "Remove %d pending prompts?"
                              (length (arc-session-queue arc-chat--session))))
        (setf (arc-session-queue arc-chat--session) nil)
        (message "Removed all pending prompts")))))

(defun arc-chat--queue-confirm-kill-buffer ()
  "Return non-nil if the current shell may be killed.

Queued prompts live only in the shell buffer, as the agent has not
received them yet, so killing the shell loses them.  Asks for
confirmation when any are queued, unless running in batch mode.

For example, given:

  :pending-prompts (\"just the filenames\" \"sorted by size\")

asks:

  2 prompts queued.  Kill anyway? (y or n)

and with a single prompt queued:

  1 prompt queued.  Kill anyway? (y or n)

Added to `kill-buffer-query-functions' in shell buffers."
  (let ((count (seq-length (arc-session-queue arc-chat--session))))
    (or noninteractive
        (zerop count)
        (y-or-n-p (format "%d prompt%s queued.  Kill anyway?"
                          count (if (= count 1) "" "s"))))))

(defun arc-chat--queue-confirm-kill-emacs ()
  "Return non-nil if Emacs may exit, given any shells with queued prompts.

Asks once, however many shells hold queued prompts, unless running in
batch mode.  The question names `arc', as the user may not be
looking at a shell when exiting, and a window lists the shells holding
queued prompts while it is asked, much like `save-buffers-kill-emacs'
does for live processes.  Declining keeps the window, where RET or a
click on a shell name switches to that shell and \\`q' closes it.

For example, given a shell named \"Claude @ proj\" with one queued
prompt, lists:

  Claude @ proj

  Pending prompts: 1

    1: \"just the filenames\"

and asks:

  arc: Queued prompts not sent yet.  Exit anyway? (y or n)

Added to `kill-emacs-query-functions' when a shell starts."
  (let ((shells (seq-filter (lambda (shell-buffer)
                              (arc-session-queue
                               (buffer-local-value 'arc-chat--session shell-buffer)))
                            (arc-buffers))))
    (or noninteractive
        (not shells)
        (with-current-buffer-window
         (get-buffer-create "*arc queued prompts*")
         '(display-buffer-at-bottom
           (dedicated . t)
           (window-height . fit-window-to-buffer)
           (preserve-size . (nil . t)))
         (lambda (window _value)
           (let ((exit (with-selected-window window
                         (y-or-n-p "arc: Queued prompts not sent yet.  Exit anyway?"))))
             ;; Kept on decline, so its shell names can be followed.
             (when (and exit (window-live-p window))
               (quit-restore-window window 'kill))
             exit))
         (special-mode)
         (let ((inhibit-read-only t))
           (insert (mapconcat (lambda (shell-buffer)
                                (format "%s

%s"
                                        (buttonize (buffer-name shell-buffer)
                                                   (lambda (_)
                                                     (pop-to-buffer shell-buffer))
                                                   nil
                                                   "Switch to shell")
                                        (with-current-buffer shell-buffer
                                          (arc-chat--queue-summary))))
                              shells
                              "\n\n")))))))

(provide 'arc-chat-queue)

;;; arc-chat-queue.el ends here
