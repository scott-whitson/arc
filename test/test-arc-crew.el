;;; test-arc-crew.el --- Crew members as ARC sessions -*- lexical-binding: t; -*-
;;; Commentary:
;; Members run on `arc-test-backend', never a real agent.  A test drives a
;; member's status and entries through the public session functions, as
;; its ACP backend would.
;;; Code:
(require 'ert)
(defvar crew-test-root (expand-file-name ".." (file-name-directory
                                                (or load-file-name buffer-file-name))))
(add-to-list 'load-path crew-test-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'cl-lib)
(require 'arc-test-helpers)
(require 'arc-crew)

(defvar crew-test--backends nil
  "The test backends the running test's members were given, newest first.")

(defmacro crew-main-test--with (root &rest body)
  "Fresh queue dir, project ROOT, session store and crew table for BODY.
Every member gets an `arc-test-backend', kept in `crew-test--backends'."
  (declare (indent 1))
  `(arc-test-with-temp-db
     (let* ((arc-crew-directory (file-name-as-directory (make-temp-file "crew-m" t)))
            (,root (let ((d (expand-file-name "my-app/" (make-temp-file "crew-root" t))))
                     (make-directory d t) d))
            (arc-session-directory (make-temp-file "crew-sessions" t))
            (arc-crew--members (make-hash-table :test #'equal))
            (crew-test--backends nil))
       (cl-letf (((symbol-function 'arc-crew--server-socket) (lambda () "/tmp/test-socket"))
                 ((symbol-function 'arc-session-make-backend)
                  (lambda (_name) (car (push (make-arc-test-backend) crew-test--backends)))))
         (unwind-protect (progn ,@body)
           (dolist (b (buffer-list))
             (when (or (provided-mode-derived-p (buffer-local-value 'major-mode b) 'arc-chat-mode)
                       (and (buffer-file-name b)
                            (string-prefix-p arc-crew-directory (buffer-file-name b))))
               (kill-buffer b)))
           (delete-directory arc-session-directory t))))))

(defun crew-test--prompts (session)
  "The texts SESSION's backend was prompted with, oldest first."
  (mapcar #'cadr (arc-test-backend-methods (arc-session-backend session) 'prompt)))

(defun crew-test--all-prompts ()
  "Every text any member was prompted with, oldest backend first."
  (mapcan (lambda (b) (mapcar #'cadr (arc-test-backend-methods b 'prompt)))
          (reverse crew-test--backends)))

(defun crew-test--starts ()
  "How many member sessions were started."
  (cl-count-if (lambda (b) (arc-test-backend-methods b 'start)) crew-test--backends))

(defun crew-test--turn (session)
  "End a turn of SESSION as its backend would: `working', then `idle'.
The first one is the end of startup, which sends the intro."
  (arc-session-set-status session 'working)
  (arc-session-turn-ended session "end_turn"))

(defun crew-test--ready (session)
  "Bring SESSION through startup and its intro's turn, leaving it `idle'."
  (crew-test--turn session)
  (crew-test--turn session))

(defun crew-test--env (session name)
  "The value of NAME in SESSION's crew MCP entry."
  (cdr (assoc name (plist-get (car (last (arc-session-mcp-servers session))) :env))))

