;;; test-arc-no-agent-shell.el --- ARC never loads agent-shell, acp or shell-maker -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; ARC carries its own copy of agent-shell's display code, so no root
;; arc*.el may depend on the upstream packages.

;;; Code:

(require 'ert)

(defconst atnas--root
  (expand-file-name ".." (file-name-directory (or load-file-name buffer-file-name))))

;; A prefix match: `agent-shell-markdown' and the like count too.
(defconst atnas--upstream-require "(require '\\(agent-shell\\|acp\\|shell-maker\\)")

(ert-deftest atui-upstream-require-pattern-catches-siblings ()
  "The static pattern rejects sibling features as well as the bare names."
  (dolist (form '("(require 'agent-shell)" "(require 'agent-shell-markdown)"
                  "(require 'agent-shell-work-buffer)" "(require 'acp)"
                  "(require 'shell-maker)"))
    (with-temp-buffer
      (insert form)
      (goto-char (point-min))
      (should (re-search-forward atnas--upstream-require nil t))))
  (with-temp-buffer
    (insert "(require 'arc-acp)")
    (goto-char (point-min))
    (should-not (re-search-forward atnas--upstream-require nil t))))

(ert-deftest atui-no-agent-shell-require ()
  "No arc*.el requires an upstream package, and loading them all leaves none loaded."
  (let ((files (directory-files atnas--root t "\\`arc.*\\.el\\'")))
    (should files)
    (dolist (f files)
      (with-temp-buffer
        (insert-file-contents f)
        (should-not (re-search-forward atnas--upstream-require nil t))))
    (let* ((expr (format "(progn (dolist (f '%S) (load f nil t))
 (princ (format \"%%S\" (seq-filter
   (lambda (f) (string-match-p \"\\\\`\\\\(agent-shell\\\\|acp\\\\|shell-maker\\\\)\" (symbol-name f)))
   ;; package-initialize provides each package's -autoloads feature.
   (seq-remove (lambda (f) (string-suffix-p \"-autoloads\" (symbol-name f))) features)))))"
                         files))
           (out (with-temp-buffer
                  (call-process (expand-file-name invocation-name invocation-directory)
                                nil t nil "-Q" "-batch" "-L" atnas--root
                                "--eval" "(progn (require 'package) (package-initialize))"
                                "--eval" expr)
                  (buffer-string))))
      (should (equal out "nil")))))

(provide 'test-arc-no-agent-shell)
;;; test-arc-no-agent-shell.el ends here
