;;; arc-crew-board-test.el --- Crew board tests -*- lexical-binding: t; -*-
;;; Commentary:
;; Hermetic: a fresh queue directory and project root per test; the merge
;; tests build a real git repository there.
;;; Code:
(require 'ert)
(require 'cl-lib)
(require 'arc-crew-board)

(defmacro crew-board-test--with (root &rest body)
  "Fresh queue dir and project ROOT for BODY."
  (declare (indent 1))
  `(let* ((arc-crew-directory (file-name-as-directory (make-temp-file "crew-b" t)))
          (,root (let ((d (expand-file-name "my-app/" (make-temp-file "crew-root" t))))
                   (make-directory d t) d))
          (arc-crew-profiles nil))
     (unwind-protect (progn ,@body)
       (dolist (b (buffer-list))
         (when (or (string-prefix-p "*crew board: " (buffer-name b))
                   (and (buffer-file-name b)
                        (string-prefix-p arc-crew-directory (buffer-file-name b))))
           (with-current-buffer b (set-buffer-modified-p nil))
           (kill-buffer b))))))

(defun crew-board-test--git (root &rest args)
  "Run git ARGS in ROOT, failing the test on error."
  (let ((default-directory root))
    (should (eql 0 (apply #'call-process "git" nil nil nil
                          "-c" "user.name=t" "-c" "user.email=t@t" args)))))

(defun crew-board-test--repo (root)
  "Make ROOT a repository on main with one commit."
  (crew-board-test--git root "init" "-q" "-b" "main")
  (crew-board-test--git root "commit" "-q" "--allow-empty" "-m" "start"))

;;; Status and branch on items

(ert-deftest crew-board-status-and-branch-are-recorded-and-carried ()
  (crew-board-test--with root
    (let* ((id (arc-crew-queue-create root "human" :title "Build" :owner "owner@my-app"
                                              :ref "37" :branch "crew/37"))
           (new (progn (arc-crew-queue-claim root "owner@my-app" id)
                       (arc-crew-queue-handoff root "owner@my-app" id "check@my-app" "built"
                                                       nil "Built; tests pass; needs a check."))))
      (should (equal (plist-get (arc-crew-queue-get root id) :status)
                     "Built; tests pass; needs a check."))
      (let ((item (arc-crew-queue-get root new)))
        (should (equal (plist-get item :ref) "37"))
        (should (equal (plist-get item :branch) "crew/37"))
        (should (equal (plist-get item :status) "Built; tests pass; needs a check.")))
      (arc-crew-queue-claim root "check@my-app" new)
      (arc-crew-queue-done root "check@my-app" new "checked" nil
                                   "Checked and merged; not deployed.")
      (should (equal (plist-get (arc-crew-queue-get root new) :status)
                     "Checked and merged; not deployed.")))))

(ert-deftest crew-board-only-the-owner-or-human-rewrites-a-status ()
  (crew-board-test--with root
    (let ((id (arc-crew-queue-create root "human" :title "T" :owner "owner@my-app")))
      (should-error (arc-crew-queue-set-status root "check@my-app" id "x")
                    :type 'arc-crew-error)
      (arc-crew-queue-set-status root "human" id "Abandoned: superseded by 41.")
      (should (equal (plist-get (arc-crew-queue-get root id) :status)
                     "Abandoned: superseded by 41.")))))

(ert-deftest crew-board-rpc-passes-status-and-branch ()
  (crew-board-test--with root
    (let* ((arc-crew-rpc-members-function (lambda (_) '("human" "owner@my-app")))
           (arc-crew-rpc-notify-function #'ignore)
           (id (alist-get 'id (arc-crew--rpc-dispatch
                               "human" root "create"
                               '((title . "T") (owner . "owner@my-app")
                                 (status . "Not started.") (branch . "crew/t"))))))
      (should (equal (alist-get 'status (arc-crew--item-json
                                         (arc-crew-queue-get root id)))
                     "Not started."))
      (should (equal (alist-get 'branch (arc-crew--item-json
                                         (arc-crew-queue-get root id)))
                     "crew/t")))))

;;; Rows

(ert-deftest crew-board-one-row-per-ref-showing-the-latest-item ()
  (crew-board-test--with root
    (let* ((a (arc-crew-queue-create root "human" :title "Order lines" :owner "owner@my-app"
                                             :ref "37"))
           (_b (arc-crew-queue-create root "human" :title "Loose end" :owner "owner@my-app")))
      (arc-crew-queue-claim root "owner@my-app" a)
      (arc-crew-queue-handoff root "owner@my-app" a "check@my-app" "built" nil
                                      "Built; waiting on its check.")
      (let ((rows (arc-crew-board--rows root)))
        (should (= (length rows) 2))
        (let ((row (seq-find (lambda (r) (equal (plist-get r :ref) "37")) rows)))
          (should (equal (plist-get row :state) "PENDING"))
          (should (equal (plist-get row :title) "Order lines"))
          (should (equal (plist-get row :owner) "check@my-app"))
          (should (equal (plist-get row :status) "Built; waiting on its check.")))))))

(ert-deftest crew-board-without-a-status-shows-the-latest-event ()
  "The package writes no sentence of its own; it shows what last happened."
  (crew-board-test--with root
    (let ((id (arc-crew-queue-create root "human" :title "T" :owner "owner@my-app")))
      (arc-crew-queue-claim root "owner@my-app" id)
      (arc-crew-queue-done root "owner@my-app" id "gated in bundle 2200")
      (let ((row (car (arc-crew-board--rows root))))
        (should-not (plist-get row :status))
        (should (equal (plist-get row :fallback) "gated in bundle 2200"))))))

(ert-deftest crew-board-a-fallback-is-one-sentence ()
  "Members write paragraphs; a row has room for one sentence."
  (crew-board-test--with root
    (let ((id (arc-crew-queue-create root "human" :title "T" :owner "owner@my-app")))
      (arc-crew-queue-claim root "owner@my-app" id)
      (arc-crew-queue-done root "owner@my-app" id
                                   "Merged and pushed, gate PASS 12492p. Branch deleted. Live check not reached.")
      (should (equal (plist-get (car (arc-crew-board--rows root)) :fallback)
                     "Merged and pushed, gate PASS 12492p.")))))

(ert-deftest crew-board-bookkeeping-is-not-the-latest-event ()
  (crew-board-test--with root
    (let ((id (arc-crew-queue-create root "human" :title "T" :owner "owner@my-app")))
      (arc-crew-queue-claim root "owner@my-app" id)
      (arc-crew-queue-done root "owner@my-app" id "gated in bundle 2200")
      (arc-crew-queue-set-branch root "human" id "crew/t")
      (should (equal (plist-get (car (arc-crew-board--rows root)) :fallback)
                     "gated in bundle 2200")))))

(ert-deftest crew-board-a-piece-without-a-branch-shows-no-stage-marks ()
  (crew-board-test--with root
    (crew-board-test--repo root)
    (let ((stages '((:name "deployed" :check "echo x") (:name "accepted"))))
      (arc-crew-queue-create root "human" :title "T" :owner "owner@my-app" :ref "29")
      (should (equal (arc-crew-board--progress
                      root (car (arc-crew-board--rows root)) "main" stages)
                     '(none none none))))))

;;; Merged

(ert-deftest crew-board-merged-yes-no-and-unknown ()
  (crew-board-test--with root
    (crew-board-test--repo root)
    (crew-board-test--git root "switch" "-q" "-c" "crew/done")
    (crew-board-test--git root "commit" "-q" "--allow-empty" "-m" "work")
    (crew-board-test--git root "switch" "-q" "-c" "crew/open")
    (crew-board-test--git root "commit" "-q" "--allow-empty" "-m" "more")
    (crew-board-test--git root "switch" "-q" "main")
    (crew-board-test--git root "merge" "-q" "--no-ff" "-m" "Merge branch 'crew/done'" "crew/done")
    (should (eq (arc-crew-board--merged root "crew/done" "main") 'yes))
    (should (eq (arc-crew-board--merged root "crew/open" "main") 'no))
    (should (eq (arc-crew-board--merged root "crew/never" "main") 'unknown))))

(ert-deftest crew-board-a-merged-branch-deleted-afterwards-still-reads-merged ()
  "Cleaning up merged branches is the first thing anyone does."
  (crew-board-test--with root
    (crew-board-test--repo root)
    (crew-board-test--git root "switch" "-q" "-c" "crew/37")
    (crew-board-test--git root "commit" "-q" "--allow-empty" "-m" "work")
    (crew-board-test--git root "switch" "-q" "main")
    (crew-board-test--git root "merge" "-q" "--no-ff" "-m" "Merge branch 'crew/37' into main" "crew/37")
    (crew-board-test--git root "branch" "-q" "-D" "crew/37")
    (should (eq (arc-crew-board--merged root "crew/37" "main") 'yes))))

(ert-deftest crew-board-trunk-comes-from-the-profile ()
  (crew-board-test--with root
    (let ((arc-crew-profiles `(("p" :root ,root :trunk "trunk" :members nil))))
      (should (equal (arc-crew-board--trunk root) "trunk")))
    (should (equal (arc-crew-board--trunk root) "main"))))

