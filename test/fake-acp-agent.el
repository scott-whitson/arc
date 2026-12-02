;;; fake-acp-agent.el --- a scripted ACP agent for tests -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; Run as `emacs -Q -batch -l test/fake-acp-agent.el SCENARIO LOG'.  It
;; speaks ACP over stdin and stdout, one JSON object per line, and does
;; only what SCENARIO says, so a test needs no live agent or model.
;; SCENARIO is a file holding one plist:
;;
;;   (:capabilities (:loadSession t)   ; initialize result agentCapabilities
;;    :turns (STEPS ...)               ; one list of steps per session/prompt
;;    :load-updates (UPDATE ...)       ; sent before session/load is answered;
;;                                     ; a (:raw STRING) item is written verbatim
;;    :load-exit CODE                  ; exit on session/load instead of answering
;;    :load-result PLIST               ; session/load result (default nil)
;;    :new-result PLIST                ; session/new result (default (:sessionId "fake-1"))
;;    :new-error (CODE MESSAGE)        ; answer session/new with this error instead
;;    :mode-error (CODE MESSAGE)       ; answer session/set_mode with this error
;;    :config-error t                  ; answer session/set_config_option with an error
;;    :config-result PLIST)            ; ... else with this result (default nil)
;;
;; session/set_mode is answered with a nil result unless :mode-error.
;;
;; A step is one of
;;   (:update PARAMS-UPDATE)       session/update notification
;;   (:request METHOD PARAMS)      agent-to-client request; waits for the reply
;;   (:raw STRING)                 written verbatim, with a newline
;;   (:split UPDATE)               one update written in two writes, cut inside
;;                                 the first multibyte character
;;   (:sleep SECONDS)              pause, still watching for session/cancel
;;   (:stop REASON)                answer the session/prompt
;;   (:error CODE MESSAGE)         answer the session/prompt with an error
;;   (:exit CODE)                  exit at once
;; The string "FILE" inside a step becomes $FAKE_ACP_FILE.  The session id is
;; always "fake-1".  Every received message is appended to LOG as a printed
;; plist.  session/cancel skips the rest of the turn and the prompt is
;; answered with stopReason "cancelled".
;;
;; Stdin is not read with `read-string': that blocks, so a cancel sent during
;; a :sleep would go unseen.  A child `cat' on this process's own fd 0 feeds
;; a process filter instead (Linux only, which is where the tests run), and
;; waits use `accept-process-output'.  Output goes through
;; `send-string-to-terminal', which flushes at once; batch `princ' buffers.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)

