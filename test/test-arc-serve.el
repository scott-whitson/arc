;;; test-arc-serve.el --- the serving daemon's init -*- lexical-binding: t; -*-
;;
;; The init is short, and every line of it is load-bearing in a way nothing
;; else checks: that it loads at all with no init file, that it brings up the
;; surfaces the daemon exists to serve, that it leaves the watcher out, and
;; that it keeps the agent's transcript from raising a frame over somebody's
;; desktop.  The daemon suite (test-arc-daemon.el) starts a real daemon on this
;; file, so what is asserted here is the contract it must keep.
(require 'ert)
(require 'cl-lib)
(defvar asv-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path asv-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))

(require 'arc-serve)

(ert-deftest asv-loading-it-brings-up-the-surfaces-the-daemon-serves ()
  "The CLI and MCP need `arc-tool', the loop needs the gate, and a person
needs `arc-agent-step'."
  (should (featurep 'arc-serve))
  (dolist (sym '(arc-tool-mcp-dispatch arc-tool-search-filtered arc-loop-run
                 arc-agent-step))
    (should (fboundp sym))))

(ert-deftest asv-it-does-not-start-the-watcher ()
  "Reindexing belongs to the interactive Emacs.  A serving process that
carried `arc-watch' would rebuild a collection because a file was saved in a
buffer it does not own."
  (should-not (featurep 'arc-watch)))

(ert-deftest asv-the-transcript-is-not-displayed-in-a-frame ()
  "`pop-to-buffer' is on the path of every task, and this process has no frame
to put one in; the rule has to be authoritative, which is what
`allow-no-window' is for."
  (let ((rule (assoc "\\`\\*arc-" display-buffer-alist)))
    (should rule)
    (should (member '(display-buffer-no-window) rule))
    (should (equal t (cdr (assq 'allow-no-window rule))))))

(provide 'test-arc-serve)
;;; test-arc-serve.el ends here