(ert-deftest crew-member-names ()
  (should (equal (arc-crew-member-name "owner" "/x/my-app/") "owner@my-app"))
  (should (equal (arc-crew-members "/x/my-app/")
                 '("human" "lead@my-app" "owner@my-app" "check@my-app"))))

(ert-deftest crew-session-config-attaches-mcp-with-identity ()
  (crew-main-test--with root
    (let* ((arc-session-mcp-servers '((:name "user-server" :command "x")))
           (s (arc-crew--start-member root "owner" :socket "/tmp/sock"))
           (servers (arc-session-mcp-servers s)))
      (should (equal (arc-session-title s) "owner@my-app"))
      (should (equal (plist-get (car servers) :name) "user-server"))
      (should (equal (crew-test--env s "CREW_AGENT") "owner@my-app"))
      (should (equal (crew-test--env s "CREW_PROJECT") root))
      (should (equal (crew-test--env s "CREW_EMACS_SOCKET") "/tmp/sock")))))

(ert-deftest crew-member-gets-crew-mcp-server ()
  (crew-main-test--with root
    (let* ((global '((:name "arc" :command "arc" :args ("mcp"))))
           (arc-session-mcp-servers global)
           (s (car (arc-crew-start root '("owner"))))
           (servers (arc-session-mcp-servers s))
           (crew (car (last servers))))
      (should (= (length servers) (1+ (length global))))
      (should (equal (butlast servers) global))
      (should (string-suffix-p "bin/arc" (plist-get crew :command)))
      (should (file-name-absolute-p (plist-get crew :command)))
      (should (equal (plist-get crew :args) '("crew-mcp")))
      (should (equal (crew-test--env s "CREW_AGENT") "owner@my-app"))
      (should (equal (crew-test--env s "CREW_PROJECT") root))
      (should (equal (crew-test--env s "CREW_EMACS_SOCKET") "/tmp/test-socket")))))

(ert-deftest crew-role-model-reaches-session ()
  (crew-main-test--with root
    (let ((arc-crew-roles '(("owner" :backend "claude" :model "m1")
                            ("check" :backend "claude"))))
      (let ((sessions (arc-crew-start root '("owner" "check"))))
        (should (equal (arc-session-model (nth 0 sessions)) "m1"))
        (should-not (arc-session-model (nth 1 sessions)))))))

(ert-deftest crew-start-names-buffers-and-sends-brief-when-ready ()
  (crew-main-test--with root
    (arc-crew-start root '("owner" "check"))
    (let ((owner (arc-crew-member-session "owner@my-app"))
          (check (arc-crew-member-session "check@my-app")))
      (should owner)
      (should check)
      (should (equal (arc-session-title owner) "owner@my-app"))
      (should (equal (arc-session-project check) root))
      (should (= (crew-test--starts) 2))
      ;; Nothing is sent before the session says it is ready.
      (should-not (crew-test--all-prompts))
      (arc-session-turn-ended owner "end_turn")
      (arc-session-set-status owner 'idle)
      (let ((prompts (crew-test--prompts owner)))
        (should (= (length prompts) 1))
        (should (string-match-p "You are owner@my-app" (car prompts)))
        (should (string-match-p "You build" (car prompts)))))))

(ert-deftest crew-intro-carries-the-protocol-once-after-the-brief ()
  (crew-main-test--with root
    (let ((intro (arc-crew--intro "owner" "owner@my-app" root)))
      (should (string-match-p "You build" intro))
      (should (= (with-temp-buffer (insert intro) (goto-char (point-min)) (how-many "^HAND-OFFS\\."))
                 1))
      (should (< (string-match "You build" intro) (string-match "HAND-OFFS" intro))))))

(ert-deftest crew-intro-without-protocol ()
  (crew-main-test--with root
    (let ((arc-crew-protocol nil))
      (should-not (string-match-p "HAND-OFFS" (arc-crew--intro "owner" "owner@my-app" root))))
    (let ((arc-crew-protocol "Our own rules."))
      (should (string-match-p "Our own rules\\.\\'" (arc-crew--intro "owner" "owner@my-app" root))))))

(ert-deftest crew-shipped-briefs-leave-the-protocol-to-the-package ()
  "Seven briefs carried their own copies, and the copies drifted."
  (dolist (role '("lead" "owner" "check"))
    (with-temp-buffer
      (insert-file-contents (expand-file-name (format "crew/briefs/%s.md" role) arc-crew--package-dir))
      (should-not (search-forward "one line of fields" nil t)))))

(ert-deftest crew-start-skips-running-member ()
  (crew-main-test--with root
    (arc-crew-start root '("owner"))
    (arc-crew-start root '("owner"))
    (should (= (crew-test--starts) 1))))

(ert-deftest crew-deliver-busy-holds-until-the-turn-ends ()
  (crew-main-test--with root
    (let ((s (arc-crew--start-member root "owner" :socket "/s")))
      (crew-test--ready s)
      (arc-session-set-status s 'working)
      (arc-crew--deliver s "hello")
      (should (= (length (crew-test--prompts s)) 1))
      (should (equal (arc-crew--get s :pending) '("hello"))))))

(ert-deftest crew-held-nudges-go-as-one-prompt-when-the-turn-ends ()
  "A bundle's nudges to the gate were a turn each, most of them finding nothing."
  (crew-main-test--with root
    (let ((s (arc-crew--start-member root "owner" :socket "/s")))
      (crew-test--ready s)
      (arc-session-set-status s 'working)
      (dolist (tx '("New crew item a." "New crew item b." "New crew item c."))
        (arc-crew--deliver s tx))
      (arc-session-turn-ended s "end_turn")
      (let ((prompts (cdr (crew-test--prompts s))))
        (should (= (length prompts) 1))
        (should (string-match-p "\\`3 crew messages" (car prompts)))
        (should (string-match-p "item a.*item b.*item c" (replace-regexp-in-string "\n" " " (car prompts)))))
      (should (null (arc-crew--get s :pending))))))

(ert-deftest crew-one-held-nudge-goes-as-it-is ()
  (should (equal (arc-crew--combine '("only")) "only")))

(ert-deftest crew-held-nudges-still-busy-at-turn-end-stay-held ()
  (crew-main-test--with root
    (let ((s (arc-crew--start-member root "owner" :socket "/s")))
      (crew-test--ready s)
      (arc-session-set-status s 'working)
      (arc-crew--put s :pending '("a" "b"))
      (arc-crew--turn-ended s)
      (should (= (length (crew-test--prompts s)) 1))
      (should (equal (length (arc-crew--get s :pending)) 1)))))

(ert-deftest crew-deliver-idle-empty-submits ()
  (crew-main-test--with root
    (let ((s (arc-crew--start-member root "owner" :socket "/s")))
      (crew-test--ready s)
      (arc-crew--deliver s "hello")
      (should (equal (car (last (crew-test--prompts s))) "hello")))))

(ert-deftest crew-deliver-never-submits-a-draft ()
  "A nudge goes to the agent beside the human's draft, which stays put."
  (crew-main-test--with root
    (let ((s (arc-crew--start-member root "owner" :socket "/s")))
      (crew-test--ready s)
      (with-current-buffer (arc-chat-open s)
        (goto-char (point-max))
        (insert "my draft"))
      (arc-crew--deliver s "hello")
      (should (equal (car (last (crew-test--prompts s))) "hello"))
      (should-not (member "my draft" (crew-test--prompts s)))
      (should (arc-chat-draft-p s)))))

(ert-deftest crew-notify-unknown-member-is-quiet ()
  (crew-main-test--with root
    (arc-crew--notify "nobody@my-app" root "hello")
    (should (null (crew-test--all-prompts)))))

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

(ert-deftest crew-nudge-before-ready-waits-for-intro ()
  "Finding 4: nudges sent during bootstrap arrive after the intro, none lost."
  (crew-main-test--with root
    (arc-crew-start root '("owner"))
    (let ((owner (arc-crew-member-session "owner@my-app" root)))
      (arc-crew--notify "owner@my-app" root "first nudge")
      (arc-crew--notify "owner@my-app" root "second nudge")
      (should-not (crew-test--all-prompts))
      (crew-test--ready owner)
      (let ((texts (crew-test--prompts owner)))
        (should (= (length texts) 2))
        (should (string-match-p "You are owner@my-app" (nth 0 texts)))
        ;; Both, in order, as one prompt.
        (should (string-match-p "\\`2 crew messages.*first nudge.*second nudge"
                                (replace-regexp-in-string "\n" " " (nth 1 texts))))))))

(ert-deftest crew-intro-lists-items-created-during-bootstrap ()
  "Finding 4: the intro's owned list is taken when the session is ready."
  (crew-main-test--with root
    (arc-crew-start root '("owner"))
    (let ((owner (arc-crew-member-session "owner@my-app" root))
          (id (arc-crew-queue-create root "human" :title "Late" :owner "owner@my-app")))
      (crew-test--turn owner)
      (should (string-match-p (regexp-quote id) (car (crew-test--prompts owner)))))))

(ert-deftest crew-same-member-name-two-projects ()
  "Finding 6: owner@app in two folders named app are different sessions."
  (crew-main-test--with root
    (ignore root)
    (let ((a (let ((d (expand-file-name "app/" (make-temp-file "crew-a" t)))) (make-directory d t) d))
          (b (let ((d (expand-file-name "app/" (make-temp-file "crew-b" t)))) (make-directory d t) d)))
      (arc-crew-start a '("owner"))
      (arc-crew-start b '("owner"))
      (should (= (crew-test--starts) 2))
      (should-not (eq (arc-crew-member-session "owner@app" a)
                      (arc-crew-member-session "owner@app" b))))))

;;; Live-run findings (2026-09-30).

(ert-deftest crew-brief-waits-for-init-finished ()
  "B: the brief waits for startup to end, whatever else the session reports."
  (crew-main-test--with root
    (arc-crew-start root '("owner"))
    (let ((owner (arc-crew-member-session "owner@my-app" root)))
      (arc-session-info-changed owner)
      (should-not (crew-test--prompts owner))
      (crew-test--turn owner)
      (should (crew-test--prompts owner)))))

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
    (let ((sessions (arc-crew-start-profile "app")))
      (should (= (crew-test--starts) 3))
      (should (equal (mapcar #'arc-session-project sessions)
                     (list (file-name-as-directory lane) (file-name-as-directory lane) root)))
      (dolist (s sessions)
        (should (equal (crew-test--env s "CREW_PROJECT") root))))
    (should (arc-crew-member-session "owner-1@my-app" root))
    (should (arc-crew-member-session "gate@my-app" root))
    (should (equal (arc-session-title (arc-crew-member-session "check-1@my-app" root))
                   "check-1@my-app"))))

(ert-deftest crew-start-profile-brief-override ()
  (crew-profile-test--with (root lane brief)
    (ignore lane brief)
    (arc-crew-start-profile "app")
    (let ((gate (arc-crew-member-session "gate@my-app" root)))
      (crew-test--turn gate)
      (let ((intro (car (crew-test--prompts gate))))
        (should (string-match-p "You are gate@my-app, the gate" intro))
        (should (string-match-p "Bundle and run the full check once" intro))))))

(ert-deftest crew-start-profile-skips-running ()
  (crew-profile-test--with (root lane brief)
    (ignore root lane brief)
    (arc-crew-start-profile "app")
    (arc-crew-start-profile "app")
    (should (= (crew-test--starts) 3))))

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
      (should (= (crew-test--starts) 0)))))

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
    (let ((arc-crew-roles '(("review" :backend "claude"))))
      (let ((s (car (arc-crew-start root '("review")))))
        (crew-test--turn s)
        (should (string-match-p "You are review@my-app" (car (crew-test--prompts s))))))))

(ert-deftest crew-start-profile-refuses-bad-briefs-and-names ()
  (crew-main-test--with root
    (let ((arc-crew-roles
           (cons '("review" :backend "claude") arc-crew-roles))
          (arc-crew-profiles
           `(("briefless" :root ,root :members ((:role "review")))
             ("typo-home" :root ,root :members ((:role "gate" :brief "~/no-such-crew-brief-4c1e.md")))
             ("typo-abs" :root ,root :members ((:role "gate" :brief "/no/such/crew-brief.md")))
             ("twins" :root ,root :members ((:role "owner") (:role "owner"))))))
      (dolist (name '("briefless" "typo-home" "typo-abs" "twins"))
        (should-error (arc-crew-start-profile name) :type 'user-error))
      (should (= (crew-test--starts) 0)))))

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
        (with-current-buffer (arc-chat-open mine)
          (should (equal (arc-crew--read-root "Crew: ") root))))
      (cl-letf (((symbol-function 'completing-read) (lambda (_p coll &rest _) (car (last coll)))))
        (with-temp-buffer (should (member (arc-crew--read-root "Crew: ") (list root other))))))))

(ert-deftest crew-read-root-no-crew-asks-for-a-directory ()
  (crew-main-test--with root
    (cl-letf (((symbol-function 'read-directory-name) (lambda (&rest _) root)))
      (with-temp-buffer (should (equal (arc-crew--read-root "Crew: ") root))))))

;;; Stopping a crew

(ert-deftest crew-stop-stops-every-member-of-an-idle-crew ()
  (crew-profile-test--with (root lane brief)
    (ignore lane brief)
    (let ((sessions (arc-crew-start-profile "app")))
      (should (= (arc-crew-stop root) 3))
      (should-not (arc-crew--member-sessions root))
      (dolist (s sessions)
        (should (eq (arc-session-status s) 'done))
        (should (arc-test-backend-methods (arc-session-backend s) 'stop))))))

(ert-deftest crew-stop-refuses-while-a-member-works-and-names-it ()
  (crew-profile-test--with (root lane brief)
    (ignore lane brief)
    (dolist (s (arc-crew-start-profile "app"))
      (arc-session-set-status s 'working))
    (let ((err (should-error (arc-crew-stop root) :type 'user-error)))
      (should (string-match-p "gate@my-app is working" (cadr err))))
    (should (= (length (arc-crew--member-sessions root)) 3))
    (should (= (arc-crew-stop root t) 3))))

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
    (let ((before (arc-crew--member-sessions root)))
      (arc-crew-restart-profile "app")
      (let ((after (arc-crew--member-sessions root)))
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

(ert-deftest crew-a-limited-member-is-told-to-resume ()
  "The limit's error arrives as a notice; a later answer means it ran since."
  (crew-main-test--with root
    (let ((s (arc-crew--start-member root "owner" :socket "/s")))
      (crew-test--ready s)
      (arc-crew--heard "owner@my-app" root nil)
      (arc-session-add-entry
       s '(:type notice :text "The prompt failed: You've hit your session limit · resets 1am"))
      (cl-letf (((symbol-function 'arc-crew--limit-reset)
                 (lambda (tail &optional _now)
                   (and (string-match-p "hit your session limit" tail) (time-subtract nil 60)))))
        (should (string-match-p "usage limit" (arc-crew--member-stuck s)))
        (should (equal (arc-crew--recover s) "told it to resume"))
        (should (string-match-p "has reset" (car (last (crew-test--prompts s)))))
        (arc-session-add-entry s '(:type agent :text "Carrying on."))
        (crew-test--turn s)
        (should-not (arc-crew--member-stuck s))))))

;;; A fresh context per item (2026-10-07)

(defmacro crew-fresh-test--with (root &rest body)
  "A crew at ROOT, for BODY."
  (declare (indent 1))
  `(crew-main-test--with ,root ,@body))

(defun crew-fresh-test--starts ()
  "How many sessions the stub has started."
  (crew-test--starts))

(defun crew-fresh-test--start (root &rest keys)
  "Start owner@my-app of ROOT with KEYS, ready and idle; return its session."
  (let ((s (apply #'arc-crew--start-member root "owner" :socket "/s" keys)))
    (crew-test--ready s)
    s))

(ert-deftest crew-start-member-leaves-windows-alone ()
  "A member starts unseen: no window changes to show it."
  (crew-fresh-test--with root
    (let ((before (window-buffer)))
      (should (arc-crew--start-member root "owner" :socket "/s"))
      (should (eq (window-buffer) before)))))

(ert-deftest crew-fresh-member-gets-a-new-session-after-closing-an-item ()
  (crew-fresh-test--with root
    (let ((old (crew-fresh-test--start root :fresh t)))
      (arc-crew--put old :pending '("held nudge"))
      (arc-crew--fresh-due "owner@my-app" root)
      (let ((new (arc-crew--maybe-refresh old)))
        (should (eq (arc-session-status old) 'done))
        (should (memq (arc-session-status new) '(starting idle)))
        (should (eq new (arc-crew-member-session "owner@my-app" root)))
        (should (= (crew-fresh-test--starts) 2))
        ;; Still fresh, not due, and the held nudge moved across.
        (should (plist-get (arc-crew--get new :spec) :fresh))
        (should-not (arc-crew--get new :refresh))
        (should (equal (arc-crew--get new :pending) '("held nudge")))))))

(ert-deftest crew-fresh-waits-while-busy-and-stays-due ()
  (crew-fresh-test--with root
    (let ((old (crew-fresh-test--start root :fresh t)))
      (arc-crew--fresh-due "owner@my-app" root)
      (arc-session-set-status old 'working)
      (should-not (arc-crew--maybe-refresh old))
      (should (eq (arc-session-status old) 'working))
      (should (arc-crew--get old :refresh))
      ;; The turn's end tries again, and nothing blocks it now.
      (arc-session-turn-ended old "end_turn")
      (should (eq (arc-session-status old) 'done))
      (should-not (eq old (arc-crew-member-session "owner@my-app" root))))))

(ert-deftest crew-fresh-never-at-a-permission-prompt-or-with-a-draft ()
  (crew-main-test--with root
    (let ((old (crew-fresh-test--start root :fresh t)))
      (arc-crew--fresh-due "owner@my-app" root)
      (with-current-buffer (arc-chat-open old)
        (goto-char (point-max))
        (insert "half a thought"))
      (should (equal (arc-crew--refresh-blocker old) "a draft in its input"))
      (with-current-buffer (arc-chat-buffer old) (delete-region (- (point-max) 14) (point-max)))
      (arc-session-request-permission old '(:request r :title "git push" :options nil))
      (should (equal (arc-crew--refresh-blocker old) "at a permission prompt"))
      (should-not (arc-crew--maybe-refresh old))
      (should (eq (arc-session-status old) 'needs-you)))))

(ert-deftest crew-a-due-refresh-carries-held-nudges-into-the-new-session ()
  "New work then starts in a fresh context, not at the end of the old one."
  (crew-fresh-test--with root
    (let ((old (crew-fresh-test--start root :fresh t)))
      (arc-session-set-status old 'working)
      (arc-crew--put old :pending '("item b"))
      (arc-crew--fresh-due "owner@my-app" root)
      (arc-session-turn-ended old "end_turn")
      (should (eq (arc-session-status old) 'done))
      (should (equal (arc-crew--get (arc-crew-member-session "owner@my-app" root) :pending)
                     '("item b")))
      (should-not (member "item b" (crew-test--all-prompts))))))

(ert-deftest crew-a-member-without-fresh-is-never-restarted ()
  (crew-fresh-test--with root
    (let ((old (crew-fresh-test--start root)))
      (arc-crew--fresh-due "owner@my-app" root)
      (should-not (arc-crew--get old :refresh))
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
      (should (plist-get (arc-crew--get (arc-crew-member-session "owner-1@my-app" root) :spec)
                         :fresh))
      (should-not (plist-get (arc-crew--get (arc-crew-member-session "check-1@my-app" root) :spec)
                             :fresh)))))

;;; Steering and usage per item (2026-10-07)

(defmacro crew-steer-test--with (session &rest body)
  "A member SESSION mid-turn whose backend can steer, for BODY."
  (declare (indent 1))
  `(crew-main-test--with crew-steer-test--root
     (let ((,session (crew-fresh-test--start crew-steer-test--root)))
       (arc-session-set-status ,session 'working)
       (setf (arc-test-backend-can-steer (arc-session-backend ,session)) t)
       ,@body)))

(defun crew-steer-test--said (session text)
  "Non-nil when TEXT reached SESSION's agent as a prompt or an accepted steer."
  (cl-find text (arc-session-entries session)
           :key (lambda (e) (and (eq (plist-get e :type) 'user) (plist-get e :text)))
           :test #'equal))

(ert-deftest crew-urgent-text-is-steered-into-a-running-turn ()
  (crew-steer-test--with b
    (arc-crew--deliver b "stop" t)
    (should (equal (arc-test-backend-methods (arc-session-backend b) 'steer)
                   (list (list b "stop"))))
    (should (crew-steer-test--said b "stop"))
    (should-not (arc-crew--get b :pending))))

(ert-deftest crew-backstop-resumes-a-held-queue ()
  "R17: a member's queue held after a turn that stopped short does not
stall the crew; the watch backstop sends it without a person."
  (crew-steer-test--with b
    (setf (arc-test-backend-can-steer (arc-session-backend b)) nil)
    ;; Without the agent's steer the text is queued first and the turn cancelled.
    (arc-crew--deliver b "stop" t)
    (should (equal (arc-session-queue b) '("stop")))
    ;; The agent ended the turn on its own before the cancel landed.
    (arc-session-turn-ended b "max_tokens")
    (should (arc-session-queue-held-p b))
    (should-not (crew-steer-test--said b "stop"))
    (arc-crew--deliver-stranded b)
    (should (crew-steer-test--said b "stop"))
    (should-not (arc-session-queue b))
    (should (eq (arc-session-status b) 'working))))

(ert-deftest crew-ordinary-text-still-waits-for-the-turn ()
  (crew-steer-test--with b
    (arc-crew--deliver b "new item")
    (should-not (arc-test-backend-methods (arc-session-backend b) 'steer))
    (should-not (crew-steer-test--said b "new item"))
    (should (equal (arc-crew--get b :pending) '("new item")))))

(ert-deftest crew-urgent-cancels-and-resends-when-it-cannot-steer ()
  "Without the agent's own steer, the turn is cancelled and the text goes first."
  (crew-steer-test--with b
    (let ((backend (arc-session-backend b)))
      (setf (arc-test-backend-can-steer backend) nil)
      (arc-crew--deliver b "item a")
      (arc-crew--deliver b "stop" t)
      ;; What it held goes with the urgent text, as one prompt.
      (should (= (length (arc-test-backend-methods backend 'cancel)) 1))
      (should (string-match-p "\\`2 crew messages.*item a.*stop"
                              (replace-regexp-in-string
                               "\n" " " (car (arc-session-queue b)))))
      (should-not (arc-crew--get b :pending))
      ;; At a permission prompt it is held: no steer, no cancel.
      (arc-session-request-permission b '(:request r :title "git push" :options nil))
      (arc-crew--deliver b "stop again" t)
      (should (equal (arc-crew--get b :pending) '("stop again")))
      (should (= (length (arc-test-backend-methods backend 'cancel)) 1))
      (should (= (length (arc-test-backend-methods backend 'steer)) 1)))))

(defun crew-urgent-test--create-at-permission (b)
  "Ask B for a permission, then create an urgent item for it; return its id."
  (arc-session-request-permission b '(:request r :title "git push" :options nil))
  (alist-get 'id (arc-crew--rpc-dispatch
                  "human" (arc-crew--get b :root) "create"
                  '((title . "Stop X") (brief . "b") (owner . "owner@my-app") (urgent . t)))))

(ert-deftest crew-urgent-waits-at-permission ()
  "Steering a member at a permission prompt would deny the permission."
  (crew-steer-test--with b
    (let* ((backend (arc-session-backend b))
           (id (crew-urgent-test--create-at-permission b)))
      (should (= (length (arc-crew--get b :pending)) 1))
      (should (string-match-p (regexp-quote id) (car (arc-crew--get b :pending))))
      (should-not (arc-test-backend-methods backend 'steer))
      (should-not (arc-test-backend-methods backend 'cancel))
      (should (eq (arc-session-status b) 'needs-you))
      (arc-session-answer b 'allow)
      (should (equal (arc-test-backend-methods backend 'answer) (list (list b 'r 'allow))))
      (should (string-match-p (regexp-quote id)
                              (cadr (car (arc-test-backend-methods backend 'steer)))))
      (should-not (arc-test-backend-methods backend 'cancel))
      (should-not (arc-crew--get b :pending)))))

(ert-deftest crew-urgent-waits-at-permission-when-it-cannot-steer ()
  "Once the prompt is answered, the turn is cancelled and the text goes first."
  (crew-steer-test--with b
    (let ((backend (arc-session-backend b)))
      (setf (arc-test-backend-can-steer backend) nil)
      (let ((id (crew-urgent-test--create-at-permission b)))
        (should (string-match-p (regexp-quote id) (car (arc-crew--get b :pending))))
        (should-not (arc-test-backend-methods backend 'steer))
        (should-not (arc-test-backend-methods backend 'cancel))
        (arc-session-answer b 'allow)
        ;; Answered first, then cancelled: the permission was allowed.
        (should (equal (arc-test-backend-methods backend 'answer) (list (list b 'r 'allow))))
        (should (= (length (arc-test-backend-methods backend 'cancel)) 1))
        (should (string-match-p (regexp-quote id) (car (arc-session-queue b))))
        (should-not (arc-crew--get b :pending))
        ;; The cancelled turn ends, and the text is the next prompt.
        (arc-session-turn-ended b "cancelled")
        (should (string-match-p (regexp-quote id) (car (last (crew-test--prompts b)))))))))

(ert-deftest crew-urgent-while-starting-waits-behind-the-intro ()
  "The intro's send must not steer or cancel a turn it has not prompted."
  (crew-main-test--with root
    (let* ((s (car (arc-crew-start root '("owner"))))
           (backend (arc-session-backend s)))
      (arc-crew--notify "owner@my-app" root "URGENT" t)
      (crew-test--turn s)
      (should (string-match-p "You are owner@my-app" (car (crew-test--prompts s))))
      (should-not (arc-test-backend-methods backend 'cancel))
      (should-not (arc-test-backend-methods backend 'steer))
      (should (equal (arc-crew--get s :pending) '("URGENT")))
      (should-not (arc-crew--get s :urgent))
      (crew-test--turn s)
      (should (equal (car (last (crew-test--prompts s))) "URGENT")))))

(ert-deftest crew-urgent-held-at-permission-goes-before-a-queued-prompt ()
  "A turn that ends unanswered sends the urgent text first, then the queue."
  (crew-steer-test--with b
    (let ((backend (arc-session-backend b)))
      (setf (arc-test-backend-can-steer backend) nil)
      (arc-session-request-permission b '(:request r :title "git push" :options nil))
      (arc-crew--deliver b "URGENT" t)
      (arc-session-send b "HUMAN")
      (should (equal (arc-session-queue b) '("HUMAN")))
      (arc-session-turn-ended b "cancelled")
      (should (equal (car (last (crew-test--prompts b))) "URGENT"))
      (should (equal (arc-session-queue b) '("HUMAN")))
      (should-not (arc-test-backend-methods backend 'cancel))
      (should-not (arc-crew--get b :pending))
      (arc-session-turn-ended b "end_turn")
      (should (equal (last (crew-test--prompts b) 2) '("URGENT" "HUMAN"))))))

(ert-deftest crew-a-queued-human-prompt-goes-before-held-nudges ()
  "The crew's flush must not jump ahead of the session's own queue."
  (crew-main-test--with root
    (let ((s (crew-fresh-test--start root)))
      (arc-session-set-status s 'working)
      (arc-crew--notify "owner@my-app" root "nudge")
      (arc-session-send s "human prompt")
      (should (equal (arc-session-queue s) '("human prompt")))
      (arc-session-turn-ended s "end_turn")
      (should (equal (car (last (crew-test--prompts s))) "human prompt"))
      (should (equal (arc-crew--get s :pending) '("nudge")))
      (arc-session-turn-ended s "end_turn")
      (should (equal (last (crew-test--prompts s) 2) '("human prompt" "nudge")))
      (should-not (arc-crew--get s :pending)))))

(ert-deftest crew-dead-member-keeps-pending ()
  (crew-main-test--with root
    (let ((old (crew-fresh-test--start root)))
      (arc-session-set-status old 'working)
      (arc-crew--notify "owner@my-app" root "do not lose me")
      (arc-session-set-status old 'failed)
      (should (eq (arc-crew-member-status "owner@my-app" root) 'not-running))
      (should-not (arc-crew-member-session "owner@my-app" root))
      (let ((new (car (arc-crew-start root '("owner")))))
        (should new)
        (should-not (eq new old))
        (crew-test--ready new)
        (should (member "do not lose me" (crew-test--prompts new)))))))

(ert-deftest crew-session-member-names-a-crew-session-only ()
  (crew-main-test--with root
    (let ((s (crew-fresh-test--start root))
          (plain (arc-session-create (make-arc-test-backend) root "plain")))
      (should (equal (arc-crew-session-member s) "owner@my-app"))
      (should-not (arc-crew-session-member plain)))))

(ert-deftest crew-member-status-reads-the-session ()
  (crew-main-test--with root
    (should (eq (arc-crew-member-status "owner@my-app" root) 'not-running))
    (let ((s (crew-fresh-test--start root)))
      (arc-crew--heard "owner@my-app" root nil)
      (should (eq (arc-crew-member-status "owner@my-app" root) 'idle))
      (arc-session-set-status s 'working)
      (should (eq (arc-crew-member-status "owner@my-app" root) 'working))
      (arc-session-request-permission s '(:request r :title "t" :options nil))
      (should (eq (arc-crew-member-status "owner@my-app" root) 'needs-you))
      (arc-session-end s)
      (should (eq (arc-crew-member-status "owner@my-app" root) 'not-running)))))

(ert-deftest crew-closing-an-item-records-what-the-session-spent-since-last-time ()
  (crew-fresh-test--with root
    (let ((member (arc-crew--start-member root "owner" :socket "/s"))
          (a (arc-crew-queue-create root "human" :title "A" :owner "owner@my-app"))
          (b (arc-crew-queue-create root "human" :title "B" :owner "owner@my-app")))
      (setf (arc-session-usage member)
            '(:sessionUpdate "usage_update" :used 46000 :size 200000
              :cost (:amount 1.5 :currency "USD")))
      (arc-crew--item-closed "owner@my-app" root a)
      (setf (arc-session-usage member)
            '(:sessionUpdate "usage_update" :used 52000 :size 200000
              :cost (:amount 2.25 :currency "USD")))
      (arc-crew--item-closed "owner@my-app" root b)
      (should (= (plist-get (arc-crew-queue-get root a) :cost) 1.5))
      (should (= (plist-get (arc-crew-queue-get root b) :cost) 0.75)))))

(ert-deftest crew-closing-an-item-records-the-brief-and-model-that-did-it ()
  (crew-fresh-test--with root
    (let ((member (arc-crew--start-member root "owner" :socket "/s"))
          (a (arc-crew-queue-create root "human" :title "A" :owner "owner@my-app"))
          (b (arc-crew-queue-create root "human" :title "B" :owner "owner@my-app")))
      (setf (arc-session-model member) "opus")
      (arc-crew--item-closed "owner@my-app" root a)
      (let ((item (arc-crew-queue-get root a)))
        (should (equal (plist-get item :model) "opus"))
        (should (string-match-p "\\`[0-9a-f]\\{8\\}\\'" (plist-get item :brief-version))))
      ;; Another brief text, another fingerprint.
      (arc-crew--put member :spec (plist-put (copy-sequence (arc-crew--get member :spec))
                                             :brief "Other text."))
      (arc-crew--item-closed "owner@my-app" root b)
      (should-not (equal (plist-get (arc-crew-queue-get root a) :brief-version)
                         (plist-get (arc-crew-queue-get root b) :brief-version))))))

;;; Heard from, acted on, and permissions logged

(defun crew-heard-test--start (root)
  "Start owner@my-app in ROOT's crew, past its intro's turn, and return it."
  (crew-fresh-test--start root))

(defun crew-heard-test--create (root title)
  "Create TITLE for owner@my-app as the MCP program would; return its id."
  (alist-get 'id (arc-crew--rpc-dispatch
                  "human" root "create" `((title . ,title) (brief . "b") (owner . "owner@my-app")))))

(defun crew-heard-test--submitted (session)
  "SESSION's member submits input, as a prompt it sends would."
  (arc-session-add-entry session '(:type user :text "input")))

(ert-deftest crew-a-member-whose-crew-tools-never-answer-is-stuck ()
  (crew-fresh-test--with root
    (let ((b (arc-crew--start-member root "owner" :socket "/s")))
      (crew-test--turn b)
      (should-not (arc-crew--member-stuck b))
      (crew-test--turn b)
      (should (string-match-p "crew tools never answered" (arc-crew--member-stuck b)))
      (should (eq (arc-crew-member-status "owner@my-app" root) 'stuck))
      (arc-crew--heard "owner@my-app" root nil)
      (should-not (arc-crew--member-stuck b)))))

(ert-deftest crew-a-member-that-leaves-new-work-untouched-is-stuck ()
  "Delivered is not acted on: only a crew_* call naming the item is."
  (crew-fresh-test--with root
    (let* ((b (crew-heard-test--start root))
           (id (crew-heard-test--create root "T")))
      (arc-crew--heard "owner@my-app" root nil)
      (crew-test--turn b)
      (should-not (arc-crew--member-stuck b))
      (crew-test--turn b)
      (should (string-match-p (format "has not touched item %s in 2 turns" (regexp-quote id))
                              (arc-crew--member-stuck b)))
      (arc-crew--heard "owner@my-app" root id)
      (should-not (arc-crew--member-stuck b)))))

(ert-deftest crew-a-held-nudge-is-not-counted-until-it-is-submitted ()
  (crew-fresh-test--with root
    (let ((b (crew-heard-test--start root)) id)
      (arc-session-set-status b 'working)
      (setq id (crew-heard-test--create root "T"))
      (arc-crew--turn-ended b)
      (arc-crew--turn-ended b)
      (should (equal (arc-crew--get b :expected) (list (cons id nil))))
      (crew-heard-test--submitted b)
      (arc-crew--turn-ended b)
      (should (equal (arc-crew--get b :expected) (list (cons id 1)))))))

(ert-deftest crew-untouched-work-is-not-stuck-while-another-item-is-active ()
  "An owner working A through several turns may leave B for later."
  (crew-fresh-test--with root
    (let* ((b (crew-heard-test--start root))
           (a (arc-crew-queue-create root "human" :title "A" :owner "owner@my-app")))
      (arc-crew-queue-claim root "owner@my-app" a)
      (crew-heard-test--create root "B")
      (arc-crew--heard "owner@my-app" root nil)
      (crew-test--turn b)
      (crew-test--turn b)
      (should-not (arc-crew--member-stuck b))
      (arc-crew-queue-done root "owner@my-app" a "done")
      (should (string-match-p "has not touched" (arc-crew--member-stuck b))))))

(ert-deftest crew-an-expected-item-that-closed-is-forgotten ()
  (crew-fresh-test--with root
    (let* ((b (crew-heard-test--start root))
           (id (crew-heard-test--create root "T")))
      (arc-crew--heard "owner@my-app" root nil)
      (crew-test--turn b)
      (crew-test--turn b)
      (arc-crew-queue-done root "human" id "not needed" t)
      (should-not (arc-crew--member-stuck b))
      (should (null (arc-crew--get b :expected))))))

(ert-deftest crew-ack-turns-nil-never-checks ()
  (crew-fresh-test--with root
    (let* ((arc-crew-ack-turns nil)
           (b (crew-heard-test--start root)))
      (crew-heard-test--create root "T")
      (arc-crew--heard "owner@my-app" root nil)
      (dotimes (_ 5) (crew-test--turn b))
      (should-not (arc-crew--member-stuck b)))))

(ert-deftest crew-a-decision-is-expected-to-be-acted-on ()
  (crew-fresh-test--with root
    (let* ((b (crew-heard-test--start root))
           (id (arc-crew-queue-create root "human" :title "T" :owner "owner@my-app")))
      (arc-crew-queue-claim root "owner@my-app" id)
      (arc-crew-queue-park root "owner@my-app" id "Which? (1) a; (2) b")
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "(1) a")))
        (arc-crew-decide-item root id))
      (should (assoc id (arc-crew--get b :expected))))))

(defun crew-heard-test--permission (b title answer)
  "Ask B's human for permission to run TITLE, and answer ANSWER.
ANSWER `cancelled' ends the turn with the request unanswered."
  (arc-session-set-status b 'working)
  (arc-session-request-permission b (list :request title :title title :options nil))
  (if (eq answer 'cancelled)
      (arc-session-turn-ended b "cancelled")
    (arc-session-answer b answer)))

(ert-deftest crew-an-answered-permission-is-logged-on-the-working-item ()
  (crew-fresh-test--with root
    (let* ((b (crew-heard-test--start root))
           (id (arc-crew-queue-create root "human" :title "T" :owner "owner@my-app")))
      (arc-crew-queue-claim root "owner@my-app" id)
      (crew-heard-test--permission b "git push" 'allow)
      (crew-heard-test--permission b "execute" 'cancelled)
      (let ((log (plist-get (arc-crew-queue-get root id) :log)))
        (should (seq-find (lambda (l) (string-match-p "permission for owner@my-app: git push -> allow" l)) log))
        (should (seq-find (lambda (l) (string-match-p "permission for owner@my-app: execute -> cancelled" l)) log))))))

(ert-deftest crew-a-permission-with-no-active-item-or-turned-off-is-not-logged ()
  (crew-fresh-test--with root
    (let* ((b (crew-heard-test--start root))
           (id (arc-crew-queue-create root "human" :title "T" :owner "owner@my-app"))
           (before (length (plist-get (arc-crew-queue-get root id) :log))))
      ;; Still PENDING: nothing is being worked on.
      (crew-heard-test--permission b "tc1" 'allow)
      (arc-crew-queue-claim root "owner@my-app" id)
      (let ((arc-crew-log-permissions nil))
        (crew-heard-test--permission b "tc1" 'allow))
      (should-not (seq-find (lambda (l) (string-match-p "permission" l))
                            (plist-get (arc-crew-queue-get root id) :log)))
      (should (= (1+ before) (length (plist-get (arc-crew-queue-get root id) :log)))))))

;;; Reloading, and the session's private fields

(ert-deftest crew-reload-keeps-members ()
  (let ((table arc-crew--members))
    (load "arc-crew" nil t)
    (should (eq table arc-crew--members))
    (should (= 1 (cl-count #'arc-crew--on-event arc-session-events-functions)))))

(ert-deftest crew-never-reads-private-session-fields ()
  (with-temp-buffer
    (insert-file-contents (expand-file-name "arc-crew.el" crew-test-root))
    (should-not (re-search-forward "arc-\\(session\\|acp\\|chat\\)--" nil t))))

;;; test-arc-crew.el ends here
