;;; arc-serve.el --- the daemon that serves retrieval and the loop -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; One process that does nothing but answer arc: retrieval for the CLI and the
;; MCP callers, and the gate the self-improvement loop runs a candidate
;; through.
;;
;; WHY A SECOND EMACS RATHER THAN THE ONE THE OPERATOR IS USING.  The fused arm
;; embeds the query before it queries, and `llm-embedding' is a blocking HTTP
;; round trip, so every agent search freezes the interactive frame for its
;; duration and agents queue behind one another.  The gates are worse on
;; purpose: they byte-compile, run the whole suite, and re-embed a corpus, and
;; a cold arm cache measured 155-158 seconds.  A process that serves nothing
;; else can be blocked for minutes; a process holding the operator's buffers
;; cannot.  Splitting them is what makes the loop usable without making the
;; editor unusable.
;;
;; WHY IT IS NOT THE INSTALLED ARC.  An accepted patch is applied to the file
;; `arc-loop--repo-root' names, which is the directory `arc' was loaded from.
;; A package installed into the store is read-only and is not a git checkout,
;; so a daemon started on that copy can propose and gate and can never apply.
;; This file is meant to be loaded with the checkout on `load-path', ahead of
;; any installed copy -- which is why the unit passes `-L' and why the socket
;; is not the interactive daemon's.
;;
;; WHY IT READS NO INIT FILE.  `-Q' means the operator's configuration is not
;; read, and that is the point: a serving process must not inherit a UI's state
;; and must not start a watcher or a timer that assumes interactive Emacs.
;; What it does need from that configuration comes from `arc-config-file'
;; instead -- the index plan, the enabled collections, the named scopes and the
;; embedding provider -- so a process with no init file still measures the
;; corpus the operator searches.  With no such file the compiled defaults
;; apply, and an unscoped query then searches `builtin manuals' alone: that
;; mismatch is the bug the configuration file exists to remove, and it is why
;; this daemon is only correct on a host whose config file is in place.
;;
;; HOW IT IS STARTED.  The systemd user unit owns the flags:
;;
;;   emacs -Q --init-directory ~/.config/emacs --fg-daemon=arc \
;;         -L ~/projects/arc \
;;         --eval "(progn (require 'package) (package-initialize))" \
;;         -l arc-serve
;;
;; `--init-directory' is load-bearing, and it is not a way of loading init.el:
;; `-Q' includes `-q', so no init file is read, but `user-emacs-directory'
;; becomes the real one -- and `arc-db-directory' defaults to
;; `<user-emacs-directory>/arc' while `package-user-dir' defaults to
;; `<user-emacs-directory>/elpa', where this machine's dependencies are.  That
;; is how the live index and the packages are found without this file naming a
;; path, and it is also why starting the daemon without it silently serves an
;; empty database in ~/.emacs.d.

;;; Code:

;; The CLI's verbs, the gate, and the proposer.  `arc-watch' is deliberately
;; absent: a serving process must not reindex a file because somebody saved it
;; in another Emacs, and the interactive one already does that.
(require 'arc)
(require 'arc-tool)
(require 'arc-loop)
(require 'arc-agent)

;; A daemon has no frame of its own, so `pop-to-buffer' -- which
;; `arc-agent--append' calls on every task -- would raise one on the operator's
;; desktop, from a process nobody is looking at.  These buffers are a
;; transcript to be read with `C-x b', and the command also returns its row, so
;; displaying them is not worth a window appearing unbidden.  `allow-no-window'
;; is what makes the entry authoritative: without it `display-buffer' falls
;; through to its other rules and creates the frame anyway.
(add-to-list 'display-buffer-alist
             '("\\`\\*arc-" (display-buffer-no-window) (allow-no-window . t)))

;; The one thing this process writes is the loop's journal row, which is the
;; record of what a candidate measured, and an accepted setting's baseline
;; entry.  Everything else it does is a read.  The database is opened read-only
;; by the *gate*, not here: the score gate loads a candidate's code, so the
;; driver it generates sets `arc-db-read-only' for that child, and a daemon
;; that did the same could not record a verdict at all.

(provide 'arc-serve)
;;; arc-serve.el ends here
