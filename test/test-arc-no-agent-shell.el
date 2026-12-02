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

(ert-deftest atui-no-agent-shell-require ()
  "No arc*.el requires an upstream package, and loading them all leaves none loaded."
  (let ((files (directory-files atnas--root t "\\`arc.*\\.el\\'")))
    (should files)
    (dolist (f files)
      (with-temp-buffer
        (insert-file-contents f)
        (should-not (re-search-forward
                     "(require '\\(agent-shell\\|acp\\|shell-maker\\)\\_>" nil t))))
    (let* ((expr (format "(progn (dolist (f '%S) (load f nil t))
 (princ (format \"%%S\" (list (featurep 'agent-shell) (featurep 'acp)
                             (featurep 'shell-maker)))))"
                         files))
           (out (with-temp-buffer
                  (call-process (expand-file-name invocation-name invocation-directory)
                                nil t nil "-Q" "-batch" "-L" atnas--root
                                "--eval" "(progn (require 'package) (package-initialize))"
                                "--eval" expr)
                  (buffer-string))))
      (should (string-suffix-p "(nil nil nil)" out)))))

(provide 'test-arc-no-agent-shell)
;;; test-arc-no-agent-shell.el ends here
