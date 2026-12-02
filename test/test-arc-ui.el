;;; test-arc-ui.el --- ARC's copied display libraries -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; Covers arc-ui, arc-markdown, arc-faces, arc-styles and arc-shell,
;; which are agent-shell's and shell-maker's code under ARC's names.

;;; Code:

(require 'ert)
(require 'cl-lib)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'arc-chat-parity)
(require 'arc-ui)
(require 'arc-markdown)
(require 'arc-faces)
(require 'arc-styles)
(require 'arc-shell)

(defconst atui--root
  (expand-file-name ".." (file-name-directory (or load-file-name buffer-file-name))))

(ert-deftest atui-fragment-roundtrip ()
  "A fragment collapses and expands, hiding and showing its body."
  (with-temp-buffer
    (let ((inhibit-read-only t))
      (arc-ui-update-fragment
       (arc-ui-make-fragment-model :namespace-id "1" :block-id "b"
                                   :label-left "Label" :body "the body text")
       :expanded t)
      (goto-char (point-min))
      (search-forward "the body text")
      (should-not (invisible-p (match-beginning 0)))
      (goto-char (point-min))
      (search-forward "Label")
      (arc-ui-toggle-fragment)
      (goto-char (point-min))
      (search-forward "the body text")
      (should (invisible-p (match-beginning 0)))
      (goto-char (point-min))
      (search-forward "Label")
      (arc-ui-toggle-fragment)
      (goto-char (point-min))
      (search-forward "the body text")
      (should-not (invisible-p (match-beginning 0))))))

(defun atui--render (replace-fn text)
  (with-temp-buffer
    (insert text)
    (funcall replace-fn :force t :complete t)
    (format "%S" (arc-chat-parity-normalize (current-buffer)))))

(ert-deftest atui-markdown-matches-upstream ()
  "arc-markdown renders the message scenario like agent-shell-markdown."
  (skip-unless (locate-library "agent-shell-markdown"))
  (require 'agent-shell-markdown)
  (let ((text (concat "Here is **bold** text and a [link](https://example.com).\n\n"
                      "```elisp\n(message \"hi\")\n```\n"
                      "| Name | Value |\n|------|-------|\n| a    | 1     |\n| b    | 2     |\n")))
    ;; The only difference is the package prefix of the markdown faces.
    (should (equal (replace-regexp-in-string
                    "\\_<arc-markdown-" "agent-shell-markdown-"
                    (atui--render #'arc-markdown-replace-markup text))
                   (atui--render #'agent-shell-markdown-replace-markup text)))))

(ert-deftest atui-no-symbol-collision ()
  "The five copied files define no symbol another arc*.el or Emacs defines."
  (let* ((five '("arc-ui" "arc-markdown" "arc-faces" "arc-styles" "arc-shell"))
         (others (cl-remove-if
                  (lambda (f) (member (file-name-base f) five))
                  (directory-files atui--root t "\\`arc.*\\.el\\'")))
         (expr (format "(let (before)
  (dolist (f '%S) (load f nil t))
  (dolist (e load-history)
    (when (and (stringp (car e))
               (not (string-match-p \"/arc-\\\\(ui\\\\|markdown\\\\|faces\\\\|styles\\\\|shell\\\\)\\\\.el\" (car e))))
      (dolist (x (cdr e))
        (let ((s (if (consp x) (and (not (memq (car x) '(provide require))) (cdr x)) x)))
          (when (and s (symbolp s)) (push s before))))))
  (let ((seen (make-hash-table :test 'eq)) dup)
    (dolist (s before) (puthash s t seen))
    (dolist (n '%S) (load (expand-file-name n \"%s\") nil t))
    (dolist (e load-history)
      (when (and (stringp (car e))
                 (string-match-p \"/arc-\\\\(ui\\\\|markdown\\\\|faces\\\\|styles\\\\|shell\\\\)\\\\.el\" (car e)))
        (dolist (x (cdr e))
          (let ((s (if (consp x) (and (not (memq (car x) '(provide require))) (cdr x)) x)))
            (when (and s (symbolp s) (gethash s seen)) (push s dup))))))
    (princ (format \"%%S\" (delete-dups dup)))))"
                       others five atui--root))
         (out (with-temp-buffer
                (call-process (expand-file-name invocation-name invocation-directory)
                              nil t nil "-Q" "-batch" "-L" atui--root
                              "--eval" "(progn (require 'package) (package-initialize))"
                              "--eval" expr)
                (buffer-string))))
    (should (equal out "nil"))))

(provide 'test-arc-ui)
;;; test-arc-ui.el ends here
