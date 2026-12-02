;;; test-arc-config.el --- the data configuration file -*- lexical-binding: t; -*-
;;
;; The file exists so a process that loads no init still configures arc
;; the way the operator did, and the init must still win where it says
;; something.  Both halves are asserted here; the ordering half runs in a
;; separate batch Emacs, because in this process arc is already loaded and
;; every variable the file sets is already bound.
(require 'ert)
(require 'cl-lib)
(defvar acf-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path acf-root)
(require 'arc-config)
(require 'arc-db)
(require 'arc-scope)
(require 'arc-index)

(defconst acf-full-config
  "(:index-plan ((\"notes\" . org) (\"src\" . file))
 :enabled-collections (\"notes\")
 :scopes ((\"all\" . (:all t)) (\"notes\" . (:collections (\"notes\"))))
 :embedding (:provider ollama :model \"mxbai-embed-large\"
             :host \"gonk\" :port 8081 :size 1024))
;; a trailing comment is not a second form
"
  "A configuration file that sets every key.")

(defmacro acf-with-file (contents &rest body)
  "Run BODY with `file' bound to a temporary file holding CONTENTS."
  (declare (indent 1))
  `(let ((file (make-temp-file "arc-config-" nil ".eld" ,contents)))
     (unwind-protect (progn ,@body)
       (delete-file file))))

(ert-deftest acf-an-absent-file-changes-nothing ()
  (let ((plan arc-index-plan)
        (collections arc-enabled-collections))
    (should-not (arc-config-load "/nonexistent/arc-config.eld"))
    (should (eq arc-index-plan plan))
    (should (eq arc-enabled-collections collections))))

(ert-deftest acf-a-full-file-reads-every-setting ()
  (acf-with-file acf-full-config
    (let ((settings (arc-config-read file)))
      (should (equal (alist-get 'arc-index-plan settings)
                     '(("notes" . org) ("src" . file))))
      (should (equal (alist-get 'arc-enabled-collections settings) '("notes")))
      (should (equal (alist-get 'arc-scope-presets settings)
                     '(("all" :all t) ("notes" :collections ("notes")))))
      (should (= (alist-get 'arc-embedding-size settings) 1024))
      (let ((provider (alist-get 'arc-embeddings-provider settings)))
        (should (llm-ollama-p provider))
        (should (equal (llm-ollama-embedding-model provider) "mxbai-embed-large"))
        (should (equal (llm-ollama-host provider) "gonk"))
        (should (= (llm-ollama-port provider) 8081))))))

(ert-deftest acf-an-omitted-host-and-port-take-the-ollama-defaults ()
  (let* ((built (arc-config--provider '(:provider ollama :model "nomic-embed-text")))
         (default (make-llm-ollama :embedding-model "nomic-embed-text")))
    (should (equal (car built) default))
    (should-not (cdr built))))

(ert-deftest acf-an-unknown-key-is-an-error-naming-it ()
  (acf-with-file "(:index-plan ((\"a\" . file)) :enabeld-collections (\"a\"))"
    (let ((err (should-error (arc-config-read file))))
      (should (string-match-p ":enabeld-collections" (error-message-string err))))))

(ert-deftest acf-bad-embedding-specs-are-errors ()
  (dolist (spec '((:provider openai :model "x")
                  (:provider ollama)
                  (:provider ollama :model "x" :port "11434")
                  (:provider ollama :model "x" :size 0)
                  (:provider ollama :model "x" :dims 768)))
    (should-error (arc-config--provider spec))))

(ert-deftest acf-an-openai-compatible-provider-is-a-llama-server ()
  "This machine serves its embedder with llama-server and has no Ollama, so
the config has to be able to say so.  The endpoint is named by `:url', which
is the shape `llm-openai' speaks."
  (let ((built (arc-config--provider
                '(:provider openai-compatible
                  :url "http://127.0.0.1:8081/v1/"
                  :model "nomic-embed-text" :size 768))))
    (should (= 768 (cdr built)))
    (should (llm-openai-compatible-p (car built)))
    (should (equal "http://127.0.0.1:8081/v1/"
                   (llm-openai-compatible-url (car built))))
    (should (equal "nomic-embed-text"
                   (llm-openai-compatible-embedding-model (car built))))))

(ert-deftest acf-naming-a-llama-server-in-a-file-reads-back ()
  (acf-with-file
   "(:embedding (:provider openai-compatible :url \"http://127.0.0.1:8081/v1/\"
                :model \"nomic-embed-text\" :size 768))"
   (let ((settings (arc-config-read file)))
     (should (= 768 (alist-get 'arc-embedding-size settings)))
     (should (llm-openai-compatible-p
              (alist-get 'arc-embeddings-provider settings))))))

(ert-deftest acf-each-provider-refuses-the-others-keys ()
  "A `:host' handed to an HTTP endpoint names something the endpoint does not
have; refusing it keeps the file honest about what the process will do."
  (should-error (arc-config--provider
                 '(:provider openai-compatible :url "http://x/v1/" :model "m" :host "localhost")))
  (should-error (arc-config--provider
                 '(:provider ollama :model "m" :url "http://x/v1/")))
  ;; the endpoint is required, and named as a URL
  (should-error (arc-config--provider '(:provider openai-compatible :model "m")))
  (should-error (arc-config--provider
                 '(:provider openai-compatible :url "127.0.0.1:8081" :model "m")))
  ;; an unknown provider names the ones there are
  (let ((err (should-error (arc-config--provider '(:provider openai :model "m")))))
    (should (string-match-p "openai-compatible" (error-message-string err))))
  ;; and a repeated key is still refused
  (should-error (arc-config--provider
                 '(:provider ollama :model "m" :host "h" :host "g"))))

(ert-deftest acf-malformed-files-are-errors ()
  (dolist (contents '(""
                      "(:enabled-collections (\"a\")) (:index-plan nil)"
                      "(:enabled-collections)"
                      "(:enabled-collections (\"a\") :enabled-collections (\"b\"))"
                      "(:enabled-collections \"a\")"
                      "(:index-plan ((\"a\" . \"file\")))"
                      "(:scopes ((\"a\" . (\"vault\"))))"))
    (acf-with-file contents
      (should-error (arc-config-read file)))))

(ert-deftest acf-a-circular-file-is-rejected-not-hung-on ()
  "With `read-circle' on, `#1=' would build a cycle the shape checks
walk forever, while `arc-db' is loading."
  (dolist (contents '("(:enabled-collections #1=(\"a\" . #1#))"
                      "#1=(:enabled-collections (\"a\") . #1#)"))
    (acf-with-file contents
      (should-error (arc-config-read file)))))

(ert-deftest acf-the-file-is-read-never-evaluated ()
  (acf-with-file "(:enabled-collections ((progn (setq acf--evaluated t) \"a\")))"
    (defvar acf--evaluated nil)
    (should-error (arc-config-read file))
    (should-not acf--evaluated)))

(ert-deftest acf-a-value-set-after-load-is-not-replaced ()
  "In this process arc is loaded, so every variable is bound: the file,
loaded again, must leave the operator's values alone."
  (acf-with-file acf-full-config
    (let ((arc-enabled-collections '("operator")))
      (arc-config-load file)
      (should (equal arc-enabled-collections '("operator"))))))

(ert-deftest acf-load-order-file-is-a-default-init-wins ()
  "A batch Emacs loading arc with the file set: unset variables take the
file's values, a variable set before arc loads keeps its value, and a
variable set after arc loads replaces the file's."
  (acf-with-file acf-full-config
    (let* ((emacs (expand-file-name invocation-name invocation-directory))
           (process-environment (cons (concat "ARC_CONFIG=" file)
                                      process-environment))
           (probe
            (concat
             "(progn"
             " (setq arc-embedding-size 768)"
             " (require 'arc-index)"
             " (setq arc-enabled-collections '(\"after\"))"
             " (prin1 (list arc-index-plan arc-enabled-collections"
             "              (mapcar #'car arc-scope-presets) arc-embedding-size"
             "              (llm-ollama-embedding-model arc-embeddings-provider))))")))
      (with-temp-buffer
        (should (= 0 (call-process emacs nil (list t nil) nil
                                   "-Q" "-batch" "-L" acf-root
                                   "--eval" "(progn (require 'package) (package-initialize))"
                                   "--eval" probe)))
        (should (equal (car (read-from-string
                             (buffer-substring
                              (save-excursion (goto-char (point-max))
                                              (re-search-backward "^((")
                                              (point))
                              (point-max))))
                       '((("notes" . org) ("src" . file))
                         ("after")
                         ("all" "notes")
                         768
                         "mxbai-embed-large")))))))

(ert-deftest acf-session-keys-set-their-variables ()
  (acf-with-file "(:session-backends ((\"pi\" \"pi-bolt\" \"--acp\") (\"x\" \"x-agent\"))
 :session-default-backend \"x\"
 :session-project-backends ((\"/p/\" . \"x\"))
 :session-mcp-servers ((:name \"arc\" :command \"arc\" :args (\"mcp\")))
 :session-default-modes ((\"claude\" . \"auto\")))"
    (let ((settings (arc-config-read file)))
      (should (equal (alist-get 'arc-session-default-modes settings) '(("claude" . "auto"))))
      (should (equal (alist-get 'arc-session-backends settings)
                     '(("pi" "pi-bolt" "--acp") ("x" "x-agent"))))
      (should (equal (alist-get 'arc-session-default-backend settings) "x"))
      (should (equal (alist-get 'arc-session-project-backends settings)
                     '(("/p/" . "x"))))
      (should (equal (plist-get (car (alist-get 'arc-session-mcp-servers settings))
                                :name)
                     "arc")))))

(ert-deftest acf-a-bad-backend-command-is-named ()
  (acf-with-file "(:session-backends ((\"pi\")))"
    (let ((err (should-error (arc-config-read file))))
      (should (string-match-p ":session-backends" (error-message-string err))))))

(provide 'test-arc-config)
;;; test-arc-config.el ends here
