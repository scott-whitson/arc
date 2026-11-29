;;; test-arc-daemon.el --- bin/arc against a real Emacs daemon -*- lexical-binding: t; -*-

;;; Commentary:

;; test-arc-shim.el drives `bin/arc' against a fake emacsclient, which
;; proves the shell's argument handling and nothing about the transport:
;; the `mcp' branch once built an unbalanced form and passed every fake
;; test while never having worked.  This suite starts a real
;; `emacs --fg-daemon' on a socket in a temp directory, with `-Q' and a
;; temp database, and runs the shim against it with ARC_SOCKET.  It never
;; reaches the operator's daemon (a different socket) or database (a
;; different directory), and it always kills the daemon it started.
;;
;; The database is its own temp directory, not the scratch directory
;; test/run.sh passes in: run.sh fails any suite that leaves a file there,
;; because that is how it detects a suite opening the default database.

;;; Code:

(require 'ert)
(require 'json)
(defvar atd-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path atd-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'arc-test-vec0)
(arc-test-ensure-vec0-or-skip!)
(require 'arc)
(require 'arc-index)

(defconst atd-ready-timeout 30
  "Seconds to wait for the daemon to answer before failing.")

(defconst atd-client-timeout 10
  "Seconds any single emacsclient call may take.
A daemon wedged at startup accepts the connection and never answers, and
`call-process' has no deadline of its own; without this the readiness
loop's deadline is never checked again and the suite hangs.")

(defun atd--emacsclient ()
  "Return the emacsclient that belongs to the Emacs running this test."
  (let ((sibling (expand-file-name "emacsclient" invocation-directory)))
    (if (file-executable-p sibling) sibling (executable-find "emacsclient"))))

(defun atd--client-eval (socket form)
  "Evaluate FORM in the daemon at SOCKET; return (STATUS . OUTPUT).
The call runs under coreutils `timeout', as bin/arc's do, so it returns
within `atd-client-timeout' seconds whatever the daemon is doing; status
124 means it gave up."
  (with-temp-buffer
    (let ((status (call-process (or (executable-find "timeout")
                                    (error "coreutils `timeout' is required"))
                                nil t nil
                                (number-to-string atd-client-timeout)
                                (atd--emacsclient) "-s" socket "-e" form)))
      (cons status (string-trim (buffer-string))))))

