;;; arc-eval-diagnose.el --- ask where retrieval actually puts things -*- lexical-binding: t; -*-

;;; Commentary:
;;
;; Diagnostics, not tests.  They need the live index, they take minutes, and
;; they answer questions no assertion can, which is why they are not in test/:
;;
;;   emacs -Q -batch -L . -l scripts/arc-eval-diagnose.el \
;;     --eval '(arc-eval-diagnose-rank-distribution)'
;;   ... --eval '(arc-eval-diagnose-arm-depth)'
;;
;; Both were written to answer a question a number could not: `recall@5'
;; equalling `recall@10' exactly, with 39% of expected sources unretrieved.
;;
;; SCOPE IS THE WHOLE POINT OF BOTH.  An unscoped question means
;; `arc-enabled-collections' (see `arc-scope-normalize'), and a batch Emacs
;; loads no operator config, so that variable sits at its default -- one
;; collection on this host.  Every number these produced before that was
;; noticed was measured against that one collection while reading like a
;; figure about the whole index: the dev baseline looked like 0.3257 and is
;; 0.5406.  So both set the scope from the plan before measuring, and both
;; print it, because a diagnostic that hides its scope is how the error
;; happened.
;;
;; A third diagnostic -- "can the arms find a source given its own name" --
;; is deliberately absent: it was written three times with three separate
;; bugs (two of them id-space confusions) and never produced a trustworthy
;; number.  Untrusted code in a diagnostic is worse than no diagnostic,
;; because its output looks like evidence.

;;; Code:

(require 'arc-loop)
(require 'arc-eval)
(require 'arc-scope)

(defun arc-eval-diagnose--settle-scope ()
  "Make the enabled collections match the plan, and say so.
Printing it is not decoration: the bug this guards against was invisible in
the output, and a wrongly scoped run is indistinguishable from a badly
performing retriever."
  (setq arc-enabled-collections (mapcar #'car arc-index-plan))
  (princ (format "enabled collections: %S\n\n" arc-enabled-collections)))

(defun arc-eval-diagnose--rank-buckets (ranks)
  "RANKS bucketed for printing: (TOTAL 1-5 6-10 11-20 21-50 51-200 absent)."
  (let (buckets)
    (dolist (r ranks)
      (push (cond ((null r) 'absent) ((<= r 5) 'a1) ((<= r 10) 'a2)
                  ((<= r 20) 'a3) ((<= r 50) 'a4) (t 'a5))
            buckets))
    (cons (length ranks)
          (mapcar (lambda (k) (cl-count k buckets)) '(a1 a2 a3 a4 a5 absent)))))

(defun arc-eval-diagnose-rank-distribution ()
  "Where the expected sources land, chunk level and document level.
Read from a cached pair of arms, so it costs no embedding: build the cache
first (an `arc-loop' trial does) and reuse it.  A miss here is not the same
as a retrieval failure -- check the scope line above it."
  (interactive)
  (arc-eval-diagnose--settle-scope)
  (let* ((file (arc-loop--cache-file "b" nil :baseline))
         (cache (arc-loop--arm-cache file))
         (shipped (arc-eval-shipped-config))
         (set (arc-eval-read-set arc-eval-set-file))
         (dev (cl-remove-if-not
               (lambda (e) (and (not (plist-get (plist-get e :q) :negative))
                                (eq 'dev (plist-get e :split))))
               cache)))
    (princ (format "cache %s, %d positive dev questions\n\n"
                   (file-name-nondirectory file) (length dev)))
    (dolist (level '(chunk document))
      (let* ((ranks (apply #'append
                           (mapcar (lambda (e) (arc-eval--entry-ranks e shipped level)) dev)))
             (h (arc-eval-diagnose--rank-buckets ranks))
             (n (float (car h))))
        (princ (format "%s level, %d expectation groups\n" level (car h)))
        (cl-loop for label in '("rank 1-5" "rank 6-10" "rank 11-20" "rank 21-50"
                                "rank 51-200" "absent")
                 for value in (cdr h) for i from 1
                 do (princ (format "  %-12s %4d  %5.1f%%\n" label value
                                   (* 100 (/ value n)))))
        (princ "\n")))
    (unless (length= set (length cache))
      (princ "NOTE: the eval set and this cache differ in size; rebuild the cache.\n"))))

(defun arc-eval-diagnose-arm-depth ()
  "Compare the arms at `arc-knn-candidates' and at the scope's pool.
`arc-eval-cache-arms' binds `arc-knn-candidates' to the pool, and that
binding moves the PLAN as well as the LIMIT, because
`arc-scope-vector-plan' computes its vec0 k from the value it sees
(`ceil(k * total / n)').  So the depth the metrics are computed at
changes which neighbours vec0 is asked for, not merely how many are kept,
and the two are printed here side by side so that is visible rather than
assumed."
  (interactive)
  (arc-eval-diagnose--settle-scope)
  (let* ((cache (arc-loop--arm-cache (arc-loop--cache-file "b" nil :baseline)))
         (kmax 25) (tested 0))
    (dolist (e (take kmax cache))
      (let* ((q (plist-get e :q))
             (text (plist-get q :question))
             (scope (arc-scope-normalize (plist-get q :scope)))
             (pool (arc-search--effective-pool scope))
             (vec (arc-vector-to-sqlite (llm-embedding arc-embeddings-provider text))))
        (when (and text scope)
          (setq tested (1+ tested))
          (let ((shallow (let ((arc-knn-candidates arc-knn-candidates))
                           (sqlite-select (arc-db) (arc-eval--arm-sql-semantic scope vec))))
                (deep (let ((arc-knn-candidates pool))
                        (sqlite-select (arc-db) (arc-eval--arm-sql-semantic scope vec)))))
            (princ (format "%-52s pool %-4d plan@%d %-12S plan@pool %-12S rows %d vs %d\n"
                           (substring text 0 (min 50 (length text))) pool
                           arc-knn-candidates
                           (let ((arc-knn-candidates arc-knn-candidates))
                             (arc-scope-vector-plan scope))
                           (let ((arc-knn-candidates pool)) (arc-scope-vector-plan scope))
                           (length shallow) (length deep)))))))
    (princ (format "\n%d question(s)\n" tested))))

(provide 'arc-eval-diagnose)
;;; arc-eval-diagnose.el ends here
