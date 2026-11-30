;;; test-arc-self.el --- self-improvement: gate, apply and show a proposal -*- lexical-binding: t; -*-
;;
;; Every test here runs against a throwaway git repository in a temp
;; directory, never the live checkout, the `arc' daemon or a model server.
;; The static and test gates run for real, as processes, over that fixture;
;; only the score batch is stubbed.
(require 'ert)
(require 'cl-lib)
(defvar ase-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path ase-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'arc-test-vec0)
(arc-test-ensure-vec0-or-skip!)
(require 'arc)
(require 'arc-test-helpers)
(require 'arc-loop)

;; Defined by arc-self.el from Task 4 on; declared here until then.
(defvar arc-self-repository)
(defvar arc-self-worktree-directory)

;;; The throwaway repository ---------------------------------------------------

(defconst ase--git-environment
  '("GIT_CONFIG_GLOBAL=/dev/null" "GIT_CONFIG_NOSYSTEM=1"
    "GIT_AUTHOR_NAME=ase" "GIT_AUTHOR_EMAIL=ase@example.invalid"
    "GIT_COMMITTER_NAME=ase" "GIT_COMMITTER_EMAIL=ase@example.invalid")
  "Git settings that keep a host's signing or hook config out of the tests.")

(defconst ase--demo
  ";;; arc-demo.el --- a fixture -*- lexical-binding: t; -*-
(defun arc-demo-value () 1)
(provide 'arc-demo)
")

(defconst ase--run-sh
  "#!/bin/sh
if grep -q FAILME arc-demo.el; then echo \"   FAILED  ademo-fails\"; echo \"arc test summary: 1 test(s)\"; exit 1; fi
echo \"arc test summary: 1 test(s)\"
")

(defun ase--git (dir &rest args)
  "Run git ARGS in DIR synchronously; signal on a non-zero exit."
  (with-temp-buffer
    (let ((default-directory (file-name-as-directory dir)))
      (unless (zerop (apply #'call-process "git" nil t nil args))
        (error "git %S failed: %s" args (buffer-string)))
      (buffer-string))))

(defun ase--write (dir file content)
  "Write CONTENT to FILE under DIR, or delete FILE when CONTENT is nil."
  (let ((path (expand-file-name file dir)))
    (if (null content)
        (delete-file path)
      (make-directory (file-name-directory path) t)
      (with-temp-file path (insert content)))))

(defun ase--commit (repo edits)
  "Make EDITS, an alist of (FILE . CONTENT-OR-nil), in REPO and commit them."
  (pcase-dolist (`(,file . ,content) edits) (ase--write repo file content))
  (ase--git repo "add" "-A")
  (ase--git repo "commit" "-q" "-m" "fixture"))

(defun ase--diff (repo edits)
  "Return the `git diff' that makes EDITS to REPO, without touching REPO."
  (let ((clone (make-temp-file "ase-clone" t)))
    (unwind-protect
        (progn
          (ase--git clone "clone" "-q" repo ".")
          (pcase-dolist (`(,file . ,content) edits) (ase--write clone file content))
          (ase--git clone "add" "-A")
          (ase--git clone "diff" "--cached" "--no-renames" "HEAD"))
      (delete-directory clone t))))

(defmacro ase--with-repo (&rest body)
  "Run BODY with a fixture repository as `arc-self-repository'.
The sandbox is stubbed out, so the gates run unconfined in the scratch copy."
  (declare (indent 0))
  `(let* ((process-environment (append ase--git-environment process-environment))
          (arc-self-repository (make-temp-file "ase-repo" t))
          (arc-self-worktree-directory (make-temp-file "ase-wt" t))
          (arc-loop-scratch-directory (make-temp-file "ase-scratch" t)))
     (unwind-protect
         (cl-letf (((symbol-function 'arc-loop--sandbox) (lambda (&rest _) nil))
                   ((symbol-function 'arc-loop--sandbox-available-p) (lambda () t)))
           (arc-test-with-temp-db
             (ase--git arc-self-repository "init" "-q")
             (ase--commit arc-self-repository
                          `(("arc-demo.el" . ,ase--demo)
                            ("test/run.sh" . ,ase--run-sh)
                            ("test/test-demo.el" . "(ert-deftest ademo-one () (should t))\n")
                            ("bin/.keep" . "")
                            ("docs/.keep" . "")
                            ("README.org" . "* demo\n")))
             ,@body))
       (dolist (d (list arc-self-repository arc-self-worktree-directory
                        arc-loop-scratch-directory))
         (delete-directory d t)))))

