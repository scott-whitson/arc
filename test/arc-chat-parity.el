;;; arc-chat-parity.el --- golden capture of agent-shell's chat buffer -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; Helpers for the chat parity tests.  A scenario in test/fixtures/chat/
;; is a `fake-acp-agent' scenario (see test/fake-acp-agent.el) with more
;; keys: :prompt, the text the test sends, if any; :default-mode, the
;; session mode set at startup; :resume, to resume session "fake-1"
;; through `session/load'; :restore-verbosity, agent-shell's and ARC's
;; restore verbosity, `minimal' when absent; :queue, a prompt typed and
;; submitted while the first turn runs, which queues it, after which the
;; capture waits for every turn in :turns.  A scenario whose `session/new' fails
;; (:new-error) is captured once the error is shown.  The scenario `permission'
;; answers each permission request with its `allow_once' option; its
;; golden `permission-pending' is the buffer just before that answer.
;;
;; `arc-chat-parity-agent-shell' plays a scenario through the real
;; agent-shell and returns the buffer as `arc-chat-parity-normalize'
;; describes; test/golden/chat/NAME.eld holds that value for each
;; scenario.  To regenerate every golden after a deliberate change:
;;
;;   emacs -Q -batch -L . -L test -l test/arc-chat-parity.el \
;;     -f arc-chat-parity-write-goldens

;;; Code:

(require 'cl-lib)
(require 'map)
(require 'seq)
(require 'subr-x)
(require 'arc-test-helpers)

(defconst arc-chat-parity--dir
  (file-name-directory (or load-file-name buffer-file-name))
  "The test directory.")

(defconst arc-chat-parity-scenarios
  '("message" "thought" "tools" "edit-diff" "plan" "permission" "error"
    "usage" "image" "options" "models" "stop-reason" "default-mode"
    "default-mode-refused" "load" "load-full" "load-default-mode" "start-failed"
    "queue" "queue-drain")
  "Every scenario in test/fixtures/chat/, by name.")

(defconst arc-chat-parity-goldens
  (append arc-chat-parity-scenarios '("permission-pending"))
  "Every golden in test/golden/chat/, by name.
Each is named after its scenario, except `permission-pending'.")

(defun arc-chat-parity-scenario-file (name)
  "Return the file of scenario NAME."
  (expand-file-name (format "fixtures/chat/%s.eld" name) arc-chat-parity--dir))

(defun arc-chat-parity--golden-file (name)
  (expand-file-name (format "golden/chat/%s.eld" name) arc-chat-parity--dir))

(defun arc-chat-parity-read-golden (name)
  "Return the golden plist of scenario NAME."
  (with-temp-buffer
    (insert-file-contents (arc-chat-parity--golden-file name))
    (read (current-buffer))))

;;;; Normalization

