;;; test-arc-crew-list.el --- Crew list view tests -*- lexical-binding: t; -*-
;;; Commentary:
;; Members run on `arc-test-backend', never a real agent.  A test drives a
;; member's status through the public session functions.
;;; Code:
(require 'ert)
(defvar crew-list-test-root (expand-file-name ".." (file-name-directory
                                                     (or load-file-name buffer-file-name))))
(add-to-list 'load-path crew-list-test-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'cl-lib)
(require 'arc-test-helpers)
(require 'arc-crew-list)

(defmacro crew-list-test--with (root &rest body)
  "Fresh queue dir, project ROOT, session store and crew table for BODY.
Every member gets an `arc-test-backend'."
  (declare (indent 1))
  `(arc-test-with-temp-db
     (let* ((arc-crew-directory (file-name-as-directory (make-temp-file "crew-l" t)))
            (,root (let ((d (expand-file-name "my-app/" (make-temp-file "crew-root" t))))
                     (make-directory d t) d))
            (arc-session-directory (make-temp-file "crew-sessions" t))
            (arc-crew--members (make-hash-table :test #'equal)))
       (cl-letf (((symbol-function 'arc-crew--server-socket) (lambda () "/tmp/test-socket"))
                 ((symbol-function 'arc-session-make-backend)
                  (lambda (_name) (make-arc-test-backend))))
         (unwind-protect (progn ,@body)
           (dolist (b (buffer-list))
             (when (or (provided-mode-derived-p (buffer-local-value 'major-mode b) 'arc-chat-mode)
                       (string-prefix-p "*crew: " (buffer-name b))
                       (and (buffer-file-name b)
                            (string-prefix-p arc-crew-directory (buffer-file-name b))))
               (kill-buffer b)))
           (delete-directory arc-session-directory t))))))

(defun crew-list-test--status (root member status)
  "Drive MEMBER of ROOT's crew to STATUS: `busy', `blocked' or `ready'."
  (let ((s (arc-crew-member-session member root)))
    (pcase status
      ('busy (arc-session-set-status s 'working))
      ('blocked (arc-session-request-permission s '(:request r :title "t" :options nil)))
      ;; The first turn's end is startup's, which sends the intro; the
      ;; second is the intro's.
      ('ready (dotimes (_ 2)
                (arc-session-set-status s 'working)
                (arc-session-turn-ended s "end_turn"))))))

(defun crew-list-test--rows (root)
  "Return ROOT's list rows as (MEMBER STATUS STATE TITLE) lists."
  (mapcar (lambda (row)
            (list (plist-get row :member) (plist-get row :status)
                  (plist-get (plist-get row :item) :state) (plist-get (plist-get row :item) :title)))
          (arc-crew-list--rows root)))

(ert-deftest crew-list-rows-members-with-status-and-items ()
  (crew-list-test--with root
    (arc-crew-start root '("owner" "check"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (let ((id (arc-crew-queue-create root "human" :title "Build it" :owner "owner@my-app")))
      (arc-crew-queue-claim root "owner@my-app" id))
    (let ((rows (crew-list-test--rows root)))
      (should (member '("owner@my-app" working "ACTIVE" "Build it") rows))
      (should (member '("check@my-app" ready nil nil) rows))
      (should (member '("lead@my-app" not-running nil nil) rows)))))

(ert-deftest crew-list-rows-one-per-open-item-closed-counted ()
  (crew-list-test--with root
    (let ((a (arc-crew-queue-create root "human" :title "A" :owner "owner@my-app"))
          (b (arc-crew-queue-create root "human" :title "B" :owner "owner@my-app")))
      (ignore b)
      (arc-crew-queue-done root "owner@my-app" a "x"))
    (let ((rows (seq-filter (lambda (r) (equal (car r) "owner@my-app")) (crew-list-test--rows root))))
      (should (equal rows '(("owner@my-app" not-running "PENDING" "B")))))
    (should (= (arc-crew-list--closed-count root) 1))))

(ert-deftest crew-list-rows-blocked-and-human-items ()
  (crew-list-test--with root
    (arc-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'blocked)
    (arc-crew-queue-create root "owner@my-app" :title "Your call" :owner "human")
    (let ((rows (crew-list-test--rows root)))
      (should (member '("owner@my-app" blocked nil nil) rows))
      (should (member '("human" nil "PENDING" "Your call") rows)))))

(ert-deftest crew-list-buffer-renders-and-marks-decisions ()
  (crew-list-test--with root
    (let ((id (arc-crew-queue-create root "human" :title "Pick one" :owner "owner@my-app")))
      (arc-crew-queue-claim root "owner@my-app" id)
      (arc-crew-queue-park root "owner@my-app" id "Which? (1) a; (2) b"))
    (with-current-buffer (arc-crew-list root)
      (should (derived-mode-p 'arc-crew-list-mode))
      (should (string-match-p "Pick one" (buffer-string)))
      (should (string-match-p "decide" (buffer-string)))
      (should (string-match-p "my-app" (buffer-name))))))

(ert-deftest crew-list-ret-opens-chat ()
  (crew-list-test--with root
    (arc-crew-start root '("owner"))
    (let ((owner (arc-crew-member-session "owner@my-app" root)) shown)
      (with-current-buffer (arc-crew-list root)
        (goto-char (point-min))
        (re-search-forward "owner@my-app")
        (cl-letf (((symbol-function 'pop-to-buffer) (lambda (b &rest _) (setq shown b))))
          (arc-crew-list-goto))
        (should shown)
        (should (eq shown (arc-chat-buffer owner)))))))

(ert-deftest crew-list-ret-without-a-session-says-so ()
  (crew-list-test--with root
    (with-current-buffer (arc-crew-list root)
      (goto-char (point-min))
      (re-search-forward "owner@my-app")
      (should-error (arc-crew-list-goto) :type 'user-error))))

(ert-deftest crew-list-d-decides-the-item-at-point ()
  (crew-list-test--with root
    (let ((id (arc-crew-queue-create root "human" :title "Pick one" :owner "owner@my-app")) got)
      (arc-crew-queue-claim root "owner@my-app" id)
      (arc-crew-queue-park root "owner@my-app" id "Which? (1) a; (2) b")
      (with-current-buffer (arc-crew-list root)
        (goto-char (point-min))
        (re-search-forward "Pick one")
        (cl-letf (((symbol-function 'arc-crew-decide-item)
                   (lambda (r i) (setq got (list r i)))))
          (arc-crew-list-decide))
        (should (equal got (list root id)))))))

(ert-deftest crew-list-refreshes-on-queue-change ()
  (crew-list-test--with root
    (let ((buffer (arc-crew-list root)))
      (arc-crew-queue-create root "human" :title "Arrived later" :owner "owner@my-app")
      (with-current-buffer buffer
        (should (string-match-p "Arrived later" (buffer-string)))))))

(ert-deftest crew-decide-item-records-and-nudges ()
  (crew-list-test--with root
    (let ((id (arc-crew-queue-create root "human" :title "T" :owner "owner@my-app")) told)
      (arc-crew-queue-claim root "owner@my-app" id)
      (arc-crew-queue-park root "owner@my-app" id "OK? (1) yes; (2) no")
      (cl-letf (((symbol-function 'arc-crew--notify) (lambda (m _r tx) (push (list m tx) told)))
                ((symbol-function 'completing-read) (lambda (&rest _) "1 — yes")))
        (arc-crew-decide-item root id))
      (should (equal (plist-get (arc-crew-queue-get root id) :decision) "1 — yes"))
      (should (equal (car (car told)) "owner@my-app")))))

(ert-deftest crew-list-shows-profile-members ()
  (crew-list-test--with root
    (let ((arc-crew-profiles
           `(("app" :root ,root :members ((:role "owner" :name "owner-1") (:role "check" :name "check-1"))))))
      (let ((members (mapcar #'car (crew-list-test--rows root))))
        (should (member "owner-1@my-app" members))
        (should (member "check-1@my-app" members))
        (should-not (member "lead@my-app" members))))))