(defvar fake-acp--scenario nil)
(defvar fake-acp--log nil)
(defvar fake-acp--turns nil "Turns of the scenario not yet run.")
(defvar fake-acp--pending "" "Unibyte stdin bytes not yet a whole line.")
(defvar fake-acp--prompts nil "Ids of session/prompt requests not yet run.")
(defvar fake-acp--cancelled nil)
(defvar fake-acp--replies (make-hash-table :test 'equal)
  "Replies from the client to our requests, by id.")
(defvar fake-acp--next-id 1000)
(defvar fake-acp--eof nil)

(defun fake-acp--write-raw (bytes)
  "Write the unibyte string BYTES to stdout now."
  (send-string-to-terminal bytes))

(defun fake-acp--send (msg)
  "Write MSG, a plist, as one line."
  (fake-acp--write-raw
   (concat (json-serialize (append '(:jsonrpc "2.0") msg) :false-object :json-false)
           "\n")))

(defun fake-acp--log (msg)
  (write-region (concat (prin1-to-string msg) "\n") nil fake-acp--log t 'silent))

(defun fake-acp--subst (x)
  "Replace the string \"FILE\" in X, deeply, by $FAKE_ACP_FILE."
  (cond ((equal x "FILE") (or (getenv "FAKE_ACP_FILE") ""))
        ((consp x) (cons (fake-acp--subst (car x)) (fake-acp--subst (cdr x))))
        ((vectorp x) (vconcat (mapcar #'fake-acp--subst x)))
        (t x)))

(defun fake-acp--handle (msg)
  "React to MSG from the client."
  (fake-acp--log msg)
  (let ((id (plist-get msg :id))
        (method (plist-get msg :method)))
    (cond
     ((and id (null method))            ; a reply to one of our requests
      (puthash id msg fake-acp--replies))
     ((equal method "initialize")
      (fake-acp--send `(:id ,id :result
                            (:protocolVersion 1 :agentCapabilities
                                              ,(plist-get fake-acp--scenario :capabilities)))))
     ((and (equal method "session/load") (plist-get fake-acp--scenario :load-exit))
      (kill-emacs (plist-get fake-acp--scenario :load-exit)))
     ((equal method "session/load")
      (dolist (update (plist-get fake-acp--scenario :load-updates))
        (if (eq (car update) :raw)
            (fake-acp--write-raw (concat (encode-coding-string (cadr update) 'utf-8) "\n"))
          (fake-acp--send `(:method "session/update"
                                    :params (:sessionId "fake-1" :update ,update)))))
      (fake-acp--send `(:id ,id :result ,(plist-get fake-acp--scenario :load-result))))
     ((and (equal method "session/new") (plist-get fake-acp--scenario :new-error))
      (let ((err (plist-get fake-acp--scenario :new-error)))
        (fake-acp--send `(:id ,id :error (:code ,(car err) :message ,(cadr err))))))
     ((and (equal method "session/set_mode") (plist-get fake-acp--scenario :mode-error))
      (let ((err (plist-get fake-acp--scenario :mode-error)))
        (fake-acp--send `(:id ,id :error (:code ,(car err) :message ,(cadr err))))))
     ((equal method "session/new")
      (fake-acp--send `(:id ,id :result ,(or (plist-get fake-acp--scenario :new-result)
                                             '(:sessionId "fake-1")))))
     ((and (equal method "session/set_config_option")
           (plist-get fake-acp--scenario :config-error))
      (fake-acp--send `(:id ,id :error (:code -32602 :message "bad model"))))
     ((equal method "session/set_config_option")
      (fake-acp--send `(:id ,id :result ,(plist-get fake-acp--scenario :config-result))))
     ((equal method "session/set_mode")
      (fake-acp--send `(:id ,id :result nil)))
     ((equal method "session/prompt")
      (setq fake-acp--cancelled nil)
      (setq fake-acp--prompts (append fake-acp--prompts (list id))))
     ((equal method "session/cancel")
      (setq fake-acp--cancelled t))
     (id (fake-acp--send `(:id ,id :error (:code -32601 :message "method not found")))))))

(defun fake-acp--filter (_proc string)
  (setq fake-acp--pending (concat fake-acp--pending string))
  (let (nl)
    (while (setq nl (string-search "\n" fake-acp--pending))
      (let ((line (decode-coding-string (substring fake-acp--pending 0 nl) 'utf-8)))
        (setq fake-acp--pending (substring fake-acp--pending (1+ nl)))
        (unless (string-blank-p line)
          (fake-acp--handle (json-parse-string line :object-type 'plist
                                               :null-object nil
                                               :false-object :json-false)))))))

(defun fake-acp--wait (pred timeout)
  "Run process output until PRED is non-nil or TIMEOUT seconds pass."
  (let ((deadline (+ (float-time) timeout)))
    (while (and (not (funcall pred)) (not fake-acp--eof)
                (< (float-time) deadline))
      (accept-process-output nil 0.02))))

(defun fake-acp--run-step (step id)
  "Run STEP of the turn answering prompt ID."
  (pcase (car step)
    (:update (fake-acp--send `(:method "session/update"
                                       :params (:sessionId "fake-1" :update ,(cadr step)))))
    (:request
     (let ((rid (cl-incf fake-acp--next-id)))
       (fake-acp--send `(:id ,rid :method ,(cadr step) :params ,(caddr step)))
       (fake-acp--wait (lambda () (or fake-acp--cancelled (gethash rid fake-acp--replies)))
                       30)))
    (:raw (fake-acp--write-raw (concat (encode-coding-string (cadr step) 'utf-8) "\n")))
    (:split
     (let* ((line (encode-coding-string
                   (json-serialize `(:jsonrpc "2.0" :method "session/update"
                                              :params (:sessionId "fake-1" :update ,(cadr step))))
                   'utf-8))
            ;; Cut one byte into the first multibyte character, if any.
            (lead (string-match "[\200-\377]" line))
            (cut (if lead (1+ lead) (/ (length line) 2))))
       (fake-acp--write-raw (substring line 0 cut))
       (sleep-for 0.05)
       (fake-acp--write-raw (concat (substring line cut) "\n"))))
    (:sleep (fake-acp--wait (lambda () fake-acp--cancelled) (cadr step)))
    (:stop (fake-acp--send `(:id ,id :result (:stopReason ,(cadr step)))))
    (:error (fake-acp--send `(:id ,id :error (:code ,(cadr step) :message ,(caddr step)))))
    (:exit (kill-emacs (cadr step)))))

(defun fake-acp--run-turn (id)
  (let ((steps (fake-acp--subst (pop fake-acp--turns)))
        (stopped nil))
    (while (and steps (not fake-acp--cancelled))
      (let ((step (pop steps)))
        (fake-acp--run-step step id)
        (when (memq (car step) '(:stop :error)) (setq stopped t))))
    (unless stopped
      (fake-acp--send `(:id ,id :result
                            (:stopReason ,(if fake-acp--cancelled "cancelled" "end_turn")))))))

(defun fake-acp-main ()
  "Entry point: read SCENARIO and LOG from the command line, then serve."
  (let ((scenario-file (nth 0 command-line-args-left))
        (log-file (nth 1 command-line-args-left)))
    (setq command-line-args-left nil
          fake-acp--log log-file
          fake-acp--scenario
          (with-temp-buffer (insert-file-contents scenario-file) (read (current-buffer)))
          fake-acp--turns (plist-get fake-acp--scenario :turns))
    (make-process :name "fake-acp-stdin" :noquery t :connection-type 'pipe
                  :command (list "cat" (format "/proc/%d/fd/0" (emacs-pid)))
                  :coding 'binary
                  :filter #'fake-acp--filter
                  :sentinel (lambda (_p _e) (setq fake-acp--eof t)))
    (while (not fake-acp--eof)
      (if fake-acp--prompts
          (fake-acp--run-turn (pop fake-acp--prompts))
        (accept-process-output nil 0.02)))
    (kill-emacs 0)))

(fake-acp-main)
;;; fake-acp-agent.el ends here
