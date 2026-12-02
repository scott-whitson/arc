;;; arc-chat-parity.el --- golden capture of agent-shell's chat buffer -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; Helpers for the chat parity tests.  A scenario in test/fixtures/chat/
;; is a `fake-acp-agent' scenario (see test/fake-acp-agent.el) with one
;; more key, :prompt, the text the test sends.  The scenario `permission'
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
    "usage" "image")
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

(defun arc-chat-parity-normalize (buffer)
  "Return BUFFER as (:text TEXT :faces RUNS :invisible FOLDS :header HEADER).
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
      ;; `replace-match' keeps the properties of the text it replaces.
      (dolist (r (cons (cons (regexp-quote name) "BUF") arc-chat-parity--replacements))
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
(defvar agent-shell--state)
(declare-function agent-shell-make-agent-config "agent-shell")
(declare-function agent-shell--make-acp-client "agent-shell")
(declare-function agent-shell--start "agent-shell")
(declare-function agent-shell-subscribe-to "agent-shell")
(declare-function agent-shell-insert "agent-shell")
(declare-function shell-maker-busy "shell-maker")
(declare-function agent-shell--state "agent-shell")
(declare-function agent-shell--send-permission-response "agent-shell")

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
         (prompt (plist-get (with-temp-buffer (insert-file-contents file)
                                              (read (current-buffer)))
                            :prompt))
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
         (config (agent-shell-make-agent-config
                  :identifier 'fake
                  :mode-line-name "Fake"
                  :buffer-name "Fake"
                  :shell-prompt "Fake> "
                  :shell-prompt-regexp "Fake> "
                  :client-maker (lambda (buffer)
                                  (agent-shell--make-acp-client
                                   :command (car command)
                                   :command-params (cdr command)
                                   :context-buffer buffer))))
         (buffers (buffer-list))
         (buffer nil)
         (ready nil)
         (done nil))
    (unwind-protect
        (progn
          (make-directory cwd)
          (setq buffer (agent-shell--start :config config :no-focus t
                                           :new-session t :cwd cwd))
          (agent-shell-subscribe-to :shell-buffer buffer :event 'init-finished
                                    :on-event (lambda (_) (setq ready t)))
          (agent-shell-subscribe-to :shell-buffer buffer :event 'turn-complete
                                    :on-event (lambda (_) (setq done t)))
          (when (equal scenario "permission")
            (agent-shell-subscribe-to :shell-buffer buffer :event 'permission-request
                                      :on-event (lambda (event)
                                                  (setq pending (arc-chat-parity-normalize buffer))
                                                  (arc-chat-parity--allow-once event))))
          (arc-chat-parity--wait (lambda () ready) "agent-shell to start")
          (agent-shell-insert :text prompt :submit t :no-focus t :shell-buffer buffer)
          (arc-chat-parity--wait
           (lambda () (or done (not (with-current-buffer buffer (shell-maker-busy)))))
           "the turn to end")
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