;;; Health

(ert-deftest crew-health-working-when-a-member-is-busy-and-nothing-is-stuck ()
  (crew-list-test--with root
    (arc-crew-start root '("owner" "check"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (let ((id (arc-crew-queue-create root "human" :title "Build it" :owner "owner@my-app")))
      (arc-crew-queue-claim root "owner@my-app" id))
    (should (eq (car (arc-crew-health root)) 'working))
    (should (string-match-p "owner@my-app working" (cdr (arc-crew-health root))))))

(ert-deftest crew-health-idle-when-running-with-nothing-open ()
  (crew-list-test--with root
    (arc-crew-start root '("owner"))
    (should (eq (car (arc-crew-health root)) 'idle))))

(ert-deftest crew-health-attention-for-a-parked-item-even-while-working ()
  (crew-list-test--with root
    (arc-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (let ((id (arc-crew-queue-create root "human" :title "Pick" :owner "owner@my-app")))
      (arc-crew-queue-claim root "owner@my-app" id)
      (arc-crew-queue-park root "owner@my-app" id "Which? (1) a; (2) b"))
    (should (equal (arc-crew-health root) '(attention . "1 waiting on you")))))

(ert-deftest crew-health-attention-for-a-blocked-member ()
  (crew-list-test--with root
    (arc-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'blocked)
    (should (equal (arc-crew-health root) '(attention . "owner@my-app blocked")))))

(ert-deftest crew-health-stalled-when-an-owner-is-not-running ()
  (crew-list-test--with root
    (arc-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (arc-crew-queue-create root "human" :title "Check it" :owner "check@my-app")
    (let ((health (arc-crew-health root)))
      (should (eq (car health) 'stalled))
      (should (string-match-p "Check it is owned by check@my-app" (cdr health))))))

(ert-deftest crew-health-stalled-when-work-is-open-and-nobody-works ()
  (crew-list-test--with root
    (arc-crew-start root '("owner"))
    (arc-crew-queue-create root "human" :title "Build it" :owner "owner@my-app")
    (should (equal (arc-crew-health root)
                   '(stalled . "1 open item and no member is working")))))

(ert-deftest crew-status-segment-nil-without-a-running-crew ()
  (crew-list-test--with root
    (ignore root)
    (should-not (arc-crew-status-segment))))

(ert-deftest crew-status-segment-is-a-dot-in-the-health-face ()
  (crew-list-test--with root
    (setq arc-crew--health-cache nil)
    (arc-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (let ((dot (arc-crew-status-segment)))
      (should (equal (substring-no-properties dot) "●"))
      (should (eq (get-text-property 0 'face dot) 'arc-crew-health-working))
      (should (string-match-p "crew my-app: owner@my-app working"
                              (get-text-property 0 'help-echo dot))))))

(ert-deftest crew-status-segment-rereads-the-queue-only-when-it-changes ()
  (crew-list-test--with root
    (setq arc-crew--health-cache nil)
    (arc-crew-start root '("owner"))
    (arc-crew-queue-create root "human" :title "Build it" :owner "owner@my-app")
    (let ((reads 0)
          (real (symbol-function 'arc-crew-queue-list)))
      (cl-letf (((symbol-function 'arc-crew-queue-list)
                 (lambda (&rest args) (cl-incf reads) (apply real args))))
        (arc-crew--cached-items root)
        (arc-crew--cached-items root)
        (should (= reads 1))))))

;;; Runs a member waits on

(ert-deftest crew-health-a-live-run-is-working-not-stalled ()
  "A gate that starts a run and waits idle for it is working, not stuck."
  (crew-list-test--with root
    (arc-crew-start root '("owner"))
    (let ((id (arc-crew-queue-create root "human" :title "Bundle it" :owner "owner@my-app")))
      (arc-crew-queue-claim root "owner@my-app" id)
      (arc-crew-queue-checkpoint root "owner@my-app" id "gate running | next: read the GATE line"))
    (let ((arc-crew-runs-function (lambda (_) '(("owner@my-app" . "run in progress, 4 min")))))
      (should (equal (arc-crew-health root)
                     '(working . "owner@my-app run in progress, 4 min"))))))

(ert-deftest crew-health-a-claimed-run-that-died-is-stalled-and-named ()
  "The checkpoint says a run is in progress and none is alive: red, and why."
  (crew-list-test--with root
    (arc-crew-start root '("owner"))
    (let ((id (arc-crew-queue-create root "human" :title "Bundle it" :owner "owner@my-app")))
      (arc-crew-queue-claim root "owner@my-app" id)
      (arc-crew-queue-checkpoint root "owner@my-app" id "gate running | next: read the GATE line"))
    (let ((arc-crew-runs-function (lambda (_) nil)))
      (should (equal (arc-crew-health root)
                     '(stalled . "Bundle it: owner@my-app says a run is in progress, but none is alive"))))))

(ert-deftest crew-health-a-busy-owner-with-an-old-claim-is-still-working ()
  "A checkpoint left over while the owner works on is not a dead run."
  (crew-list-test--with root
    (arc-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (let ((id (arc-crew-queue-create root "human" :title "Bundle it" :owner "owner@my-app")))
      (arc-crew-queue-claim root "owner@my-app" id)
      (arc-crew-queue-checkpoint root "owner@my-app" id "gate running"))
    (let ((arc-crew-runs-function (lambda (_) nil)))
      (should (eq (car (arc-crew-health root)) 'working)))))

;;; Stages waiting on the human

(ert-deftest crew-health-idle-with-merged-work-at-your-stage-is-attention ()
  "Grey would say nothing is pending; five merged packages awaiting a deploy is."
  (crew-list-test--with root
    (arc-crew-start root '("owner"))
    (let ((arc-crew-waiting-function (lambda (_) '(("37" . "deployed") ("40" . "deployed")))))
      (should (equal (arc-crew-health root)
                     '(attention . "2 waiting on you at a stage: 37 deployed, 40 deployed"))))))

(ert-deftest crew-health-a-working-crew-stays-green-despite-stages ()
  (crew-list-test--with root
    (arc-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (let ((arc-crew-waiting-function (lambda (_) '(("37" . "deployed")))))
      (should (eq (car (arc-crew-health root)) 'working)))))

;;; Stuck members

(defun crew-list-test--quiet (root member minutes &optional held)
  "Make MEMBER of ROOT's crew quiet for MINUTES with HELD messages held.
Call it after the status is set: a status change counts as activity."
  (let ((s (arc-crew-member-session member root)))
    (arc-crew--put s :last-activity (time-subtract nil (* 60 minutes)))
    (arc-crew--put s :pending held)))

(ert-deftest crew-stuck-when-busy-and-quiet-past-the-limit ()
  "The gate on 2026-09-30: busy for an hour, two decisions held behind it."
  (crew-list-test--with root
    (arc-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (crew-list-test--quiet root "owner@my-app" 56 '("decision 1" "decision 2"))
    (should (member '("owner@my-app" stuck nil nil) (crew-list-test--rows root)))
    (let ((health (arc-crew-health root)))
      (should (eq (car health) 'stalled))
      (should (string-match-p "no activity for 56 min (2 messages waiting)" (cdr health))))))

(ert-deftest crew-not-stuck-when-busy-and-recently-active ()
  (crew-list-test--with root
    (arc-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (crew-list-test--quiet root "owner@my-app" 2)
    (should (eq (car (arc-crew-health root)) 'working))))

(ert-deftest crew-watch-warns-once-per-stuck-episode ()
  (crew-list-test--with root
    (arc-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (crew-list-test--quiet root "owner@my-app" 30)
    (let ((arc-crew--warned nil) (warnings 0))
      (cl-letf (((symbol-function 'arc-crew--say) (lambda (&rest _) (cl-incf warnings))))
        (arc-crew--watch)
        (arc-crew--watch)
        (should (= warnings 1))
        (crew-list-test--quiet root "owner@my-app" 0)
        (arc-crew--watch)
        (crew-list-test--quiet root "owner@my-app" 30)
        (arc-crew--watch)
        (should (= warnings 2))))))

;;; Recovering a stuck member

(defun crew-list-test--cancelled (root)
  "Non-nil when the owner's backend was asked to cancel."
  (arc-test-backend-methods
   (arc-session-backend (arc-crew-member-session "owner@my-app" root)) 'cancel))

(ert-deftest crew-recover-cancels-a-busy-silent-member-with-messages ()
  "The gate, 2026-09-30 22:10 to 07:49: busy, silent, a decision waiting."
  (crew-list-test--with root
    (arc-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (crew-list-test--quiet root "owner@my-app" 30 '("Decision: merge"))
    (let ((arc-crew-auto-recover t) (arc-crew--warned nil) (said nil))
      (cl-letf (((symbol-function 'arc-crew--say) (lambda (tx) (push tx said))))
        (arc-crew--watch))
      (should (crew-list-test--cancelled root))
      (should (string-match-p "owner@my-app was stuck .*; cancelled its turn" (car said)))
      ;; It is told its last action may not have finished.
      (should (member arc-crew--interrupted-text
                      (arc-crew--get (arc-crew-member-session "owner@my-app" root) :pending))))))

(ert-deftest crew-recover-leaves-a-member-at-a-permission-prompt-alone ()
  "A cancel denies the prompt, which is a decision that belongs to the human."
  (crew-list-test--with root
    (arc-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'blocked)
    (crew-list-test--quiet root "owner@my-app" 30 '("a"))
    (let ((arc-crew-auto-recover t) (arc-crew--warned nil))
      (cl-letf (((symbol-function 'arc-crew--say) #'ignore))
        (arc-crew--watch))
      (should-not (crew-list-test--cancelled root)))))

(ert-deftest crew-recover-needs-messages-waiting ()
  (crew-list-test--with root
    (arc-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (crew-list-test--quiet root "owner@my-app" 30)
    (let ((arc-crew-auto-recover t) (arc-crew--warned nil))
      (cl-letf (((symbol-function 'arc-crew--say) #'ignore))
        (arc-crew--watch))
      (should-not (crew-list-test--cancelled root)))))

(ert-deftest crew-recover-is-off-by-default ()
  (crew-list-test--with root
    (arc-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (crew-list-test--quiet root "owner@my-app" 30 '("a"))
    (let ((arc-crew--warned nil))
      (cl-letf (((symbol-function 'arc-crew--say) #'ignore))
        (arc-crew--watch))
      (should-not (crew-list-test--cancelled root)))))

(ert-deftest crew-recover-counts-held-nudges-as-messages-waiting ()
  (crew-list-test--with root
    (arc-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (crew-list-test--quiet root "owner@my-app" 30 '("Decision: merge"))
    (let ((arc-crew-auto-recover t) (arc-crew--warned nil))
      (cl-letf (((symbol-function 'arc-crew--say) #'ignore))
        (arc-crew--watch))
      (should (crew-list-test--cancelled root)))))

;;; Held nudges

(ert-deftest crew-watch-delivers-nudges-stranded-by-a-missed-turn-end ()
  (crew-list-test--with root
    (arc-crew-start root '("owner"))
    (let* ((s (arc-crew-member-session "owner@my-app" root))
           before)
      (crew-list-test--status root "owner@my-app" 'ready)
      (setq before (length (arc-test-backend-methods (arc-session-backend s) 'prompt)))
      (arc-crew--put s :pending '("a" "b"))
      (cl-letf (((symbol-function 'arc-crew--say) #'ignore))
        (arc-crew--watch))
      (should (null (arc-crew--get s :pending)))
      (should (= (- (length (arc-test-backend-methods (arc-session-backend s) 'prompt)) before) 1)))))

;;; test-arc-crew-list.el ends here
