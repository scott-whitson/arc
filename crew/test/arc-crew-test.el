;;; arc-crew-test.el --- Session and command tests -*- lexical-binding: t; -*-
;;; Commentary:
;; Runs against test/stubs, never a real agent.
;;; Code:
(require 'ert)
(require 'cl-lib)
(require 'arc-crew)

(defmacro crew-main-test--with (root &rest body)
  "Fresh queue dir, project ROOT, and clean stub state for BODY."
  (declare (indent 1))
  `(let* ((arc-crew-directory (file-name-as-directory (make-temp-file "crew-m" t)))
          (,root (let ((d (expand-file-name "my-app/" (make-temp-file "crew-root" t))))
                   (make-directory d t) d))
          (agent-shell-test--calls nil)
          (agent-shell-test--subscriptions nil)
          (agent-shell-test--busy nil))
     (cl-letf (((symbol-function 'arc-crew--server-socket) (lambda () "/tmp/test-socket")))
       (unwind-protect (progn ,@body)
         (dolist (b (buffer-list))
           (when (or (buffer-local-value 'arc-crew--member b)
                     (and (buffer-file-name b)
                          (string-prefix-p arc-crew-directory (buffer-file-name b))))
             (kill-buffer b)))))))

(ert-deftest crew-member-names ()
  (should (equal (arc-crew-member-name "owner" "/x/my-app/") "owner@my-app"))
  (should (equal (arc-crew-members "/x/my-app/")
                 '("human" "lead@my-app" "owner@my-app" "check@my-app"))))

(ert-deftest crew-session-config-attaches-mcp-with-identity ()
  (let* ((agent-shell-mcp-servers '(((name . "user-server") (command . "x"))))
         (config (arc-crew--session-config "owner" "/x/my-app/" "/tmp/sock"))
         (servers (alist-get :mcp-servers config))
         (crew (seq-find (lambda (s) (equal (alist-get 'name s) "arc-crew")) servers))
         (env (alist-get 'env crew)))
    (should (equal (alist-get :buffer-name config) "owner@my-app"))
    (should (seq-find (lambda (s) (equal (alist-get 'name s) "user-server")) servers))
    (should (equal (alist-get 'command crew) arc-crew-python))
    (should (equal (alist-get 'args crew) (list arc-crew-mcp-program)))
    (should (seq-find (lambda (e) (and (equal (alist-get 'name e) "CREW_AGENT")
                                       (equal (alist-get 'value e) "owner@my-app")))
                      env))
    (should (seq-find (lambda (e) (and (equal (alist-get 'name e) "CREW_PROJECT")
                                       (equal (alist-get 'value e) "/x/my-app/")))
                      env))
    (should (seq-find (lambda (e) (equal (alist-get 'value e) "/tmp/sock")) env))))

(ert-deftest crew-start-names-buffers-and-sends-brief-when-ready ()
  (crew-main-test--with root
    (arc-crew-start root '("owner" "check"))
    (let ((owner (arc-crew--member-buffer "owner@my-app"))
          (check (arc-crew--member-buffer "check@my-app")))
      (should (buffer-live-p owner))
      (should (buffer-live-p check))
      (should (equal (buffer-name owner) "owner@my-app"))
      ;; Created with that name, never renamed: shell-maker finds its
      ;; process by the buffer's original name.
      (should (equal (buffer-local-value 'agent-shell-test--created-name owner) "owner@my-app"))
      (should (= (length (seq-filter (lambda (c) (eq (car c) 'start)) agent-shell-test--calls)) 2))
      ;; Nothing is sent before the session says it is ready.
      (should-not (seq-find (lambda (c) (eq (car c) 'insert)) agent-shell-test--calls))
      (cl-letf (((symbol-function 'arc-crew--input-empty-p) (lambda (_b) t)))
        (agent-shell-test--emit owner 'init-finished)
        (agent-shell-test--emit owner 'init-finished))
      (let ((inserts (seq-filter (lambda (c) (eq (car c) 'insert)) agent-shell-test--calls)))
        (should (= (length inserts) 1))
        (should (string-match-p "You are owner@my-app" (nth 1 (car inserts))))
        (should (string-match-p "You build" (nth 1 (car inserts))))))))

(ert-deftest crew-intro-carries-the-protocol-once-after-the-brief ()
  (let ((intro (arc-crew--intro "owner" "owner@my-app" (make-temp-file "crew-root" t))))
    (should (string-match-p "You build" intro))
    (should (= (with-temp-buffer (insert intro) (goto-char (point-min)) (how-many "^HAND-OFFS\\."))
               1))
    (should (< (string-match "You build" intro) (string-match "HAND-OFFS" intro)))))

(ert-deftest crew-intro-without-protocol ()
  (let ((arc-crew-protocol nil))
    (should-not (string-match-p "HAND-OFFS"
                                (arc-crew--intro "owner" "owner@my-app" (make-temp-file "crew-root" t)))))
  (let ((arc-crew-protocol "Our own rules."))
    (should (string-match-p "Our own rules\\.\\'"
                            (arc-crew--intro "owner" "owner@my-app" (make-temp-file "crew-root" t))))))

(ert-deftest crew-shipped-briefs-leave-the-protocol-to-the-package ()
  "Seven briefs carried their own copies, and the copies drifted."
  (dolist (role '("lead" "owner" "check"))
    (with-temp-buffer
      (insert-file-contents (expand-file-name (format "briefs/%s.md" role) arc-crew--package-dir))
      (should-not (search-forward "one line of fields" nil t)))))

(ert-deftest crew-start-skips-running-member ()
  (crew-main-test--with root
    (arc-crew-start root '("owner"))
    (arc-crew-start root '("owner"))
    (should (= (length (seq-filter (lambda (c) (eq (car c) 'start)) agent-shell-test--calls)) 1))))

(ert-deftest crew-deliver-busy-holds-until-the-turn-ends ()
  (with-temp-buffer
    (let ((agent-shell-test--calls nil) (agent-shell-test--busy t))
      (setq arc-crew--ready t)
      (arc-crew--deliver (current-buffer) "hello")
      (should (null agent-shell-test--calls))
      (should (equal arc-crew--pending '("hello"))))))

(ert-deftest crew-held-nudges-go-as-one-prompt-when-the-turn-ends ()
  "A bundle's nudges to the gate were a turn each, most of them finding nothing."
  (with-temp-buffer
    (let ((agent-shell-test--calls nil) (agent-shell-test--busy t) (b (current-buffer)))
      (setq arc-crew--ready t)
      (dolist (tx '("New crew item a." "New crew item b." "New crew item c."))
        (arc-crew--deliver b tx))
      (setq agent-shell-test--busy nil)
      (cl-letf (((symbol-function 'arc-crew--input-empty-p) (lambda (_b) t)))
        (arc-crew--turn-ended b))
      (let ((inserts (seq-filter (lambda (c) (eq (car c) 'insert)) agent-shell-test--calls)))
        (should (= (length inserts) 1))
        (should (string-match-p "\\`3 crew messages" (nth 1 (car inserts))))
        (should (string-match-p "item a.*item b.*item c" (replace-regexp-in-string "\n" " " (nth 1 (car inserts))))))
      (should (null arc-crew--pending)))))

