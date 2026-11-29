;;; test-arc-agent.el --- the proposal parser, which is where this could lie -*- lexical-binding: t; -*-
;;
;; The gate can only judge what it is given, so the one way this feature could
;; mislead is by reading a proposal out of something that is not one. Every test
;; here is about refusal: prose with JSON embedded in it, an array, a bare
;; string, an object with no kind. A parser that searched for the first brace
;; would pass a proposal the model never made.
(require 'ert)
(require 'cl-lib)
(defvar aag-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path aag-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'arc-test-vec0)
(arc-test-ensure-vec0-or-skip!)
(require 'arc)
(require 'arc-test-helpers)
(require 'arc-agent)

(ert-deftest aag-parses-a-bare-setting-proposal ()
  (let ((p (arc-agent-parse "{\"kind\":\"setting\",\"target\":\"arc-rrf-k\",\"value\":10,\"why\":\"flatter\"}")))
    (should (equal "setting" (alist-get 'kind p)))
    (should (equal "arc-rrf-k" (alist-get 'target p)))
    (should (= 10 (alist-get 'value p)))))

(ert-deftest aag-parses-a-fenced-code-proposal ()
  (let* ((diff "--- a/arc-eval.el\n+++ b/arc-eval.el\n@@ -1,1 +1,2 @@\n ;; it's fine\n+;; still fine\n")
         (text (concat "```json\n"
                       (json-encode `((kind . "code") (target . "arc-eval.el")
                                      (diff . ,diff) (why . "a comment")))
                       "\n```"))
         (p (arc-agent-parse text)))
    (should (equal "code" (alist-get 'kind p)))
    (should (equal diff (alist-get 'diff p)))))

(ert-deftest aag-refuses-prose-with-a-proposal-inside-it ()
  "The property that matters: a preamble means the model did not answer, and
searching for a brace would manufacture agreement it never gave."
  (should-not (arc-agent-parse
               "Sure! Here is a proposal: {\"kind\":\"setting\",\"target\":\"arc-rrf-k\",\"value\":1}")))

(ert-deftest aag-refuses-shapes-that-are-not-a-proposal ()
  (should-not (arc-agent-parse "[1,2,3]"))
  (should-not (arc-agent-parse "\"just a string\""))
  (should-not (arc-agent-parse ""))
  (should-not (arc-agent-parse nil))
  (should-not (arc-agent-parse "{\"target\":\"arc-rrf-k\",\"value\":1}"))) ; no kind

(ert-deftest aag-builds-a-class-a-candidate-for-a-fusion-knob ()
  "Class assignment stays the loop's rule, not a second copy of it here."
  (let ((c (arc-agent--candidate (arc-agent-parse
                                  "{\"kind\":\"setting\",\"target\":\"arc-rrf-k\",\"value\":10}"))))
    (should (equal "a" (plist-get c :class)))
    (should (equal "arc-rrf-k=10" (plist-get c :target)))))

(ert-deftest aag-builds-a-class-b-candidate-for-a-pool-setting ()
  (let ((c (arc-agent--candidate (arc-agent-parse
                                  "{\"kind\":\"setting\",\"target\":\"arc-search-pool\",\"value\":300}"))))
    (should (equal "b" (plist-get c :class)))))

(ert-deftest aag-a-code-proposal-needs-a-diff ()
  (should-not (arc-agent--candidate (arc-agent-parse
                                     "{\"kind\":\"code\",\"target\":\"arc-eval.el\"}")))
  (should-not (arc-agent--candidate (arc-agent-parse
                                     "{\"kind\":\"code\",\"target\":\"arc-eval.el\",\"diff\":\"\"}"))))

(ert-deftest aag-declining-yields-no-candidate ()
  (should-not (arc-agent--candidate (arc-agent-parse
                                     "{\"kind\":\"none\",\"why\":\"nothing to change\"}"))))

(ert-deftest aag-the-request-body-uses-real-booleans ()
  "`json-encode' encodes the keyword :false as the string \":false\", which
llama-server rejects with a 500 that names a type error and not our mistake.
The type is what is asserted here, not the text."
  (let* ((parsed (json-parse-string (arc-agent--request-body "hi" "sys")
                                    :object-type 'alist :false-object :json-false)))
    (should (eq :json-false (alist-get 'stream parsed)))
    (should (eq :json-false
                (alist-get 'enable_thinking (alist-get 'chat_template_kwargs parsed))))
    (should (equal "sys" (alist-get 'content (aref (alist-get 'messages parsed) 0))))
    (should (equal "hi" (alist-get 'content (aref (alist-get 'messages parsed) 1))))))

(ert-deftest aag-coerces-a-number-that-arrived-as-a-string ()
  "A model answering in JSON can send 10 as `\"10\"'.  The gate would then set a
variable to a string and die on a `number-or-marker-p' error mid-way through a
cache build, which looks like a fault in the change."
  (let ((arc-search-pool 200))
    (should (= 10 (arc-agent--coerce-setting 'arc-search-pool "10")))
    (should (= 10 (arc-agent--coerce-setting 'arc-search-pool 10)))
    (should (= 0.5 (arc-agent--coerce-setting 'arc-search-pool "0.5")))
    (should (eq :invalid (arc-agent--coerce-setting 'arc-search-pool "ten")))
    (should (eq :invalid (arc-agent--coerce-setting 'arc-search-pool nil)))))

(ert-deftest aag-refuses-a-setting-whose-value-is-not-a-number ()
  (should-not (arc-agent--candidate (arc-agent-parse
                                     "{\"kind\":\"setting\",\"target\":\"arc-search-pool\",\"value\":\"ten\"}"))))

;;; The proposer's memory, and the apply guard --------------------------------

(defun aag--journal-insert (target status before after)
  "A journal row for the current corpus generation."
  (arc-loop--journal-insert
   (list :class "b" :kind "setting" :target target :diff ""
         :eval-set-hash "x" :corpus-generation (arc-loop--corpus-generation)
         :static-gate "n/a" :test-gate "n/a"
         :objective-before (format "%S" before) :objective-after (format "%S" after)
         :dev-before before :dev-after after :status status :note "test")))

(ert-deftest aag-the-journal-context-names-what-was-already-refused ()
  "The proposer re-proposed a candidate this loop had refused six times, because
it could not see the record. This is that record."
  (let ((arc-embedding-size 3)
        (arc-loop-baseline-file (make-temp-file "aag-baseline" nil ".eld")))
    (unwind-protect
        (arc-test-with-temp-db
         (aag--journal-insert "arc-search-pool=10" "rejected" 0.5406 0.5363)
         (aag--journal-insert "arc-search-pool=300" "rejected" 0.5406 0.5406)
         (aag--journal-insert "arc-rrf-k=10" "accepted" 0.5406 0.61)
         (let ((text (arc-agent--journal-context)))
           (should (string-match-p "arc-search-pool=10" text))
           (should (string-match-p "rejected" text))
           (should (string-match-p "0.5363" text))
           (should (string-match-p "arc-rrf-k=10" text))
           (should (string-match-p "do not propose these again" text))))
      (delete-file arc-loop-baseline-file))))

(ert-deftest aag-the-journal-context-keeps-another-generations-trials-but-marks-them ()
  "Scoping the memory by corpus generation was the first attempt and it was
wrong: the generation moves whenever arc-watch reindexes, so the memory emptied
itself and hid six refusals of the same knob. The row is kept and labelled."
  (let ((arc-embedding-size 3))
    (arc-test-with-temp-db
     (arc-loop--journal-insert
      (list :class "b" :kind "setting" :target "arc-search-pool=999" :diff ""
            :eval-set-hash "x" :corpus-generation "some-other-corpus"
            :static-gate "n/a" :test-gate "n/a"
            :objective-before nil :objective-after nil
            :dev-before 0.1 :dev-after 0.2 :status "rejected" :note "old"))
     (let ((text (arc-agent--journal-context)))
       (should (string-match-p "999" text))
       (should (string-match-p "other corpus" text))))))

(ert-deftest aag-the-journal-context-names-the-space-a-grid-already-sweeps ()
  "The proposer offered pool=10, then pool=15. A different number on a knob the
mechanical grid owns is a slower grid, so it is told which knobs those are."
  (let ((arc-embedding-size 3))
    (arc-test-with-temp-db
     (let ((text (arc-agent--journal-context)))
       (should (string-match-p "mechanical grid already sweeps" text))
       (should (string-match-p "arc-search-pool" text))
       (should (string-match-p "arc-knn-candidates" text))))))

(ert-deftest aag-applying-without-a-gated-patch-is-refused ()
  (let ((arc-agent--last-code nil))
    (should-error (arc-agent-apply-last nil))))

(ert-deftest aag-the-buffer-appends-rather-than-replacing ()
  "The buffer is the session; a session that forgets the last task cannot be
read back."
  (let ((arc-agent--last-code nil))
    (with-current-buffer (get-buffer-create "*arc-agent*")
      (let ((inhibit-read-only t)) (erase-buffer)))
    (arc-agent--append "first task block\n")
    (arc-agent--append "second task block\n")
    (with-current-buffer "*arc-agent*"
      (should (string-match-p "first task block" (buffer-string)))
      (should (string-match-p "second task block" (buffer-string)))
      (should (= 2 (how-many "task block" (point-min) (point-max)))))))

(ert-deftest aag-a-passed-code-row-gets-an-apply-button ()
  (let ((arc-agent--last-code nil))
    (with-current-buffer (get-buffer-create "*arc-agent*")
      (let ((inhibit-read-only t)) (erase-buffer)))
    (arc-agent-render "the task"
                      '((kind . "code") (target . "arc-eval.el")
                        (diff . "--- a/arc-eval.el\n+++ b/arc-eval.el\n")
                        (why . "test"))
                      (list :static-gate "pass" :test-gate "pass" :class "a"
                            :status "rejected" :dev-before 0.5 :dev-after 0.5
                            :note "no strict gain"))
    (with-current-buffer "*arc-agent*"
      (should (string-match-p "apply into the repo" (buffer-string))))))

(ert-deftest aag-a-gate-failed-code-row-gets-no-apply-button ()
  (let ((arc-agent--last-code nil))
    (with-current-buffer (get-buffer-create "*arc-agent*")
      (let ((inhibit-read-only t)) (erase-buffer)))
    (arc-agent-render "the task"
                      '((kind . "code") (target . "arc-eval.el")
                        (diff . "--- a/arc-eval.el\n+++ b/arc-eval.el\n"))
                      (list :static-gate "fail" :test-gate "n/a" :class "a"
                            :status "gated-out" :dev-before nil :dev-after nil
                            :note "byte-compile"))
    (with-current-buffer "*arc-agent*"
      (should-not (string-match-p "apply into the repo" (buffer-string))))))

(provide 'test-arc-agent)
;;; test-arc-agent.el ends here
