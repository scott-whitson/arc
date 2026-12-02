;;; arc-config.el --- arc's settings as a data file -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; One file holds the settings that decide WHAT arc indexes and searches
;; and HOW it embeds: the index plan, the enabled collections, the named
;; scopes and the embedding provider.  Before it, those lived only in the
;; operator's init, so any Emacs that did not load that init -- the
;; loop's batch gate, an `async-start' child, a dedicated serving daemon
;; -- ran with the compiled-in defaults and searched a different corpus
;; from the one the operator meant.  The gate once measured the wrong
;; corpus for exactly that reason.
;;
;; The file is data.  It is read with `read', never `load'ed or
;; `eval'ed, so it cannot run code in whatever process reads it.  Its
;; shape is one plist:
;;
;;   (:index-plan (("vault" . org) ("home" . file))
;;    :enabled-collections ("vault" "home")
;;    :scopes (("everything" . (:all t))
;;             ("vault" . (:collections ("vault"))))
;;    :embedding (:provider ollama :model "nomic-embed-text"
;;                :host "localhost" :port 11434 :size 768)
;;    :embedding (:provider openai-compatible :model "nomic-embed-text"
;;                :url "http://127.0.0.1:8081/v1/" :size 768))
;;
;; The second shape is a `llama-server': `openai-compatible' is what it speaks,
;; and it is the one to use on a host that serves its embedder with llama.cpp
;; and has no Ollama to point at.  Both are the same model here on purpose --
;; the stored vectors decide which model may query them, and
;; `arc-check-embedder' refuses a mismatch rather than answering with
;; confident nonsense.
;;
;; Every key is optional.  An absent file changes nothing.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'xdg)
(require 'llm-ollama)

(defcustom arc-config-file
  (or (let ((env (getenv "ARC_CONFIG")))
        (and env (not (string-empty-p env)) env))
      (expand-file-name "arc/config.eld" (xdg-config-home)))
  "The arc configuration file, read by `arc-config-load'.
Defaults to the ARC_CONFIG environment variable when it is set and not
empty, otherwise to arc/config.eld under the XDG config directory
\(~/.config unless XDG_CONFIG_HOME says otherwise).  The file is read
once, when arc loads, so setting this variable only has an effect
before that; ARC_CONFIG is the way to point a process that loads no
init file, such as a batch Emacs or a serving daemon, at a file."
  :type 'file :group 'arc)

(defconst arc-config--keys
  '((:index-plan . arc-index-plan)
    (:enabled-collections . arc-enabled-collections)
    (:scopes . arc-scope-presets)
    (:session-backends . arc-session-backends)
    (:session-default-backend . arc-session-default-backend)
    (:session-project-backends . arc-session-project-backends)
    (:session-mcp-servers . arc-session-mcp-servers)
    (:session-default-modes . arc-session-default-modes))
  "Configuration keys that set one variable each, verbatim.
`:embedding' is not here: it is a description of a provider, which
`arc-config--provider' turns into the struct `arc-embeddings-provider'
holds, and its `:size' sets `arc-embedding-size' as well.")

(defun arc-config--string-list-p (value)
  "Return non-nil when VALUE is a list of non-empty strings."
  (and (listp value)
       (cl-every (lambda (s) (and (stringp s) (not (string-empty-p s)))) value)))

