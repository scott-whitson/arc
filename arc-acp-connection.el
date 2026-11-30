;;; arc-acp-connection.el --- newline-framed JSON-RPC for ACP -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; ACP, the Agent Client Protocol, is JSON-RPC 2.0 over an agent's
;; stdin and stdout with ONE message per line.  Emacs's `jsonrpc.el'
;; speaks the same JSON-RPC but frames each message the way LSP does,
;; with a `Content-Length:' header, so `jsonrpc-process-connection'
;; cannot talk to an agent as it is.  Request ids, replies, timeouts,
;; dispatchers and shutdown are all still wanted, so this file keeps
;; the parent class and replaces only the two framing points: the
;; process filter that reads, and `jsonrpc-connection-send' that writes.
;;
;; Reading.  The process must be binary, so a chunk can end anywhere,
;; including inside a multibyte character.  The parent's initializer
;; sets binary coding; the :after method here sets it again so this file
;; does not depend on that detail of the jsonrpc.el version in use.  The filter therefore keeps
;; unconsumed BYTES in a unibyte slot, cuts complete lines on 0x0A, and
;; decodes each whole line as UTF-8 only then.  A line that is not JSON
;; is not an error: agents print banners and log lines on stdout, and
;; one of those must not kill the session.  It goes to
;; `arc-acp-connection-junk-function' and reading continues.
;;
;; Messages are built and read as plists here, not through
;; `jsonrpc-convert-to-endpoint' and `jsonrpc-convert-from-endpoint':
;; those are internal and differ between the jsonrpc.el versions Emacs
;; 30 and 31 ship.  `jsonrpc-connection-receive' takes the plist with
;; keyword keys in both.

;;; Code:

(require 'cl-lib)
(require 'eieio)
(require 'jsonrpc)

(defvar arc-acp-connection-junk-function #'ignore
  "Function of (CONN LINE) called for a line that is not valid JSON.
Bind or set it per connection; the default drops the line.")

(defclass arc-acp-connection (jsonrpc-process-connection)
  ((-pending
    :initform ""
    :accessor arc-acp-connection--pending
    :documentation "Unibyte bytes received but not yet a whole line.")
   (-in-filter
    :initform nil
    :accessor arc-acp-connection--in-filter
    :documentation "Non-nil while the filter is dispatching lines."))
  :documentation "A JSON-RPC connection framed as one JSON object per line.
Created like `jsonrpc-process-connection': :name, :process,
:request-dispatcher, :notification-dispatcher and :on-shutdown.")

(cl-defmethod initialize-instance :after ((conn arc-acp-connection) _slots)
  ;; The parent installs `jsonrpc--process-filter' (Content-Length framing).
  (set-process-filter (jsonrpc--process conn) #'arc-acp-connection--filter)
  (set-process-coding-system (jsonrpc--process conn) 'binary 'binary))

(cl-defgeneric arc-acp-connection-receive (conn message)
  "Handle MESSAGE, a plist read from CONN.
The default gives it to `jsonrpc-connection-receive', which replies to a
request with whatever the request dispatcher returns.  A method on this
generic can take a message first, such as a request whose reply must wait."
  (jsonrpc-connection-receive conn message))

(defun arc-acp-connection--dispatch-line (conn line)
  "Parse the UTF-8 byte string LINE and hand it to CONN, or report it as junk."
  (let* ((text (decode-coding-string line 'utf-8))
         (msg (condition-case nil
                  (json-parse-string text :object-type 'plist
                                     :null-object nil :false-object :json-false)
                (error nil))))
    (cond ((string-blank-p text))
          ((consp msg) (arc-acp-connection-receive conn msg))
          (t (funcall arc-acp-connection-junk-function conn text)))))

(defun arc-acp-connection--filter (proc string)
  "Process filter for PROC: split STRING, with earlier leftovers, into lines."
  (let ((conn (process-get proc 'jsonrpc-connection)))
    (setf (arc-acp-connection--pending conn)
          (concat (arc-acp-connection--pending conn) string))
    ;; A handler may send, and a reply can arrive re-entrantly.  The outer
    ;; loop re-reads the slot, so a nested call only appends and returns,
    ;; which keeps messages in arrival order.
    (unless (arc-acp-connection--in-filter conn)
      (setf (arc-acp-connection--in-filter conn) t)
      (unwind-protect
          (let (nl)
            (while (setq nl (string-search "\n" (arc-acp-connection--pending conn)))
              (let ((line (substring (arc-acp-connection--pending conn) 0 nl)))
                (setf (arc-acp-connection--pending conn)
                      (substring (arc-acp-connection--pending conn) (1+ nl)))
                (arc-acp-connection--dispatch-line conn line))))
        (setf (arc-acp-connection--in-filter conn) nil)))))

(cl-defmethod jsonrpc-connection-send ((conn arc-acp-connection)
                                       &rest args
                                       &key id method params
                                       (result nil result-supplied-p)
                                       error &allow-other-keys)
  "Write one JSON-RPC message for ARGS to CONN as a single line."
  (let ((msg (list :jsonrpc "2.0")))
    (when id (setq msg (append msg (list :id id))))
    ;; `jsonrpc--reply' passes the request's :method along with the result;
    ;; on the wire a reply has none.
    (when (and method (not result-supplied-p) (not error))
      (setq msg (append msg (list :method
                                  (cond ((keywordp method) (substring (symbol-name method) 1))
                                        ((symbolp method) (symbol-name method))
                                        ((stringp method) method)
                                        (t (error "[arc-acp] invalid method %s" method)))))))
    (when (plist-member args :params) (setq msg (append msg (list :params params))))
    (when error (setq msg (append msg (list :error error))))
    ;; `json-serialize' writes nil as {}; a null result (fs/write_text_file
    ;; for one) must go out as null.
    (when result-supplied-p
      (setq msg (append msg (list :result (or result :null)))))
    (process-send-string (jsonrpc--process conn)
                         (concat (json-serialize msg :false-object :json-false :null-object :null)
                                 "\n"))))

(provide 'arc-acp-connection)
;;; arc-acp-connection.el ends here
