;;; test-arc-crew-mcp.el --- `arc crew-mcp' end to end -*- lexical-binding: t; -*-

;;; Commentary:

;; Runs `bin/arc crew-mcp' with CREW_EMACSCLIENT pointing at a fake
;; emacsclient.  The fake records its argv, can fail or hang once, and
;; otherwise evaluates the form it was given in a batch Emacs that has
;; this checkout's `arc-crew-rpc' loaded.  That Emacs records every call
;; to the heard function and to `arc-crew--rpc-dispatch', which it
;; replaces, so a test sees what the crew's Lisp side received.  The
;; reply goes back through the shell exactly as emacsclient's printed
;; string would.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'arc-crew-rpc)

(defvar crew-mcp-test-root
  (expand-file-name ".." (file-name-directory (or load-file-name buffer-file-name))))

(defvar crew-mcp-test-shim (expand-file-name "bin/arc" crew-mcp-test-root))

(defconst crew-mcp-test-setup
  '(progn
     (require 'arc-crew-rpc)
     (setq arc-crew-directory (file-name-as-directory (expand-file-name "crew" (getenv "FAKE_DIR"))))
     (defun crew-mcp-fake-log (entry)
       (let ((coding-system-for-write 'utf-8))
         (write-region (concat (prin1-to-string entry) "\n") nil
                       (expand-file-name "calls" (getenv "FAKE_DIR")) t 'silent)))
     (defun crew-mcp-fake-file (name)
       (let ((file (expand-file-name name (getenv "FAKE_DIR"))))
         (when (file-exists-p file)
           (with-temp-buffer
             (let ((coding-system-for-read 'utf-8)) (insert-file-contents file))
             (buffer-string)))))
     (setq arc-crew-rpc-heard-function
           (lambda (actor root id) (crew-mcp-fake-log (list 'heard actor root id))))
     (advice-add 'arc-crew--rpc-dispatch :override
                 (lambda (actor root verb args)
                   (crew-mcp-fake-log (list 'dispatch actor root verb args))
                   (let ((error (crew-mcp-fake-file "error")))
                     (when error (arc-crew--fail "%s" error)))
                   (json-parse-string (or (crew-mcp-fake-file "result") "{\"id\":\"c-1\"}")
                                      :object-type 'alist :array-type 'array)))
     (let ((value (eval (car (read-from-string (crew-mcp-fake-file "form"))) t))
           (coding-system-for-write 'utf-8))
       (write-region (prin1-to-string value) nil
                     (expand-file-name "out" (getenv "FAKE_DIR")) nil 'silent)))
  "What the fake emacsclient's batch Emacs evaluates.")

(defconst crew-mcp-test-fake
  "#!/usr/bin/env bash
n=$(ls \"$FAKE_DIR\" | grep -c '^argv-')
printf '%s\\n' \"$@\" > \"$FAKE_DIR/argv-$n\"
if [ -n \"${FAKE_SLEEP_ONCE:-}\" ] && [ ! -e \"$FAKE_DIR/slept\" ]; then
  touch \"$FAKE_DIR/slept\"
  sleep \"$FAKE_SLEEP_ONCE\" >/dev/null 2>&1
fi
if [ -n \"${FAKE_RC:-}\" ]; then
  echo \"emacsclient: can't find socket; have you started the server?\" >&2
  exit \"$FAKE_RC\"
fi
printf '%s' \"${@: -1}\" > \"$FAKE_DIR/form\"
rm -f \"$FAKE_DIR/out\"
\"$FAKE_EMACS\" -Q --batch -L \"$FAKE_ROOT\" -l \"$FAKE_DIR/setup.el\" >/dev/null 2>\"$FAKE_DIR/stderr\" \\
  || { printf '*ERROR*: '; cat \"$FAKE_DIR/stderr\"; exit 1; } >&2
cat \"$FAKE_DIR/out\"
printf '\\n'
"
  "The fake emacsclient.")

(cl-defun crew-mcp-test-run (messages &key env result error)
  "Send MESSAGES, plists, to `arc crew-mcp'; return (RESPONSES CALLS ARGVS).
