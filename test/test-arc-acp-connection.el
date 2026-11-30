;;; test-arc-acp-connection.el --- newline-framed jsonrpc for ACP -*- lexical-binding: t; -*-
(require 'ert)
(defvar arf-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path arf-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'cl-lib)
(require 'arc-acp-connection)
(require 'arc-test-helpers)

(defvar arf--conns nil "Connections made by the running test, for cleanup.")

(defun arf--connection (command &optional on-notify)
  "Return an `arc-acp-connection' over a process running COMMAND.
ON-NOTIFY is called with (METHOD PARAMS) for each notification."
  (let ((conn (make-instance
               'arc-acp-connection
               :name (format "arf-%d" (length arf--conns))
               :process (make-process :name "arf" :command command
                                      :connection-type 'pipe :noquery t
                                      :stderr (generate-new-buffer " *arf-err*"))
               :request-dispatcher #'ignore
               :notification-dispatcher
               (lambda (_c method params)
                 (when on-notify (funcall on-notify method params))))))
    (push conn arf--conns)
    conn))

(defmacro arf--with-conns (&rest body)
  "Run BODY, then shut down every connection it made."
  (declare (indent 0))
  `(let ((arf--conns nil))
     (unwind-protect (progn ,@body)
       (dolist (c arf--conns) (ignore-errors
                           (set-process-sentinel (jsonrpc--process c) #'ignore)
                           (delete-process (jsonrpc--process c)))))))

(defun arf--idle ()
  "A connection over `cat', which never replies, for feeding the filter."
  (arf--connection '("cat")))

(defun arf--feed (conn string)
  (arc-acp-connection--filter (jsonrpc--process conn) string))

(defun arf--scenario (plist)
  (let ((f (make-temp-file "arf-scenario")))
    (with-temp-file f (prin1 plist (current-buffer)))
    f))

(ert-deftest arf-a-request-gets-its-reply ()
  (arf--with-conns
    (let* ((log (make-temp-file "arf-log"))
           (conn (arf--connection
                  (arc-test-fake-agent (arf--scenario '(:capabilities (:loadSession t))) log)))
           (res (jsonrpc-request conn "initialize" '(:protocolVersion 1) :timeout 10)))
      (should (equal (plist-get res :protocolVersion) 1))
      (should (eq (plist-get (plist-get res :agentCapabilities) :loadSession) t)))))

(ert-deftest arf-two-messages-in-one-chunk-are-both-handled ()
  (arf--with-conns
    (let* ((seen nil)
           (conn (arf--connection '("cat") (lambda (m p) (push (list m p) seen)))))
      (arf--feed conn (concat "{\"jsonrpc\":\"2.0\",\"method\":\"a\",\"params\":{\"n\":1}}\n"
                              "{\"jsonrpc\":\"2.0\",\"method\":\"b\",\"params\":{\"n\":2}}\n"))
      (should (equal (mapcar (lambda (x) (cons (car x) (plist-get (cadr x) :n)))
                             (reverse seen))
                     '((a . 1) (b . 2)))))))

(ert-deftest arf-a-message-split-across-chunks-is-handled-once ()
  (arf--with-conns
    (let* ((seen nil)
           (conn (arf--connection '("cat") (lambda (m _p) (push m seen))))
           (line "{\"jsonrpc\":\"2.0\",\"method\":\"a\",\"params\":{}}\n"))
      (arf--feed conn (substring line 0 20))
      (should (null seen))
      (arf--feed conn (substring line 20))
      (should (equal seen '(a))))))

(ert-deftest arf-a-character-split-across-chunks-decodes ()
  (arf--with-conns
    (let* ((seen nil)
           (conn (arf--connection '("cat") (lambda (_m p) (push (plist-get p :text) seen))))
           (bytes (encode-coding-string
                   "{\"jsonrpc\":\"2.0\",\"method\":\"a\",\"params\":{\"text\":\"a—b\"}}\n" 'utf-8))
           (cut (1+ (string-match "\342" bytes))))
      (arf--feed conn (substring bytes 0 cut))
      (arf--feed conn (substring bytes cut))
      (should (equal seen '("a—b"))))))

(ert-deftest arf-a-junk-line-is-a-notice-not-an-error ()
  (arf--with-conns
    (let* ((junk nil) (seen nil)
           (arc-acp-connection-junk-function (lambda (_c line) (push line junk)))
           (conn (arf--connection '("cat") (lambda (m _p) (push m seen)))))
      (arf--feed conn (concat "not json\n"
                              "{\"jsonrpc\":\"2.0\",\"method\":\"a\",\"params\":{}}\n"))
      (should (equal junk '("not json")))
      (should (equal seen '(a))))))

(ert-deftest arf-sends-one-line-per-message ()
  (arf--with-conns
    (let* ((log (make-temp-file "arf-log"))
           (conn (arf--connection (arc-test-fake-agent (arf--scenario '(:turns nil)) log))))
      (jsonrpc-request conn "initialize" '(:protocolVersion 1) :timeout 10)
      (let ((first (car (arc-test-fake-log log))))
        (should (equal (plist-get first :jsonrpc) "2.0"))
        (should (equal (plist-get first :method) "initialize"))
        (should (= 1 (length (arc-test-fake-log log))))))))

(ert-deftest arf-a-reply-to-an-agent-request-carries-no-method ()
  (arf--with-conns
    (let* ((log (make-temp-file "arf-log"))
           (sc (arf--scenario '(:turns (((:request "fs/write_text_file" (:path "p"))
                                         (:stop "end_turn"))))))
           (conn (make-instance
                  'arc-acp-connection :name "arf-reply"
                  :process (make-process :name "arf" :noquery t :connection-type 'pipe
                                         :command (arc-test-fake-agent sc log)
                                         :stderr (generate-new-buffer " *arf-err*"))
                  :request-dispatcher (lambda (_c _m _p) '(:ok t))
                  :notification-dispatcher #'ignore)))
      (push conn arf--conns)
      (jsonrpc-request conn "session/prompt" '(:sessionId "fake-1") :timeout 10)
      (let ((reply (cl-find-if (lambda (m) (plist-member m :result))
                               (arc-test-fake-log log))))
        (should reply)
        (should-not (plist-member reply :method))
        (should (eq (plist-get (plist-get reply :result) :ok) t))))))

(defun arf--prompt-conn (steps notify)
  "Connection to a fake agent whose one turn is STEPS; NOTIFY gets (METHOD PARAMS)."
  (arf--connection (arc-test-fake-agent
                    (arf--scenario `(:turns (,steps))) (make-temp-file "arf-log"))
                   notify))

(ert-deftest arf-a-split-step-through-a-real-process-arrives-once-and-decodes ()
  (arf--with-conns
    (let* ((texts nil)
           (conn (arf--prompt-conn
                  '((:split (:sessionUpdate "agent_message_chunk"
                             :content (:type "text" :text "a—b")))
                    (:stop "end_turn"))
                  (lambda (_m p)
                    (push (plist-get (plist-get (plist-get p :update) :content) :text) texts)))))
      (jsonrpc-request conn "session/prompt" '(:sessionId "fake-1") :timeout 10)
      (should (equal texts '("a—b"))))))

(ert-deftest arf-a-raw-junk-step-through-a-real-process-is-a-notice ()
  (arf--with-conns
    (let* ((junk nil) (seen nil)
           (arc-acp-connection-junk-function (lambda (_c line) (push line junk)))
           (conn (arf--prompt-conn
                  '((:raw "not json")
                    (:update (:sessionUpdate "agent_message_chunk"))
                    (:stop "end_turn"))
                  (lambda (m _p) (push m seen))))
           (res (jsonrpc-request conn "session/prompt" '(:sessionId "fake-1") :timeout 10)))
      (should (equal junk '("not json")))
      (should (equal seen '(session/update)))
      (should (equal (plist-get res :stopReason) "end_turn")))))

(ert-deftest arf-a-nil-result-reply-goes-out-as-null ()
  (arf--with-conns
    (let* ((conn (arf--idle)) (sent nil))
      (cl-letf (((symbol-function 'process-send-string)
                 (lambda (_p s) (push s sent))))
        (jsonrpc-connection-send conn :id 7 :result nil)
        (jsonrpc-connection-send conn :id 8 :method "m" :params nil))
      (should (string-match-p "\"result\":null" (cadr sent)))
      (should-not (string-match-p "null" (car sent))))))

(provide 'test-arc-acp-connection)
;;; test-arc-acp-connection.el ends here