;;; Stages

(defun crew-board-test--merged-piece (root ref)
  "Create piece REF on branch crew/REF, merged --no-ff into main; return its item id."
  (crew-board-test--git root "switch" "-q" "-c" (concat "crew/" ref))
  (crew-board-test--git root "commit" "-q" "--allow-empty" "-m" ref)
  (crew-board-test--git root "switch" "-q" "main")
  (crew-board-test--git root "merge" "-q" "--no-ff" "-m" (format "Merge branch 'crew/%s'" ref)
                        (concat "crew/" ref))
  (arc-crew-queue-create root "human" :title ref :owner "owner@my-app" :ref ref
                                 :branch (concat "crew/" ref)))

(ert-deftest crew-board-a-recorded-stage-shows-reached ()
  (crew-board-test--with root
    (crew-board-test--repo root)
    (let* ((arc-crew-stages '((:name "live-checked")))
           (id (crew-board-test--merged-piece root "40")))
      (should (equal (cdr (arc-crew-board--progress
                           root (car (arc-crew-board--rows root)) "main"
                           arc-crew-stages))
                     '(no)))
      (arc-crew-queue-stage root "human" id "live-checked" "card used the lesson on the test tenant")
      (should (equal (arc-crew-board--progress
                      root (car (arc-crew-board--rows root)) "main" arc-crew-stages)
                     '(yes yes))))))

(ert-deftest crew-board-a-stage-records-on-a-closed-item-by-owner-or-human ()
  (crew-board-test--with root
    (let ((id (arc-crew-queue-create root "human" :title "T" :owner "owner@my-app")))
      (arc-crew-queue-claim root "owner@my-app" id)
      (arc-crew-queue-done root "owner@my-app" id "built")
      (arc-crew-queue-stage root "owner@my-app" id "deployed" "playground 1a2b")
      (should-error (arc-crew-queue-stage root "check@my-app" id "deployed" "x")
                    :type 'arc-crew-error)
      (should-error (arc-crew-queue-stage root "human" id "deployed" "  ")
                    :type 'arc-crew-error))))

(ert-deftest crew-board-a-check-stage-compares-commits-in-the-background ()
  "The check names a commit; a piece is there when its merge is an ancestor."
  (crew-board-test--with root
    (crew-board-test--repo root)
    (crew-board-test--merged-piece root "38")
    (let ((deployed (arc-crew-board--git-out root "rev-parse" "HEAD")))
      (crew-board-test--merged-piece root "40")
      (let* ((arc-crew-board--checks nil)
             (arc-crew-board--running nil)
             (stages `((:name "deployed" :check ,(format "echo %s" deployed))))
             (arc-crew-stages stages)
             (progress (lambda (ref)
                         (cdr (arc-crew-board--progress
                               root (seq-find (lambda (r) (equal (plist-get r :ref) ref))
                                              (arc-crew-board--rows root))
                               "main" stages)))))
        (should (equal (funcall progress "38") '(pending)))
        (with-timeout (10 (ert-fail "the check never answered"))
          (while arc-crew-board--running (accept-process-output nil 0.05)))
        (should (equal (funcall progress "38") '(yes)))
        (should (equal (funcall progress "40") '(no)))))))

(ert-deftest crew-board-merged-work-at-a-human-stage-waits-on-the-human ()
  (crew-board-test--with root
    (crew-board-test--repo root)
    (let ((arc-crew-stages '((:name "deployed") (:name "accepted"))))
      (crew-board-test--merged-piece root "37")
      (let ((id (crew-board-test--merged-piece root "39")))
        (arc-crew-queue-stage root "human" id "deployed" "prod d3457"))
      (should (equal (sort (mapcar (lambda (w) (format "%s %s" (car w) (cdr w)))
                                   (cdr (cdr (progn (arc-crew-board--recompute root)
                                                    (assoc root arc-crew-board--waiting)))))
                           #'string<)
                     '("37 deployed" "39 accepted"))))))

(ert-deftest crew-board-a-stage-a-member-owns-does-not-wait-on-the-human ()
  (crew-board-test--with root
    (crew-board-test--repo root)
    (let ((arc-crew-stages '((:name "deployed" :owner "gate@my-app"))))
      (crew-board-test--merged-piece root "37")
      (arc-crew-board--recompute root)
      (should-not (cddr (assoc root arc-crew-board--waiting))))))

(ert-deftest crew-board-hides-closed-rows-without-a-ref-until-asked ()
  (crew-board-test--with root
    (crew-board-test--repo root)
    (let ((slate (arc-crew-queue-create root "human" :title "Slate" :owner "lead@my-app")))
      (arc-crew-queue-claim root "lead@my-app" slate)
      (arc-crew-queue-done root "lead@my-app" slate "approved"))
    (arc-crew-queue-create root "human" :title "Real work" :owner "owner@my-app" :ref "41")
    (with-current-buffer (arc-crew-board root)
      (should (string-match-p "Real work" (buffer-string)))
      (should-not (string-match-p "Slate" (buffer-string)))
      (arc-crew-board-toggle-all)
      (should (string-match-p "Slate" (buffer-string))))))

(ert-deftest crew-board-columns-include-each-stage ()
  (should (equal (mapcar #'car (arc-crew-board--format '((:name "deployed") (:name "accepted"))))
                 '("Ref" "State" "Cost" "deployed" "accepted" "Title" "Status"))))

(ert-deftest crew-board-columns-without-stages-are-five ()
  (should (equal (mapcar #'car (arc-crew-board--format nil))
                 '("Ref" "State" "Cost" "Title" "Status"))))

(ert-deftest crew-board-columns-fit-what-they-hold ()
  (let* ((rows (list (list :ref "48" :title "The agent sees the whole conversation")
                     (list :ref "flaky-via-ctx" :title "A flaky test")))
         (fmt (arc-crew-board--format nil rows 95)))
    (should (= (nth 1 (aref fmt 0)) 8))           ; Ref: capped at 8
    (should (<= (nth 1 (aref fmt 3)) (floor (* 0.45 (- 95 8 1 9 7)))))
    (should (= (nth 1 (aref fmt 4)) 0))))         ; Status takes the rest

(ert-deftest crew-board-row-cost-sums-its-items ()
  (let ((rows (arc-crew-board--rows
               nil (list (list :id "a" :ref "48" :title "T" :cost 1.25 :log nil)
                         (list :id "b" :ref "48" :title "Review" :cost 0.5 :log nil)
                         (list :id "c" :ref "49" :title "U" :log nil)))))
    (should (= (plist-get (car (seq-filter (lambda (r) (equal (plist-get r :ref) "48")) rows)) :cost)
               1.75))
    (should-not (plist-get (car (seq-filter (lambda (r) (equal (plist-get r :ref) "49")) rows)) :cost))))

(ert-deftest crew-board-finished-merged-work-reads-merged ()
  (should (equal (arc-crew-board--state-label '(:state "DONE") '(yes)) "MERGED"))
  (should (equal (arc-crew-board--state-label '(:state "HANDED") '(yes)) "MERGED"))
  (should (equal (arc-crew-board--state-label '(:state "DONE") '(no)) "DONE"))
  (should (equal (arc-crew-board--state-label '(:state "ACTIVE") '(yes)) "ACTIVE"))
  (should (eq (arc-crew-board--state-face "MERGED") 'arc-crew-board-merged))
  (should (eq (arc-crew-board--state-face "PENDING") 'arc-crew-board-pending)))

;;; Archive

(ert-deftest crew-board-shows-archived-work ()
  (crew-board-test--with root
    (let ((id (arc-crew-queue-create root "human" :title "Old work" :owner "owner@my-app"
                                             :ref "12" :status "Merged; accepted.")))
      (arc-crew-queue-claim root "owner@my-app" id)
      (arc-crew-queue-done root "owner@my-app" id "done")
      (arc-crew--with-queue root
        (arc-crew--goto id)
        (while (re-search-forward "^- \\[[^]]+\\]" nil t)
          (replace-match "- [2026-01-01 Thu 09:00]" t t)))
      (should (= (arc-crew-queue-archive root 7) 1))
      (should-not (arc-crew-queue-list root))
      (let ((row (car (arc-crew-board--rows root))))
        (should (equal (plist-get row :ref) "12"))
        (should (equal (plist-get row :status) "Merged; accepted."))))))

(ert-deftest crew-board-an-item-in-both-files-is-shown-once ()
  "An archive interrupted between its two writes leaves a duplicate."
  (crew-board-test--with root
    (arc-crew-queue-create root "human" :title "T" :owner "owner@my-app" :ref "7")
    (copy-file (arc-crew-queue-file root) (arc-crew-archive-file root))
    (should (= (length (arc-crew-board--all-items root)) 1))))

;;; Buffer

(ert-deftest crew-board-buffer-renders-a-row-with-its-sentence ()
  (crew-board-test--with root
    (crew-board-test--repo root)
    (arc-crew-queue-create root "human" :title "Office documents" :owner "owner@my-app"
                                   :ref "38" :status "Merged; not deployed.")
    (with-current-buffer (arc-crew-board root)
      (should (derived-mode-p 'arc-crew-board-mode))
      (should (string-match-p "38" (buffer-string)))
      (should (string-match-p "Merged; not deployed\\." (buffer-string))))))

(provide 'arc-crew-board-test)
;;; arc-crew-board-test.el ends here