ENV is extra environment, a list of \"NAME=VALUE\" or \"NAME\" to unset.
RESULT is the JSON text the fake dispatcher returns; ERROR makes it fail
with that message.  RESPONSES are the parsed stdout lines, CALLS the
heard and dispatch calls the Lisp side saw, ARGVS each emacsclient argv."
  (let* ((dir (make-temp-file "crew-mcp-fake" t))
         (project (file-name-as-directory (make-temp-file "crew-mcp-project" t)))
         (fake (expand-file-name "emacsclient" dir))
         (input (expand-file-name "input" dir)))
    (unwind-protect
        (progn
          (with-temp-file fake (insert crew-mcp-test-fake))
          (set-file-modes fake #o755)
          (with-temp-file (expand-file-name "setup.el" dir)
            (prin1 crew-mcp-test-setup (current-buffer)))
          (let ((coding-system-for-write 'utf-8))
            (when result (write-region result nil (expand-file-name "result" dir)))
            (when error (write-region error nil (expand-file-name "error" dir)))
            (with-temp-file input
              (dolist (m messages)
                (insert (decode-coding-string (json-serialize m) 'utf-8) "\n"))))
          (let* ((process-environment
                  (append env
                          (list "CREW_AGENT=owner@my-app"
                                (concat "CREW_PROJECT=" project)
                                "CREW_EMACS_SOCKET=/tmp/sock"
                                (concat "CREW_EMACSCLIENT=" fake)
                                (concat "FAKE_DIR=" dir)
                                (concat "FAKE_ROOT=" crew-mcp-test-root)
                                (concat "FAKE_EMACS="
                                        (expand-file-name invocation-name invocation-directory)))
                          process-environment))
                 (out (with-temp-buffer
                        (let ((coding-system-for-read 'utf-8))
                          (call-process crew-mcp-test-shim input '(t nil) nil "crew-mcp"))
                        (buffer-string))))
            (list
             (mapcar (lambda (line)
                       (json-parse-string line :object-type 'alist :false-object :false
                                          :null-object nil))
                     (split-string out "\n" t))
             (let ((file (expand-file-name "calls" dir)) calls)
               (when (file-exists-p file)
                 (with-temp-buffer
                   (let ((coding-system-for-read 'utf-8)) (insert-file-contents file))
                   (condition-case nil
                       (while t (push (read (current-buffer)) calls))
                     (end-of-file nil))))
               (nreverse calls))
             (cl-loop for n from 0
                      for file = (expand-file-name (format "argv-%d" n) dir)
                      while (file-exists-p file)
                      collect (with-temp-buffer
                                (let ((coding-system-for-read 'utf-8))
                                  (insert-file-contents file))
                                (split-string (buffer-string) "\n" t))))))
      (delete-directory dir t)
      (delete-directory project t))))

(defun crew-mcp-test-call (id name arguments)
  "A `tools/call' message with ID calling tool NAME with ARGUMENTS, a plist."
  `(:jsonrpc "2.0" :id ,id :method "tools/call"
             :params (:name ,name :arguments ,(or arguments (make-hash-table)))))

(defun crew-mcp-test-text (response)
  "The text of tool-call RESPONSE's first content item."
  (alist-get 'text (aref (alist-get 'content (alist-get 'result response)) 0)))

(defun crew-mcp-test-error-p (response)
  "Non-nil when tool-call RESPONSE is an `isError' result."
  (eq (alist-get 'isError (alist-get 'result response)) t))

(defun crew-mcp-test-dispatches (calls)
  "The dispatch entries of CALLS, without the leading symbol."
  (mapcar #'cdr (seq-filter (lambda (c) (eq (car c) 'dispatch)) calls)))

(ert-deftest crew-mcp-initialize-and-list-tools ()
  (pcase-let ((`(,out ,_ ,_)
               (crew-mcp-test-run
                (list '(:jsonrpc "2.0" :id 1 :method "initialize"
                                 :params (:protocolVersion "2025-06-18"
                                          :clientInfo (:name "t")))
                      '(:jsonrpc "2.0" :method "notifications/initialized")
                      '(:jsonrpc "2.0" :id 2 :method "tools/list")))))
    (should (= (length out) 2))
    (let-alist (car out)
      (should (equal .result.serverInfo.name "arc-crew"))
      (should (equal .result.protocolVersion "2025-06-18")))
    (let ((tools (append (alist-get 'tools (alist-get 'result (cadr out))) nil)))
      (should (equal (sort (mapcar (lambda (tool) (alist-get 'name tool)) tools) #'string<)
                     (sort (list "crew_mine" "crew_list" "crew_show" "crew_create"
                                 "crew_claim" "crew_note" "crew_handoff" "crew_stage"
                                 "crew_park" "crew_done" "crew_checkpoint")
                           #'string<)))
      (dolist (tool tools)
        (should (eq (alist-get 'additionalProperties (alist-get 'inputSchema tool))
                    :false))))))

(ert-deftest crew-mcp-heard-on-each-list ()
  "A member that never calls a crew tool is still heard from once it lists them.
Every list is reported; `arc-crew--heard' acts only on the first."
  (pcase-let ((`(,_ ,calls ,_)
               (crew-mcp-test-run (list '(:jsonrpc "2.0" :id 1 :method "tools/list")
                                        '(:jsonrpc "2.0" :id 2 :method "tools/list")))))
    (should (equal (mapcar (lambda (c) (list (car c) (nth 1 c) (nth 3 c))) calls)
                   '((heard "owner@my-app" nil) (heard "owner@my-app" nil))))))

(ert-deftest crew-mcp-no-heard-without-a-tool-list ()
  (pcase-let ((`(,_ ,calls ,argvs)
               (crew-mcp-test-run
                (list '(:jsonrpc "2.0" :id 1 :method "initialize" :params ())))))
    ;; Emacs answered the initialize, and heard nothing from it.
    (should (= (length argvs) 1))
    (should (null calls))))

(ert-deftest crew-mcp-identity-from-environment ()
  (pcase-let ((`(,out ,calls ,argvs)
               (crew-mcp-test-run
                (list (crew-mcp-test-call 3 "crew_claim" '(:id "c-1" :actor "human"))))))
    (should-not (crew-mcp-test-error-p (car out)))
    (should (equal (seq-take (car argvs) 2) '("-s" "/tmp/sock")))
    (should (string-match-p "(arc-crew-mcp-dispatch " (car (last (car argvs)))))
    (pcase-let ((`((,actor ,root ,verb ,args)) (crew-mcp-test-dispatches calls)))
      (should (equal actor "owner@my-app"))
      (should (string-prefix-p temporary-file-directory root))
      (should (equal verb "claim"))
      ;; The smuggled actor is dropped.
      (should (equal args '((id . "c-1")))))
    (should (equal (nth 3 (assq 'heard calls)) "c-1"))))

(ert-deftest crew-mcp-emacs-error-becomes-tool-error ()
  (pcase-let ((`(,out ,_ ,_)
               (crew-mcp-test-run (list (crew-mcp-test-call 4 "crew_claim" '(:id "c-1")))
                                  :error "check@x does not own c-1")))
    (should (crew-mcp-test-error-p (car out)))
    (should (string-match-p "does not own" (crew-mcp-test-text (car out))))))

(ert-deftest crew-mcp-unreachable-emacs-becomes-error-reply ()
  "A transport failure is a JSON-RPC error, as `arc mcp' answers a busy daemon."
  (pcase-let ((`(,out ,_ ,_)
               (crew-mcp-test-run (list (crew-mcp-test-call 5 "crew_list" nil))
                                  :env '("FAKE_RC=1"))))
    (let-alist (car out)
      (should (equal .id 5))
      (should (equal .error.code -32603))
      (should (string-match-p "reach Emacs" .error.message)))))

(ert-deftest crew-mcp-long-reply-is-read ()
  "A long reply is read whole.  The Python server misread one (2026-10-12)."
  (pcase-let ((`(,out ,_ ,_)
               (crew-mcp-test-run
                (list (crew-mcp-test-call 9 "crew_list" nil))
                :result (json-serialize
                         (vconcat (cl-loop for n from 1 to 400
                                           collect (list :id (format "c-%d" n))))))))
    (should-not (crew-mcp-test-error-p (car out)))
    (should (string-match-p "\"c-400\"" (crew-mcp-test-text (car out))))))

(ert-deftest crew-mcp-long-reply-intact ()
  "A reply over 8 KB with a quote, a backslash, a newline and é arrives unchanged."
  (let ((text (concat (make-string 9000 ?x) "\"q\\b\nend é")))
    (pcase-let ((`(,out ,_ ,_)
                 (crew-mcp-test-run (list (crew-mcp-test-call 9 "crew_show" '(:id "c-1")))
                                    :result (decode-coding-string
                                             (json-serialize (list :text text)) 'utf-8))))
      (should (equal (alist-get 'text (json-parse-string (crew-mcp-test-text (car out))
                                                         :object-type 'alist))
                     text)))))

(ert-deftest crew-mcp-unknown-tool-and-method ()
  (pcase-let ((`(,out ,calls ,_)
               (crew-mcp-test-run (list (crew-mcp-test-call 6 "rm" nil)
                                        '(:jsonrpc "2.0" :id 7 :method "nope")))))
    (should (crew-mcp-test-error-p (car out)))
    (should (equal (alist-get 'code (alist-get 'error (cadr out))) -32601))
    (should (null (crew-mcp-test-dispatches calls)))))

(ert-deftest crew-mcp-unicode-arguments-pass-through ()
  (let ((title "Fix “quotes” and \"these\" and \\ and 日本 and 🚀"))
    (pcase-let ((`(,_ ,calls ,_)
                 (crew-mcp-test-run
                  (list (crew-mcp-test-call 8 "crew_create"
                                            `(:title ,title :owner "check@my-app" :brief "b"))))))
      (should (equal (alist-get 'title (nth 3 (car (crew-mcp-test-dispatches calls))))
                     title)))))

(ert-deftest crew-mcp-request-id-filled ()
  "A create without a request_id gets a UUID, filled by the shell."
  (pcase-let ((`(,_ ,calls ,_)
               (crew-mcp-test-run
                (list (crew-mcp-test-call 9 "crew_create"
                                          '(:title "t" :owner "check@my-app" :brief "b"))))))
    (should (= (length (alist-get 'request_id (nth 3 (car (crew-mcp-test-dispatches calls)))))
               36))))

(ert-deftest crew-mcp-agents-request-id-kept ()
  (pcase-let ((`(,_ ,calls ,_)
               (crew-mcp-test-run
                (list (crew-mcp-test-call 9 "crew_create"
                                          '(:title "t" :owner "check@my-app" :brief "b"
                                                   :request_id "r-1"))))))
    (should (equal (alist-get 'request_id (nth 3 (car (crew-mcp-test-dispatches calls))))
                   "r-1"))))

(ert-deftest crew-mcp-timed-out-create-retried-with-same-request-id ()
  "2026-10-07: crew_create timed out, but Emacs had made the item."
  (pcase-let ((`(,out ,calls ,argvs)
               (crew-mcp-test-run
                (list (crew-mcp-test-call 9 "crew_create"
                                          '(:title "t" :owner "check@my-app" :brief "b")))
                :env '("FAKE_SLEEP_ONCE=3" "CREW_RPC_TIMEOUT=1"))))
    (should-not (crew-mcp-test-error-p (car out)))
    (should (= (length argvs) 2))
    ;; The retry sends the very same form, request_id included, and that
    ;; id is the one the dispatcher saw.
    (should (equal (car argvs) (cadr argvs)))
    (let ((id (alist-get 'request_id (nth 3 (car (crew-mcp-test-dispatches calls))))))
      (should (= (length id) 36))
      (should (string-search id (car (last (car argvs))))))))

(ert-deftest crew-mcp-rejects-a-non-positive-timeout ()
  "CREW_RPC_TIMEOUT=0 exits non-zero with a message and starts no loop."
  (let* ((dir (make-temp-file "crew-mcp-timeout" t))
         (marker (expand-file-name "ran" dir))
         (client (expand-file-name "emacsclient" dir)))
    (unwind-protect
        (progn
          (with-temp-file client (insert "#!/bin/sh\ntouch " marker "\n"))
          (set-file-modes client #o755)
          (dolist (bad '("0" "0.0" "." "1.2.3"))
            (let ((process-environment (append (list (concat "CREW_RPC_TIMEOUT=" bad)
                                                     (concat "CREW_EMACSCLIENT=" client))
                                               process-environment)))
              (with-temp-buffer
                (let ((status (call-process crew-mcp-test-shim nil t nil "crew-mcp")))
                  (should-not (eq status 0))
                  (should (string-match-p "CREW_RPC_TIMEOUT must be a positive number"
                                          (buffer-string)))))))
          (should-not (file-exists-p marker)))
      (delete-directory dir t))))

(ert-deftest crew-mcp-timed-out-claim-not-retried ()
  (pcase-let ((`(,out ,_ ,argvs)
               (crew-mcp-test-run (list (crew-mcp-test-call 10 "crew_claim" '(:id "c-1")))
                                  :env '("FAKE_SLEEP_ONCE=3" "CREW_RPC_TIMEOUT=1"))))
    (should (equal (alist-get 'code (alist-get 'error (car out))) -32603))
    (should (= (length argvs) 1))))

(ert-deftest crew-mcp-no-arc-socket ()
  "Unset CREW_EMACS_SOCKET means no `-s', whatever ARC_SOCKET says."
  (pcase-let ((`(,_ ,_ ,argvs)
               (crew-mcp-test-run (list '(:jsonrpc "2.0" :id 1 :method "ping"))
                                  :env '("ARC_SOCKET=arc" "CREW_EMACS_SOCKET"))))
    (should (= (length argvs) 1))
    (should-not (member "-s" (car argvs)))))

(ert-deftest crew-mcp-socket-from-env ()
  (pcase-let ((`(,_ ,_ ,argvs)
               (crew-mcp-test-run (list '(:jsonrpc "2.0" :id 1 :method "ping"))
                                  :env '("CREW_EMACS_SOCKET=/tmp/x"))))
    (should (equal (seq-take (car argvs) 2) '("-s" "/tmp/x")))))

(provide 'test-arc-crew-mcp)
;;; test-arc-crew-mcp.el ends here
