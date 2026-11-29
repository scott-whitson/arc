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
  "Pretty-printed, because that is what a model sends.  On one line this
passed while `.' -- which never matches a newline in an Emacs regexp --
refused every real reply."
  (let* ((diff "--- a/arc-eval.el\n+++ b/arc-eval.el\n@@ -1,1 +1,2 @@\n ;; it's fine\n+;; still fine\n")
         (text (concat "```json\n"
                       (with-temp-buffer
                         (insert (json-encode `((kind . "code") (target . "arc-eval.el")
                                                (diff . ,diff) (why . "a comment"))))
                         (json-pretty-print-buffer)
                         (buffer-string))
                       "\n```"))
         (p (arc-agent-parse text)))
    (should (> (cl-count ?\n text) 4))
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
                            :status "accepted" :dev-before 0.5 :dev-after 0.6
                            :note "gain"))
    (with-current-buffer "*arc-agent*"
      (should (string-match-p "apply into the repo" (buffer-string))))))

(defun aag--rendered-button-p (row)
  "Render a code proposal with ROW and return non-nil if it got a button."
  (with-current-buffer (get-buffer-create "*arc-agent*")
    (let ((inhibit-read-only t)) (erase-buffer)))
  (arc-agent-render "the task"
                    '((kind . "code") (target . "arc-eval.el")
                      (diff . "--- a/arc-eval.el\n+++ b/arc-eval.el\n"))
                    row)
  (with-current-buffer "*arc-agent*"
    (string-match-p "apply into the repo" (buffer-string))))

(ert-deftest aag-only-an-accepted-row-is-applicable ()
  "Static pass and test fail was offered for applying: the button read the
static gate alone.  A rejected patch passed both gates and bought nothing,
and is not applicable either -- the human's decision, recorded here."
  (should-not (aag--rendered-button-p
               (list :static-gate "pass" :test-gate "fail" :status "gated-out")))
  (should-not (aag--rendered-button-p
               (list :static-gate "pass" :test-gate "pass" :status "rejected")))
  (should-not (aag--rendered-button-p
               (list :static-gate "pass" :test-gate "pass" :status "crashed")))
  (should-not (arc-agent--applicable-p
               (list :static-gate "pass" :test-gate "fail" :status "accepted")))
  (should (arc-agent--applicable-p
           (list :static-gate "pass" :test-gate "pass" :status "accepted"))))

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

;;; The allow-list, the HTTP status, the dirty-file refusal --------------------

(ert-deftest aag-refuses-a-setting-outside-the-allow-list ()
  "The list was shown to the model and never checked, so any variable could
be set in the gate process -- `arc-db-directory' among them."
  (should-not (arc-agent--candidate
               (arc-agent-parse "{\"kind\":\"setting\",\"target\":\"arc-db-directory\",\"value\":\"/tmp\"}")))
  (should-not (arc-agent--candidate (arc-agent-parse "{\"kind\":\"setting\",\"value\":1}")))
  ;; `intern-soft', so a refused name is not created as a side effect.
  (should-not (arc-agent--candidate
               (arc-agent-parse "{\"kind\":\"setting\",\"target\":\"aag-no-such-symbol-x9\",\"value\":1}")))
  (should-not (intern-soft "aag-no-such-symbol-x9")))