(defun atd--wait-ready (socket process)
  "Return non-nil once the daemon at SOCKET has finished its --eval args.
The last --eval binds `atd-daemon-ready'; the daemon serves no client
until its command line is done, so seeing it bound means the database
settings before it are in place too.  Nil when PROCESS died or the
daemon did not answer within `atd-ready-timeout' seconds."
  (let ((deadline (+ (float-time) atd-ready-timeout))
        ready)
    (while (and (not ready)
                (process-live-p process)
                (< (float-time) deadline))
      (if (and (file-exists-p socket)
               (equal (atd--client-eval socket "(boundp 'atd-daemon-ready)")
                      '(0 . "t")))
          (setq ready t)
        (sleep-for 0.2)))
    ready))

(defun atd--shim (socket args &optional input)
  "Run bin/arc with ARGS against SOCKET, feeding INPUT on stdin.
Return (STATUS . STDOUT)."
  (let ((process-environment
         (append (list (concat "ARC_SOCKET=" socket)
                       "ARC_TIMEOUT=30"
                       (concat "PATH=" (file-name-directory (atd--emacsclient))
                               path-separator (getenv "PATH")))
                 process-environment))
        (in (make-temp-file "atd-in" nil nil (or input ""))))
    (unwind-protect
        (with-temp-buffer
          (let ((status (apply #'call-process
                               (expand-file-name "bin/arc" atd-root)
                               in (list t nil) nil args)))
            (cons status (buffer-string))))
      (delete-file in))))

(defun atd--parse (s)
  "Parse the JSON string S into alists and lists."
  (let ((json-object-type 'alist) (json-array-type 'list))
    (json-read-from-string s)))

(ert-deftest atd-shim-round-trips-through-a-real-daemon ()
  (let* ((tmp (make-temp-file "atd" t))
         (socket (expand-file-name "s" tmp))
         (db (expand-file-name "db" tmp))
         (vec0 (getenv "ARC_VEC0_PATH"))
         process)
    (unwind-protect
        (progn
          ;; A fixture document, indexed here before the daemon opens the
          ;; same file, so the search below has something to find.
          (make-directory db)
          (let ((arc-db-directory db) (arc--db nil))
            (unwind-protect
                (arc-index-source
                 '(:kind "file" :path "/tmp/atd-fixture.txt"
                   :chunks ((:text "daemon roundtrip token" :line-start 1 :line-end 1)))
                 "test")
              (arc-close-db)))
          (let ((process-environment
                 (cons "ARC_CONFIG=/nonexistent/arc-test-config.eld"
                       process-environment)))
            (setq process
                  (start-process
                   "atd-daemon" (generate-new-buffer " *atd-daemon*")
                   (expand-file-name invocation-name invocation-directory)
                   "-Q" (concat "--fg-daemon=" socket) "-L" atd-root
                   "--eval" "(progn (require 'package) (package-initialize))"
                   "--eval" (format "(setq arc-db-directory %S arc-sqlite-vec-path %S)"
                                    db vec0)
                   ;; The shipped serving init, not a hand-rolled `require':
                   ;; this is what the systemd unit runs, so the round trip
                   ;; below covers it too.
                   "-l" "arc-serve"
                   "--eval" "(defvar atd-daemon-ready t)")))
          (set-process-query-on-exit-flag process nil)
          ;; A failure, not a skip: run.sh counts only suite-level vec0
          ;; skips, so an ERT skip here would let CI pass with the round
          ;; trip unrun.  An environment that genuinely cannot run a daemon
          ;; says so explicitly.
          (unless (atd--wait-ready socket process)
            (let ((why (format "no Emacs daemon came up on %s: %s"
                               socket
                               (with-current-buffer (process-buffer process)
                                 (buffer-string)))))
              (if (equal (getenv "ARC_SKIP_DAEMON_TEST") "1")
                  (ert-skip (concat "ARC_SKIP_DAEMON_TEST=1: " why))
                (ert-fail why))))
          ;; MCP: initialize and tools/list, one response line each.
          (let* ((out (atd--shim
                       socket '("mcp")
                       (concat
                        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}\n"
                        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}\n")))
                 (lines (split-string (cdr out) "\n" t)))
            (should (= (car out) 0))
            (should (= (length lines) 2))
            (let ((init (atd--parse (nth 0 lines)))
                  (tools (atd--parse (nth 1 lines))))
              (should (= (alist-get 'id init) 1))
              (should (equal (alist-get 'name (alist-get 'serverInfo (alist-get 'result init)))
                             "arc"))
              (should (= (alist-get 'id tools) 2))
              (should (= (length (alist-get 'tools (alist-get 'result tools))) 5))))
          ;; CLI search: the keyword arm, so no embedder is needed.
          (let* ((out (atd--shim socket '("search" "--arm" "keyword" "--scope" "everything"
                                          "--json" "--" "roundtrip")))
                 (json (atd--parse (cdr out))))
            (should (= (car out) 0))
            (should (= (alist-get 'schema_version json) 1))
            (should (= (alist-get 'count json) 1))
            (should (equal (alist-get 'path (car (alist-get 'results json)))
                           "/tmp/atd-fixture.txt"))))
      ;; Ask politely, bounded by `atd-client-timeout', give it five
      ;; seconds to exit, then kill it whatever happened.
      (when (and process (process-live-p process))
        (ignore-errors (atd--client-eval socket "(kill-emacs)"))
        (let ((deadline (+ (float-time) 5)))
          (while (and (process-live-p process) (< (float-time) deadline))
            (sleep-for 0.1))))
      (when process
        (ignore-errors (kill-process process)))
      (when process (kill-buffer (process-buffer process)))
      (delete-directory tmp t))))

(provide 'test-arc-daemon)
;;; test-arc-daemon.el ends here