(ert-deftest crew-one-held-nudge-goes-as-it-is ()
  (should (equal (arc-crew--combine '("only")) "only")))

(ert-deftest crew-held-nudges-still-busy-at-turn-end-stay-held ()
  (with-temp-buffer
    (let ((agent-shell-test--calls nil) (agent-shell-test--busy t) (b (current-buffer)))
      (setq arc-crew--ready t arc-crew--pending '("a" "b"))
      (arc-crew--turn-ended b)
      (should (null agent-shell-test--calls))
      (should (equal (length arc-crew--pending) 1)))))

(ert-deftest crew-deliver-idle-empty-submits ()
  (with-temp-buffer
    (let ((agent-shell-test--calls nil) (agent-shell-test--busy nil))
      (cl-letf (((symbol-function 'arc-crew--input-empty-p) (lambda (_b) t)))
        (arc-crew--deliver (current-buffer) "hello"))
      (should (equal (car agent-shell-test--calls)
                     (list 'insert "hello" t t (current-buffer)))))))

(ert-deftest crew-deliver-never-submits-a-draft ()
  (with-temp-buffer
    (let ((agent-shell-test--calls nil) (agent-shell-test--busy nil) (buffer (current-buffer)))
      (cl-letf (((symbol-function 'arc-crew--input-empty-p) (lambda (_b) nil)))
        (arc-crew--deliver buffer "hello"))
      (should (null agent-shell-test--calls))
      (should (equal arc-crew--pending '("hello")))
      ;; Once the human submits and the turn runs, it is still held, for
      ;; the turn's end, never typed into the input.
      (setq agent-shell-test--busy t)
      (arc-crew--flush buffer)
      (should (null agent-shell-test--calls))
      (should (equal arc-crew--pending '("hello"))))))

(ert-deftest crew-input-empty-without-process-is-not-empty ()
  (with-temp-buffer
    (should-not (arc-crew--input-empty-p (current-buffer)))))

(ert-deftest crew-notify-unknown-member-is-quiet ()
  (let ((agent-shell-test--calls nil))
    (arc-crew--notify "nobody@my-app" "/x/my-app/" "hello")
    (should (null agent-shell-test--calls))))

(ert-deftest crew-rpc-wired-to-members-and-notify ()
  (should (eq arc-crew-rpc-members-function #'arc-crew-members))
  (should (eq arc-crew-rpc-notify-function #'arc-crew--notify)))

(ert-deftest crew-options-parse ()
  (should (equal (arc-crew--options "Pick: (1) numbers only - raise; (2) accept strings; (3) leave it.")
                 '("1 — numbers only - raise" "2 — accept strings" "3 — leave it")))
  (should (equal (arc-crew--options "(1) yes (2) no") '("1 — yes" "2 — no")))
  (should (null (arc-crew--options "Should it?"))))

(ert-deftest crew-options-only-the-last-list-counts ()
  "The lead's slate of 2026-10-01: a preamble's \"(1)\" was taken as option 1."
  (should (equal (arc-crew--options
                  "Decision (1) is recorded, so: (1) copy the drafts; (2) add an allow rule")
                 '("1 — copy the drafts" "2 — add an allow rule")))
  (should (equal (arc-crew--options "Steps (1), (3) done. (1) ship; (2) hold")
                 '("1 — ship" "2 — hold"))))

(ert-deftest crew-decide-prompt-is-readable ()
  "A ten-line question was one wrapped line, its options shown twice."
  (let* ((question (concat (mapconcat (lambda (_) "The owner found a thing worth asking about.")
                                      (number-sequence 1 8) " ")
                           " Pick: (1) merge it; (2) send it back"))
         (prompt (arc-crew--decide-prompt
                  "/x/my-app/" '(:title "Fix it" :id "crew-7")
                  question (arc-crew--options question))))
    (should (string-prefix-p "[my-app] Fix it (crew-7)\n\n" prompt))
    (should (string-match-p "Pick:\n\\'" prompt))
    (should-not (string-match-p "(1)" prompt))
    (should (> (length (split-string prompt "\n")) 4))
    (dolist (line (split-string prompt "\n"))
      (should (< (length line) (frame-width)))))
  ;; No list, nothing cut.
  (should (string-match-p "Ship (1) now\\?\n\\'"
                          (arc-crew--decide-prompt "/x/a/" '(:title "T" :id "i")
                                                           "Ship (1) now?" nil))))

(ert-deftest crew-new-creates-and-nudges ()
  (crew-main-test--with root
    (let ((told nil))
      (cl-letf (((symbol-function 'arc-crew--notify)
                 (lambda (m _r tx) (push (list m tx) told))))
        (let* ((id (arc-crew-new root "owner@my-app" "Do it" "brief" "notes/e.md"))
               (item (arc-crew-queue-get root id)))
          (should (equal (plist-get item :from) "human"))
          (should (equal (plist-get item :evidence) "notes/e.md"))
          (should (equal (car (car told)) "owner@my-app")))))))

(ert-deftest crew-decide-records-and-nudges ()
  (crew-main-test--with root
    (let* ((id (arc-crew-queue-create root "human" :title "T" :owner "owner@my-app"))
           (told nil))
      (arc-crew-queue-claim root "owner@my-app" id)
      (arc-crew-queue-park root "owner@my-app" id "Pick (1) a; (2) b")
      (cl-letf (((symbol-function 'arc-crew--notify) (lambda (m _r tx) (push (list m tx) told)))
                ((symbol-function 'completing-read)
                 (lambda (_p coll &rest _) (if (member "1 — a" coll) "1 — a" (car coll)))))
        (arc-crew-decide))
      (let ((item (arc-crew-queue-get root id)))
        (should (equal (plist-get item :state) "ACTIVE"))
        (should (equal (plist-get item :decision) "1 — a")))
      (should (equal (car (car told)) "owner@my-app"))
      (should (string-match-p "1 — a" (nth 1 (car told))))
      ;; The question it answers rides along, so no crew_show is needed.
      (should (string-match-p "Pick (1) a; (2) b" (nth 1 (car told))))
      (should-not (string-match-p "crew_show" (nth 1 (car told)))))))

(ert-deftest crew-decide-offers-a-typed-decision-beside-the-options ()
  "Approving an option the owner cannot carry out needs words of your own."
  (crew-main-test--with root
    (let* ((id (arc-crew-queue-create root "human" :title "T" :owner "owner@my-app"))
           (offered nil))
      (arc-crew-queue-claim root "owner@my-app" id)
      (arc-crew-queue-park root "owner@my-app" id "Pick (1) merge; (2) send back")
      (cl-letf (((symbol-function 'arc-crew--notify) #'ignore)
                ((symbol-function 'completing-read)
                 (lambda (_p coll &rest _) (setq offered coll) arc-crew--type-own))
                ((symbol-function 'read-string)
                 (lambda (&rest _) "  1, and you may push it yourself  ")))
        (arc-crew-decide))
      (should (equal (car (last offered)) arc-crew--type-own))
      (should (equal (plist-get (arc-crew-queue-get root id) :decision)
                     "1, and you may push it yourself")))))

(ert-deftest crew-decide-owner-not-running ()
  (crew-main-test--with root
    (let ((id (arc-crew-queue-create root "human" :title "T" :owner "owner@my-app")))
      (arc-crew-queue-claim root "owner@my-app" id)
      (arc-crew-queue-park root "owner@my-app" id "OK?")
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "yes")))
        (arc-crew-decide))
      (should (equal (plist-get (arc-crew-queue-get root id) :decision) "yes"))
      (should (string-match-p (regexp-quote id)
                              (arc-crew--intro "owner" "owner@my-app" root))))))

(ert-deftest crew-decide-nothing-waiting ()
  (crew-main-test--with root
    (ignore root)
    (should-error (arc-crew-decide) :type 'user-error)))

(ert-deftest crew-mode-line-counts-parked ()
  (crew-main-test--with root
    (let ((global-mode-string nil))
      (arc-crew-mode-line-mode 1)
      (unwind-protect
          (let ((id (arc-crew-queue-create root "human" :title "T" :owner "owner@my-app")))
            (should (= arc-crew--parked-count 0))
            (arc-crew-queue-claim root "owner@my-app" id)
            (arc-crew-queue-park root "owner@my-app" id "Q?")
            (should (= arc-crew--parked-count 1))
            (should (member arc-crew--mode-line global-mode-string)))
        (arc-crew-mode-line-mode -1))
      (should-not (member arc-crew--mode-line global-mode-string)))))

;;; Final-review findings.

(ert-deftest crew-start-asks-for-a-new-session ()
  "Finding 3: every role gets a NEW session, never a picker or a resume."
  (crew-main-test--with root
    (let ((agent-shell-session-strategy 'prompt))
      (arc-crew-start root '("owner" "check")))
    (should (equal (mapcar #'cadr (seq-filter (lambda (c) (eq (car c) 'strategy)) agent-shell-test--calls))
                   '(new new)))))

(ert-deftest crew-nudge-before-ready-waits-for-intro ()
  "Finding 4: nudges sent during bootstrap arrive after the intro, none lost."
  (crew-main-test--with root
    (arc-crew-start root '("owner"))
    (let ((owner (arc-crew--member-buffer "owner@my-app" root)))
      (arc-crew--notify "owner@my-app" root "first nudge")
      (arc-crew--notify "owner@my-app" root "second nudge")
      (should-not (seq-find (lambda (c) (eq (car c) 'insert)) agent-shell-test--calls))
      (cl-letf (((symbol-function 'arc-crew--input-empty-p) (lambda (_b) t)))
        (agent-shell-test--emit owner 'init-finished))
      (let ((texts (mapcar (lambda (c) (nth 1 c))
                           (reverse (seq-filter (lambda (c) (eq (car c) 'insert)) agent-shell-test--calls)))))
        (should (= (length texts) 2))
        (should (string-match-p "You are owner@my-app" (nth 0 texts)))
        ;; Both, in order, as one prompt.
        (should (string-match-p "\\`2 crew messages.*first nudge.*second nudge"
                                (replace-regexp-in-string "\n" " " (nth 1 texts))))))))

(ert-deftest crew-intro-lists-items-created-during-bootstrap ()
  "Finding 4: the intro's owned list is taken when the session is ready."
  (crew-main-test--with root
    (arc-crew-start root '("owner"))
    (let ((owner (arc-crew--member-buffer "owner@my-app" root))
          (id (arc-crew-queue-create root "human" :title "Late" :owner "owner@my-app")))
      (cl-letf (((symbol-function 'arc-crew--input-empty-p) (lambda (_b) t)))
        (agent-shell-test--emit owner 'init-finished))
      (should (seq-find (lambda (c) (and (eq (car c) 'insert) (string-match-p (regexp-quote id) (nth 1 c))))
                        agent-shell-test--calls)))))

(ert-deftest crew-restarted-session-is-re-adopted ()
  "Finding 5: a restart (same crew identity, no live holder) is tracked again."
  (crew-main-test--with root
    (let ((buf (generate-new-buffer "restarted")))
      (with-current-buffer buf
        (setq-local agent-shell--state
                    (list (cons :agent-config
                                (arc-crew--session-config "owner" root "/tmp/s"))))
        (arc-crew--maybe-adopt))
      (should (eq (arc-crew--member-buffer "owner@my-app" root) buf)))))

(ert-deftest crew-forked-session-is-not-a-second-owner ()
  "Finding 5: a fork while the member is live is not adopted as a twin."
  (crew-main-test--with root
    (arc-crew-start root '("owner"))
    (let ((live (arc-crew--member-buffer "owner@my-app" root))
          (fork (generate-new-buffer "forked")))
      (with-current-buffer fork
        (setq-local agent-shell--state
                    (list (cons :agent-config
                                (arc-crew--session-config "owner" root "/tmp/s"))))
        (arc-crew--maybe-adopt))
      (should (eq (arc-crew--member-buffer "owner@my-app" root) live))
      (should-not (buffer-local-value 'arc-crew--member fork))
      (kill-buffer fork))))

(ert-deftest crew-same-member-name-two-projects ()
  "Finding 6: owner@app in two folders named app are different sessions."
  (crew-main-test--with root
    (ignore root)
    (let ((a (let ((d (expand-file-name "app/" (make-temp-file "crew-a" t)))) (make-directory d t) d))
          (b (let ((d (expand-file-name "app/" (make-temp-file "crew-b" t)))) (make-directory d t) d)))
      (arc-crew-start a '("owner"))
      (arc-crew-start b '("owner"))
      (should (= (length (seq-filter (lambda (c) (eq (car c) 'start)) agent-shell-test--calls)) 2))
      (should-not (eq (arc-crew--member-buffer "owner@app" a)
                      (arc-crew--member-buffer "owner@app" b))))))

;;; Live-run findings (2026-09-30).

(ert-deftest crew-start-from-an-agent-shell-buffer-still-new ()
  "A: a buffer-local strategy in the calling buffer must not leak in."
  (crew-main-test--with root
    (with-temp-buffer
      (setq-local agent-shell-session-strategy 'prompt)
      (arc-crew-start root '("owner")))
    (should (equal (mapcar #'cadr (seq-filter (lambda (c) (eq (car c) 'strategy)) agent-shell-test--calls))
                   '(new)))))

(ert-deftest crew-brief-waits-for-init-finished ()
  "B: prompt-ready comes before the session mode is set; the brief must wait."
  (crew-main-test--with root
    (arc-crew-start root '("owner"))
    (let ((owner (arc-crew--member-buffer "owner@my-app" root)))
      (cl-letf (((symbol-function 'arc-crew--input-empty-p) (lambda (_b) t)))
        (agent-shell-test--emit owner 'prompt-ready)
        (should-not (seq-find (lambda (c) (eq (car c) 'insert)) agent-shell-test--calls))
        (agent-shell-test--emit owner 'init-finished))
      (should (seq-find (lambda (c) (eq (car c) 'insert)) agent-shell-test--calls)))))

(ert-deftest crew-owner-candidates-running-first ()
  "C: members with a running session are offered first."
  (crew-main-test--with root
    (arc-crew-start root '("check"))
    (should (equal (car (arc-crew--owner-candidates root)) "check@my-app"))
    (should (member "lead@my-app" (arc-crew--owner-candidates root)))
    (should-not (member "human" (arc-crew--owner-candidates root)))))

;;; Profiles.

(defun crew-profile-test--dir (parent name)
  "Make and return directory NAME under PARENT, without a trailing slash."
  (let ((dir (expand-file-name name parent))) (make-directory dir t) dir))

(defmacro crew-profile-test--with (vars &rest body)
  "Bind VARS (ROOT LANE GATE-BRIEF) around a profile named \"app\" and run BODY."
  (declare (indent 1))
  (let ((root (nth 0 vars)) (lane (nth 1 vars)) (brief (nth 2 vars)))
    `(crew-main-test--with ,root
       (let* ((parent (file-name-directory (directory-file-name ,root)))
              (,lane (crew-profile-test--dir parent "my-app-lane-1"))
              (,brief (let ((f (make-temp-file "gate-brief" nil ".md")))
                        (with-temp-file f (insert "You gate. Bundle and run the full check once."))
                        f))
              (arc-crew-profiles
               `(("app" :root ,,root
                  :members ((:role "owner" :name "owner-1" :directory ,,lane)
                            (:role "check" :name "check-1" :directory ,,lane)
                            (:role "gate" :brief ,,brief))))))
         ,@body))))

(ert-deftest crew-profile-members ()
  (crew-profile-test--with (root lane brief)
    (ignore lane brief)
    (should (equal (arc-crew-members root)
                   '("human" "owner-1@my-app" "check-1@my-app" "gate@my-app")))
    (let ((other (crew-profile-test--dir (make-temp-file "crew-o" t) "other")))
      (should (member "lead@other" (arc-crew-members other))))))

(ert-deftest crew-start-profile-each-member-in-its-directory ()
  (crew-profile-test--with (root lane brief)
    (ignore brief)
    (arc-crew-start-profile "app")
    (let ((starts (reverse (seq-filter (lambda (c) (eq (car c) 'start)) agent-shell-test--calls))))
      (should (= (length starts) 3))
      (should (equal (mapcar (lambda (c) (nth 2 c)) starts)
                     (list (file-name-as-directory lane) (file-name-as-directory lane) root)))
      (dolist (c starts)
        (let* ((config (nth 1 c))
               (crew (seq-find (lambda (s) (equal (alist-get 'name s) "arc-crew"))
                               (alist-get :mcp-servers config)))
               (env (alist-get 'env crew)))
          (should (seq-find (lambda (e) (and (equal (alist-get 'name e) "CREW_PROJECT")
                                             (equal (alist-get 'value e) root)))
                            env)))))
    (should (buffer-live-p (arc-crew--member-buffer "owner-1@my-app" root)))
    (should (buffer-live-p (arc-crew--member-buffer "gate@my-app" root)))
    (should (equal (buffer-name (arc-crew--member-buffer "check-1@my-app" root))
                   "check-1@my-app"))))

(ert-deftest crew-start-profile-brief-override ()
  (crew-profile-test--with (root lane brief)
    (ignore lane brief)
    (arc-crew-start-profile "app")
    (let ((gate (arc-crew--member-buffer "gate@my-app" root)))
      (cl-letf (((symbol-function 'arc-crew--input-empty-p) (lambda (_b) t)))
        (agent-shell-test--emit gate 'init-finished))
      (let ((insert (seq-find (lambda (c) (and (eq (car c) 'insert) (eq (nth 4 c) gate)))
                              agent-shell-test--calls)))
        (should (string-match-p "You are gate@my-app, the gate" (nth 1 insert)))
        (should (string-match-p "Bundle and run the full check once" (nth 1 insert)))))))

(ert-deftest crew-start-profile-skips-running ()
  (crew-profile-test--with (root lane brief)
    (ignore root lane brief)
    (arc-crew-start-profile "app")
    (arc-crew-start-profile "app")
    (should (= (length (seq-filter (lambda (c) (eq (car c) 'start)) agent-shell-test--calls)) 3))))

(ert-deftest crew-start-profile-refuses-before-starting ()
  (crew-profile-test--with (root lane brief)
    (ignore lane brief)
    (let ((arc-crew-profiles
           `(("bad-dir" :root ,root :members ((:role "owner" :directory "/nonexistent/lane")
                                              (:role "check")))
             ("bad-role" :root ,root :members ((:role "owner")
                                               (:role "nobrief"))))))
      (should-error (arc-crew-start-profile "bad-dir") :type 'user-error)
      (should-error (arc-crew-start-profile "bad-role") :type 'user-error)
      (should-error (arc-crew-start-profile "missing") :type 'user-error)
      (should (null (seq-filter (lambda (c) (eq (car c) 'start)) agent-shell-test--calls))))))

(ert-deftest crew-profile-members-union-of-profiles-sharing-a-root ()
  (crew-main-test--with root
    (let ((arc-crew-profiles
           `(("small" :root ,root :members ((:role "lead") (:role "owner" :name "owner-1")))
             ("full" :root ,root :members ((:role "lead") (:role "owner" :name "owner-1")
                                           (:role "owner" :name "owner-2"))))))
      (should (equal (arc-crew-members root)
                     '("human" "lead@my-app" "owner-1@my-app" "owner-2@my-app"))))))

(ert-deftest crew-start-briefless-role-still-introduced ()
  (crew-main-test--with root
    (let ((arc-crew-roles
           '(("review" :config-maker agent-shell-anthropic-make-claude-code-config))))
      (let ((buffer (car (arc-crew-start root '("review")))))
        (cl-letf (((symbol-function 'arc-crew--input-empty-p) (lambda (_b) t)))
          (agent-shell-test--emit buffer 'init-finished))
        (should (seq-find (lambda (c) (and (eq (car c) 'insert) (eq (nth 4 c) buffer)
                                           (string-match-p "You are review@my-app" (nth 1 c))))
                          agent-shell-test--calls))))))

(ert-deftest crew-start-profile-refuses-bad-briefs-and-names ()
  (crew-main-test--with root
    (let ((arc-crew-roles
           (cons '("review" :config-maker agent-shell-anthropic-make-claude-code-config)
                 arc-crew-roles))
          (arc-crew-profiles
           `(("briefless" :root ,root :members ((:role "review")))
             ("typo-home" :root ,root :members ((:role "gate" :brief "~/no-such-crew-brief-4c1e.md")))
             ("typo-abs" :root ,root :members ((:role "gate" :brief "/no/such/crew-brief.md")))
             ("twins" :root ,root :members ((:role "owner") (:role "owner"))))))
      (dolist (name '("briefless" "typo-home" "typo-abs" "twins"))
        (should-error (arc-crew-start-profile name) :type 'user-error))
      (should (null (seq-filter (lambda (c) (eq (car c) 'start)) agent-shell-test--calls))))))

(ert-deftest crew-read-root-uses-the-running-crew-without-asking ()
  (crew-main-test--with root
    (arc-crew-start root '("owner"))
    (cl-letf (((symbol-function 'read-directory-name) (lambda (&rest _) (error "Asked")))
              ((symbol-function 'completing-read) (lambda (&rest _) (error "Asked"))))
      (with-temp-buffer (should (equal (arc-crew--read-root "Crew: ") root))))))

(ert-deftest crew-read-root-inside-a-member-uses-its-crew ()
  (crew-main-test--with root
    (let* ((other (let ((d (expand-file-name "other/" (make-temp-file "crew-o" t)))) (make-directory d t) d))
           (mine (car (arc-crew-start root '("owner")))))
      (arc-crew-start other '("owner"))
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) (error "Asked"))))
        (with-current-buffer mine (should (equal (arc-crew--read-root "Crew: ") root))))
      (cl-letf (((symbol-function 'completing-read) (lambda (_p coll &rest _) (car (last coll)))))
        (with-temp-buffer (should (member (arc-crew--read-root "Crew: ") (list root other))))))))

(ert-deftest crew-read-root-no-crew-asks-for-a-directory ()
  (crew-main-test--with root
    (cl-letf (((symbol-function 'read-directory-name) (lambda (&rest _) root)))
      (with-temp-buffer (should (equal (arc-crew--read-root "Crew: ") root))))))

(provide 'arc-crew-test)
;;; Stopping a crew

(ert-deftest crew-stop-stops-every-member-of-an-idle-crew ()
  (crew-profile-test--with (root lane brief)
    (ignore lane brief)
    (arc-crew-start-profile "app")
    (should (= (arc-crew-stop root) 3))
    (should-not (arc-crew--member-buffers root))))

(ert-deftest crew-stop-refuses-while-a-member-works-and-names-it ()
  (crew-profile-test--with (root lane brief)
    (ignore lane brief)
    (arc-crew-start-profile "app")
    (let ((agent-shell-test--busy t))
      (let ((err (should-error (arc-crew-stop root) :type 'user-error)))
        (should (string-match-p "gate@my-app is working" (cadr err))))
      (should (= (length (arc-crew--member-buffers root)) 3))
      (should (= (arc-crew-stop root t) 3)))))

(ert-deftest crew-stop-refuses-while-an-item-is-active ()
  "Stopping a member mid-item loses the session that was doing it."
  (crew-profile-test--with (root lane brief)
    (ignore lane brief)
    (arc-crew-start-profile "app")
    (let ((id (arc-crew-queue-create root "human" :title "T" :owner "owner-1@my-app")))
      (arc-crew-queue-claim root "owner-1@my-app" id)
      (let ((err (should-error (arc-crew-stop root) :type 'user-error)))
        (should (string-match-p (format "%s is ACTIVE for owner-1@my-app" id) (cadr err)))))))

(ert-deftest crew-restart-profile-stops-then-starts ()
  (crew-profile-test--with (root lane brief)
    (ignore lane brief)
    (arc-crew-start-profile "app")
    (let ((before (arc-crew--member-buffers root)))
      (arc-crew-restart-profile "app")
      (let ((after (arc-crew--member-buffers root)))
        (should (= (length after) 3))
        (should-not (seq-intersection before after))))))

;;; Creating an item from Emacs

(ert-deftest crew-new-uses-the-running-crew-without-asking-for-a-directory ()
  (crew-profile-test--with (root lane brief)
    (ignore lane brief)
    (arc-crew-start-profile "app")
    (let ((default-directory lane) (asked nil))
      (cl-letf (((symbol-function 'read-directory-name) (lambda (&rest _) (setq asked t) lane))
                ((symbol-function 'completing-read) (lambda (_p coll &rest _) (car coll)))
                ((symbol-function 'read-string) (lambda (p &rest _) (if (string-prefix-p "Title" p) "T" ""))))
        (call-interactively #'arc-crew-new))
      (should-not asked)
      (should (equal (plist-get (car (arc-crew-queue-list root)) :title) "T")))))

;;; A member stopped by a usage limit

(defconst arc-crew-test--limit-tail
  "\n╭─\n\n  ⚠ Error (-32603) ⚠\n\n  Internal error: You've hit your session limit · resets 5:50pm (America/New_York)\n\n   Details \n\n╰─\n\nClaude> "
  "The gate's buffer as it stood on 2026-10-01 after the limit.")

(ert-deftest arc-crew-limit-reset-reads-the-error ()
  (let* ((now (encode-time (list 0 30 18 1 10 2026 nil -1 nil)))
         (reset (arc-crew--limit-reset arc-crew-test--limit-tail now)))
    (should reset)
    (should (equal (format-time-string "%H:%M" reset) "17:50"))
    (should (time-less-p reset now))))

(ert-deftest arc-crew-limit-reset-reads-a-plain-tail ()
  (let ((now (encode-time (list 0 0 9 1 10 2026 nil -1 nil))))
    (should (equal (format-time-string
                    "%H:%M" (arc-crew--limit-reset
                             "Not done.\n\nYou've hit your session limit · resets 1pm\n\nClaude> " now))
                   "13:00"))))

(ert-deftest arc-crew-limit-reset-ignores-a-session-that-ran-since ()
  (should-not (arc-crew--limit-reset
               (concat arc-crew-test--limit-tail
                       "resume\n\nChecked the queue; three items are open and I am on the first.\n\nClaude> "))))

(ert-deftest arc-crew-limit-reset-ignores-ordinary-output ()
  (should-not (arc-crew--limit-reset "All done; the gate passed.\n\nClaude> ")))

;;; A fresh context per item (2026-10-07)

(defmacro crew-fresh-test--with (root &rest body)
  "A crew at ROOT whose input always reads empty, for BODY."
  (declare (indent 1))
  `(crew-main-test--with ,root
     (cl-letf (((symbol-function 'arc-crew--input-empty-p) (lambda (_b) t)))
       ,@body)))

(defun crew-fresh-test--starts ()
  "How many sessions the stub has started."
  (length (seq-filter (lambda (c) (eq (car c) 'start)) agent-shell-test--calls)))

(ert-deftest crew-start-member-leaves-windows-alone ()
  "agent-shell shows a new session in the selected window; a member starts unseen."
  (crew-fresh-test--with root
    (let ((start (symbol-function 'agent-shell-start))
          (before (window-buffer)))
      (cl-letf (((symbol-function 'agent-shell-start)
                 (lambda (&rest args) (let ((b (apply start args))) (switch-to-buffer b) b))))
        (should (arc-crew--start-member root "owner" :socket "/s")))
      (should (eq (window-buffer) before)))))

(ert-deftest crew-fresh-member-gets-a-new-session-after-closing-an-item ()
  (crew-fresh-test--with root
    (let ((old (arc-crew--start-member root "owner" :socket "/s" :fresh t)))
      (with-current-buffer old (setq arc-crew--pending '("held nudge")))
      (arc-crew--fresh-due "owner@my-app" root)
      (let ((new (arc-crew--maybe-refresh old)))
        (should-not (buffer-live-p old))
        (should (buffer-live-p new))
        (should (eq new (arc-crew--member-buffer "owner@my-app" root)))
        (should (= (crew-fresh-test--starts) 2))
        ;; Still fresh, not due, and the held nudge moved across.
        (should (plist-get (buffer-local-value 'arc-crew--spec new) :fresh))
        (should-not (buffer-local-value 'arc-crew--refresh new))
        (should (equal (buffer-local-value 'arc-crew--pending new) '("held nudge")))))))

(ert-deftest crew-fresh-waits-while-busy-and-stays-due ()
  (crew-fresh-test--with root
    (let ((old (arc-crew--start-member root "owner" :socket "/s" :fresh t)))
      (arc-crew--fresh-due "owner@my-app" root)
      (let ((agent-shell-test--busy t))
        (should-not (arc-crew--maybe-refresh old)))
      (should (buffer-live-p old))
      (should (buffer-local-value 'arc-crew--refresh old))
      (should (arc-crew--maybe-refresh old)))))

(ert-deftest crew-fresh-never-at-a-permission-prompt-or-with-a-draft ()
  (crew-main-test--with root
    (let ((old (arc-crew--start-member root "owner" :socket "/s" :fresh t)))
      (arc-crew--fresh-due "owner@my-app" root)
      ;; The stub buffer has no process, so its input never reads empty: a draft.
      (should (equal (arc-crew--refresh-blocker old) "a draft in its input"))
      (cl-letf (((symbol-function 'arc-crew--input-empty-p) (lambda (_b) t)))
        (with-current-buffer old (setq agent-shell-test--status 'blocked))
        (should (equal (arc-crew--refresh-blocker old) "at a permission prompt"))
        (should-not (arc-crew--maybe-refresh old))
        (should (buffer-live-p old))))))

(ert-deftest crew-a-due-refresh-carries-held-nudges-into-the-new-session ()
  "New work then starts in a fresh context, not at the end of the old one."
  (crew-fresh-test--with root
    (let ((old (arc-crew--start-member root "owner" :socket "/s" :fresh t)))
      (with-current-buffer old (setq arc-crew--ready t arc-crew--pending '("item b")))
      (arc-crew--fresh-due "owner@my-app" root)
      (arc-crew--turn-ended old)
      (should-not (buffer-live-p old))
      (should (equal (buffer-local-value 'arc-crew--pending
                                         (arc-crew--member-buffer "owner@my-app" root))
                     '("item b")))
      (should-not (seq-find (lambda (c) (eq (car c) 'insert)) agent-shell-test--calls)))))

(ert-deftest crew-a-member-without-fresh-is-never-restarted ()
  (crew-fresh-test--with root
    (let ((old (arc-crew--start-member root "owner" :socket "/s")))
      (arc-crew--fresh-due "owner@my-app" root)
      (should-not (buffer-local-value 'arc-crew--refresh old))
      (should-not (arc-crew--maybe-refresh old))
      (should (= (crew-fresh-test--starts) 1)))))

(ert-deftest crew-intro-carries-each-items-checkpoint ()
  (crew-main-test--with root
    (let ((id (arc-crew-queue-create root "human" :title "T" :owner "owner@my-app")))
      (arc-crew-queue-checkpoint root "owner@my-app" id "phase 2 | next: tests")
      (should (string-match-p (regexp-quote (format "%s (checkpoint: phase 2 | next: tests)" id))
                              (arc-crew--intro "owner" "owner@my-app" root))))))

(ert-deftest crew-profile-fresh-per-item-member-overrides-profile ()
  (crew-fresh-test--with root
    (let ((arc-crew-profiles
           `(("app" :root ,root :fresh-per-item t
              :members ((:role "owner" :name "owner-1")
                        (:role "check" :name "check-1" :fresh-per-item nil))))))
      (arc-crew-start-profile "app")
      (should (plist-get (buffer-local-value
                          'arc-crew--spec (arc-crew--member-buffer "owner-1@my-app" root))
                         :fresh))
      (should-not (plist-get (buffer-local-value
                              'arc-crew--spec (arc-crew--member-buffer "check-1@my-app" root))
                             :fresh)))))

;;; Steering and usage per item (2026-10-07)

(defmacro crew-steer-test--with (buffer &rest body)
  "A ready member BUFFER with clean stub state, for BODY."
  (declare (indent 1))
  `(with-temp-buffer
     (let ((,buffer (current-buffer))
           (agent-shell-test--calls nil) (agent-shell-test--busy t)
           (agent-shell-test--steering t) (agent-shell-test--steer-fails nil))
       (setq arc-crew--ready t)
       ,@body)))

(ert-deftest crew-urgent-text-is-steered-into-a-running-turn ()
  (crew-steer-test--with b
    (arc-crew--deliver b "stop" t)
    (should (equal (car agent-shell-test--calls) (list 'steer "stop" b)))))

(ert-deftest crew-ordinary-text-still-waits-for-the-turn ()
  (crew-steer-test--with b
    (arc-crew--deliver b "new item")
    (should (null agent-shell-test--calls))
    (should (equal arc-crew--pending '("new item")))))

(ert-deftest crew-urgent-falls-back-to-holding-when-it-cannot-steer ()
  (crew-steer-test--with b
    (let ((agent-shell-test--steering nil))
      (arc-crew--deliver b "stop" t))
    (setq agent-shell-test--status 'blocked)
    (arc-crew--deliver b "stop" t)
    (setq agent-shell-test--status nil agent-shell-test--steer-fails t)
    (arc-crew--deliver b "stop" t)
    (should-not (seq-find (lambda (c) (eq (car c) 'steer)) agent-shell-test--calls))
    (should (equal arc-crew--pending '("stop" "stop" "stop")))))

(ert-deftest crew-closing-an-item-records-what-the-session-spent-since-last-time ()
  (crew-fresh-test--with root
    (let ((member (arc-crew--start-member root "owner" :socket "/s"))
          (a (arc-crew-queue-create root "human" :title "A" :owner "owner@my-app"))
          (b (arc-crew-queue-create root "human" :title "B" :owner "owner@my-app")))
      (with-current-buffer member
        (setq agent-shell--state (list (cons :usage (list (cons :cost-amount 1.5)
                                                          (cons :context-used 46000))))))
      (arc-crew--item-closed "owner@my-app" root a)
      (with-current-buffer member
        (setf (alist-get :cost-amount (alist-get :usage agent-shell--state)) 2.25))
      (arc-crew--item-closed "owner@my-app" root b)
      (should (= (plist-get (arc-crew-queue-get root a) :cost) 1.5))
      (should (= (plist-get (arc-crew-queue-get root b) :cost) 0.75)))))

(ert-deftest crew-closing-an-item-records-the-brief-and-model-that-did-it ()
  (crew-fresh-test--with root
    (let ((member (arc-crew--start-member root "owner" :socket "/s"))
          (a (arc-crew-queue-create root "human" :title "A" :owner "owner@my-app"))
          (b (arc-crew-queue-create root "human" :title "B" :owner "owner@my-app")))
      (with-current-buffer member
        (setq agent-shell--state (list (cons :session (list (cons :model-id "opus"))))))
      (arc-crew--item-closed "owner@my-app" root a)
      (let ((item (arc-crew-queue-get root a)))
        (should (equal (plist-get item :model) "opus"))
        (should (string-match-p "\\`[0-9a-f]\\{8\\}\\'" (plist-get item :brief-version))))
      ;; Another brief text, another fingerprint.
      (with-current-buffer member
        (setq arc-crew--spec (plist-put (copy-sequence arc-crew--spec) :brief "Other text.")))
      (arc-crew--item-closed "owner@my-app" root b)
      (should-not (equal (plist-get (arc-crew-queue-get root a) :brief-version)
                         (plist-get (arc-crew-queue-get root b) :brief-version))))))

;;; Heard from, acted on, and permissions logged

(defun crew-heard-test--start (root)
  "Start owner@my-app in ROOT's crew, ready, and return its buffer."
  (let ((b (arc-crew--start-member root "owner" :socket "/s")))
    (agent-shell-test--emit b 'init-finished)
    b))

(defun crew-heard-test--create (root title)
  "Create TITLE for owner@my-app as the MCP program would; return its id."
  (alist-get 'id (arc-crew--rpc-dispatch
                  "human" root "create" `((title . ,title) (brief . "b") (owner . "owner@my-app")))))

(ert-deftest crew-a-member-whose-crew-tools-never-answer-is-stuck ()
  (crew-fresh-test--with root
    (let ((b (crew-heard-test--start root)))
      (should-not (arc-crew--member-stuck b))
      (arc-crew--turn-ended b)
      (should (string-match-p "crew tools never answered" (arc-crew--member-stuck b)))
      (arc-crew--heard "owner@my-app" root nil)
      (should-not (arc-crew--member-stuck b)))))

(ert-deftest crew-a-session-adopted-before-hearing-existed-counts-as-heard ()
  (with-temp-buffer
    (setq arc-crew--member "owner@my-app" arc-crew--ready t
          arc-crew--turns 3)
    (should-not (arc-crew--member-stuck (current-buffer)))))

(ert-deftest crew-a-member-that-leaves-new-work-untouched-is-stuck ()
  "Delivered is not acted on: only a crew_* call naming the item is."
  (crew-fresh-test--with root
    (let* ((b (crew-heard-test--start root))
           (id (crew-heard-test--create root "T")))
      (arc-crew--heard "owner@my-app" root nil)
      (agent-shell-test--emit b 'input-submitted)
      (arc-crew--turn-ended b)
      (should-not (arc-crew--member-stuck b))
      (arc-crew--turn-ended b)
      (should (string-match-p (format "has not touched item %s in 2 turns" (regexp-quote id))
                              (arc-crew--member-stuck b)))
      (arc-crew--heard "owner@my-app" root id)
      (should-not (arc-crew--member-stuck b)))))

(ert-deftest crew-a-held-nudge-is-not-counted-until-it-is-submitted ()
  (crew-fresh-test--with root
    (let ((b (crew-heard-test--start root)) id)
      (let ((agent-shell-test--busy t))
        (setq id (crew-heard-test--create root "T"))
        (arc-crew--turn-ended b)
        (arc-crew--turn-ended b))
      (should (equal (buffer-local-value 'arc-crew--expected b) (list (cons id nil))))
      (agent-shell-test--emit b 'input-submitted)
      (arc-crew--turn-ended b)
      (should (equal (buffer-local-value 'arc-crew--expected b) (list (cons id 1)))))))

(ert-deftest crew-untouched-work-is-not-stuck-while-another-item-is-active ()
  "An owner working A through several turns may leave B for later."
  (crew-fresh-test--with root
    (let* ((b (crew-heard-test--start root))
           (a (arc-crew-queue-create root "human" :title "A" :owner "owner@my-app")))
      (arc-crew-queue-claim root "owner@my-app" a)
      (crew-heard-test--create root "B")
      (arc-crew--heard "owner@my-app" root nil)
      (agent-shell-test--emit b 'input-submitted)
      (arc-crew--turn-ended b)
      (arc-crew--turn-ended b)
      (should-not (arc-crew--member-stuck b))
      (arc-crew-queue-done root "owner@my-app" a "done")
      (should (string-match-p "has not touched" (arc-crew--member-stuck b))))))

(ert-deftest crew-an-expected-item-that-closed-is-forgotten ()
  (crew-fresh-test--with root
    (let* ((b (crew-heard-test--start root))
           (id (crew-heard-test--create root "T")))
      (arc-crew--heard "owner@my-app" root nil)
      (agent-shell-test--emit b 'input-submitted)
      (arc-crew--turn-ended b)
      (arc-crew--turn-ended b)
      (arc-crew-queue-done root "human" id "not needed" t)
      (should-not (arc-crew--member-stuck b))
      (should (null (buffer-local-value 'arc-crew--expected b))))))

(ert-deftest crew-ack-turns-nil-never-checks ()
  (crew-fresh-test--with root
    (let* ((arc-crew-ack-turns nil)
           (b (crew-heard-test--start root)))
      (crew-heard-test--create root "T")
      (arc-crew--heard "owner@my-app" root nil)
      (agent-shell-test--emit b 'input-submitted)
      (dotimes (_ 5) (arc-crew--turn-ended b))
      (should-not (arc-crew--member-stuck b)))))

(ert-deftest crew-a-decision-is-expected-to-be-acted-on ()
  (crew-fresh-test--with root
    (let* ((b (crew-heard-test--start root))
           (id (arc-crew-queue-create root "human" :title "T" :owner "owner@my-app")))
      (arc-crew-queue-claim root "owner@my-app" id)
      (arc-crew-queue-park root "owner@my-app" id "Which? (1) a; (2) b")
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "(1) a")))
        (arc-crew-decide-item root id))
      (should (assoc id (buffer-local-value 'arc-crew--expected b))))))

(defun crew-heard-test--permission (b call-id option &optional cancelled)
  "Answer a permission for CALL-ID in B with OPTION."
  (agent-shell-test--emit b 'permission-response
                          `((:tool-call-id . ,call-id) (:option-id . ,option) (:cancelled . ,cancelled))))

(ert-deftest crew-an-answered-permission-is-logged-on-the-working-item ()
  (crew-fresh-test--with root
    (let* ((b (crew-heard-test--start root))
           (id (arc-crew-queue-create root "human" :title "T" :owner "owner@my-app")))
      (arc-crew-queue-claim root "owner@my-app" id)
      (with-current-buffer b
        (setq agent-shell--state
              (list (cons :tool-calls (list (cons "tc1" (list (cons :title "git push")))
                                            (cons "tc2" (list (cons :kind "execute"))))))))
      (crew-heard-test--permission b "tc1" "allow")
      (crew-heard-test--permission b "tc2" nil t)
      (let ((log (plist-get (arc-crew-queue-get root id) :log)))
        (should (seq-find (lambda (l) (string-match-p "permission for owner@my-app: git push -> allow" l)) log))
        (should (seq-find (lambda (l) (string-match-p "permission for owner@my-app: execute -> cancelled" l)) log))))))

(ert-deftest crew-a-permission-with-no-active-item-or-turned-off-is-not-logged ()
  (crew-fresh-test--with root
    (let* ((b (crew-heard-test--start root))
           (id (arc-crew-queue-create root "human" :title "T" :owner "owner@my-app"))
           (before (length (plist-get (arc-crew-queue-get root id) :log))))
      ;; Still PENDING: nothing is being worked on.
      (crew-heard-test--permission b "tc1" "allow")
      (arc-crew-queue-claim root "owner@my-app" id)
      (let ((arc-crew-log-permissions nil))
        (crew-heard-test--permission b "tc1" "allow"))
      (should-not (seq-find (lambda (l) (string-match-p "permission" l))
                            (plist-get (arc-crew-queue-get root id) :log)))
      (should (= (1+ before) (length (plist-get (arc-crew-queue-get root id) :log)))))))

;;; arc-crew-test.el ends here
