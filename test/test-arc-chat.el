;;; test-arc-chat.el --- the session buffer -*- lexical-binding: t; -*-
(require 'ert)
(defvar ach-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path ach-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'cl-lib)
(require 'arc-chat)
(require 'arc-test-helpers)
(require 'arc-acp)
(require 'arc-chat-parity)

(defvar ach--shell-root (make-temp-file "arc-chat-shell" t)
  "Scratch `arc-shell-root-path', so the input ring is not written to the
real `user-emacs-directory'.")

(defmacro ach--with-chat (vars &rest body)
  "Run BODY with (SESSION BACKEND BUFFER) bound by VARS, the buffer current.
The hook is bound to nil so no other subscriber sees the events."
  (declare (indent 1))
  `(let* ((arc-session-events-functions nil)
          (arc-shell-root-path ach--shell-root)
          ;; Streamed text is drawn at once, so a test sees it.
          (arc-chat--stream-render-interval nil)
          (,(cadr vars) (make-arc-test-backend))
          (,(car vars) (let ((s (arc-session-create ,(cadr vars) "/proj" "t")))
                         ;; Ready, so entries are drawn as they come.
                         (setf (arc-session-status s) 'idle)
                         s))
          (,(caddr vars) (arc-chat-open ,(car vars))))
     (unwind-protect (with-current-buffer ,(caddr vars) ,@body)
       (when (buffer-live-p ,(caddr vars)) (kill-buffer ,(caddr vars))))))

(defun ach--text ()
  "Return the buffer text without properties."
  (buffer-substring-no-properties (point-min) (point-max)))

(defun ach--transcript ()
  "Return the buffer text after agent-shell's bootstrap block."
  (let ((text (ach--text)))
    (substring text (+ (string-search "Available /commands\n\n" text)
                       (length "Available /commands\n\n")))))

(defun ach--input ()
  "Return the text typed at the prompt."
  (buffer-substring-no-properties (arc-chat--input-start) (point-max)))

(defun ach--count (string)
  "Return how many times STRING occurs in the buffer."
  (let ((case-fold-search nil) (n 0))
    (save-excursion
      (goto-char (point-min))
      (while (search-forward string nil t) (cl-incf n)))
    n))

(ert-deftest ach-an-added-entry-appears ()
  (ach--with-chat (s b buf)
    (should (eq (arc-chat-buffer s) buf))
    (should (equal (buffer-name buf) "*arc: t*"))
    (arc-session-add-entry s '(:type agent :text "hello there"))
    (should (string-match-p "hello there" (ach--text)))))

(ert-deftest ach-an-updated-entry-redraws-only-its-node ()
  (ach--with-chat (s b buf)
    (arc-session-add-entry s '(:type agent :text "first"))
    (let ((second (arc-session-add-entry s '(:type agent :text "second")))
          (mark (copy-marker (save-excursion
                               (goto-char (point-min))
                               (search-forward "first")
                               (1- (point))))))
      (arc-session-update-entry s (plist-get second :id) '(:text "second, grown"))
      (should (string-match-p "second, grown" (ach--text)))
      (should-not (string-match-p "second$" (ach--text)))
      (should (= mark (save-excursion (goto-char (point-min))
                                      (search-forward "first")
                                      (1- (point))))))))

(ert-deftest ach-text-before-the-prompt-is-read-only ()
  (ach--with-chat (s b buf)
    (arc-session-add-entry s '(:type agent :text "locked"))
    (goto-char (point-min))
    (search-forward "loc")
    (should-error (insert "x") :type 'text-read-only)
    (should-error (delete-region (point-min) (point)) :type 'text-read-only)
    (goto-char (point-max))
    (insert "typed")
    (should (equal (ach--input)
                   "typed"))))

(ert-deftest ach-the-prompt-keeps-point-as-the-transcript-grows ()
  (ach--with-chat (s b buf)
    (goto-char (point-max))
    (insert "abc")
    (arc-session-add-entry s '(:type agent :text "more"))
    (should (= (point) (point-max)))
    (should (equal (ach--input)
                   "abc"))))

(ert-deftest ach-send-takes-the-prompt-text-and-clears-it ()
  (ach--with-chat (s b buf)
    (setf (arc-session-status s) 'idle)
    (goto-char (point-max))
    (insert "do the thing")
    (arc-chat-send)
    (should (equal (ach--input) ""))
    (should (equal (arc-test-backend-methods b 'prompt) (list (list s "do the thing"))))
    (should (string-match-p "do the thing" (ach--text)))))

(ert-deftest ach-draft-p-sees-unsent-prompt-text ()
  (ach--with-chat (s b buf)
    (should-not (arc-chat-draft-p s))
    (goto-char (point-max))
    (insert "  \n")
    (should-not (arc-chat-draft-p s))
    (insert "half a thought")
    (should (arc-chat-draft-p s))
    (kill-buffer buf)
    (should-not (arc-chat-draft-p s))))

(defconst ach--options
  [(:optionId "always" :name "Always allow" :kind "allow_always")
   (:optionId "allow" :name "Allow" :kind "allow_once")
   (:optionId "reject" :name "Reject" :kind "reject_once")]
  "Permission options in the agent's order, which the card reorders.")

(defun ach--permission (session)
  "Ask SESSION's permission to run ls."
  (arc-session-request-permission
   session (list :request 'r1 :title "Run ls" :options ach--options
                 :toolCall '(:toolCallId "t1" :title "Run ls" :kind "execute"
                             :rawInput (:command "ls")))))

(ert-deftest ach-y-on-a-permission-answers-allow ()
  (ach--with-chat (s b buf)
    (ach--permission s)
    (should (string-match-p "⚠ Tool Permission ⚠" (ach--text)))
    (should (string-match-p (regexp-quote "[ Allow (y) ] [ Reject (C-c C-c) ] [ Always allow (!) ]")
                            (ach--text)))
    (goto-char (point-min))
    (search-forward "Allow (y)")
    (should (eq (key-binding "y") #'arc-chat-allow))
    (should (eq (key-binding "!") #'arc-chat-always))
    (call-interactively (key-binding "y"))
    (should (equal (cddr (car (arc-test-backend-methods b 'answer))) '(allow)))
    ;; The answered card is gone, as agent-shell deletes it.
    (should-not (string-match-p "Tool Permission" (ach--text)))))

(ert-deftest achat-permission-reject-cancels ()
  (ach--with-chat (s b buf)
    (arc-session-set-status s 'working)
    (ach--permission s)
    (goto-char (point-min))
    (search-forward "Reject")
    (call-interactively (key-binding (kbd "C-c C-c")))
    (should (equal (cddr (car (arc-test-backend-methods b 'answer))) '(deny)))
    (should (arc-test-backend-methods b 'cancel))
    (should-not (string-match-p "Tool Permission" (ach--text)))))

(ert-deftest ach-y-in-the-prompt-types-a-y ()
  (ach--with-chat (s b buf)
    (arc-session-request-permission s '(:request r1 :title "Run ls"))
    (goto-char (point-max))
    (should (eq (key-binding "y") 'self-insert-command))))

(defun ach--entry (type json)
  "Return an entry of TYPE built from JSON text, as the ACP backend does.
JSON arrays arrive as vectors, so the entry's shape is the wire's."
  (cons :type (cons type (json-parse-string json :object-type 'plist))))

(ert-deftest ach-a-tool-entry-toggles ()
  (ach--with-chat (s b buf)
    (let ((e (arc-session-add-entry
              s (ach--entry 'tool "{\"toolCallId\":\"t1\",\"title\":\"Read it\",\"kind\":\"read\",
\"status\":\"pending\",\"locations\":[{\"path\":\"/a\"}]}"))))
      (arc-session-update-entry
       s (plist-get e :id)
       (list :status "completed"
             :content [(:type "content" :content (:type "text" :text "file body"))])))
    (should (string-match-p "▶ ✓ Read it" (ach--text)))
    (goto-char (point-min))
    (search-forward "file body")
    (should (invisible-p (match-beginning 0)))
    (search-backward "Read it")
    (arc-chat-toggle)
    (should-not (invisible-p (save-excursion (search-forward "file body")
                                             (match-beginning 0))))))

(ert-deftest ach-a-diff-renders-as-a-diff ()
  (ach--with-chat (s b buf)
    (let ((e (arc-session-add-entry
              s (ach--entry 'tool "{\"toolCallId\":\"t1\",\"title\":\"Edit\",\"kind\":\"edit\",
\"status\":\"pending\",
\"content\":[{\"type\":\"diff\",\"path\":\"a.txt\",\"oldText\":\"one\\n\",\"newText\":\"two\\n\"}]}"))))
      (arc-session-update-entry s (plist-get e :id) '(:status "completed")))
    (should (string-match-p (regexp-quote "Edit Edit +1 -1") (ach--text)))
    (should (string-match-p "^-one" (ach--text)))
    (should (string-match-p "^\\+two" (ach--text)))
    (goto-char (point-min))
    (search-forward "+two")
    (should (eq (get-text-property (match-beginning 0) 'font-lock-face) 'diff-added))))

(ert-deftest ach-a-plan-draws-its-entries ()
  (ach--with-chat (s b buf)
    (arc-session-add-entry
     s (ach--entry 'plan "{\"entries\":[{\"content\":\"write it\",\"status\":\"completed\"},
{\"content\":\"test it\",\"status\":\"pending\"}]}"))
    (should (string-match-p "▼ Plan\n\n✓ write it\n◔ test it" (ach--transcript)))))

(ert-deftest ach-killing-the-buffer-unsubscribes-and-keeps-the-session ()
  (let ((arc-session-events-functions nil)
        (arc-shell-root-path ach--shell-root)
        (b (make-arc-test-backend)))
    (let* ((s (arc-session-create b "/proj" "k"))
           (buf (arc-chat-open s)))
      (should (= (length arc-session-events-functions) 1))
      (kill-buffer buf)
      (should-not arc-session-events-functions)
      (should-not (arc-chat-buffer s))
      (arc-session-add-entry s '(:type agent :text "still fine"))
      (should (arc-session-get (arc-session-id s))))))

(ert-deftest ach-the-chat-runs-in-the-session-project ()
  "As agent-shell: the chat buffer's directory is the session's project,
whichever buffer opened it."
  (let* ((arc-session-events-functions nil)
         (arc-shell-root-path ach--shell-root)
         (project (make-temp-file "ach-proj" t))
         (elsewhere (file-name-as-directory (make-temp-file "ach-else" t)))
         (s (arc-session-create (make-arc-test-backend) project "p"))
         buf)
    (unwind-protect
        (progn
          (with-temp-buffer
            (setq default-directory elsewhere)
            (setq buf (arc-chat-open s)))
          (should (equal (buffer-local-value 'default-directory buf)
                         (file-name-as-directory project))))
      (when (buffer-live-p buf) (kill-buffer buf))
      (delete-directory project t)
      (delete-directory elsewhere t))))

(ert-deftest ach-a-subscriber-error-is-reported-not-raised ()
  (ach--with-chat (s b buf)
    (let ((messages nil))
      (cl-letf (((symbol-function 'arc-chat--handle) (lambda (&rest _) (error "bang")))
                ((symbol-function 'message)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
        (should (arc-session-add-entry s '(:type agent :text "x"))))
      (should (cl-some (lambda (m) (string-match-p "bang" m)) messages)))))

;;;; Proposals

(defvar ach--acts nil "The actions a hand-built proposal's :act received.")

(defun ach--proposal (verdict &rest extra)
  "Add a proposal with VERDICT and EXTRA entry keys; return the entry."
  (setq ach--acts nil)
  (arc-session-add-entry
   arc-chat--session
   (append (list :type 'proposal :diff "d" :files '("arc-x.el") :verdict verdict
                 :act (lambda (a) (push a ach--acts)))
           extra)))

(defun ach--has (regexp)
  "Return non-nil when the buffer text matches REGEXP, case-sensitively."
  (let ((case-fold-search nil)) (string-match-p regexp (ach--text))))

(defun ach--at-proposal ()
  "Put point in the proposal's body, where its keys are."
  (goto-char (point-min))
  (search-forward "Proposal to ARC")
  (search-forward "arc-x.el"))

(ert-deftest achat-proposal-keys ()
  (ach--with-chat (s b buf)
    (ach--proposal '(:status "accepted" :static "ok" :test "ok"))
    (should (ach--has "▼ Proposal to ARC"))
    (ach--at-proposal)
    (should (eq (key-binding (kbd "RET")) #'arc-chat-proposal-diff))
    (should (eq (key-binding "a") #'arc-chat-proposal-approve))
    (should (eq (key-binding "A") #'arc-chat-proposal-apply))))

(ert-deftest ach-a-gating-proposal-offers-only-the-diff ()
  (ach--with-chat (s b buf)
    (ach--proposal '(:status "gating" :stage "static"))
    (should (ach--has "gating (static)"))
    (should (ach--has "\\[RET\\] view diff"))
    (should-not (ach--has "\\[A\\]"))))

(ert-deftest ach-an-accepted-proposal-offers-apply ()
  (ach--with-chat (s b buf)
    (ach--proposal '(:status "accepted" :static "ok" :test "ok"))
    (should (ach--has "\\[A\\] apply \\+ reload"))
    (ach--at-proposal)
    (call-interactively (key-binding "A"))
    (should (equal ach--acts '(apply)))))

(ert-deftest ach-a-needs-you-proposal-offers-approve-not-apply ()
  (ach--with-chat (s b buf)
    (ach--proposal '(:status "needs-you" :static "ok" :test "ok"))
    (should (ach--has "\\[a\\]pprove"))
    (should-not (ach--has "\\[A\\]"))
    (ach--at-proposal)
    (should-error (call-interactively (key-binding "A")) :type 'user-error)
    (should-not ach--acts)))

(ert-deftest ach-an-approved-proposal-offers-apply ()
  (ach--with-chat (s b buf)
    (ach--proposal '(:status "needs-you" :static "ok" :test "ok") :approved t)
    (should (ach--has "\\[A\\] apply"))
    (should-not (ach--has "\\[a\\]pprove"))))

(ert-deftest ach-a-superseded-proposal-offers-nothing ()
  (ach--with-chat (s b buf)
    (ach--proposal '(:status "accepted") :superseded t)
    (should (ach--has "superseded by a newer proposal"))
    (should-not (ach--has "\\[A\\]"))
    (ach--at-proposal)
    (should-error (call-interactively (key-binding "A")) :type 'user-error)
    (should-not ach--acts)))

(ert-deftest ach-an-applied-proposal-shows-its-commit ()
  (ach--with-chat (s b buf)
    (ach--proposal '(:status "accepted") :applied "abc123")
    (should (ach--has "✓ applied as abc123"))
    (should-not (ach--has "\\[A\\]"))))

(ert-deftest ach-ret-on-a-proposal-asks-for-the-diff ()
  (ach--with-chat (s b buf)
    (ach--proposal '(:status "accepted"))
    (ach--at-proposal)
    (call-interactively (key-binding (kbd "RET")))
    (should (equal ach--acts '(diff)))))

(ert-deftest ach-a-retrieval-verdict-shows-the-score ()
  (ach--with-chat (s b buf)
    (ach--proposal '(:status "accepted" :static "ok" :test "ok"
                     :before (0.5406) :after (0.5412)))
    (should (ach--has "score 0.5406 -> 0.5412"))))

;;;; The mode and the prompt

(ert-deftest achat-public-surface ()
  (dolist (f '(arc-chat-open arc-chat-buffer arc-chat-draft-p
               arc-chat--proposal-applicable-p arc-chat--render
               arc-chat-send arc-chat-cancel arc-chat-steer arc-chat-toggle
               arc-chat-allow arc-chat-always arc-chat-deny
               arc-chat-conflict-keep arc-chat-conflict-take arc-chat-conflict-diff
               arc-chat-proposal-diff arc-chat-proposal-approve arc-chat-proposal-apply
               arc-chat-send-region arc-chat-mode))
    (should (fboundp f)))
  (should (boundp 'arc-chat-before-send-hook))
  (ach--with-chat (s b buf)
    (should (eq major-mode 'arc-chat-mode))
    (should (eq (current-local-map) arc-chat-mode-map))
    (should (eq (key-binding (kbd "M-RET")) #'arc-chat-steer))
    (should (eq (key-binding (kbd "C-c C-c")) #'arc-chat-cancel))
    (should (eq (key-binding (kbd "RET")) #'arc-chat-send))))

(ert-deftest achat-the-prompt-names-the-backend ()
  (should (equal (arc-chat--prompt "claude") "Claude> "))
  (should (equal (arc-chat--prompt "pi") "Pi> "))
  (ach--with-chat (s b buf)
    (should (string-suffix-p "\n\nTest> " (ach--text)))
    (should (equal (ach--transcript) "Test> "))))

(ert-deftest achat-submit-calls-session-send ()
  (ach--with-chat (s b buf)
    (setf (arc-session-status s) 'idle)
    (goto-char (point-max))
    (insert "  do the thing \n")
    (let ((sent nil))
      (cl-letf* ((orig (symbol-function 'arc-session-send))
                 ((symbol-function 'arc-session-send)
                  (lambda (session text)
                    (push (list session text (ach--input)) sent)
                    (funcall orig session text))))
        (call-interactively (key-binding (kbd "RET"))))
      ;; Sent trimmed, once, with the prompt already cleared.
      (should (equal sent (list (list s "do the thing" ""))))
      (should (equal (arc-test-backend-methods b 'prompt) (list (list s "do the thing"))))
      (should (equal (ring-ref comint-input-ring 0) "do the thing")))))

(ert-deftest achat-user-entry-drawn-once ()
  (ach--with-chat (s b buf)
    (setf (arc-session-status s) 'idle)
    ;; Typed at the prompt.
    (goto-char (point-max))
    (insert "typed one")
    (arc-chat-send)
    (should (= (ach--count "Test> typed one\n") 1))
    ;; Sent by the crew, never through the prompt; queued while working.
    (arc-session-send s "crew nudge")
    (should (= (ach--count "crew nudge") 0))
    (arc-session-turn-ended s "end_turn")
    (should (= (ach--count "Test> crew nudge\n") 1))
    ;; Sent while idle by the crew.
    (arc-session-turn-ended s "end_turn")
    (arc-session-send s "direct")
    (should (= (ach--count "Test> direct\n") 1))
    ;; The echo is comint's: prompt face, input face, then the hidden marker.
    (goto-char (point-min))
    (search-forward "Test> typed one")
    (should (equal (get-text-property (match-beginning 0) 'font-lock-face)
                   '(comint-highlight-prompt comint-highlight-prompt)))
    (should (eq (get-text-property (- (point) 1) 'font-lock-face) 'comint-highlight-input))
    (should (looking-at "\n<arc-shell-end-of-prompt>\n"))
    (should (get-text-property (1+ (point)) 'invisible))
    (should (get-text-property (1+ (point)) 'arc-shell--marker))
    ;; The live prompt is still last, and empty.
    (should (string-suffix-p "Test> " (ach--text)))
    (should (equal (ach--input) ""))))

(ert-deftest achat-an-updated-user-entry-redraws-in-place ()
  ;; A `session/load' replay grows a user entry chunk by chunk.
  (ach--with-chat (s b buf)
    (let ((e (arc-session-add-entry s '(:type user :text "hel"))))
      (arc-session-add-entry s '(:type agent :text "reply"))
      (arc-session-update-entry s (plist-get e :id) '(:text "hello"))
      (should (= (ach--count "Test> ") 2))
      (should (string-match-p "\\`Test> hello\n<arc-shell-end-of-prompt>\nreply" (ach--transcript))))))

(ert-deftest achat-busy-follows-status ()
  (ach--with-chat (s b buf)
    (let ((finished 0))
      (add-hook 'arc-shell-finish-output-hook (lambda () (cl-incf finished)) nil t)
      (should-not (arc-shell-busy))
      (arc-session-set-status s 'working)
      (should (arc-shell-busy))
      (should (= finished 0))
      (arc-session-set-status s 'needs-you)
      (should-not (arc-shell-busy))
      (should (= finished 1))
      (arc-session-set-status s 'working)
      (should (arc-shell-busy))
      (arc-session-set-status s 'idle)
      (should-not (arc-shell-busy))
      (should (= finished 2))
      ;; One live prompt, at the end.
      (should (= (ach--count "Test> ") 1))
      (should (string-suffix-p "Test> " (ach--text))))))

(ert-deftest achat-a-chat-opened-mid-turn-is-busy ()
  (let ((arc-session-events-functions nil)
        (arc-shell-root-path ach--shell-root)
        (b (make-arc-test-backend)))
    (let* ((s (arc-session-create b "/proj" "mid"))
           (_ (arc-session-set-status s 'working))
           (buf (arc-chat-open s)))
      (unwind-protect (with-current-buffer buf (should (arc-shell-busy)))
        (kill-buffer buf)))))

(ert-deftest achat-draft-survives-stream ()
  (ach--with-chat (s b buf)
    (setf (arc-session-status s) 'idle)
    (goto-char (point-max))
    (insert "sent")
    (arc-chat-send)
    (goto-char (point-max))
    (insert "half a thought")
    (backward-char 7)
    (let ((from-end (- (point-max) (point)))
          (e (arc-session-add-entry s '(:type agent :text "a"))))
      (dotimes (i 20)
        (arc-session-update-entry s (plist-get e :id)
                                  (list :text (make-string (+ 2 i) ?a))))
      (arc-session-add-entry s '(:type tool :title "Read" :kind "read" :status "pending"))
      (should (equal (ach--input) "half a thought"))
      (should (= (- (point-max) (point)) from-end))
      (should (arc-chat-draft-p s))
      (should (equal (arc-test-backend-methods b 'prompt) (list (list s "sent"))))
      (should (string-match-p (concat (make-string 21 ?a) "\n") (ach--text))))))

(ert-deftest achat-before-send-hook-runs ()
  (ach--with-chat (s b buf)
    (setf (arc-session-status s) 'idle)
    (let* ((seen nil)
           (arc-chat-before-send-hook
            (list (lambda ()
                    (push (list (current-buffer)
                                (arc-test-backend-methods b 'prompt))
                          seen)))))
      (goto-char (point-max))
      (insert "go")
      (arc-chat-send)
      (should (equal seen (list (list buf nil))))
      (should (equal (arc-test-backend-methods b 'prompt) (list (list s "go")))))))

(ert-deftest achat-steer-takes-the-prompt ()
  (ach--with-chat (s b buf)
    (setf (arc-test-backend-can-steer b) t)
    (arc-session-set-status s 'working)
    (goto-char (point-max))
    (insert "do this instead")
    (call-interactively (key-binding (kbd "M-RET")))
    (should (equal (arc-test-backend-methods b 'steer) (list (list s "do this instead"))))
    (should (equal (ach--input) ""))
    (should (= (ach--count "Test> do this instead\n") 1))))

(defmacro achat--in-file (lines &rest body)
  "Run BODY in a file buffer holding LINES, inside the session's project.
Binds `s', `b' and `buf' as `ach--with-chat' does."
  (declare (indent 1))
  `(ach--with-chat (s b buf)
     (let* ((dir (make-temp-file "achat-region" t))
            (file (expand-file-name "a.el" dir)))
       (setf (arc-session-project s) (file-name-as-directory dir))
       (unwind-protect
           (with-current-buffer (find-file-noselect file)
             (insert (mapconcat #'identity ,lines "\n") "\n")
             (unwind-protect (progn ,@body)
               (set-buffer-modified-p nil)
               (kill-buffer)))
         (delete-directory dir t)))))

(ert-deftest achat-send-region ()
  (achat--in-file (mapcar (lambda (i) (format "line%d" i)) (number-sequence 1 7))
    (arc-chat-send-region (point-min) (point-max))
    (with-current-buffer buf
      (should (equal (ach--input)
                     (concat "\n\na.el:1-7\n\n"
                             "   1: line1\n   2: line2\n   3: line3\n"
                             "   4: line4\n   5: line5\n\n   [ Expand... ]")))
      ;; The label is a link that opens the file.
      (let ((pos (+ (arc-chat--input-start) 2)))
        (should (eq (get-text-property pos 'font-lock-face) 'arc-link))
        (should (lookup-key (get-text-property pos 'keymap) (kbd "RET"))))
      (should-not (arc-test-backend-methods b 'prompt)))))

(ert-deftest achat-send-region-needs-a-region ()
  ;; With no active region, "r" would read a stale mark: point and mark
  ;; on the empty last line gave "a.el:3-2".
  (achat--in-file '("one" "two")
    (goto-char (point-max))
    (push-mark (point-max) t)
    (should-error (call-interactively #'arc-chat-send-region) :type 'user-error)
    (with-current-buffer buf (should (equal (ach--input) "")))))

(ert-deftest achat-send-region-one-line-keeps-its-faces ()
  (achat--in-file '("one" "two")
    (put-text-property 1 4 'face 'bold)
    (arc-chat-send-region 1 4)
    (with-current-buffer buf
      (should (equal (ach--input) "\n\na.el:1\n\none"))
      (should (eq (get-text-property (- (point-max) 2) 'face) 'bold)))))

(defun achat--undo ()
  "Undo once, as a command would, after the command loop's boundary."
  (undo-boundary)
  (let ((last-command nil)) (undo))
  (undo-boundary))

(ert-deftest achat-undo-touches-only-the-prompt ()
  (ach--with-chat (s b buf)
    (goto-char (point-max))
    (undo-boundary)
    (insert "abc")
    (undo-boundary)
    (let ((e (arc-session-add-entry s '(:type agent :text "streamed"))))
      (arc-session-update-entry s (plist-get e :id) '(:text "streamed reply text")))
    (achat--undo)
    (should (equal (ach--input) ""))
    (should (equal (ach--transcript) "streamed reply text\n\nTest> "))))

(ert-deftest achat-undo-chain-survives-redraws ()
  ;; As agent-shell: a redraw leaves the input as one undoable insertion,
  ;; and undo never reaches the transcript.
  (ach--with-chat (s b buf)
    (let ((e (arc-session-add-entry s '(:type agent :text "r"))))
      (goto-char (point-max))
      (dolist (part '("abc" "def" "ghi"))
        (undo-boundary)
        (insert part))
      (achat--undo)
      (should (equal (ach--input) "abcdef"))
      (arc-session-update-entry s (plist-get e :id) '(:text "r1"))
      (achat--undo)
      (should (equal (ach--input) ""))
      (dolist (part '("xyz" "uvw"))
        (undo-boundary)
        (insert part))
      (achat--undo)
      (should (equal (ach--input) "xyz"))
      (arc-session-update-entry s (plist-get e :id) '(:text "r2"))
      (achat--undo)
      (should (equal (ach--input) ""))
      (should (equal (ach--transcript) "r2\n\nTest> ")))))

(ert-deftest achat-undo-after-clear-keeps-it-clear ()
  (ach--with-chat (s b buf)
    (arc-session-add-entry s '(:type agent :text "old reply"))
    (arc-session-set-status s 'idle)
    (goto-char (point-max))
    (insert "clear")
    (arc-chat-send)
    (undo-boundary)
    (insert "x")
    (achat--undo)
    (should-not (string-match-p "old reply" (ach--text)))
    (should (equal (ach--input) ""))))

(ert-deftest achat-a-long-region-is-sent-whole ()
  (achat--in-file (mapcar (lambda (i) (format "line%d" i)) (number-sequence 1 7))
    (arc-chat-send-region (point-min) (point-max))
    (with-current-buffer buf
      (arc-session-set-status s 'idle)
      (arc-chat-send)
      (let ((sent (cadr (car (arc-test-backend-methods b 'prompt)))))
        (should (string-match-p "   7: line7" sent))
        (should-not (string-match-p "\\[ Expand" sent))))))

(ert-deftest achat-builtins-while-idle ()
  (ach--with-chat (s b buf)
    (arc-session-set-status s 'idle)
    (dolist (input '("help" "config"))
      (goto-char (point-max))
      (insert input)
      (arc-chat-send)
      (should (equal (ach--input) ""))
      (should (string-suffix-p "Test> " (ach--text))))
    (should (string-match-p "arc-chat" (ach--text)))
    (should-not (arc-test-backend-methods b 'prompt))
    (should-not (arc-session-entries s))))

(ert-deftest achat-clear-while-idle ()
  (ach--with-chat (s b buf)
    (let ((e (arc-session-add-entry s '(:type agent :text "old reply"))))
      (arc-session-set-status s 'idle)
      (goto-char (point-max))
      (insert "clear")
      (arc-chat-send)
      (should-not (string-match-p "old reply" (ach--text)))
      (should-not (arc-test-backend-methods b 'prompt))
      (should (= (length (arc-session-entries s)) 1))
      ;; An update to an entry no longer shown is drawn anew, above the prompt.
      (arc-session-update-entry s (plist-get e :id) '(:text "old reply, grown"))
      (should (string-match-p "old reply, grown\n\nTest> \\'" (ach--text))))))

(ert-deftest achat-help-while-busy-queues ()
  (ach--with-chat (s b buf)
    (arc-session-set-status s 'working)
    (goto-char (point-max))
    (insert "help")
    (arc-chat-send)
    (should (equal (arc-session-queue s) '("help")))
    (should (equal (ach--input) ""))))

;;;; Drawing as agent-shell does

(ert-deftest achat-long-stream-batched ()
  ;; Review Focus 2: 2,000 chunks are drawn in a few batches, not one
  ;; render each, and the text is the chunks joined.
  (ach--with-chat (s b buf)
    (let* ((arc-chat--stream-render-interval 0.05)
           (renders 0)
           (orig (symbol-function 'arc-chat--render-chunk))
           (chunks (mapcar (lambda (i) (format "word%d " i)) (number-sequence 1 2000)))
           (start (float-time)))
      (cl-letf (((symbol-function 'arc-chat--render-chunk)
                 (lambda (chunk) (cl-incf renders) (funcall orig chunk))))
        (let ((e (arc-session-add-entry s (list :type 'agent :text (car chunks))))
              (text (car chunks)))
          (dolist (chunk (cdr chunks))
            (setq text (concat text chunk))
            (arc-session-update-entry s (plist-get e :id) (list :text text)))
          (arc-test-wait-until (lambda () (not arc-chat--stream-pending)) 5)))
      (should (< (- (float-time) start) 2))
      (should (< renders 10))
      (should (string-prefix-p (string-trim (apply #'concat chunks)) (ach--transcript))))))

(ert-deftest achat-unclosed-fence ()
  ;; Review Focus 3: a fence still open mid-stream draws without error,
  ;; and renders as a code block once it closes.
  (ach--with-chat (s b buf)
    (let ((errors nil))
      (cl-letf (((symbol-function 'message)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) errors))))
        (let ((e (arc-session-add-entry s '(:type agent :text "Code:\n\n```elisp\n(defun f ()"))))
          (arc-session-update-entry s (plist-get e :id)
                                    '(:text "Code:\n\n```elisp\n(defun f ()\n  1)"))
          (arc-session-update-entry s (plist-get e :id)
                                    '(:text "Code:\n\n```elisp\n(defun f ()\n  1)\n```\nafter"))))
      (should-not (cl-some (lambda (m) (string-prefix-p "arc-chat" m)) errors))
      (let ((text (ach--transcript)))
        (should-not (string-match-p "```" text))
        (should (string-match-p "elisp ⧉" text))
        (should (string-match-p "(defun f ()\n  1)" text))
        (should (string-match-p "after" text))))))

(ert-deftest achat-reopen-300-entries ()
  ;; Review Focus 4: a chat opened on a session that has entries draws
  ;; each once, in order, ...
  (let ((arc-session-events-functions nil)
        (arc-shell-root-path ach--shell-root)
        (b (make-arc-test-backend)))
    (let ((s (arc-session-create b "/proj" "many")))
      (setf (arc-session-status s) 'idle)
      (dotimes (i 75)
        (arc-session-add-entry s (list :type 'user :text (format "ask %d" i)))
        (arc-session-add-entry s (list :type 'thought :text (format "think %d" i)))
        (arc-session-add-entry s (list :type 'tool :toolCallId (format "c%d" i)
                                       :title (format "Read f%d.el" i) :kind "read"
                                       :status "completed"))
        (arc-session-add-entry s (list :type 'agent :text (format "answer %d" i))))
      (should (= (length (arc-session-entries s)) 300))
      (let ((buf (arc-chat-open s)))
        (unwind-protect
            (with-current-buffer buf
              (let ((pos (point-min)))
                (dotimes (i 75)
                  (dolist (text (list (format "Test> ask %d\n" i) (format "f%d.el" i)
                                      (format "answer %d\n" i)))
                    (should (= (ach--count text) 1))
                    (goto-char pos)
                    (should (search-forward text nil t))
                    (setq pos (point))))))
          (kill-buffer buf)))))
  ;; ... and draws as a live run does.
  (require 'arc-chat-parity)
  (dolist (name '("tools" "message" "thought" "plan"))
    (let ((golden (arc-chat-parity-read-golden name))
          (actual (arc-chat-parity-arc name :reopen t)))
      (should (equal (plist-get actual :text) (plist-get golden :text)))
      (should (equal (plist-get actual :faces) (plist-get golden :faces)))
      (should (equal (plist-get actual :invisible) (plist-get golden :invisible))))))

(ert-deftest achat-conflict-keys ()
  (ach--with-chat (s b buf)
    (let* ((choices nil)
           (e (arc-session-add-entry
               s (list :type 'conflict :path "/proj/a.txt" :incoming "theirs\n"
                       :resolve (lambda (choice) (push choice choices))))))
      (should (string-match-p "File Conflict" (ach--text)))
      (should (string-match-p (regexp-quote "[ Keep mine (k) ] [ Take theirs (t) ] [ Diff (d) ]")
                              (ach--text)))
      (goto-char (text-property-any (point-min) (point-max) 'arc-entry-id (plist-get e :id)))
      (should (eq (key-binding "k") #'arc-chat-conflict-keep))
      (should (eq (key-binding "t") #'arc-chat-conflict-take))
      (should (eq (key-binding "d") #'arc-chat-conflict-diff))
      (call-interactively (key-binding "d"))
      (should (equal choices '(diff)))
      ;; The person's answer is the backend's to record; once it is, the
      ;; keys go.
      (arc-session-update-entry s (plist-get e :id) '(:answer take))
      (should (string-match-p "✓ /proj/a.txt (take)" (ach--text)))
      (should-not (get-text-property
                   (text-property-any (point-min) (point-max) 'arc-entry-id (plist-get e :id))
                   'keymap)))))

(defun achat--replay-scenario (name)
  "Return a scenario file that replays scenario NAME's turn on `session/load'."
  (let* ((scenario (with-temp-buffer
                     (insert-file-contents (arc-chat-parity-scenario-file name))
                     (read (current-buffer))))
         (updates (cl-loop for step in (car (plist-get scenario :turns))
                           when (eq (car step) :update) collect (cadr step)))
         (file (make-temp-file "achat-replay" nil ".eld")))
    (with-temp-file file
      (prin1 (list :capabilities '(:loadSession t)
                   :load-updates
                   (cons (list :sessionUpdate "user_message_chunk"
                               :content (list :type "text" :text (plist-get scenario :prompt)))
                         updates))
             (current-buffer)))
    file))

(ert-deftest achat-load-replay-matches-live ()
  ;; A session resumed through `session/load' draws as agent-shell's does:
  ;; its load steps, "Resuming session", and the replayed prompt drawn as
  ;; agent-shell draws one.
  (require 'arc-chat-parity)
  (let ((golden (arc-chat-parity-read-golden "load"))
        (replay (arc-chat-parity-arc "load")))
    (should (string-match-p "Loading session SID\\.\\.\\." (plist-get replay :text)))
    (should (equal (plist-get replay :text) (plist-get golden :text)))
    (should (equal (plist-get replay :faces) (plist-get golden :faces)))
    (should (equal (plist-get replay :invisible) (plist-get golden :invisible)))))

(ert-deftest achat-image-cached ()
  (require 'arc-chat-parity)
  (let* ((arc-session-directory (make-temp-file "achat-sessions" t))
         (scenario (with-temp-buffer
                     (insert-file-contents (arc-chat-parity-scenario-file "image"))
                     (read (current-buffer))))
         ;; The second step of its one turn: (:update (... :content IMAGE)).
         (image (plist-get (cadr (nth 1 (car (plist-get scenario :turns)))) :content))
         (file (expand-file-name (format "images/%s.png" (md5 (plist-get image :data)))
                                 arc-session-directory)))
    (unwind-protect
        (ach--with-chat (s b buf)
          (arc-session-add-entry s (list :type 'agent :text "Here it is:\n"
                                         :content (list '(:type "text" :text "Here it is:\n")
                                                        image)))
          (should (file-exists-p file))
          (should (string-match-p (regexp-quote file) (ach--text)))
          (should (equal (arc-chat--image-directory)
                         (file-name-as-directory
                          (expand-file-name "images" arc-session-directory)))))
      (delete-directory arc-session-directory t))))

(ert-deftest achat-stop-reason-line ()
  (ach--with-chat (s b buf)
    (dolist (case '(("refusal" . "Refused") ("cancelled" . "Cancelled")
                    ("max_tokens" . "Max token limit reached")))
      (arc-session-send s "go")
      (arc-session-turn-ended s (car case))
      (should (= (ach--count (cdr case)) 1))
      ;; Ending the session after the turn draws no second line.
      (arc-session-set-status s 'done)
      (should (= (ach--count (cdr case)) 1))
      (setf (arc-session-status s) 'idle))
    (arc-session-send s "go")
    (arc-session-turn-ended s "end_turn")
    (should (= (ach--count "Finished") 0))))

(ert-deftest achat-resume-lists-options-before-history ()
  ;; A `session/load' reply's modes are known at Ready, so they are listed
  ;; above the replayed conversation, as agent-shell lists them.
  (require 'arc-chat-parity)
  (let* ((file (achat--replay-scenario "message"))
         (scenario (with-temp-buffer (insert-file-contents file) (read (current-buffer)))))
    (with-temp-file file
      (prin1 (plist-put scenario :load-result
                        '(:modes (:currentModeId "default"
                                  :availableModes [(:id "default" :name "Default")])))
             (current-buffer)))
    (let ((text (plist-get (arc-chat-parity-arc "message" :file file :resume t) :text)))
      (should (string-match-p "▶ Available modes\n\nDefault (id: default)\n\n  Available /commands\n\nFake> Show me"
                              text)))))

(ert-deftest achat-options-are-listed-once ()
  ;; As agent-shell: modes that change after Ready show in the header,
  ;; and the bootstrap block keeps what it listed.
  (ach--with-chat (s b buf)
    (setf (arc-session-modes s) '(:availableModes [(:id "plan" :name "Plan")]))
    (arc-session-info-changed s)
    (should-not (string-match-p "Available modes" (ach--text)))
    (setf (arc-session-commands s) [(:name "init" :description "Write it")])
    (arc-session-info-changed s)
    (should (string-match-p "▶ Available /commands\n\n/init\nWrite it" (ach--text)))))

(ert-deftest achat-startup-steps-drawn-as-they-come ()
  (let ((arc-session-events-functions nil)
        (arc-shell-root-path ach--shell-root)
        (b (make-arc-test-backend)))
    (let* ((s (arc-session-create b "/proj" "steps"))
           (buf (arc-chat-open s)))
      (unwind-protect
          (with-current-buffer buf
            (should-not (string-match-p "Starting agent" (ach--text)))
            (arc-session-startup-step s '(:step "Creating client..."))
            (should (string-match-p "◔ Starting agent\n\nCreating client...\n\nTest> \\'"
                                    (ach--text)))
            (arc-session-startup-step s '(:step "Initializing..."))
            (should (string-match-p "Creating client...\n\nInitializing...\n\nTest> \\'"
                                    (ach--text)))
            ;; A failed start does not say Ready, and its notice shows.
            (arc-session-add-entry s '(:type notice :text "boom"
                                       :error (:code 1 :message "boom")))
            (arc-session-set-status s 'failed)
            (should-not (string-match-p "Ready" (ach--text)))
            (should (string-match-p "Error (1)" (ach--text))))
        (kill-buffer buf)))))

(defun achat--replayed-session (backend capabilities)
  "Return an idle session on BACKEND resumed from three replayed turns.
CAPABILITIES are the agent's, as its startup reported them."
  (let ((s (arc-session-create backend "/proj" "resumed")))
    (dolist (step `((:capabilities ,capabilities) (:loading "fake-1")
                    (:resumed "fake-1") (:ready t)))
      (arc-session-startup-step s step))
    (dotimes (i 3)
      (arc-session-add-entry s (list :type 'user :text (format "ask %d" i) :replayed t))
      (arc-session-add-entry s (list :type 'agent :text (format "answer %d" i) :replayed t)))
    (setf (arc-session-status s) 'idle)
    s))

(ert-deftest achat-restore-verbosity ()
  ;; As agent-shell's restore verbosity, over the same three turns.
  (dolist (case '((minimal (:loadSession t :sessionCapabilities (:resume nil)) () nil)
                  (minimal (:loadSession t) (0 2) "first and last only")
                  (last (:loadSession t) (2) "last only")
                  (first-last (:loadSession t) (0 2) "first and last only")
                  (full (:loadSession t) (0 1 2) nil)))
    (pcase-let ((`(,verbosity ,capabilities ,shown ,note) case))
      (let* ((arc-session-events-functions nil)
             (arc-shell-root-path ach--shell-root)
             (arc-chat-session-restore-verbosity verbosity)
             (s (achat--replayed-session (make-arc-test-backend) capabilities))
             (buf (arc-chat-open s)))
        (unwind-protect
            (with-current-buffer buf
              (dotimes (i 3)
                (should (eq (and (memq i shown) t)
                            (and (string-match-p (format "answer %d" i) (ach--text)) t))))
              (should (eq (and note t)
                          (and (string-match-p "truncated history" (ach--text)) t)))
              (when note (should (string-match-p note (ach--text)))))
          (kill-buffer buf))))))

;;;; Header, keymap and session settings

(ert-deftest achat-header-text ()
  ;; The usage scenario's header: mode, project and context used.
  (require 'arc-chat-parity)
  (should (equal (plist-get (arc-chat-parity-arc "usage") :header)
                 (plist-get (arc-chat-parity-read-golden "usage") :header))))

(defun achat--select (id name category current values)
  "Return a `select' config option plist with VALUES, (VALUE . NAME) pairs."
  (list :id id :name name :category category :type "select" :currentValue current
        :options (vconcat (mapcar (lambda (v) (list :value (car v) :name (cdr v))) values))))

(ert-deftest achat-header-parts ()
  ;; Every part of agent-shell's text header, in its order.
  (ach--with-chat (s b buf)
    (setf (arc-session-backend-id s) "sid-1"
          (arc-session-modes s) '(:currentModeId "plan"
                                  :availableModes [(:id "default" :name "Default")
                                                   (:id "plan" :name "Plan")])
          (arc-session-config-options s)
          (list (achat--select "model" "Model" "model" "sonnet"
                               '(("sonnet" . "Sonnet") ("opus" . "Opus")))
                (achat--select "effort" "Effort" "thought_level" "high"
                               '(("low" . "Low") ("high" . "High")))
                (achat--select "speed" "Speed" "speed" "fast" '(("fast" . "Fast"))))
          (arc-session-usage s) '(:used 68000 :size 1000000
                                  :cost (:amount 0.4237 :currency "USD")))
    (let ((arc-show-session-id t)
          (arc-show-cost-indicator t))
      (arc-chat--update-header)
      (should (equal (substring-no-properties header-line-format)
                     " Test ➤ Sonnet ➤ High ➤ Plan (+1) ➤ proj ➤ sid-1 ➤ 68k/1m (7%%) ➤ $0.43"))
      ;; Model, thought level, mode and the count open menus on a click.
      (dolist (label '("Sonnet" "High" "Plan" "(+1)"))
        (let ((map (get-text-property (string-search label header-line-format)
                                      'local-map header-line-format)))
          (should (keymapp (keymap-lookup map "<header-line> <mouse-1>")))))
      (should (string-match-p "C-c C-v"
                              (get-text-property (string-search "Sonnet" header-line-format)
                                                 'help-echo header-line-format)))
      ;; While the agent works, the busy frame ends the header.
      (setq arc-chat--heartbeat '((:status . busy) (:value . 1)))
      (arc-chat--update-header)
      (should (string-suffix-p "$0.43 ░░  " header-line-format)))))

(ert-deftest achat-heartbeat-follows-status ()
  ;; The busy indicator runs while the session works and stops after.
  (ach--with-chat (s b buf)
    (arc-session-send s "go")
    (should (timerp (map-elt arc-chat--heartbeat :heartbeat-timer)))
    (arc-session-turn-ended s "end_turn")
    (should-not (map-elt arc-chat--heartbeat :heartbeat-timer))
    (should (eq (map-elt arc-chat--heartbeat :status) 'ended))
    (arc-session-send s "go")
    (let ((timer (map-elt arc-chat--heartbeat :heartbeat-timer)))
      (kill-buffer buf)
      (should-not (memq timer timer-list)))))

(ert-deftest achat-keymap-complete ()
  ;; The spec's keymap table.  Motion (n, p, TAB, <backtab>, C-M-u) is
  ;; checked by `achat-motion-next-item'; C-c C-p is Task 8's.
  (dolist (binding '(("r" . arc-chat-quote-region)
                     ("+" . arc-chat-image-scale-increase)
                     ("-" . arc-chat-image-scale-decrease)
                     ("0" . arc-chat-image-scale-reset)
                     ("C-<tab>" . arc-chat-cycle-mode)
                     ("C-c C-m" . arc-chat-set-mode)
                     ("C-c C-v" . arc-chat-set-model)
                     ("C-c C-t" . arc-chat-set-thought-level)
                     ("C-c C-s" . arc-chat-set-config-option)
                     ("C-c C-o" . arc-chat-other-buffer)
                     ("C-c C-c" . arc-chat-cancel)
                     ("<remap> <comint-send-input>" . arc-chat-send)
                     ("M-RET" . arc-chat-steer)
                     ("M-<return>" . arc-chat-steer)))
    (should (eq (keymap-lookup arc-chat-mode-map (car binding)) (cdr binding))))
  (should (eq arc-markdown-image-scale-increase-command #'arc-chat-image-scale-increase)))

(ert-deftest achat-single-keys-type-at-the-prompt ()
  ;; At the prompt the single-letter keys type; in the transcript they act.
  (ach--with-chat (s b buf)
    (arc-session-add-entry s '(:type agent :text "quote me"))
    ;; Keyboard macros run in the selected window's buffer.
    (switch-to-buffer buf)
    (goto-char (point-max))
    (execute-kbd-macro "r+0")
    (should (equal (ach--input) "r+0"))
    (let ((inhibit-read-only t)) (delete-region (arc-chat--input-start) (point-max)))
    (goto-char (point-min))
    (search-forward "quote me")
    (transient-mark-mode 1)
    (set-mark (match-beginning 0))
    (activate-mark)
    (execute-kbd-macro "r")
    (should (= (point) (point-max)))
    (should (equal (ach--input) "\n\n> quote me\n\n"))))

(defmacro achat--with-agent (scenario vars &rest body)
  "Run BODY in a chat whose session runs the fake agent on SCENARIO.
VARS is (SESSION LOG): the session, started and idle, and the file the
agent logs what it receives to."
  (declare (indent 2))
  `(let* ((arc-session-events-functions nil)
          (arc-shell-root-path ach--shell-root)
          (arc-chat--stream-render-interval nil)
          (tmp (make-temp-file "achat-agent" t))
          (arc-session-directory (expand-file-name "sessions" tmp))
          (,(cadr vars) (expand-file-name "fake.log" tmp))
          (backend (make-arc-acp-backend
                    :name "fake"
                    :command (arc-test-fake-agent (arc-chat-parity-scenario-file ,scenario)
                                                  ,(cadr vars))))
          (,(car vars) (arc-session-create backend tmp "t"))
          (chat (arc-chat-open ,(car vars))))
     (unwind-protect
         (with-current-buffer chat
           (arc-backend-start backend ,(car vars))
           (arc-test-wait-until (lambda () (eq (arc-session-status ,(car vars)) 'idle)))
           ,@body)
       (arc-chat-parity--stop-agent ,(car vars))
       (kill-buffer chat)
       (delete-directory tmp t))))

(defun achat--sent (log method)
  "Return the params of the last METHOD request the fake agent logged to LOG."
  (plist-get (car (last (cl-remove-if-not (lambda (m) (equal (plist-get m :method) method))
                                          (arc-test-fake-log log))))
             :params))

(defun achat--header ()
  "Return the chat's header line as shown."
  (arc-chat-parity--batch-mode-line header-line-format))

(defmacro achat--answering (answers &rest body)
  "Run BODY with `completing-read' answering ANSWERS in turn.
An answer is a string prefix: the first candidate it starts is chosen."
  (declare (indent 1))
  `(let ((answers ,answers))
     (cl-letf (((symbol-function 'completing-read)
                (lambda (_prompt collection &rest _)
                  (let ((prefix (pop answers)))
                    (or (seq-find (lambda (c) (string-prefix-p prefix c))
                                  (all-completions "" collection))
                        (error "No candidate for %s" prefix))))))
       ,@body)))

(defmacro achat--echoes (vars &rest body)
  "Run BODY with the car of VARS bound to the messages echoed, newest first."
  (declare (indent 1))
  `(let ((,(car vars) nil))
     (cl-letf* ((orig (symbol-function 'message))
                ((symbol-function 'message)
                 (lambda (fmt &rest args)
                   (when fmt (push (apply #'format-message fmt args) ,(car vars)))
                   (apply orig fmt args))))
       ,@body)))

(ert-deftest achat-set-mode-command ()
  (require 'arc-chat-parity)
  (achat--with-agent "usage" (s log)
    (should (string-prefix-p " Fake ➤ Default ➤ achat-agent" (achat--header)))
    (achat--echoes (echoes)
      (achat--answering '("Plan") (arc-chat-set-mode))
      (arc-test-wait-until (lambda () (equal (arc-backend-mode (arc-session-backend s) s) "plan")))
      (arc-test-wait-until (lambda () (member "Session mode: Plan" echoes)))
      ;; As agent-shell: a set the agent agrees to echoes once.
      (accept-process-output nil 0.2)
      (should (= (cl-count "Session mode: Plan" echoes :test #'equal) 1)))
    (should (equal (plist-get (achat--sent log "session/set_mode") :modeId) "plan"))
    (should (string-prefix-p " Fake ➤ Plan ➤ " (achat--header)))
    ;; Cycling goes on to the next mode, round to the first.
    (arc-chat-cycle-mode)
    (arc-test-wait-until (lambda () (equal (arc-backend-mode (arc-session-backend s) s) "default")))
    (should (string-prefix-p " Fake ➤ Default ➤ " (achat--header)))))

(ert-deftest achat-set-model-command ()
  (require 'arc-chat-parity)
  (achat--with-agent "options" (s log)
    (should (string-prefix-p " Fake ➤ Sonnet ➤ High ➤ " (achat--header)))
    (achat--echoes (echoes)
      (achat--answering '("Opus") (arc-chat-set-model))
      (arc-test-wait-until (lambda () (member "Model: Opus" echoes))))
    (should (equal (arc-session-model s) "opus"))
    (should (equal (achat--sent log "session/set_config_option")
                   '(:sessionId "fake-1" :configId "model" :value "opus")))
    ;; The agent did not echo its options, so the local option follows.
    (should (string-prefix-p " Fake ➤ Opus ➤ High ➤ " (achat--header)))
    (achat--echoes (echoes)
      (achat--answering '("Low") (arc-chat-set-thought-level))
      (arc-test-wait-until (lambda () (member "Thought level: Low" echoes))))
    (should (string-prefix-p " Fake ➤ Opus ➤ Low ➤ " (achat--header)))
    (should (equal (plist-get (achat--sent log "session/set_config_option") :configId) "effort"))
    (achat--echoes (echoes)
      (achat--answering '("Effort" "High") (arc-chat-set-config-option))
      (arc-test-wait-until (lambda () (member "Effort: High" echoes))))
    (should (string-prefix-p " Fake ➤ Opus ➤ High ➤ " (achat--header)))))

(ert-deftest achat-agent-mode-change-echoes ()
  ;; As agent-shell on `current_mode_update': the agent switching mode
  ;; itself echoes once.  The modes listed at start echo nothing.
  (require 'arc-chat-parity)
  (achat--echoes (echoes)
    (achat--with-agent "usage" (s log)
      (should-not (cl-some (lambda (m) (string-prefix-p "Session mode" m)) echoes))
      (goto-char (point-max))
      (insert "Switch mode.")
      (arc-chat-send)
      (arc-test-wait-until (lambda () (eq (arc-session-status s) 'idle)))
      (should (equal (cl-remove-if-not (lambda (m) (string-prefix-p "Session mode" m)) echoes)
                     '("Session mode: Plan"))))))

(ert-deftest achat-refused-set-echoes-nothing ()
  ;; The echo is for a set the agent agreed to.
  (require 'arc-chat-parity)
  (let ((file (make-temp-file "achat-refuse" nil ".eld")))
    (unwind-protect
        (progn
          (with-temp-file file
            (prin1 (list :mode-error '(-32602 "no")
                         :new-result '(:sessionId "fake-1"
                                       :modes (:currentModeId "default"
                                               :availableModes [(:id "default" :name "Default")
                                                                (:id "plan" :name "Plan")])))
                   (current-buffer)))
          (cl-letf (((symbol-function 'arc-chat-parity-scenario-file) (lambda (_) file)))
            (achat--with-agent "refuse" (s log)
              (achat--echoes (echoes)
                (achat--answering '("Plan") (arc-chat-set-mode))
                (arc-test-wait-until (lambda () (achat--sent log "session/set_mode")))
                (accept-process-output nil 0.2)
                (should-not (cl-some (lambda (m) (string-prefix-p "Session mode" m)) echoes))))))
      (delete-file file))))

(ert-deftest achat-other-buffer ()
  (ach--with-chat (s b buf)
    (should-error (arc-chat-other-buffer) :type 'user-error)
    (let ((other (arc-chat-open (arc-session-create b "/proj" "u"))))
      (unwind-protect
          (progn
            (achat--answering (list (buffer-name other)) (arc-chat-other-buffer))
            (should (eq (current-buffer) other)))
        (kill-buffer other)))))

;;;; Yank, busy prompt and copy filter

(defmacro achat--in-project (vars &rest body)
  "Run BODY in a chat on a session in a new git project.
VARS is (SESSION DIRECTORY)."
  (declare (indent 1))
  `(let* ((arc-session-events-functions nil)
          (arc-shell-root-path ach--shell-root)
          (,(cadr vars) (file-name-as-directory (make-temp-file "achat-project" t)))
          (,(car vars) (let ((s (arc-session-create (make-arc-test-backend) ,(cadr vars) "t")))
                         (setf (arc-session-status s) 'idle)
                         s))
          (chat (arc-chat-open ,(car vars))))
     (unwind-protect
         (with-current-buffer chat
           (let ((default-directory ,(cadr vars)))
             (call-process "git" nil nil nil "init" "-q"))
           ,@body)
       (kill-buffer chat)
       (delete-directory ,(cadr vars) t))))

(ert-deftest achat-yank-saves-clipboard-image ()
  ;; As agent-shell-yank-dwim: a clipboard image is saved under the
  ;; project's .arc/screenshots/, which git is told to ignore, and the
  ;; prompt gets an @ mention of it.
  (achat--in-project (s dir)
    (let ((arc-clipboard-image-handlers
           (list (list (cons :command "true")
                       (cons :save (lambda (file) (write-region "png" nil file nil 'silent)))))))
      (cl-letf (((symbol-function 'window-system) (lambda (&rest _) 'x)))
        (goto-char (point-max))
        (arc-chat-yank-dwim))
      (let ((files (directory-files (expand-file-name ".arc/screenshots" dir) t "\\`clipboard-.*\\.png\\'")))
        (should (= (length files) 1))
        (should (equal (ach--input) (concat "\n\n@" (car files)))))
      (should (string-match-p "^/\\.arc/$"
                              (with-temp-buffer
                                (insert-file-contents (expand-file-name ".git/info/exclude" dir))
                                (buffer-string)))))))

(ert-deftest achat-yank-without-an-image-yanks ()
  (achat--in-project (s dir)
    (let ((arc-clipboard-image-handlers
           (list (list (cons :command "true")
                       (cons :save (lambda (_file) (error "No image")))))))
      (kill-new "plain text")
      (cl-letf (((symbol-function 'window-system) (lambda (&rest _) 'x)))
        (goto-char (point-max))
        (arc-chat-yank-dwim))
      (should (equal (ach--input) "plain text"))
      (should (eq (keymap-lookup arc-chat-mode-map "<remap> <yank>") #'arc-chat-yank-dwim)))))

(ert-deftest achat-busy-prompt ()
  ;; While the agent works, the frame is drawn before the prompt's
  ;; chevron: "Test|> ".  It goes when the turn ends.
  (ach--with-chat (s b buf)
    (arc-session-send s "go")
    (map-put! arc-chat--heartbeat :status 'busy)
    (map-put! arc-chat--heartbeat :value 2)
    (arc-chat--animate-busy-prompt)
    (let ((overlay arc-chat--busy-prompt-overlay))
      (should (equal (overlay-get overlay 'before-string) "-"))
      (should (equal (buffer-substring-no-properties (overlay-start overlay) (overlay-end overlay))
                     "> ")))
    (arc-session-turn-ended s "end_turn")
    (should-not arc-chat--busy-prompt-overlay)
    (should-not (cl-some (lambda (o) (overlay-get o 'before-string))
                         (overlays-in (point-min) (point-max))))))

(ert-deftest achat-copy-filter ()
  ;; As agent-shell's copy: no properties, no hidden markers, quotes
  ;; without "> ", and a collapsed fold copied pointing down.
  (ach--with-chat (s b buf)
    (let ((inhibit-read-only t))
      (goto-char (point-min))
      (insert (propertize "▶" 'arc-ui-section 'indicator) " Thought ▶\n"
              "ask" (propertize "<arc-shell-end-of-prompt>" 'arc-shell--marker t)
              " <arc-shell-x>\n"
              (arc-chat--block-quote "quoted\nlines") "\n> kept\n"))
    (let ((copy (filter-buffer-substring (point) (point-min))))
      (should (equal copy "▼ Thought ▶\nask <arc-shell-x>\nquoted\nlines\n> kept\n"))
      (should-not (text-properties-at 0 copy)))))

;;;; Task 7: motion, diff view, queue and completion

(ert-deftest achat-motion-next-item ()
  ;; As agent-shell-next-item: n and p walk the blocks and the prompts,
  ;; and type themselves at the prompt.
  (dolist (binding '(("n" . arc-chat-next-item) ("p" . arc-chat-previous-item)
                     ("TAB" . arc-chat-next-item) ("<backtab>" . arc-chat-previous-item)
                     ("C-M-u" . arc-chat-backward-up-item)))
    (should (eq (keymap-lookup arc-chat-mode-map (car binding)) (cdr binding))))
  (ach--with-chat (s b buf)
    (arc-session-send s "first prompt")
    (arc-session-add-entry s '(:type tool :toolCallId "t1" :title "Run ls" :kind "execute"
                               :status "completed" :rawInput (:command "ls")))
    (arc-session-turn-ended s "end_turn")
    (switch-to-buffer buf)
    (goto-char (point-min))
    (search-forward "Available /commands")
    (let ((stops nil))
      (dotimes (_ 3)
        (execute-kbd-macro "n")
        (push (buffer-substring-no-properties (point) (min (point-max) (+ (point) 12))) stops))
      (setq stops (nreverse stops))
      ;; The submitted prompt's input, the tool call, then the live prompt.
      (should (string-prefix-p "first prompt" (nth 0 stops)))
      (should (string-prefix-p "▶ Ran" (nth 1 stops)))
      (should (= (point) (arc-chat--input-start)))
      (execute-kbd-macro "n")
      (should (equal (ach--input) "n"))
      (let ((inhibit-read-only t)) (delete-region (arc-chat--input-start) (point-max)))
      (goto-char (point-max))
      (forward-line -1)
      (execute-kbd-macro "p")
      (should (string-prefix-p "▶ Ran"
                               (buffer-substring-no-properties (point) (+ (point) 12)))))
    ;; C-M-a moves by block, as agent-shell's `beginning-of-defun-function'.
    (should (eq beginning-of-defun-function #'arc--beginning-of-block))))

(defun achat--diff-permission (session)
  "Ask SESSION's permission to write src/new.el, with its diff."
  (arc-session-request-permission
   session (list :request 'r1 :title "Write src/new.el" :options ach--options
                 :toolCall '(:toolCallId "w1" :title "Write src/new.el" :kind "edit"
                             :content [(:type "diff" :path "/proj/src/new.el"
                                        :oldText "old\n" :newText "new\n")]))))

(ert-deftest achat-diff-view-accept-answers ()
  ;; v on the card opens agent-shell's diff buffer; y there answers allow.
  (ach--with-chat (s b buf)
    (arc-session-set-status s 'working)
    (achat--diff-permission s)
    (goto-char (point-min))
    (search-forward "View (v)")
    (should (eq (key-binding "v") #'arc-chat-diff-view))
    (call-interactively #'arc-chat-diff-view)
    (let ((diff (current-buffer)))
      (should (derived-mode-p 'arc-diff-mode))
      (should (string-match-p "^-old$" (buffer-substring-no-properties (point-min) (point-max))))
      (should (string-match-p "^\\+new$" (buffer-substring-no-properties (point-min) (point-max))))
      (should (string-match-p "new.el" (format "%s" header-line-format)))
      (should (eq (key-binding "y") #'arc-diff-accept-all))
      (call-interactively #'arc-diff-accept-all)
      (should-not (buffer-live-p diff)))
    (should (equal (cddr (car (arc-test-backend-methods b 'answer))) '(allow)))
    (with-current-buffer buf
      (should-not (string-match-p "Tool Permission" (ach--text))))))

(ert-deftest achat-diff-view-reject-denies-and-cancels ()
  (ach--with-chat (s b buf)
    (arc-session-set-status s 'working)
    (achat--diff-permission s)
    (goto-char (point-min))
    (search-forward "View (v)")
    (call-interactively #'arc-chat-diff-view)
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
      (call-interactively #'arc-diff-reject-all))
    (should (equal (cddr (car (arc-test-backend-methods b 'answer))) '(deny)))
    (should (arc-test-backend-methods b 'cancel))))

(ert-deftest achat-diff-view-acts-at-point ()
  ;; Point on a tool call's block shows that call's diff, not the pending card's.
  (ach--with-chat (s b buf)
    (arc-session-set-status s 'working)
    (arc-session-add-entry s '(:type tool :toolCallId "e1" :title "Edit a.el" :kind "edit"
                               :status "completed"
                               :content [(:type "diff" :path "/proj/a.el"
                                          :oldText "alpha\n" :newText "beta\n")]))
    (achat--diff-permission s)
    (goto-char (point-min))
    (search-forward "Edit a.el")
    (call-interactively #'arc-chat-diff-view)
    (unwind-protect
        (let ((text (buffer-substring-no-properties (point-min) (point-max))))
          (should (string-match-p "^-alpha$" text))
          (should-not (string-match-p "^\\+new$" text)))
      (arc-diff-kill-buffer (current-buffer)))))

(ert-deftest achat-pending-block-shows-queue ()
  ;; As agent-shell: prompts queued while busy are echoed, and a turn that
  ;; does not finish keeps them and lists them in a pending block.
  (ach--with-chat (s b buf)
    (arc-session-send s "running")
    (dolist (text '("just the filenames" "sorted by size"))
      (goto-char (point-max))
      (insert text)
      (arc-chat-send))
    (should (equal (arc-session-queue s) '("just the filenames" "sorted by size")))
    (should (equal (ach--input) ""))
    ;; Queued prompts join the input ring only when they are sent.
    (should-not (member "sorted by size" (ring-elements comint-input-ring)))
    (arc-session-turn-ended s "max_tokens")
    (should (equal (arc-session-queue s) '("just the filenames" "sorted by size")))
    (should (string-match-p (regexp-quote "Pending prompts: 2

  1: \"just the filenames\"
  2: \"sorted by size\"

Resume: M-x arc-chat-queue-resume
Remove: M-x arc-chat-queue-remove")
                            (ach--text)))
    (arc-chat-queue-resume)
    (should (equal (cadr (car (last (arc-test-backend-methods b 'prompt))))
                   "just the filenames\n\nsorted by size"))
    (should (equal (ring-ref comint-input-ring 0) "just the filenames\n\nsorted by size"))))

(ert-deftest achat-queue-drains-on-end-turn ()
  (ach--with-chat (s b buf)
    (arc-session-send s "running")
    (goto-char (point-max))
    (insert "later")
    (arc-chat-send)
    (arc-session-turn-ended s "end_turn")
    (should-not (arc-session-queue s))
    (should-not (string-match-p "Pending prompts" (ach--text)))
    (should (equal (ring-ref comint-input-ring 0) "later"))))

(ert-deftest achat-queue-remove ()
  (ach--with-chat (s b buf)
    (arc-session-set-status s 'working)
    (setf (arc-session-queue s) (list "a" "b" "c"))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
      (arc-chat-queue-remove 1)
      (should (equal (arc-session-queue s) '("a" "c")))
      (arc-chat-queue-remove)
      (should-not (arc-session-queue s)))))

(ert-deftest achat-empty-steer-reroutes-the-last-queued-prompt ()
  ;; M-RET at an empty prompt mid-turn steers the last queued prompt.
  (ach--with-chat (s b buf)
    (setf (arc-test-backend-can-steer b) t)
    (arc-session-send s "running")
    (setf (arc-session-queue s) (list "a" "meant as a steer"))
    (goto-char (point-max))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
      (call-interactively (key-binding (kbd "M-RET"))))
    (should (equal (arc-test-backend-methods b 'steer) (list (list s "meant as a steer"))))
    (should (equal (arc-session-queue s) '("a")))))

(ert-deftest achat-at-completion-lists-project-files ()
  (ach--with-chat (s b buf)
    (let ((dir (make-temp-file "achat-proj" t))
          (project-find-functions (list (lambda (dir) (cons 'transient dir)))))
      (unwind-protect
          (progn
            (make-directory (expand-file-name "src" dir))
            (write-region "" nil (expand-file-name "src/main.el" dir))
            (setf (arc-session-project s) (file-name-as-directory dir))
            (goto-char (point-max))
            (insert "look at @src/ma")
            (let ((capf (run-hook-wrapped 'completion-at-point-functions
                                          (lambda (f) (funcall f)))))
              (should capf)
              (should (member "src/main.el" (all-completions "src/ma" (nth 2 capf))))))
        (delete-directory dir t)))))

(ert-deftest achat-slash-completion-lists-commands ()
  (ach--with-chat (s b buf)
    (setf (arc-session-commands s) [(:name "compact" :description "Compact the context")
                                     (:name "review" :description "Review")])
    (goto-char (point-max))
    (insert "/co")
    (let ((capf (arc--command-completion-at-point)))
      (should capf)
      (should (equal (all-completions "co" (nth 2 capf)) '("compact")))
      (should (equal (funcall (plist-get (nthcdr 3 capf) :annotation-function) "compact")
                     "  Compact the context")))
    ;; Only at the start of the input.
    (insert " /re")
    (should-not (arc--command-completion-at-point))))

(ert-deftest achat-cancel-asks-about-the-queue-continue ()
  ;; R18: as agent-shell when a cancelled turn has prompts queued behind
  ;; it, the person is asked; yes sends them as the next turn.
  (ach--with-chat (s b buf)
    (arc-session-send s "running")
    (setf (arc-session-queue s) (list "just the filenames" "sorted by size"))
    (let (asked)
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (q) (push q asked) t)))
        (call-interactively (key-binding (kbd "C-c C-c"))))
      (should (equal asked (list "Pending prompts: 2

  1: \"just the filenames\"
  2: \"sorted by size\"

Continue?"))))
    (should (arc-test-backend-methods b 'cancel))
    (arc-session-turn-ended s "cancelled")
    (should (equal (cadr (car (last (arc-test-backend-methods b 'prompt))))
                   "just the filenames\n\nsorted by size"))
    (should-not (arc-session-queue s))))

(ert-deftest achat-cancel-asks-about-the-queue-decline ()
  ;; No keeps the queue and shows only how to resume or remove it, as
  ;; agent-shell's `:skip-summary' block.
  (ach--with-chat (s b buf)
    (arc-session-send s "running")
    (setf (arc-session-queue s) (list "later"))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) nil)))
      (arc-chat-cancel))
    (should (arc-test-backend-methods b 'cancel))
    (arc-session-turn-ended s "cancelled")
    (should (= (length (arc-test-backend-methods b 'prompt)) 1))
    (should (equal (arc-session-queue s) '("later")))
    (should (string-match-p (regexp-quote "Cancelled

Resume: M-x arc-chat-queue-resume
Remove: M-x arc-chat-queue-remove")
                            (ach--text)))
    (should-not (string-match-p "Pending prompts" (ach--text)))
    ;; The crew does not resume what the person declined.
    (should-not (arc-session-queue-held-p s))
    ;; The next finished turn sends it, as agent-shell's.
    (arc-session-send s "another")
    (arc-session-turn-ended s "end_turn")
    (should (equal (cadr (car (last (arc-test-backend-methods b 'prompt)))) "later"))))

(ert-deftest achat-cancel-without-a-queue-asks-nothing ()
  (ach--with-chat (s b buf)
    (arc-session-send s "running")
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) (error "Asked"))))
      (arc-chat-cancel))
    (should (arc-test-backend-methods b 'cancel))))

(ert-deftest arc-chat-gitignore-works-in-a-linked-worktree ()
  (let* ((base (make-temp-file "arc-wt" t))
         (main (file-name-as-directory (expand-file-name "main" base)))
         (wt (file-name-as-directory (expand-file-name "wt" base)))
         (id '("-c" "user.name=t" "-c" "user.email=t@t")))
    (unwind-protect
        (progn
          (make-directory main)
          (let ((default-directory main))
            (call-process "git" nil nil nil "init" "-q")
            (apply #'call-process "git" nil nil nil
                   (append id '("commit" "-q" "--allow-empty" "-m" "x")))
            (call-process "git" nil nil nil "worktree" "add" "-q" (directory-file-name wt)))
          (let ((default-directory wt))
            (make-directory (expand-file-name ".arc" wt))
            (write-region "" nil (expand-file-name ".arc/f" wt))
            (should (string-match-p "\\.arc" (shell-command-to-string "git status --porcelain")))
            (arc-chat--ensure-gitignore wt)
            (should-not (string-match-p "\\.arc" (shell-command-to-string "git status --porcelain")))))
      (delete-directory base t))))

(provide 'test-arc-chat)