(ert-deftest aag-a-non-200-answer-signals ()
  "A 500 with a JSON body used to surface as \"no choices\", which reads as a
model that proposed nothing rather than a server that failed."
  (cl-letf (((symbol-function 'url-retrieve-synchronously)
             (lambda (&rest _)
               (let ((b (generate-new-buffer " *aag-http*")))
                 (with-current-buffer b
                   (insert "HTTP/1.1 500 Internal Server Error\nContent-Type: application/json\n\n"
                           "{\"choices\":[{\"message\":{\"content\":\"{}\"}}]}"))
                 b))))
    (let ((err (should-error (arc-agent-ask "hi"))))
      (should (string-match-p "500" (cadr err))))))

(defun aag--git (dir &rest args)
  (with-temp-buffer
    (unless (zerop (apply #'call-process "git" nil t nil "-C" dir args))
      (error "git %S: %s" args (buffer-string)))))

(ert-deftest aag-apply-refuses-a-file-with-uncommitted-work ()
  "The printed undo is `git checkout -- FILE', which would discard an edit
made before the patch.  So a dirty file is refused, and the edit survives;
a clean one is applied, and the undo restores exactly the committed file."
  (let* ((repo (make-temp-file "aag-repo" t))
         (file (expand-file-name "arc-eval.el" repo))
         (patch '((kind . "code") (target . "arc-eval.el")
                  (diff . "--- a/arc-eval.el\n+++ b/arc-eval.el\n@@ -1,1 +1,2 @@\n ;; one\n+;; patched\n"))))
    (unwind-protect
        (progn
          (aag--git repo "init" "-q")
          (with-temp-file file (insert ";; one\n"))
          (aag--git repo "add" "arc-eval.el")
          (aag--git repo "-c" "user.name=t" "-c" "user.email=t@t" "commit" "-q" "-m" "x")
          (cl-letf (((symbol-function 'arc-loop--repo-root) (lambda () (file-name-as-directory repo)))
                    ((symbol-function 'y-or-n-p) (lambda (prompt) (string-prefix-p "Apply" prompt))))
            (with-temp-file file (insert ";; one\n;; my own edit\n"))
            (should-error (arc-agent-apply-last patch) :type 'user-error)
            (should (string-match-p "my own edit" (with-temp-buffer (insert-file-contents file)
                                                                    (buffer-string))))
            (aag--git repo "checkout" "--" "arc-eval.el")
            (arc-agent-apply-last patch)
            (should (string-match-p "patched" (with-temp-buffer (insert-file-contents file)
                                                                (buffer-string))))))
      (delete-directory repo t))))

(ert-deftest aag-apply-refuses-when-git-cannot-answer ()
  (let ((dir (make-temp-file "aag-nogit" t)))
    (unwind-protect
        (cl-letf (((symbol-function 'arc-loop--repo-root) (lambda () (file-name-as-directory dir))))
          (should-error (arc-agent-apply-last '((kind . "code") (target . "arc-eval.el") (diff . "x")))
                        :type 'user-error))
      (delete-directory dir t))))

;;; The model sees the code it patches ---------------------------------------

(ert-deftest aag-a-task-naming-a-function-gets-its-source ()
  (pcase-let ((`(,file ,start ,end ,text ,_cut)
               (arc-agent--code-region "make arc-eval-fuse break ties by source id")))
    (should (equal file "arc-eval.el"))
    (should (string-prefix-p "(defun arc-eval-fuse " text))
    (should (<= (length text) arc-agent-code-limit))
    (should (= (1+ (- end start)) (length (split-string text "\n"))))
    (should (string-match-p "arc-eval.el, lines"
                            (arc-agent--code-context
                             (arc-agent--code-region
                              "make arc-eval-fuse break ties by source id"))))))

(ert-deftest aag-the-contract-asks-for-the-region-not-for-a-diff ()
  "A patch wants line numbers and context reproduced exactly, and a model
cannot count either: two proposals in a row quoted the right lines and were
refused with `diff did not apply'.  Both halves of the contract say so now,
because a model that reads only one of them will still send a patch."
  (should (string-match-p "replacement" arc-agent--system))
  (should-not (string-match-p "\"diff\"" arc-agent--system))
  (let ((shown (arc-agent--code-context
                (arc-agent--code-region "change arc-eval-fuse"))))
    (should (string-match-p "replaces" shown))
    (should (string-match-p "character for character" shown))))

(ert-deftest aag-a-task-naming-nothing-is-told-settings-only ()
  "No whole files: gonk's context is 8192 tokens."
  (should-not (arc-agent--code-region "make retrieval better somehow"))
  (should (string-match-p "Only a setting" (arc-agent--code-context nil))))

(ert-deftest aag-a-forbidden-file-is-never-shown ()
  (should-not (arc-agent--code-region "speed up arc-loop--tail")))

(ert-deftest aag-a-long-definition-is-cut-at-the-limit ()
  (let ((arc-agent-code-limit 200))
    (pcase-let ((`(,_f ,start ,end ,text ,cut)
                 (arc-agent--code-region "change arc-eval-fuse")))
      (should cut)
      (should (<= (length text) 200))
      (should (= (1+ (- end start)) (length (split-string text "\n")))))))

(ert-deftest aag-a-diff-against-the-shown-region-applies ()
  "End to end, with the model stubbed: the region is shown, a diff is written
against exactly those lines and numbers, and it applies in a scratch copy.
A region whose text or line numbers were off would fail here."
  (pcase-let* ((`(,file ,start ,end ,text ,_cut)
                (arc-agent--code-region "make arc-eval-fuse break ties by source id"))
               (lines (split-string text "\n"))
               (n (1+ (- end start)))
               (diff (concat (format "--- a/%s\n+++ b/%s\n@@ -%d,%d +%d,%d @@\n"
                                     file file start n start (1+ n))
                             " " (car lines) "\n+  ;; ties broken by id\n"
                             (mapconcat (lambda (l) (concat " " l "\n")) (cdr lines) "")))
               (reply (json-encode `((kind . "code") (target . ,file) (diff . ,diff)
                                     (why . "ties")))))
    (cl-letf (((symbol-function 'arc-agent-ask) (lambda (&rest _) reply)))
      (let* ((candidate (arc-agent--candidate (arc-agent-parse (arc-agent-ask "x"))))
             (arc-loop-scratch-directory (make-temp-file "aag-scratch" t)))
        (unwind-protect
            (let ((scratch (arc-loop--scratch-copy)))
              (should (equal "a" (plist-get candidate :class)))
              (should (arc-loop--apply-diff scratch file (plist-get candidate :diff))))
          (delete-directory arc-loop-scratch-directory t))))))

(ert-deftest aag-a-code-proposal-outside-arc-eval-is-class-b ()
  "Left at the default class A, every file but arc-eval.el was gated out."
  (should (equal "b" (plist-get (arc-agent--candidate
                                 '((kind . "code") (target . "arc-search.el") (diff . "x")))
                                :class))))

;;; The replacement contract, which is what a model can actually do

(defun aag--lines-of (path)
  "Return PATH's lines, with no trailing empty element."
  (with-temp-buffer
    (insert-file-contents path)
    (let ((s (buffer-string)))
      (split-string (if (string-suffix-p "\n" s) (substring s 0 -1) s) "\n"))))

(defun aag--replacement-for (symbol edit)
  "Return (REGION . REPLACEMENT) for SYMBOL, whose lines EDIT rewrites.
EDIT is a function of the region's lines returning the new lines, so a test
says what changed rather than reproducing a function."
  (let* ((region (arc-agent--code-region (format "change %s" symbol)))
         (lines (split-string (nth 3 region) "\n")))
    (cons region (mapconcat #'identity (funcall edit lines) "\n"))))

(ert-deftest aag-a-replacement-becomes-a-diff-that-applies ()
  "The point of the change: the model rewrites the region and this side
computes the `@@' header and the context from the file.  If that arithmetic
were wrong the patch would not apply, and if the numbers came from the model
this test would be testing the model."
  (pcase-let* ((`(,region . ,replacement)
                (aag--replacement-for
                 "arc-eval--stats"
                 (lambda (lines)
                   (cons "  ;; A mean of an empty list is zero, not a division." lines))))
               (proposal (arc-agent-parse
                          (json-encode `((kind . "code") (target . "arc-eval.el")
                                         (replacement . ,replacement)
                                         (why . "empty input")))))
               (candidate (arc-agent--candidate proposal region))
               (arc-loop-scratch-directory (make-temp-file "aag-replace" t))
               (before (aag--lines-of (expand-file-name "arc-eval.el"
                                                        (arc-loop--repo-root)))))
    (unwind-protect
        (let* ((scratch (arc-loop--scratch-copy))
               (new (split-string replacement "\n"))
               (old-n (1+ (- (nth 2 region) (nth 1 region))))
               (at (1- (nth 1 region))))
          (should candidate)
          (should (equal "a" (plist-get candidate :class)))
          (should (arc-loop--apply-diff scratch "arc-eval.el" (plist-get candidate :diff)))
          (let ((after (aag--lines-of (expand-file-name "arc-eval.el" scratch))))
            ;; The region reads exactly as the model wrote it...
            (should (equal (seq-subseq after at (+ at (length new))) new))
            ;; ...everything before it is untouched...
            (should (equal (seq-subseq after 0 at) (seq-subseq before 0 at)))
            ;; ...and the file grew by the delta alone.
            (should (= (length after) (+ (length before) (- (length new) old-n))))))
      (delete-directory arc-loop-scratch-directory t))))

(ert-deftest aag-the-built-diff-carries-file-context ()
  "Context is what lets `patch' find the hunk when the file has moved, and it
is read from the file rather than taken from the replacement, so the header's
counts and the lines it emits cannot disagree."
  (pcase-let* ((`(,region . ,replacement)
                (aag--replacement-for "arc-eval--stats"
                                      (lambda (lines) (cons "  ;; new" lines))))
               (diff (arc-agent--region-diff region replacement))
               (lines (arc-agent--file-lines "arc-eval.el"))
               (start (nth 1 region))
               (before-n (min arc-agent--diff-context (1- start)))
               (hdr (and (string-match
                          "@@ -\\([0-9]+\\),\\([0-9]+\\) \\+\\([0-9]+\\),\\([0-9]+\\) @@"
                          diff)
                         (mapcar (lambda (n) (string-to-number (match-string n diff)))
                                 '(1 2 3 4))))
               (hunks (seq-drop (split-string diff "\n") 3))
               (minus (seq-count (lambda (l) (string-prefix-p "-" l)) hunks))
               (plus (seq-count (lambda (l) (string-prefix-p "+" l)) hunks))
               (space (seq-count (lambda (l) (string-prefix-p " " l)) hunks)))
    (should (string-prefix-p "--- a/arc-eval.el\n+++ b/arc-eval.el\n" diff))
    (should (= (nth 0 hdr) (- start before-n)))
    (should (= (nth 2 hdr) (- start before-n)))
    (should (= (nth 1 hdr) (+ minus space)))
    (should (= (nth 3 hdr) (+ plus space)))
    (should (member (concat " " (nth (- start 2) lines)) hunks))))

(ert-deftest aag-an-identical-replacement-is-refused ()
  "A no-op is not a candidate; the gate would measure nothing and journal a
refusal that reads like a failed change."
  (pcase-let* ((`(,region . ,replacement)
                (aag--replacement-for "arc-eval--stats" #'identity)))
    (should-not (arc-agent--region-diff region replacement))))

(ert-deftest aag-a-replacement-for-another-file-is-refused ()
  "The region is what the diff is built from, so a replacement naming any
other file has nowhere to go."
  (let ((region (arc-agent--code-region "change arc-eval--stats")))
    (should-not (arc-agent--candidate
                 '((kind . "code") (target . "arc-search.el") (replacement . "x"))
                 region))))

(ert-deftest aag-a-diff-is-still-accepted-without-a-region ()
  "The hand-written path is the one that already works, and the gate takes a
patch from a person as readily as from a model."
  (should (arc-agent--candidate
           '((kind . "code") (target . "arc-eval.el")
             (diff . "--- a/arc-eval.el\n+++ b/arc-eval.el\n")))))

(provide 'test-arc-agent)
;;; test-arc-agent.el ends here
