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

(provide 'test-arc-agent)
;;; test-arc-agent.el ends here