(defun ase--gate (diff)
  "Gate DIFF against `arc-self-repository'.  Return (FINAL . CALLS).
CALLS is every verdict the callback saw, oldest first."
  (let (calls final)
    (should-not (arc-loop-gate-proposal
                 arc-self-repository diff
                 (lambda (v)
                   (push v calls)
                   (unless (equal (plist-get v :status) "gating") (setq final v)))))
    (arc-test-wait-until (lambda () (and final t)) 60)
    (cons final (reverse calls))))

(defun ase--row (id)
  "Return mutations row ID as a plist."
  (arc-loop--journal-row-to-plist
   (car (sqlite-select (arc-db)
                       "SELECT id, created_at, class, kind, target, diff,
                               eval_set_hash, corpus_generation, static_gate,
                               test_gate, objective_before, objective_after,
                               dev_before, dev_after, status, note
                        FROM mutations WHERE id = ?;"
                       (list id)))))

(defun ase--no-scratch-left ()
  "Non-nil when no candidate copy remains in `arc-loop-scratch-directory'."
  (null (directory-files arc-loop-scratch-directory nil "\\`candidate-")))

(defun ase--demo-returning (n &optional extra)
  "The demo file with `arc-demo-value' returning N, and EXTRA appended."
  (format ";;; arc-demo.el --- a fixture -*- lexical-binding: t; -*-
(defun arc-demo-value () %s)
%s(provide 'arc-demo)
" n (or extra "")))

;;; The gate -----------------------------------------------------------------

(ert-deftest ase-gate-accepts-a-passing-change ()
  (ase--with-repo
    (let* ((final (car (ase--gate (ase--diff arc-self-repository
                                             `(("arc-demo.el" . ,(ase--demo-returning 2)))))))
           (row (ase--row (plist-get final :journal))))
      (should (equal "accepted" (plist-get final :status)))
      (should (equal "pass" (plist-get final :static)))
      (should (equal "pass" (plist-get final :test)))
      (should-not (plist-get final :retrieval))
      (should (equal '("arc-demo.el") (plist-get final :files)))
      (should (= 1 (caar (sqlite-select (arc-db) "SELECT count(*) FROM mutations;"))))
      (should (equal "proposal" (plist-get row :kind)))
      (should (equal "-" (plist-get row :class)))
      (should (equal "-" (plist-get row :eval-set-hash)))
      (should (equal "accepted" (plist-get row :status)))
      (should (equal "arc-demo.el" (plist-get row :target)))
      (should (ase--no-scratch-left)))))

(ert-deftest ase-gate-reports-each-stage ()
  (ase--with-repo
    (let* ((calls (cdr (ase--gate (ase--diff arc-self-repository
                                             `(("arc-demo.el" . ,(ase--demo-returning 2)))))))
           (stages (delq nil (mapcar (lambda (v) (plist-get v :stage)) (butlast calls)))))
      (should (equal '("static" "test") stages))
      (should (cl-every (lambda (v) (equal "gating" (plist-get v :status))) (butlast calls)))
      (should (plist-get (car (last calls)) :journal)))))

(ert-deftest ase-gate-outs-a-failing-suite ()
  (ase--with-repo
    (let ((final (car (ase--gate (ase--diff arc-self-repository
                                            `(("arc-demo.el" . ,(ase--demo-returning 2 ";; FAILME\n"))))))))
      (should (equal "gated-out" (plist-get final :status)))
      (should (equal "fail" (plist-get final :test)))
      (should (string-match-p "ademo-fails" (plist-get final :note)))
      (should (ase--no-scratch-left)))))

(ert-deftest ase-gate-outs-a-compile-warning ()
  (ase--with-repo
    (let ((final (car (ase--gate (ase--diff arc-self-repository
                                            `(("arc-demo.el" . ,(ase--demo-returning
                                                                 2 "(defun arc-demo-x () free-var)\n"))))))))
      (should (equal "gated-out" (plist-get final :status)))
      (should (equal "fail" (plist-get final :static)))
      (should-not (plist-get final :test)))))

(ert-deftest ase-gate-refuses-a-forbidden-file ()
  (ase--with-repo
    (let ((final (car (ase--gate (ase--diff arc-self-repository
                                            `(("test/run.sh" . ,(concat ase--run-sh "exit 0\n"))))))))
      (should (equal "refused" (plist-get final :status)))
      (should (string-match-p "test/run\\.sh" (plist-get final :note)))
      (should (equal "refused" (plist-get (ase--row (plist-get final :journal)) :status)))
      (should (ase--no-scratch-left)))))

(ert-deftest ase-gate-refuses-a-file-outside-the-gated-tree ()
  "The scratch copy carries no .gitignore, so a patch to it cannot be gated."
  (ase--with-repo
    (ase--commit arc-self-repository '((".gitignore" . "*.elc\n")))
    (let ((final (car (ase--gate (ase--diff arc-self-repository
                                            '((".gitignore" . "*.elc\n*.log\n")))))))
      (should (equal "refused" (plist-get final :status)))
      (should (equal "outside the gated tree: .gitignore" (plist-get final :note)))
      (should (ase--no-scratch-left)))))

(ert-deftest ase-gate-needs-you-for-an-edited-test ()
  (ase--with-repo
    (let ((final (car (ase--gate (ase--diff arc-self-repository
                                            '(("test/test-demo.el"
                                               . "(ert-deftest ademo-one () (should (= 1 1)))\n")))))))
      (should (equal "needs-you" (plist-get final :status)))
      (should (equal "n/a" (plist-get final :static)))
      (should (equal "pass" (plist-get final :test)))
      (should (equal "changes an existing test: test/test-demo.el" (plist-get final :note))))))

(ert-deftest ase-gate-outs-a-diff-that-does-not-apply ()
  (ase--with-repo
    (let ((diff (ase--diff arc-self-repository `(("arc-demo.el" . ,(ase--demo-returning 2))))))
      (ase--commit arc-self-repository `(("arc-demo.el" . ,(ase--demo-returning 3))))
      (let ((final (car (ase--gate diff))))
        (should (equal "gated-out" (plist-get final :status)))
        (should (string-match-p "does not apply to the live checkout" (plist-get final :note)))
        (should (ase--no-scratch-left))))))

(defun ase--search (n)
  "A fixture arc-search.el whose function returns N."
  (format ";;; arc-search.el --- a fixture -*- lexical-binding: t; -*-
(defun arc-search-demo () %s)
(provide 'arc-search)
" n))

(defun ase--score (base cand)
  "Gate a retrieval proposal with the score batch answering BASE and CAND.
Return the final verdict."
  (let ((orig (symbol-function 'arc-loop--start))
        (arc-eval-set-file (expand-file-name "test/fixtures/eval-set-sample.eld" ase-root)))
    (cl-letf (((symbol-function 'arc-loop--preconditions) #'ignore)
              ((symbol-function 'arc-loop--cache-file)
               (lambda (class _c &optional basep)
                 (expand-file-name (format "cache-%s-%s.eld" class (if basep "base" "cand"))
                                   arc-loop-scratch-directory)))
              ((symbol-function 'arc-eval--better-p)
               (lambda (a b) (> (car a) (car b))))
              ((symbol-function 'arc-loop--start)
               (lambda (name command callback &optional env)
                 (let ((driver (and (member "-l" command)
                                    (seq-find (lambda (a) (string-match-p "/driver-" a))
                                              command))))
                   (if (not driver)
                       (funcall orig name command callback env)
                     (with-temp-file (concat driver ".result")
                       (prin1 (if (string-match-p "/candidate-[^/]*/driver-" driver) cand base)
                              (current-buffer)))
                     (funcall callback 0 "")
                     nil)))))
      (car (ase--gate (ase--diff arc-self-repository
                                 `(("arc-search.el" . ,(ase--search 2)))))))))

(ert-deftest ase-a-retrieval-proposal-runs-the-score-gate ()
  (ase--with-repo
    (ase--commit arc-self-repository `(("arc-search.el" . ,(ase--search 1))))
    (let* ((base '(:ok t :objective (0.50) :agrees (45 45) :folds (0.5 0.5 0.5 0.5 0.5)))
           (worse '(:ok t :objective (0.40) :agrees (45 45) :folds (0.4 0.4 0.4 0.4 0.4)))
           (final (ase--score base worse))
           (row (ase--row (plist-get final :journal))))
      (should (plist-get final :retrieval))
      (should (equal "rejected" (plist-get final :status)))
      (should (equal '(0.50) (plist-get final :before)))
      (should (equal '(0.40) (plist-get final :after)))
      (should (equal "b" (plist-get row :class)))
      (should (equal "rejected" (plist-get row :status)))
      (should-not (equal "-" (plist-get row :eval-set-hash)))
      (should (ase--no-scratch-left))
      (should (equal "accepted" (plist-get (ase--score base base) :status))))))

(ert-deftest ase-a-retrieval-proposal-the-offline-fusion-disagrees-with-is-gated-out ()
  (ase--with-repo
    (ase--commit arc-self-repository `(("arc-search.el" . ,(ase--search 1))))
    (let* ((base '(:ok t :objective (0.50) :agrees (45 45) :folds (0.5 0.5 0.5 0.5 0.5)))
           (final (ase--score base (plist-put (copy-sequence base) :agrees '(40 45)))))
      (should (equal "gated-out" (plist-get final :status)))
      (should (string-match-p "only 40 of 45" (plist-get final :note))))))

(ert-deftest ase-a-crash-inside-a-stage-is-a-crashed-verdict ()
  "A signal in a sentinel must end the gate, not leave the caller waiting."
  (ase--with-repo
    (cl-letf (((symbol-function 'arc-loop--test-verdict)
               (lambda (&rest _) (error "boom"))))
      (let ((final (car (ase--gate (ase--diff arc-self-repository
                                              `(("arc-demo.el" . ,(ase--demo-returning 2))))))))
        (should (equal "crashed" (plist-get final :status)))
        (should (string-match-p "boom" (plist-get final :note)))
        (should (plist-get final :journal))
        (should (ase--no-scratch-left))))))

(ert-deftest ase-the-gate-runs-under-bwrap-when-present ()
  (skip-unless (executable-find "bwrap"))
  (let ((sandbox (symbol-function 'arc-loop--sandbox))
        (available (symbol-function 'arc-loop--sandbox-available-p)))
    (ase--with-repo
      (cl-letf (((symbol-function 'arc-loop--sandbox) sandbox)
                ((symbol-function 'arc-loop--sandbox-available-p) available))
        (let ((final (car (ase--gate (ase--diff arc-self-repository
                                                `(("arc-demo.el" . ,(ase--demo-returning 2))))))))
          (should (equal "accepted" (plist-get final :status)))
          (should (ase--no-scratch-left)))))))

;;; The journal ----------------------------------------------------------------

(ert-deftest ase-journal-set-status-appends-the-note ()
  (arc-test-with-temp-db
    (let ((id (arc-loop--journal-insert
               (list :class "-" :kind "proposal" :target "arc-demo.el" :diff "d"
                     :eval-set-hash "-" :status "accepted" :note "gates passed"))))
      (arc-loop-journal-set-status id "applied" "sha abc")
      (let ((row (ase--row id)))
        (should (equal "applied" (plist-get row :status)))
        (should (string-suffix-p "\nsha abc" (plist-get row :note))))
      (arc-loop-journal-set-status id "apply-failed" nil)
      (should (string-suffix-p "\nsha abc" (plist-get (ase--row id) :note))))))

(provide 'test-arc-self)
;;; test-arc-self.el ends here