(defconst arc-chat-parity--replacements
  `(("fake-1" . "SID")
    ;; The capture's scratch directory, which holds agent-shell's cache.
    (,(concat (regexp-quote (file-name-as-directory temporary-file-directory))
              "arc-parity[^/]*")
     . "TMP")
    ;; ISO dates, with or without a time and a zone.
    ("[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\([T ][0-9]\\{2\\}:[0-9]\\{2\\}\\(:[0-9]\\{2\\}\\(\\.[0-9]+\\)?\\)?\\(Z\\|[+-][0-9]\\{2\\}:?[0-9]\\{2\\}\\)?\\)?" . "TS")
    ;; Elapsed times such as 1.2s, 350ms, 3m 4s or 1h2m.
    ("\\_<\\([0-9]+\\(\\.[0-9]+\\)?\\(ms\\|[hms]\\)\\)\\( ?[0-9]+\\(\\.[0-9]+\\)?\\(ms\\|[hms]\\)\\)*\\_>" . "DUR"))
  "Regexps of volatile text and what `arc-chat-parity-normalize' puts there.")

(defun arc-chat-parity--face-at (pos)
  "Return the face at POS: `face' and `font-lock-face' when both differ."
  (let ((face (get-text-property pos 'face))
        (flf (get-text-property pos 'font-lock-face)))
    (cond ((null flf) face)
          ((or (null face) (equal face flf)) flf)
          (t (list face flf)))))

(defun arc-chat-parity--batch-mode-line (format)
  "Return FORMAT, a mode line construct, as text, for batch Emacs.
`format-mode-line' returns \"\" when `noninteractive'."
  ;; ponytail: covers strings, symbols, (:eval FORM) and lists of these,
  ;; with %% as the only %-construct; agent-shell's text header uses no
  ;; more.  Extend here if a header grows other constructs.
  (pcase format
    ((pred stringp) (string-replace "%%" "%" format))
    ((pred null) "")
    ((pred symbolp) (arc-chat-parity--batch-mode-line (symbol-value format)))
    (`(:eval ,form) (arc-chat-parity--batch-mode-line (eval form t)))
    ((pred consp) (mapconcat #'arc-chat-parity--batch-mode-line format ""))
    (_ "")))

(defun arc-chat-parity--normalize-string (string)
  "Return STRING normalized as `arc-chat-parity-normalize' says."
  (dolist (r arc-chat-parity--replacements string)
    (setq string (replace-regexp-in-string (car r) (cdr r) string t t))))

(defun arc-chat-parity--runs (props value-at)
  "Return the runs (START END VALUE) of the current buffer.
A run ends at each change of a property in PROPS.  VALUE-AT returns the
value at a position; runs whose value is nil are left out.  START and
END count from 0."
  (let ((pos (point-min)) runs)
    (while (< pos (point-max))
      (let ((next (apply #'min (mapcar (lambda (p)
                                         (next-single-property-change
                                          pos p nil (point-max)))
                                       props)))
            (value (funcall value-at pos)))
        (when value
          (push (list (1- pos) (1- next) value) runs))
        (setq pos next)))
    (nreverse runs)))

(defun arc-chat-parity-visible-markers (buffer)
  "Return the arc-shell or shell-maker marker texts in BUFFER that show.
A marker is text such as <arc-shell-end-of-prompt>; ruling R9 lets the
normalizer rename them only while every character of each is invisible."
  (with-current-buffer buffer
    (save-excursion
      (save-restriction
        (widen)
        (goto-char (point-min))
        (let (visible)
          (while (re-search-forward "<\\(arc-shell\\|shell-maker\\)-[a-z-]+>" nil t)
            (unless (cl-loop for pos from (match-beginning 0) below (match-end 0)
                             always (invisible-p pos))
              (push (match-string-no-properties 0) visible)))
          (nreverse visible))))))

(defun arc-chat-parity-normalize (buffer &optional extra)
  "Return BUFFER as (:text TEXT :faces RUNS :invisible FOLDS :header HEADER).
EXTRA is a list of (REGEXP . REPLACEMENT) applied before the others.
TEXT is the whole buffer text and HEADER the shown header line, both
with session ids, ISO timestamps, durations, BUFFER's name and the
capture's scratch directory replaced by SID, TS, DUR, BUF and TMP.
RUNS is a list of (START END FACE), one per stretch of the normalized
text over which the `face' and `font-lock-face' properties do not
change and are not both nil.  FOLDS is a list of (START END VALUE),
one per stretch over which `invisible', from text or an overlay, has
the non-nil VALUE."
  (let ((name (buffer-name buffer))
        (header (with-current-buffer buffer
                  (and header-line-format
                       (substring-no-properties
                        (if noninteractive
                            (arc-chat-parity--batch-mode-line header-line-format)
                          (format-mode-line header-line-format nil nil buffer))))))
        text faces folds)
    (with-temp-buffer
      (setq-local inhibit-read-only t)  ; the copied text keeps `read-only'
      (insert (with-current-buffer buffer
                (save-restriction (widen) (buffer-string))))
      ;; Overlay folds become text properties, so they move with the
      ;; text when normalization below changes its length.
      (dolist (o (with-current-buffer buffer
                   (overlays-in (point-min) (point-max))))
        (when-let* ((value (overlay-get o 'invisible)))
          (put-text-property (overlay-start o) (overlay-end o) 'invisible value)))
      ;; arc-shell's hidden markers are shell-maker's, renamed (ruling
      ;; R9); `arc-chat-parity-visible-markers' checks they stay hidden.
      ;; The new spelling keeps the old one's properties.
      (goto-char (point-min))
      (while (search-forward "<arc-shell-" nil t)
        (let ((start (match-beginning 0))
              (props (text-properties-at (match-beginning 0))))
          (replace-match "<shell-maker-" t t)
          (set-text-properties start (point) props)))
      ;; `replace-match' keeps the properties of the text it replaces.
      (dolist (r (append extra (list (cons (regexp-quote name) "BUF"))
                         arc-chat-parity--replacements))
        (goto-char (point-min))
        (while (re-search-forward (car r) nil t)
          (replace-match (cdr r) t t)))
      (setq text (buffer-substring-no-properties (point-min) (point-max)))
      (setq faces (arc-chat-parity--runs '(face font-lock-face)
                                         #'arc-chat-parity--face-at)
            folds (arc-chat-parity--runs '(invisible)
                                         (lambda (pos) (get-text-property pos 'invisible)))))
    (list :text text
          :faces faces
          :invisible folds
          :header (and header
                       (arc-chat-parity--normalize-string
                        (replace-regexp-in-string (regexp-quote name) "BUF" header t t))))))

;;;; agent-shell

(defvar agent-shell-header-style)
(defvar agent-shell-thought-process-expand-by-default)
(defvar agent-shell-tool-use-expand-by-default)
(defvar agent-shell-activity-group-expand-by-default)
(defvar agent-shell-session-strategy)
(defvar agent-shell-transcript-file-path-function)
(defvar agent-shell-show-welcome-message)
(defvar agent-shell-session-restore-verbosity)
(defvar agent-shell--state)
(declare-function agent-shell-make-agent-config "agent-shell")
(declare-function agent-shell--make-acp-client "agent-shell")
(declare-function agent-shell--start "agent-shell")
(declare-function agent-shell-subscribe-to "agent-shell")
(declare-function agent-shell-insert "agent-shell")
(declare-function shell-maker-busy "shell-maker")
(declare-function agent-shell--state "agent-shell")
(declare-function agent-shell--send-permission-response "agent-shell")
(declare-function agent-shell-submit "agent-shell")

(defun arc-chat-parity--wait (pred what &optional timeout)
  "Run process output until PRED is non-nil; signal naming WHAT after TIMEOUT."
  (let ((deadline (+ (float-time) (or timeout 20))))
    (while (not (funcall pred))
      (when (> (float-time) deadline)
        (error "Timed out waiting for %s" what))
      (accept-process-output nil 0.05))))

(defun arc-chat-parity--allow-once (event)
  "Answer the permission request of EVENT with its `allow_once' option.
This is what pressing the Allow button does."
  (let* ((state (agent-shell--state))
         (data (map-elt event :data))
         (action (seq-find (lambda (a) (equal (map-elt a :kind) "allow_once"))
                           (map-nested-elt data '(:tool-call :permission-actions)))))
    (agent-shell--send-permission-response
     :client (map-elt state :client)
     :request-id (map-elt data :request-id)
     :option-id (map-elt action :option-id)
     :state state
     :tool-call-id (map-elt data :tool-call-id))))

(defun arc-chat-parity-agent-shell (scenario)
  "Play SCENARIO, a scenario name, through agent-shell; return it normalized.
SCENARIO may also be `permission-pending', which plays `permission' and
returns the buffer as it is when the permission request arrives.  The
display settings are fixed here, since the tests load no init file."
  (require 'agent-shell)
  (let* ((pending-p (equal scenario "permission-pending"))
         (scenario (if pending-p "permission" scenario))
         (pending nil)
         (file (arc-chat-parity-scenario-file scenario))
         (plist (with-temp-buffer (insert-file-contents file)
                                  (read (current-buffer))))
         (prompt (plist-get plist :prompt))
         (queue (plist-get plist :queue))
         (turns (length (plist-get plist :turns)))
         (mode (plist-get plist :default-mode))
         (fails (plist-get plist :new-error))
         (tmp (make-temp-file "arc-parity" t))
         ;; The header shows the directory's name, so it must not vary.
         (cwd (file-name-as-directory (expand-file-name "project" tmp)))
         (log (expand-file-name "fake.log" tmp))
         (command (arc-test-fake-agent file log))
         ;; agent-shell writes images under $XDG_CACHE_HOME/agent-shell/.
         (process-environment (cons (concat "XDG_CACHE_HOME=" tmp "/cache")
                                    process-environment))
         (agent-shell-header-style 'text)
         (agent-shell-thought-process-expand-by-default nil)
         (agent-shell-tool-use-expand-by-default nil)
         (agent-shell-activity-group-expand-by-default 'latest)
         (agent-shell-session-strategy 'new)
         (agent-shell-transcript-file-path-function nil)
         (agent-shell-show-welcome-message nil)
         ;; agent-shell's default unless the scenario says otherwise.
         (agent-shell-session-restore-verbosity
          (or (plist-get plist :restore-verbosity) 'minimal))
         (config (agent-shell-make-agent-config
                  :identifier 'fake
                  :mode-line-name "Fake"
                  :buffer-name "Fake"
                  :shell-prompt "Fake> "
                  :shell-prompt-regexp "Fake> "
                  :default-session-mode-id (and mode (lambda () mode))
                  :client-maker (lambda (buffer)
                                  (agent-shell--make-acp-client
                                   :command (car command)
                                   :command-params (cdr command)
                                   :context-buffer buffer))))
         (buffers (buffer-list))
         (buffer nil)
         (ready nil)
         (done 0))
    (unwind-protect
        (progn
          (make-directory cwd)
          (setq buffer (agent-shell--start :config config :no-focus t
                                           :new-session t :cwd cwd
                                           :session-id (and (plist-get plist :resume)
                                                            "fake-1")))
          (agent-shell-subscribe-to :shell-buffer buffer
                                    :event (if fails 'error 'init-finished)
                                    :on-event (lambda (_) (setq ready t)))
          (agent-shell-subscribe-to :shell-buffer buffer :event 'turn-complete
                                    :on-event (lambda (_) (cl-incf done)))
          (when (equal scenario "permission")
            (agent-shell-subscribe-to :shell-buffer buffer :event 'permission-request
                                      :on-event (lambda (event)
                                                  (setq pending (arc-chat-parity-normalize buffer))
                                                  (arc-chat-parity--allow-once event))))
          (arc-chat-parity--wait (lambda () ready) "agent-shell to start")
          (when prompt
            (agent-shell-insert :text prompt :submit t :no-focus t :shell-buffer buffer)
            (when queue
              (arc-chat-parity--wait (lambda () (with-current-buffer buffer (shell-maker-busy)))
                                     "the turn to start")
              (with-current-buffer buffer
                (goto-char (point-max))
                (insert queue)
                (agent-shell-submit)))
            (arc-chat-parity--wait
             (lambda () (if queue
                            (>= done turns)
                          (or (> done 0)
                              (not (with-current-buffer buffer (shell-maker-busy))))))
             "the turn to end"))
          ;; Late notifications and streamed text land on timers.
          (accept-process-output nil 0.2)
          (if pending-p
              (or pending (error "No permission request arrived"))
            (arc-chat-parity-normalize buffer)))
      ;; Kill the shell and every buffer it made.  acp.el leaves its
      ;; stderr buffer behind, whose `default-directory' is TMP; a later
      ;; capture that reused it would then fail to run diff.
      (let ((kill-buffer-query-functions nil))
        (dolist (b (buffer-list))
          (unless (memq b buffers) (kill-buffer b))))
      (delete-directory tmp t))))

;;;; ARC

(defvar arc-session-directory)
(defvar arc-session-default-modes)
(defvar arc-chat-session-restore-verbosity)
(defvar arc-shell-root-path)
(defvar arc-session-events-functions)
(declare-function arc-chat-open "arc-chat")
(declare-function arc-chat-send "arc-chat")
(declare-function arc-chat-allow "arc-chat")
(declare-function arc-session-create "arc-session")
(declare-function arc-session-status "arc-session")
(declare-function arc-backend-start "arc-session")
(declare-function arc-backend-resume "arc-session")
(declare-function make-arc-acp-backend "arc-acp")

(defun arc-chat-parity--stop-agent (session)
  "Stop SESSION's agent process, if it runs."
  (when-let* ((p (plist-get (arc-session-state session) :process)))
    (set-process-sentinel p #'ignore)
    (delete-process p)))

(cl-defun arc-chat-parity-arc (scenario &key file resume reopen)
  "Play SCENARIO through ARC's chat buffer; return it normalized.
As `arc-chat-parity-agent-shell', including `permission-pending'.  FILE,
when given, is the scenario file to play instead of SCENARIO's own.
RESUME resumes the session through `session/load' and sends no prompt.
REOPEN kills the chat buffer once the turn is over and returns a new
one, drawn from the session's entries.

The chat is captured as agent-shell's is, in batch without font-lock.
ARC caches images under `arc-session-directory', so that directory's
image cache is renamed to agent-shell's in the text."
  (require 'arc-chat)
  (require 'arc-acp)
  (let* ((pending-p (equal scenario "permission-pending"))
         (scenario (if pending-p "permission" scenario))
         (file (or file (arc-chat-parity-scenario-file scenario)))
         (plist (with-temp-buffer (insert-file-contents file)
                                  (read (current-buffer))))
         (prompt (plist-get plist :prompt))
         (queue (plist-get plist :queue))
         (turns (length (plist-get plist :turns)))
         (resume (or resume (plist-get plist :resume)))
         (fails (plist-get plist :new-error))
         (arc-chat-session-restore-verbosity
          (or (plist-get plist :restore-verbosity) 'minimal))
         (arc-session-default-modes (and (plist-get plist :default-mode)
                                         (list (cons "fake" (plist-get plist :default-mode)))))
         (tmp (make-temp-file "arc-parity" t))
         (cwd (file-name-as-directory (expand-file-name "project" tmp)))
         (arc-session-directory (expand-file-name "sessions" tmp))
         (arc-shell-root-path (file-name-as-directory tmp))
         (arc-session-events-functions nil)
         (backend (make-arc-acp-backend
                   :name "fake"
                   :command (arc-test-fake-agent
                             file (expand-file-name "fake.log" tmp))))
         (buffers (buffer-list))
         session chat pending)
    (unwind-protect
        (progn
          (make-directory cwd)
          (setq session (arc-session-create backend cwd "t"))
          (when resume
            (setf (arc-session-backend-id session) "fake-1"))
          (setq chat (arc-chat-open session))
          (if resume
              (arc-backend-resume backend session)
            (arc-backend-start backend session))
          (arc-chat-parity--wait (lambda () (eq (arc-session-status session)
                                                (if fails 'failed 'idle)))
                                 "ARC to start")
          (when prompt
            (with-current-buffer chat
              (goto-char (point-max))
              (insert prompt)
              (arc-chat-send)
              (when queue
                (goto-char (point-max))
                (insert queue)
                (arc-chat-send)))
            (arc-chat-parity--wait
             (lambda ()
               (pcase (and (or (not queue)
                               (>= (seq-count (lambda (e) (eq (plist-get e :type) 'user))
                                              (arc-session-entries session))
                                   turns))
                           (arc-session-status session))
                 ('needs-you
                  (when (equal scenario "permission")
                    (setq pending (arc-chat-parity--arc-normalize chat tmp))
                    (with-current-buffer chat (arc-chat-allow)))
                  nil)
                 ('idle t)))
             "the turn to end"))
          ;; Streamed text is drawn on a timer, as agent-shell's is.
          (accept-process-output nil 0.2)
          (when reopen
            (kill-buffer chat)
            (setq chat (arc-chat-open session)))
          (if pending-p
              (or pending (error "No permission request arrived"))
            (arc-chat-parity--arc-normalize chat tmp)))
      (when session (arc-chat-parity--stop-agent session))
      (let ((kill-buffer-query-functions nil))
        (dolist (b (buffer-list))
          (unless (memq b buffers) (kill-buffer b))))
      (delete-directory tmp t))))

(defun arc-chat-parity--upstream-face (face)
  "Return FACE with ARC's face names spelled as agent-shell's.
The copies renamed agent-shell- to arc- and, where that collided,
arc-chat-; FACE may be a symbol or a list of faces and attributes."
  (cond ((and (symbolp face) (string-match "\\`arc-\\(?:chat-\\)?" (symbol-name face)))
         (intern (concat "agent-shell-" (substring (symbol-name face) (match-end 0)))))
        ((consp face) (cons (arc-chat-parity--upstream-face (car face))
                            (arc-chat-parity--upstream-face (cdr face))))
        (t face)))

(defun arc-chat-parity--arc-normalize (chat tmp)
  "Return CHAT normalized, its image cache under TMP renamed to agent-shell's.
The queue commands the pending block names are spelled as agent-shell's.
Face names are agent-shell's, as `arc-chat-parity--upstream-face' spells
them.  The value also has :visible-markers, from
`arc-chat-parity-visible-markers'."
  (let ((value (arc-chat-parity-normalize
                chat (list (cons (regexp-quote (expand-file-name "sessions/images/" tmp))
                                 (expand-file-name "cache/agent-shell/content/" tmp))
                           ;; The pending block names the renamed queue commands.
                           (cons "M-x arc-chat-queue-" "M-x agent-shell-prompt-queue-")))))
    (plist-put value :faces (mapcar (pcase-lambda (`(,start ,end ,face))
                                      (list start end (arc-chat-parity--upstream-face face)))
                                    (plist-get value :faces)))
    (append value (list :visible-markers (arc-chat-parity-visible-markers chat)))))

(defun arc-chat-parity-write-goldens ()
  "Write test/golden/chat/NAME.eld from agent-shell for every scenario."
  (dolist (name arc-chat-parity-goldens)
    (let ((value (arc-chat-parity-agent-shell name)))
      (with-temp-file (arc-chat-parity--golden-file name)
        (let ((print-length nil) (print-level nil) (print-escape-newlines nil))
          (insert ";; Generated by `arc-chat-parity-write-goldens'.  Do not edit.\n")
          (pp value (current-buffer))))
      (message "wrote %s" name))))

(provide 'arc-chat-parity)
;;; arc-chat-parity.el ends here
