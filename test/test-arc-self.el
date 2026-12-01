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
(require 'arc-self)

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
                            ("crew/.keep" . "")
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

(defvar ase--baseline-codes nil
  "The CODE argument of each baseline cache file the score gate asked for, newest first.")

(defmacro ase--with-scores (base cand &rest body)
  "Run BODY with the score batch answering BASE for the baseline and CAND."
  (declare (indent 2))
  `(let ((orig (symbol-function 'arc-loop--start))
         (arc-eval-set-file (expand-file-name "test/fixtures/eval-set-sample.eld" ase-root)))
     (cl-letf (((symbol-function 'arc-loop--preconditions) #'ignore)
               ((symbol-function 'arc-loop--cache-file)
                (lambda (class _c &optional basep code)
                  (when basep (push code ase--baseline-codes))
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
                        (prin1 (if (string-match-p "/candidate-[^/]*/driver-" driver)
                                   ,cand ,base)
                               (current-buffer)))
                      (funcall callback 0 "")
                      nil)))))
       ,@body)))

(defun ase--score (base cand)
  "Gate a retrieval proposal with the score batch answering BASE and CAND.
Return the final verdict."
  (ase--with-scores base cand
    (car (ase--gate (ase--diff arc-self-repository
                               `(("arc-search.el" . ,(ase--search 2))))))))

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

