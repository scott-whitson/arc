;;; test-arc-chat-parity.el --- agent-shell matches its chat goldens -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; Each scenario in test/fixtures/chat/ is played through the real
;; agent-shell in batch, against test/fake-acp-agent.el, and the
;; normalized buffer must equal test/golden/chat/NAME.eld.  These tests
;; guard the goldens themselves: a later agent-shell release that draws
;; differently fails here, and the goldens are then regenerated on
;; purpose (see test/arc-chat-parity.el).  They skip where agent-shell is
;; not installed.
;;
;; agent-shell runs in batch, so no interactive capture is needed.  Two
;; things differ from an interactive Emacs: images are not displayed
;; (the buffer text, a markdown image link, is the same), and
;; `format-mode-line' returns "" in batch, so the header is read by
;; `arc-chat-parity--batch-mode-line'.

;;; Code:

(require 'ert)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'arc-chat-parity)

(defmacro atcp--deftest (name)
  "Define the test that scenario NAME matches its golden."
  `(ert-deftest ,(intern (format "atcp-agent-shell-matches-golden/%s" name)) ()
     ,(format "agent-shell draws scenario %s as its golden says." name)
     (skip-unless (locate-library "agent-shell"))
     (let ((golden (arc-chat-parity-read-golden ,name))
           (actual (arc-chat-parity-agent-shell ,name)))
       (should (equal (plist-get actual :text) (plist-get golden :text)))
       (should (equal (plist-get actual :header) (plist-get golden :header)))
       (should (equal (plist-get actual :faces) (plist-get golden :faces)))
       (should (equal (plist-get actual :invisible) (plist-get golden :invisible))))))

(defmacro atcp--arc-deftest (name)
  "Define the test that ARC draws scenario NAME as its golden says."
  `(ert-deftest ,(intern (format "atcp-arc-matches-golden/%s" name)) ()
     ,(format "ARC draws scenario %s as agent-shell does." name)
     (let ((golden (arc-chat-parity-read-golden ,name))
           (actual (arc-chat-parity-arc ,name)))
       ;; Ruling R9: the normalizer renames only hidden markers.
       (should-not (plist-get actual :visible-markers))
       (should (equal (plist-get actual :text) (plist-get golden :text)))
       (should (equal (plist-get actual :header) (plist-get golden :header)))
       (should (equal (plist-get actual :faces) (plist-get golden :faces)))
       (should (equal (plist-get actual :invisible) (plist-get golden :invisible))))))

(defmacro atcp--deftests ()
  `(progn ,@(mapcar (lambda (name) `(atcp--deftest ,name)) arc-chat-parity-goldens)
          ,@(mapcar (lambda (name) `(atcp--arc-deftest ,name)) arc-chat-parity-goldens)))

(atcp--deftests)

(provide 'test-arc-chat-parity)
;;; test-arc-chat-parity.el ends here