(defun arc-config--check (key value)
  "Signal unless VALUE has the shape configuration KEY requires.
The checks are on shape only, so a mistake names the key at read time
instead of surfacing later as a query that matches nothing or a
`wrong-type-argument' deep inside indexing."
  (unless
      (pcase key
        (:index-plan
         (and (consp value)
              (cl-every (lambda (cell)
                          (and (consp cell) (stringp (car cell))
                               (symbolp (cdr cell)) (cdr cell)))
                        value)))
        (:enabled-collections (arc-config--string-list-p value))
        (:scopes
         (and (listp value)
              (cl-every (lambda (cell)
                          (and (consp cell) (stringp (car cell))
                               (listp (cdr cell)) (keywordp (cadr cell))))
                        value)))
        (:session-backends
         (and (listp value)
              (cl-every (lambda (cell)
                          (and (consp cell) (stringp (car cell))
                               (proper-list-p (cdr cell))
                               (cdr cell)
                               (arc-config--string-list-p (cdr cell))))
                        value)))
        (:session-default-backend (stringp value))
        ((or :session-project-backends :session-default-modes)
         (and (listp value)
              (cl-every (lambda (cell)
                          (and (consp cell) (stringp (car cell))
                               (stringp (cdr cell))))
                        value)))
        (:session-mcp-servers
         (and (listp value)
              (cl-every (lambda (server)
                          (and (proper-list-p server)
                               (stringp (plist-get server :name))
                               (stringp (plist-get server :command))))
                        value))))
    (error "arc config: %S has the wrong shape: %S" key value)))

;; Declared rather than required at load time: `llm-openai' prints a licence
;; warning when it is loaded, and only an `openai-compatible' provider needs
;; it, so the require stays inside that branch.
(declare-function make-llm-openai-compatible "llm-openai" (&rest args))

(defconst arc-config--embeddings-keys
  '((ollama :model :host :port :size)
    (openai-compatible :url :model :size))
  "Keys each `:embedding' `:provider' accepts, `:provider' itself aside.
A key belonging to the other provider is refused rather than ignored: a
`:host' handed to an HTTP endpoint names something the endpoint does not
have, and dropping it quietly would leave a file that says one thing and a
process doing another.")

(defun arc-config--provider (spec)
  "Return (PROVIDER . SIZE) for the embedding SPEC plist.
SPEC is (:provider PROVIDER ...) with the keys `arc-config--embeddings-keys'
allows for that provider:

  (:provider ollama :model NAME [:host HOST] [:port PORT] [:size DIM])
  (:provider openai-compatible :url URL :model NAME [:size DIM])

`openai-compatible' is how a llama.cpp server is named -- it is what
`llm-openai' speaks -- which matters because a machine that serves its
embedder with `llama-server' has no Ollama to point at.  A provider whose
model does not match the stored vectors is refused at query time by
`arc-check-embedder', not here: this file says what to run, and only the
database knows what the vectors were made with.  SIZE is nil when SPEC has
no `:size', and the provider's own defaults fill in the rest."
  (let* ((provider (plist-get spec :provider))
         (allowed (cdr (assq provider arc-config--embeddings-keys)))
         (rest spec) seen)
    (unless allowed
      (error "arc config: :embedding :provider must be one of %s, got %S"
             (mapconcat (lambda (cell) (symbol-name (car cell)))
                        arc-config--embeddings-keys ", ")
             provider))
    (while rest
      (let ((key (car rest)))
        (unless (and (memq key (cons :provider allowed)) (cdr rest))
          (error "arc config: :embedding for %s takes %s, not %S"
                 provider (mapconcat #'symbol-name allowed ", ") key))
        (when (memq key seen)
          (error "arc config: duplicate :embedding key %S" key))
        (push key seen)
        (setq rest (cddr rest))))
    (let ((model (plist-get spec :model))
          (host (plist-get spec :host))
          (port (plist-get spec :port))
          (url (plist-get spec :url))
          (size (plist-get spec :size)))
      (unless (and (stringp model) (not (string-empty-p model)))
        (error "arc config: :embedding :model must be a non-empty string"))
      (unless (or (null size) (and (natnump size) (> size 0)))
        (error "arc config: :embedding :size must be a positive integer"))
      (pcase provider
        ('ollama
         (unless (or (null host) (and (stringp host) (not (string-empty-p host))))
           (error "arc config: :embedding :host must be a non-empty string"))
         (unless (or (null port) (and (natnump port) (< 0 port 65536)))
           (error "arc config: :embedding :port must be an integer from 1 to 65535"))
         (cons (apply #'make-llm-ollama
                      :embedding-model model
                      (append (and host (list :host host))
                              (and port (list :port port))))
               size))
        ('openai-compatible
         (unless (and (stringp url) (string-prefix-p "http" url))
           (error "arc config: :embedding :url must be an http(s) URL, got %S" url))
         ;; `llm-openai' is not free software, which is why arc does not
         ;; require it for the default provider; a llama-server endpoint is the
         ;; reason to load it at all, and the model is local either way.
         (require 'llm-openai)
         (cons (make-llm-openai-compatible :url url :embedding-model model)
               size))))))

(defun arc-config-read (file)
  "Return the settings in FILE as an alist of (VARIABLE . VALUE).
FILE must hold exactly one plist (see the commentary of arc-config.el).
It is read with `read', so it is data and nothing in it is evaluated,
and with `read-circle' off, so it cannot describe a circular structure.
Signals, naming FILE, when it holds no form or more than one, when a
key is unknown or repeated, or when a value has the wrong shape: a
typo here would otherwise be silently ignored and the process would
run on defaults the operator thought were replaced."
  (let ((form (with-temp-buffer
                (insert-file-contents file)
                ;; No `#1=' / `#1#' syntax: a circular value would hang the
                ;; shape checks below, and they run while `arc-db' loads.
                (let* ((read-circle nil)
                       (form (condition-case nil (read (current-buffer))
                              (end-of-file (error "arc config: %s is empty" file)))))
                  (when (condition-case nil (progn (read (current-buffer)) t)
                          (end-of-file nil))
                    (error "arc config: %s holds more than one form" file))
                  form)))
        settings seen)
    (unless (and (proper-list-p form) (cl-evenp (length form)))
      (error "arc config: %s must hold one plist" file))
    (while form
      (let ((key (pop form))
            (value (pop form)))
        (unless (or (eq key :embedding) (assq key arc-config--keys))
          (error "arc config: unknown key %S in %s (known: %s)" key file
                 (mapconcat #'symbol-name
                            (append (mapcar #'car arc-config--keys) '(:embedding))
                            ", ")))
        (when (memq key seen)
          (error "arc config: duplicate key %S in %s" key file))
        (push key seen)
        (if (eq key :embedding)
            (let ((provider (arc-config--provider value)))
              (push (cons 'arc-embeddings-provider (car provider)) settings)
              (when (cdr provider)
                (push (cons 'arc-embedding-size (cdr provider)) settings)))
          (arc-config--check key value)
          (push (cons (alist-get key arc-config--keys) value) settings))))
    (nreverse settings)))

(defun arc-config-load (&optional file)
  "Apply the settings in FILE, default `arc-config-file', and return them.
Does nothing when FILE does not exist: the defcustoms keep their
compiled-in defaults, as they did before this file existed.

This runs once, when `arc-db' loads (it requires this file first),
which is before any of the variables the file sets is defined.  It
binds a variable only when it is still unbound and the operator has no
saved or themed value for it; the variable's `defcustom' then finds it
bound and keeps it.  The file therefore behaves as a default the
operator's init overrides in either order:

- a `setq' AFTER arc loads replaces the file's value, as it would
  replace the compiled default;
- a `setq' BEFORE arc loads, a `custom-set-variables' entry and a
  `use-package' `:custom' value are all present when this runs, so the
  file leaves those variables alone.  `arc--async-do' and the loop's
  batch driver rely on this: each sets the operator's provider before
  loading arc, and the file must not replace it.

The rule also makes a second call a no-op for every variable arc has
already defined, so this is a load-time default, not a way to reload
a changed file into a running Emacs; `setopt' is that."
  (let ((file (or file arc-config-file)))
    (when (and file (file-exists-p file))
      (let ((settings (arc-config-read file)))
        (pcase-dolist (`(,var . ,value) settings)
          (unless (or (boundp var)
                      (get var 'saved-value)
                      (get var 'theme-value))
            (set-default var value)))
        settings))))

(arc-config-load)

(provide 'arc-config)
;;; arc-config.el ends here