(ert-deftest ase-the-baseline-arms-are-keyed-by-the-live-retrieval-code ()
  "Applying a retrieval change must not leave later proposals scored
against arms cached from the code before it."
  (ase--with-repo
    (ase--commit arc-self-repository `(("arc-search.el" . ,(ase--search 1))))
    (let ((base '(:ok t :objective (0.50) :agrees (45 45) :folds (0.5 0.5 0.5 0.5 0.5)))
          (ase--baseline-codes nil))
      (ase--score base base)
      (ase--commit arc-self-repository '(("README.org" . "* demo, edited\n")))
      (ase--score base base)
      (ase--commit arc-self-repository `(("arc-search.el" . ,(ase--search 3))))
      (ase--score base base)
      (pcase-let ((`(,third ,second ,first) ase--baseline-codes))
        (should (stringp first))
        (should (equal first second))
        (should-not (equal second third))))))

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

;;; Self-improvement sessions -------------------------------------------------

(defmacro ase--with-self (&rest body)
  "Run BODY in `ase--with-repo' with no sessions, no gates and a temp store."
  (declare (indent 0))
  `(ase--with-repo
     (let ((arc-session--registry (make-hash-table :test #'equal))
           (arc-session-directory (make-temp-file "ase-sessions" t))
           (arc-self--gates (make-hash-table :test #'equal)))
       (unwind-protect (progn ,@body)
         (delete-directory arc-session-directory t)))))

(defun ase--self-session (&optional project)
  "Return a stub-backed session in a fresh worktree, or in PROJECT."
  (let ((wt (expand-file-name "self-test" arc-self-worktree-directory)))
    (unless project
      (ase--git arc-self-repository "worktree" "add" "-q" "--detach" wt "HEAD"))
    (arc-session-create (make-arc-test-backend) (or project wt) "self: test")))

(defun ase--turn (session)
  "End a turn of SESSION: `working', then `idle'."
  (arc-session-set-status session 'working)
  (arc-session-set-status session 'idle))

(defun ase--proposals (session)
  "SESSION's proposal entries, oldest first."
  (cl-remove-if-not (lambda (e) (eq (plist-get e :type) 'proposal))
                    (arc-session-entries session)))

(defun ase--final-proposal (session)
  "Wait for SESSION's newest proposal to have a final verdict, and return it."
  (arc-test-wait-until
   (lambda ()
     (let ((p (car (last (ase--proposals session)))))
       (and p (not (equal "gating" (plist-get (plist-get p :verdict) :status))) p)))
   60))

(defmacro ase--with-held-gates (calls &rest body)
  "Run BODY with the gate stubbed: each call is pushed on CALLS as (DIFF . CALLBACK)."
  (declare (indent 1))
  `(let (,calls)
     (cl-letf (((symbol-function 'arc-loop-gate-proposal)
                (lambda (_repo diff callback) (push (cons diff callback) ,calls) nil)))
       ,@body)))

(ert-deftest ase-new-refuses-outside-a-git-checkout ()
  (let ((arc-self-repository (make-temp-file "ase-nogit" t)))
    (unwind-protect
        (should-error (arc-self-new) :type 'user-error)
      (delete-directory arc-self-repository t))))

(ert-deftest ase-new-makes-a-worktree-under-the-directory ()
  (ase--with-self
    (let ((backend (make-arc-test-backend)))
      (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "demo"))
                ((symbol-function 'arc-session--choose-backend) (lambda (&rest _) "test"))
                ((symbol-function 'arc-session-make-backend) (lambda (_) backend))
                ((symbol-function 'pop-to-buffer) #'ignore))
        (arc-self-new)
        (let* ((session (arc-test-wait-until
                         (lambda ()
                           (cl-find-if (lambda (s)
                                         (string-prefix-p
                                          (file-name-as-directory arc-self-worktree-directory)
                                          (arc-session-project s)))
                                       (arc-session-all)))
                         10)))
          (unwind-protect
              (progn
                (should (equal (ase--git (arc-session-project session) "rev-parse" "HEAD")
                               (ase--git arc-self-repository "rev-parse" "HEAD")))
                (should (equal "self: demo" (arc-session-title session)))
                (should (arc-test-backend-methods backend 'start)))
            (kill-buffer (arc-chat-open session))))))))

(ert-deftest ase-session-p-is-the-worktree-prefix ()
  (ase--with-self
    (should (arc-self-session-p (ase--self-session)))
    (should-not (arc-self-session-p (ase--self-session arc-self-repository)))
    (should-not (arc-self-session-p
                 (ase--self-session (concat arc-self-worktree-directory "-sibling"))))))

(ert-deftest ase-an-idle-turn-with-changes-adds-a-proposal ()
  (ase--with-self
    (let ((session (ase--self-session)))
      (ase--write (arc-session-project session) "arc-demo.el" (ase--demo-returning 2))
      (ase--turn session)
      (let ((p (ase--final-proposal session)))
        (should (equal "accepted" (plist-get (plist-get p :verdict) :status)))
        (should (equal '("arc-demo.el") (plist-get p :files)))
        (should (eq 'idle (arc-session-status session)))
        (cl-letf (((symbol-function 'pop-to-buffer) #'ignore))
          (funcall (plist-get p :act) 'diff))
        (with-current-buffer (format "*arc proposal %s/%s*"
                                    (arc-session-id session) (plist-get p :id))
          (unwind-protect
              (progn
                (should (derived-mode-p 'diff-mode))
                (should buffer-read-only)
                (should (equal (file-name-as-directory (arc-session-project session))
                               default-directory))
                (should (equal (plist-get p :diff) (buffer-string))))
            (kill-buffer)))))))

(ert-deftest ase-a-new-file-is-part-of-the-candidate ()
  (ase--with-self
    (let ((session (ase--self-session)))
      (ase--write (arc-session-project session) "arc-new.el"
                  ";;; arc-new.el --- new -*- lexical-binding: t; -*-\n(provide 'arc-new)\n")
      (ase--turn session)
      (should (member "arc-new.el" (plist-get (ase--final-proposal session) :files))))))

(ert-deftest ase-an-idle-turn-without-changes-adds-nothing ()
  (ase--with-self
    (let ((session (ase--self-session)))
      (ase--turn session)
      (accept-process-output nil 1)
      (should-not (ase--proposals session)))))

(ert-deftest ase-the-same-diff-is-not-gated-twice ()
  (ase--with-self
    (let ((session (ase--self-session)))
      (ase--write (arc-session-project session) "arc-demo.el" (ase--demo-returning 2))
      (ase--turn session)
      (ase--final-proposal session)
      (ase--turn session)
      (accept-process-output nil 1)
      (should (= 1 (length (ase--proposals session)))))))

(ert-deftest ase-a-turn-during-a-gate-queues-only-the-newest-diff ()
  (ase--with-self
    (ase--with-held-gates calls
      (let* ((session (ase--self-session))
             (wt (arc-session-project session))
             (pending (lambda () (plist-get (gethash (arc-session-id session) arc-self--gates)
                                            :pending))))
        (ase--write wt "arc-demo.el" (ase--demo-returning 2))
        (ase--turn session)
        (arc-test-wait-until (lambda () calls))
        (ase--write wt "arc-demo.el" (ase--demo-returning 3))
        (ase--turn session)
        (arc-test-wait-until (lambda () (string-search "() 3)" (or (funcall pending) ""))))
        (ase--write wt "arc-demo.el" (ase--demo-returning 4))
        (ase--turn session)
        (arc-test-wait-until (lambda () (string-search "() 4)" (or (funcall pending) ""))))
        (should (= 1 (length calls)))
        (funcall (cdar calls) '(:status "accepted"))
        (should (= 2 (length calls)))
        (should (string-search "() 4)" (caar calls)))
        (funcall (cdar calls) '(:status "accepted"))
        (accept-process-output nil 0.2)
        (should (= 2 (length calls)))
        (let ((ps (ase--proposals session)))
          (should (= 2 (length ps)))
          (should (plist-get (car ps) :superseded))
          (should-not (plist-get (cadr ps) :superseded))
          (should (equal (caar calls) (plist-get (cadr ps) :diff))))))))

(ert-deftest ase-a-plain-session-is-ignored ()
  (ase--with-self
    (let ((session (ase--self-session arc-self-repository)))
      (ase--write arc-self-repository "arc-demo.el" (ase--demo-returning 2))
      (ase--turn session)
      (accept-process-output nil 1)
      (should-not (ase--proposals session)))))

(ert-deftest ase-approve-needs-confirmation ()
  (ase--with-self
    (ase--with-held-gates calls
      (let ((session (ase--self-session)))
        (ase--write (arc-session-project session) "arc-demo.el" (ase--demo-returning 2))
        (ase--turn session)
        (arc-test-wait-until (lambda () calls))
        (funcall (cdar calls) '(:status "needs-you"))
        (let ((p (car (ase--proposals session))))
          (cl-letf (((symbol-function 'yes-or-no-p) #'ignore))
            (funcall (plist-get p :act) 'approve))
          (should-not (plist-get p :approved))
          (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) t)))
            (funcall (plist-get p :act) 'approve))
          (should (plist-get p :approved))
          (should (eq 'idle (arc-session-status session))))
        (ase--write (arc-session-project session) "arc-demo.el" (ase--demo-returning 3))
        (ase--turn session)
        (arc-test-wait-until (lambda () (= 2 (length calls))))
        (funcall (cdar calls) '(:status "accepted"))
        (should-error (funcall (plist-get (cadr (ase--proposals session)) :act) 'approve)
                      :type 'user-error)))))

(ert-deftest ase-back-to-back-turns-take-one-candidate-at-a-time ()
  "Two turns ending with no wait between them must not run git at once
in the worktree."
  (ase--with-self
    (let ((orig (symbol-function 'arc-loop--start)) (live 0) (most 0)
          (wt (expand-file-name "self-test" arc-self-worktree-directory)))
      (cl-letf (((symbol-function 'arc-loop--start)
                 (lambda (name command callback &optional env)
                   (if (not (equal (list "git" "-C" wt) (seq-take command 3)))
                       (funcall orig name command callback env)
                     (setq most (max most (cl-incf live)))
                     (funcall orig name command
                              (lambda (exit out) (cl-decf live) (funcall callback exit out))
                              env)))))
        (let ((session (ase--self-session)))
          (ase--write (arc-session-project session) "arc-demo.el" (ase--demo-returning 2))
          (ase--turn session)
          (ase--turn session)
          (let ((p (ase--final-proposal session)))
            (accept-process-output nil 1)
            (should (= 1 most))
            (should (= 1 (length (ase--proposals session))))
            (should (string-search "() 2)" (plist-get p :diff)))
            (should-not (arc-session-last-entry session 'notice))))))))

(ert-deftest ase-a-failed-take-adds-a-notice ()
  (ase--with-self
    (let* ((dir (expand-file-name "self-not-a-repo" arc-self-worktree-directory))
           (session (progn (make-directory dir) (ase--self-session dir))))
      (should (arc-self-session-p session))
      (ase--turn session)
      (let ((notice (arc-test-wait-until
                     (lambda () (arc-session-last-entry session 'notice)) 10)))
        (should (string-match-p "not gated: git add failed" (plist-get notice :text))))
      (should-not (ase--proposals session)))))

(ert-deftest ase-stderr-is-never-a-proposal ()
  (ase--with-self
    (let ((orig (symbol-function 'arc-loop--start)))
      (cl-letf (((symbol-function 'arc-loop--start)
                 (lambda (name command callback &optional env)
                   (if (member "diff" command)
                       (progn (funcall callback 0 "warning: something\n") nil)
                     (funcall orig name command callback env)))))
        (let ((session (ase--self-session)))
          (ase--turn session)
          (let ((notice (arc-test-wait-until
                         (lambda () (arc-session-last-entry session 'notice)) 10)))
            (should (string-match-p "printed no diff: warning: something"
                                    (plist-get notice :text))))
          (should-not (ase--proposals session)))))))

(ert-deftest ase-the-candidate-ignores-the-users-diff-config ()
  (ase--with-self
    (ase--with-held-gates calls
      (let ((process-environment
             (append '("GIT_CONFIG_COUNT=3"
                       "GIT_CONFIG_KEY_0=diff.noprefix" "GIT_CONFIG_VALUE_0=true"
                       "GIT_CONFIG_KEY_1=color.diff" "GIT_CONFIG_VALUE_1=always"
                       "GIT_CONFIG_KEY_2=diff.mnemonicPrefix" "GIT_CONFIG_VALUE_2=true")
                     process-environment))
            (session (ase--self-session)))
        (ase--write (arc-session-project session) "arc-demo.el" (ase--demo-returning 2))
        (ase--turn session)
        (arc-test-wait-until (lambda () calls) 10)
        (should (string-prefix-p "diff --git a/arc-demo.el b/arc-demo.el\n" (caar calls)))
        (should (equal '("arc-demo.el") (plist-get (car (ase--proposals session)) :files)))))))

(ert-deftest ase-resuming-or-the-pane-installs-the-gate ()
  "A session resumed after a restart is gated even if arc-self.el never loaded."
  (arc-test-with-temp-db
    (let ((arc-session--registry (make-hash-table :test #'equal))
          (arc-session-directory (make-temp-file "ase-sessions" t))
          (arc-sessions--loaded t))
      (unwind-protect
          (dolist (entry-point
                   (list (lambda ()
                           (arc-session--resume
                            (arc-session-create (make-arc-test-backend)
                                                arc-session-directory "plain")))
                         (lambda ()
                           (cl-letf (((symbol-function 'display-buffer-in-side-window)
                                      #'ignore))
                             (arc-sessions))
                           (kill-buffer arc-sessions--buffer-name))))
            ;; The state of an Emacs that never loaded arc-self.el.
            (unload-feature 'arc-self t)
            (remove-hook 'arc-session-events-functions #'arc-self--on-event)
            (funcall entry-point)
            (should (memq 'arc-self--on-event arc-session-events-functions)))
        (require 'arc-self)
        (delete-directory arc-session-directory t)))))

;;; Applying a proposal ---------------------------------------------------------

(defvar ase--explode)

(defun ase--accepted-proposal (edits)
  "Start a self session through `arc-self-new', make EDITS in its worktree, end a turn.
Return the session once its proposal has a final verdict."
  (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "demo"))
            ((symbol-function 'arc-session--choose-backend) (lambda (&rest _) "test"))
            ((symbol-function 'arc-session-make-backend) (lambda (_) (make-arc-test-backend)))
            ((symbol-function 'pop-to-buffer) #'ignore))
    (arc-self-new))
  (let ((session (arc-test-wait-until (lambda () (car (arc-session-all))) 10)))
    (pcase-dolist (`(,file . ,content) edits)
      (ase--write (arc-session-project session) file content))
    (ase--turn session)
    (should (equal "accepted" (plist-get (plist-get (ase--final-proposal session) :verdict)
                                         :status)))
    session))

(defun ase--apply (session)
  "Press `A' on SESSION's newest proposal and wait for every step to finish."
  (let ((state (arc-self--state session)))
    (funcall (plist-get (car (last (ase--proposals session))) :act) 'apply)
    (arc-test-wait-until (lambda () (not (or (plist-get state :applying)
                                             (plist-get state :taking))))
                         30)))

(defun ase--notices (session)
  "The text of SESSION's notices, joined by newlines."
  (mapconcat (lambda (e) (plist-get e :text))
             (cl-remove-if-not (lambda (e) (eq (plist-get e :type) 'notice))
                               (arc-session-entries session))
             "\n"))

(defun ase--applied-row (session)
  "The journal row of SESSION's newest proposal."
  (ase--row (plist-get (plist-get (car (last (ase--proposals session))) :verdict) :journal)))

(defmacro ase--with-daemon-log (running &rest body)
  "Run BODY with the daemon command appending its form to `log', a temp file.
RUNNING is what `server-running-p' returns."
  (declare (indent 1))
  `(let* ((log (expand-file-name "daemon.log" arc-self-worktree-directory))
          (arc-self-daemon-command
           (list "sh" "-c" (format "printf '%%s\\n' \"$1\" >> %s" log) "sh")))
     (cl-letf (((symbol-function 'server-running-p) (lambda (&rest _) ,running)))
       ,@body)))

(ert-deftest ase-apply-patches-commits-and-reloads ()
  (ase--with-self
    (load (expand-file-name "arc-demo.el" arc-self-repository) nil t t)
    (should (= 1 (arc-demo-value)))
    (let ((session (ase--accepted-proposal `(("arc-demo.el" . ,(ase--demo-returning 2))))))
      (ase--apply session)
      (let ((head (string-trim (ase--git arc-self-repository "rev-parse" "HEAD")))
            (p (car (last (ase--proposals session)))))
        (should (= 2 (arc-demo-value)))
        (should (equal "self: demo\n" (ase--git arc-self-repository "log" "-1" "--format=%s")))
        (should (string-search "journal row"
                               (ase--git arc-self-repository "log" "-1" "--format=%b")))
        (should (equal "applied" (plist-get (ase--applied-row session) :status)))
        (should (string-suffix-p (concat "sha " head) (plist-get (ase--applied-row session) :note)))
        (should (equal head (plist-get p :applied)))
        (should (string-search (format "Applied as %s and reloaded: arc-demo.el" head)
                               (ase--notices session)))
        (should (string-empty-p (ase--git (arc-session-project session) "diff" "HEAD")))))))

(ert-deftest ase-the-commit-message-carries-the-verdict ()
  (ase--with-self
    (let ((session (ase--accepted-proposal `(("arc-demo.el" . ,(ase--demo-returning 2))))))
      (ase--apply session)
      (let ((body (ase--git arc-self-repository "log" "-1" "--format=%B")))
        (should (string-search "Gate: static pass, test pass, score n/a." body))
        (should (string-search (format "Proposal from ARC session %s, journal row %s."
                                       (arc-session-id session)
                                       (plist-get (ase--applied-row session) :id))
                               body))
        (should-not (string-search "Co-Authored-By" body))))))

(ert-deftest ase-apply-refuses-over-uncommitted-edits ()
  (ase--with-self
    (let ((session (ase--accepted-proposal `(("arc-demo.el" . ,(ase--demo-returning 2)))))
          (head (ase--git arc-self-repository "rev-parse" "HEAD")))
      (ase--write arc-self-repository "arc-demo.el" (ase--demo-returning 5))
      (let ((status (ase--git arc-self-repository "status" "--porcelain")))
        (ase--apply session)
        (should (equal status (ase--git arc-self-repository "status" "--porcelain")))
        (should (equal head (ase--git arc-self-repository "rev-parse" "HEAD")))
        (should (string-search "() 5)" (with-temp-buffer
                                         (insert-file-contents
                                          (expand-file-name "arc-demo.el" arc-self-repository))
                                         (buffer-string))))
        (should (string-match-p "uncommitted changes" (ase--notices session)))
        (should (equal "accepted" (plist-get (ase--applied-row session) :status)))
        (should-not (plist-get (car (last (ase--proposals session))) :applied))))))

(ert-deftest ase-the-commit-holds-only-the-proposals-files ()
  (ase--with-self
    (let ((session (ase--accepted-proposal `(("arc-demo.el" . ,(ase--demo-returning 2))))))
      (ase--write arc-self-repository "notes.txt" "mine\n")
      (ase--git arc-self-repository "add" "notes.txt")
      (ase--apply session)
      (should (equal "applied" (plist-get (ase--applied-row session) :status)))
      (should (equal "arc-demo.el\n"
                     (ase--git arc-self-repository "show" "--name-only" "--format=" "HEAD")))
      (should (equal "notes.txt\n"
                     (ase--git arc-self-repository "diff" "--cached" "--name-only"))))))

(ert-deftest ase-a-reload-error-reverts-the-commit ()
  (ase--with-self
    (load (expand-file-name "arc-demo.el" arc-self-repository) nil t t)
    (let ((session (ase--accepted-proposal
                    `(("arc-demo.el"
                       . ,(ase--demo-returning
                           2 "(when (boundp 'ase--explode) (error \"boom\"))\n")))))
          (ase--explode t))
      (ase--apply session)
      (should (string-match-p "\\`Revert \"self: demo\"\nself: demo\n\\'"
                              (ase--git arc-self-repository "log" "-2" "--format=%s")))
      (should (string-match-p "\\`This reverts commit [0-9a-f]+: arc-demo.el: boom\\.\n"
                              (ase--git arc-self-repository "log" "-1" "--format=%b")))
      (should (= 1 (arc-demo-value)))
      (let ((row (ase--applied-row session)))
        (should (equal "apply-failed" (plist-get row :status)))
        (should (string-search "boom" (plist-get row :note))))
      (should (string-match-p "Not applied: .*boom.*reverted" (ase--notices session)))
      (should-not (plist-get (car (last (ase--proposals session))) :applied)))))

(ert-deftest ase-a-retrieval-file-is-reloaded-in-the-daemon ()
  (ase--with-self
    (ase--commit arc-self-repository `(("arc-search.el" . ,(ase--search 1))))
    (let ((base '(:ok t :objective (0.50) :agrees (45 45) :folds (0.5 0.5 0.5 0.5 0.5))))
      (ase--with-scores base base
        (ase--with-daemon-log t
          (let ((session (ase--accepted-proposal `(("arc-search.el" . ,(ase--search 2))))))
            (ase--apply session)
            (should (equal "applied" (plist-get (ase--applied-row session) :status)))
            (should (string-search "score 0.5 -> 0.5."
                                   (ase--git arc-self-repository "log" "-1" "--format=%b")))
            (let ((lines (with-temp-buffer (insert-file-contents log)
                                           (split-string (buffer-string) "\n" t))))
              (should (= 1 (length lines)))
              (should (string-search "(load " (car lines)))
              (should (string-search (prin1-to-string
                                      (expand-file-name "arc-search.el" arc-self-repository))
                                     (car lines))))))))))

(ert-deftest ase-a-missing-daemon-is-skipped-with-a-notice ()
  (ase--with-self
    (ase--commit arc-self-repository `(("arc-search.el" . ,(ase--search 1))))
    (let ((base '(:ok t :objective (0.50) :agrees (45 45) :folds (0.5 0.5 0.5 0.5 0.5))))
      (ase--with-scores base base
        (ase--with-daemon-log nil
          (let ((session (ase--accepted-proposal `(("arc-search.el" . ,(ase--search 2))))))
            (ase--apply session)
            (should (equal "applied" (plist-get (ase--applied-row session) :status)))
            (should-not (file-exists-p log))
            (should (string-match-p "daemon" (ase--notices session)))))))))

(ert-deftest ase-a-daemon-reload-failure-reverts ()
  "The daemon fails its first reload; the undo reloads its previous files."
  (ase--with-self
    (ase--commit arc-self-repository `(("arc-search.el" . ,(ase--search 1))))
    (let ((base '(:ok t :objective (0.50) :agrees (45 45) :folds (0.5 0.5 0.5 0.5 0.5))))
      (ase--with-scores base base
        (ase--with-daemon-log t
          (let ((arc-self-daemon-command
                 (list "sh" "-c" (format "printf '%%s\\n' \"$1\" >> %s; [ -e %s.ok ] && exit 0; touch %s.ok; exit 1"
                                         log log log)
                       "sh"))
                (session (ase--accepted-proposal `(("arc-search.el" . ,(ase--search 2))))))
            (ase--apply session)
            (should (equal "apply-failed" (plist-get (ase--applied-row session) :status)))
            (should (string-prefix-p "Revert \"self: demo\"\n"
                                     (ase--git arc-self-repository "log" "-2" "--format=%s")))
            (should (string-search "() 1)" (ase--git arc-self-repository
                                                     "show" "HEAD:arc-search.el")))
            (let ((lines (with-temp-buffer (insert-file-contents log)
                                           (split-string (buffer-string) "\n" t))))
              (should (= 2 (length lines)))
              (should (string-search "(load " (cadr lines))))
            (should (string-match-p "Not applied: the arc daemon's reload exited 1.*reverted"
                                    (ase--notices session)))))))))

(ert-deftest ase-the-undo-keeps-staged-files-and-removes-added-ones ()
  (ase--with-self
    (load (expand-file-name "arc-demo.el" arc-self-repository) nil t t)
    (let ((session (ase--accepted-proposal
                    `(("arc-demo.el"
                       . ,(ase--demo-returning
                           2 "(when (boundp 'ase--explode) (error \"boom\"))\n"))
                      ("arc-extra.el"
                       . ";;; arc-extra.el --- added -*- lexical-binding: t; -*-\n(provide 'arc-extra)\n"))))
          (ase--explode t))
      (ase--write arc-self-repository "notes.txt" "mine\n")
      (ase--git arc-self-repository "add" "notes.txt")
      (ase--apply session)
      (should (equal "apply-failed" (plist-get (ase--applied-row session) :status)))
      (should (string-prefix-p "Revert \"self: demo\"\n"
                               (ase--git arc-self-repository "log" "-2" "--format=%s")))
      (should (equal "A  notes.txt\n" (ase--git arc-self-repository "status" "--porcelain")))
      (should-not (file-exists-p (expand-file-name "arc-extra.el" arc-self-repository)))
      (should (string-search "() 1)" (ase--git arc-self-repository "show" "HEAD:arc-demo.el")))
      (should-not (featurep 'arc-extra))
      (should (= 1 (arc-demo-value))))))

(ert-deftest ase-no-undo-over-a-newer-commit ()
  (ase--with-self
    (let ((session (ase--accepted-proposal `(("arc-demo.el" . ,(ase--demo-returning 2))))))
      (cl-letf (((symbol-function 'arc-self--reload)
                 (lambda (_files)
                   (ase--commit arc-self-repository '(("other.txt" . "x\n")))
                   "boom")))
        (ase--apply session))
      (let ((self-sha (string-trim (ase--git arc-self-repository "rev-parse" "HEAD^"))))
        (should (equal "fixture\nself: demo\n"
                       (ase--git arc-self-repository "log" "-2" "--format=%s")))
        (should (equal "apply-failed" (plist-get (ase--applied-row session) :status)))
        (should (string-search (format "HEAD moved since the commit; revert %s by hand" self-sha)
                               (ase--notices session)))))))

(ert-deftest ase-no-undo-over-an-edit-made-during-the-apply ()
  (ase--with-self
    (let ((session (ase--accepted-proposal `(("arc-demo.el" . ,(ase--demo-returning 2))))))
      (cl-letf (((symbol-function 'arc-self--reload)
                 (lambda (_files)
                   (ase--write arc-self-repository "arc-demo.el" (ase--demo-returning 7))
                   "boom")))
        (ase--apply session))
      (let ((sha (string-trim (ase--git arc-self-repository "rev-parse" "HEAD"))))
        (should (equal "self: demo\n" (ase--git arc-self-repository "log" "-1" "--format=%s")))
        (should (string-search "() 7)" (with-temp-buffer
                                         (insert-file-contents
                                          (expand-file-name "arc-demo.el" arc-self-repository))
                                         (buffer-string))))
        (should (equal "apply-failed" (plist-get (ase--applied-row session) :status)))
        (should (string-search (format "uncommitted edits; revert %s by hand" sha)
                               (ase--notices session)))))))

(ert-deftest ase-a-signal-after-success-keeps-the-proposal-applied ()
  (ase--with-self
    (let ((session (ase--accepted-proposal `(("arc-demo.el" . ,(ase--demo-returning 2))))))
      (cl-letf (((symbol-function 'arc-self--reset-worktree)
                 (lambda (&rest _) (error "late"))))
        (ase--apply session))
      (should (equal "applied" (plist-get (ase--applied-row session) :status)))
      (should (plist-get (car (last (ase--proposals session))) :applied))
      (should-not (string-search "Not applied" (ase--notices session))))))

(ert-deftest ase-a-failed-commit-unapplies-the-patch ()
  (ase--with-self
    (let* ((session (ase--accepted-proposal `(("arc-demo.el" . ,(ase--demo-returning 2)))))
           (hooks (expand-file-name "hooks" arc-self-worktree-directory))
           (head (ase--git arc-self-repository "rev-parse" "HEAD")))
      (ase--write hooks "pre-commit" "#!/bin/sh\nexit 1\n")
      (set-file-modes (expand-file-name "pre-commit" hooks) #o755)
      (ase--git arc-self-repository "config" "core.hooksPath" hooks)
      (let ((status (ase--git arc-self-repository "status" "--porcelain")))
        (ase--apply session)
        (should (equal status (ase--git arc-self-repository "status" "--porcelain")))
        (should (equal head (ase--git arc-self-repository "rev-parse" "HEAD")))
        (should (equal "apply-failed" (plist-get (ase--applied-row session) :status)))
        (should (string-match-p "Not applied: git commit failed" (ase--notices session)))))))

(ert-deftest ase-apply-refuses-while-working ()
  (ase--with-self
    (let ((session (ase--accepted-proposal `(("arc-demo.el" . ,(ase--demo-returning 2)))))
          (head (ase--git arc-self-repository "rev-parse" "HEAD")))
      (arc-session-set-status session 'working)
      (should-error (funcall (plist-get (car (last (ase--proposals session))) :act) 'apply)
                    :type 'user-error)
      (accept-process-output nil 0.5)
      (should (equal head (ase--git arc-self-repository "rev-parse" "HEAD")))
      (should (equal "" (ase--git arc-self-repository "status" "--porcelain"))))))

(ert-deftest ase-apply-leaves-a-worktree-with-newer-changes ()
  (ase--with-self
    (let* ((session (ase--accepted-proposal `(("arc-demo.el" . ,(ase--demo-returning 2)))))
           (wt (arc-session-project session)))
      (ase--write wt "arc-demo.el" (ase--demo-returning 3))
      (ase--apply session)
      (should (equal "applied" (plist-get (ase--applied-row session) :status)))
      (should (string-search "() 3)" (with-temp-buffer
                                       (insert-file-contents (expand-file-name "arc-demo.el" wt))
                                       (buffer-string))))
      (should (string-match-p "worktree has newer changes" (ase--notices session))))))

(ert-deftest ase-apply-refuses-after-the-checkout-moved-and-the-next-turn-regates ()
  "Two sessions with disjoint changes: applying the first moves HEAD, so
the second's verdict no longer covers the checkout."
  (ase--with-self
    (let* ((wt1 (expand-file-name "self-one" arc-self-worktree-directory))
           (wt2 (expand-file-name "self-two" arc-self-worktree-directory))
           (_ (progn (ase--git arc-self-repository "worktree" "add" "-q" "--detach" wt1 "HEAD")
                     (ase--git arc-self-repository "worktree" "add" "-q" "--detach" wt2 "HEAD")))
           (s1 (arc-session-create (make-arc-test-backend) wt1 "self: one"))
           (s2 (arc-session-create (make-arc-test-backend) wt2 "self: two")))
      (ase--write wt1 "arc-demo.el" (ase--demo-returning 2))
      (ase--write wt2 "arc-new.el"
                  ";;; arc-new.el --- new -*- lexical-binding: t; -*-\n(provide 'arc-new)\n")
      (ase--turn s1)
      (ase--turn s2)
      (let ((gated (string-trim (ase--git arc-self-repository "rev-parse" "HEAD"))))
        (should (equal gated (plist-get (plist-get (ase--final-proposal s1) :verdict) :head)))
        (should (equal gated (plist-get (plist-get (ase--final-proposal s2) :verdict) :head))))
      (ase--apply s1)
      (let ((head (ase--git arc-self-repository "rev-parse" "HEAD")))
        (ase--apply s2)
        (should (equal head (ase--git arc-self-repository "rev-parse" "HEAD")))
        (should-not (file-exists-p (expand-file-name "arc-new.el" arc-self-repository)))
        (should-not (plist-get (car (last (ase--proposals s2))) :applied))
        (should (string-search "The checkout moved since this proposal was gated; \
end another turn to gate it again" (ase--notices s2)))
        (ase--turn s2)
        (arc-test-wait-until (lambda () (= 2 (length (ase--proposals s2)))) 10)
        (let ((fresh (ase--final-proposal s2)))
          (should (equal (string-trim head) (plist-get (plist-get fresh :verdict) :head)))
          (should (plist-get (car (ase--proposals s2)) :superseded))
          (ase--apply s2)
          (should (plist-get (car (last (ase--proposals s2))) :applied))
          (should (file-exists-p (expand-file-name "arc-new.el" arc-self-repository))))))))

(ert-deftest ase-the-daemon-reload-times-out ()
  "A hung daemon must fail the reload, which reverts, rather than hold `A'."
  (should (member "--timeout=120"
                  (eval (car (get 'arc-self-daemon-command 'standard-value)) t))))

(ert-deftest ase-a-failed-take-clears-taking-even-if-the-notice-signals ()
  (ase--with-self
    (let* ((session (ase--self-session))
           (state (arc-self--state session)))
      (plist-put state :taking t)
      (cl-letf (((symbol-function 'arc-session-add-entry) (lambda (&rest _) (error "no"))))
        (should-error (arc-self--failed session "x")))
      (should-not (plist-get state :taking)))))

(provide 'test-arc-self)
;;; test-arc-self.el ends here
