;;; test-arc-chat.el --- the session buffer -*- lexical-binding: t; -*-
(require 'ert)
(defvar ach-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path ach-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'cl-lib)
(require 'arc-chat)
(require 'arc-test-helpers)

(defvar ach--shell-root (make-temp-file "arc-chat-shell" t)
  "Scratch `arc-shell-root-path', so the input ring is not written to the
real `user-emacs-directory'.")

(defmacro ach--with-chat (vars &rest body)
  "Run BODY with (SESSION BACKEND BUFFER) bound by VARS, the buffer current.
The hook is bound to nil so no other subscriber sees the events."
  (declare (indent 1))
  `(let* ((arc-session-events-functions nil)
          (arc-shell-root-path ach--shell-root)
          (,(cadr vars) (make-arc-test-backend))
          (,(car vars) (arc-session-create ,(cadr vars) "/proj" "t"))
          (,(caddr vars) (arc-chat-open ,(car vars))))
     (unwind-protect (with-current-buffer ,(caddr vars) ,@body)
       (when (buffer-live-p ,(caddr vars)) (kill-buffer ,(caddr vars))))))

(defun ach--text ()
  "Return the buffer text without properties."
  (buffer-substring-no-properties (point-min) (point-max)))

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

(ert-deftest ach-y-on-a-permission-answers-allow ()
  (ach--with-chat (s b buf)
    (arc-session-request-permission s '(:request r1 :title "Run ls"))
    (goto-char (point-min))
    (search-forward "Run ls")
    (should (string-match-p "\\[y\\]es" (ach--text)))
    (call-interactively (key-binding "y"))
    (should (equal (cddr (car (arc-test-backend-methods b 'answer))) '(allow)))
    (should-not (string-match-p "\\[y\\]es" (ach--text)))
    (should (string-match-p "allow" (ach--text)))))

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
    (arc-session-add-entry
     s (ach--entry 'tool "{\"toolCallId\":\"t1\",\"title\":\"Read it\",\"kind\":\"read\",
\"status\":\"completed\",\"locations\":[{\"path\":\"/a\"}],
\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":\"file body\"}}]}"))
    (should (string-match-p "▸ read Read it completed" (ach--text)))
    (should-not (string-match-p "file body" (ach--text)))
    (goto-char (point-min))
    (arc-chat-toggle)
    (should (string-match-p "file body" (ach--text)))
    (should-not (string-match-p "could not draw" (ach--text)))
    (goto-char (point-min))
    (arc-chat-toggle)
    (should-not (string-match-p "file body" (ach--text)))))

(ert-deftest ach-a-diff-renders-as-a-diff ()
  (ach--with-chat (s b buf)
    (arc-session-add-entry
     s (ach--entry 'tool "{\"toolCallId\":\"t1\",\"title\":\"Edit\",\"kind\":\"edit\",
\"status\":\"completed\",
\"content\":[{\"type\":\"diff\",\"path\":\"a.txt\",\"oldText\":\"one\\n\",\"newText\":\"two\\n\"}]}"))
    (goto-char (point-min))
    (arc-chat-toggle)
    (should (string-match-p "^-one" (ach--text)))
    (should (string-match-p "^\\+two" (ach--text)))
    (goto-char (point-min))
    (search-forward "+two")
    (should (get-text-property (match-beginning 0) 'face))))

(ert-deftest ach-a-plan-draws-its-entries ()
  (ach--with-chat (s b buf)
    (arc-session-add-entry
     s (ach--entry 'plan "{\"entries\":[{\"content\":\"write it\",\"status\":\"completed\"},
{\"content\":\"test it\"}]}"))
    (should (string-match-p "\\[completed\\] write it" (ach--text)))
    (should (string-match-p "\\[pending\\] test it" (ach--text)))))

(ert-deftest ach-a-code-block-is-fontified ()
  (ach--with-chat (s b buf)
    (arc-session-add-entry
     s '(:type agent :text "see:\n```elisp\n(defun f () 1)\n```\ndone"))
    (goto-char (point-min))
    (search-forward "defun")
    (let ((face (get-text-property (match-beginning 0) 'face)))
      (should (or (eq face 'font-lock-keyword-face)
                  (memq 'font-lock-keyword-face (ensure-list face)))))
    (should-not (string-match-p "```" (ach--text)))
    (should (string-match-p "done" (ach--text)))))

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

(ert-deftest ach-a-drawing-error-does-not-reach-the-session ()
  (ach--with-chat (s b buf)
    (let ((messages nil) entry)
      (cl-letf (((symbol-function 'arc-chat--insert-text)
                 (lambda (_) (error "boom"))))
        (setq entry (arc-session-add-entry s '(:type agent :text "x")))
        (should (string-match-p "could not draw this entry: boom" (ach--text))))
      (ignore messages)
      ;; The node is recorded, so a later update draws it properly.
      (arc-session-update-entry s (plist-get entry :id) '(:text "recovered"))
      (should (string-match-p "recovered" (ach--text)))
      (should-not (string-match-p "could not draw" (ach--text))))))

(ert-deftest ach-a-subscriber-error-is-reported-not-raised ()
  (ach--with-chat (s b buf)
    (let ((messages nil))
      (cl-letf (((symbol-function 'arc-chat--handle) (lambda (&rest _) (error "bang")))
                ((symbol-function 'message)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
        (should (arc-session-add-entry s '(:type agent :text "x"))))
      (should (cl-some (lambda (m) (string-match-p "bang" m)) messages)))))

(define-minor-mode ach--stub-mode "Stub minor mode that a fence must never call.")
(defvar ach--hook-calls 0)

(ert-deftest ach-listed-languages-need-no-loaded-mode ()
  ;; An autoloaded mode that is not loaded yet is derived from nothing as
  ;; far as `provided-mode-derived-p' knows; a fresh Emacs is in that state.
  (cl-letf (((symbol-function 'provided-mode-derived-p) (lambda (&rest _) nil)))
    (should (eq (arc-chat--lang-mode "python") 'python-mode))
    (should (eq (arc-chat--lang-mode "py") 'python-mode))
    (should (eq (arc-chat--lang-mode "bash") 'sh-mode))
    (should (eq (arc-chat--lang-mode "shell") 'sh-mode))
    (should (eq (arc-chat--lang-mode "c++") 'c++-mode))
    ;; Outside the list the derivation check still decides.
    (should-not (arc-chat--lang-mode "lisp"))))

(ert-deftest ach-a-fence-cannot-call-a-minor-mode ()
  (ach--with-chat (s b buf)
    (arc-session-add-entry
     s '(:type agent :text "```ach--stub\nx\n```\n```display-time\ny\n```"))
    (should-not ach--stub-mode)
    (should-not (bound-and-true-p display-time-mode))))

(ert-deftest ach-a-fence-with-a-non-text-mode-renders-plain ()
  (ach--with-chat (s b buf)
    (arc-session-add-entry s '(:type agent :text "```dired\nplain code\n```"))
    (should (string-match-p "plain code" (ach--text)))
    (should-not (string-match-p "could not draw" (ach--text)))))

(ert-deftest ach-fontifying-does-not-run-font-lock-mode-hook ()
  (ach--with-chat (s b buf)
    (let ((ach--hook-calls 0)
          (font-lock-mode-hook (list (lambda () (cl-incf ach--hook-calls)))))
      (arc-session-add-entry s '(:type agent :text "```elisp\n(defun f () 1)\n```"))
      (should (= ach--hook-calls 0)))))

(ert-deftest ach-a-closed-block-is-fontified-once-while-streaming ()
  (ach--with-chat (s b buf)
    (let ((calls 0)
          (orig (symbol-function 'arc-chat--fontify))
          (e (arc-session-add-entry s '(:type agent :text "```elisp\n(defun f () 1)\n```\n"))))
      (cl-letf (((symbol-function 'arc-chat--fontify)
                 (lambda (&rest args) (cl-incf calls) (apply orig args))))
        (dotimes (i 5)
          (arc-session-update-entry
           s (plist-get e :id)
           (list :text (format "```elisp\n(defun f () 1)\n```\nmore %d" i)))))
      (should (= calls 0))
      (should (string-match-p "more 4" (ach--text))))))

(ert-deftest ach-redraw-keeps-the-offset-of-point-in-the-node ()
  (ach--with-chat (s b buf)
    (let ((e (arc-session-add-entry s '(:type agent :text "abcdefghij"))))
      (goto-char (point-min))
      (search-forward "abcde")
      (let ((offset (- (point) (save-excursion (goto-char (point-min))
                                               (search-forward "abcdefghij")
                                               (- (point) 10)))))
        (arc-session-update-entry s (plist-get e :id) '(:text "abcdefghij more"))
        (should (= (- (point) (save-excursion (goto-char (point-min))
                                              (search-forward "abcdefghij more")
                                              (- (point) 15)))
                   offset))))))

(ert-deftest ach-the-header-shows-backend-status-and-mode ()
  (ach--with-chat (s b buf)
    (should (equal (arc-chat--header) "test · starting"))
    (cl-letf (((symbol-function 'arc-backend-mode) (lambda (&rest _) "plan")))
      (should (equal (arc-chat--header) "test · starting · plan")))))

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
  (goto-char (point-min))
  (search-forward "proposal to ARC"))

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
    (should (equal (ach--text) "Test> "))))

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
      (should (string-match-p "\\`Test> hello\n<arc-shell-end-of-prompt>\nreply" (ach--text))))))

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

(ert-deftest achat-send-region ()
  (ach--with-chat (s b buf)
    (let* ((dir (make-temp-file "achat-region" t))
           (file (expand-file-name "a.el" dir)))
      (setf (arc-session-project s) (file-name-as-directory dir))
      (unwind-protect
          (with-current-buffer (find-file-noselect file)
            (insert "one\ntwo\nthree\n")
            (arc-chat-send-region (point-min) (save-excursion
                                                (goto-char (point-min))
                                                (forward-line 2)
                                                (point)))
            (with-current-buffer buf
              (should (equal (ach--input) "\n\na.el:1-2\n\none\ntwo\n"))
              (should-not (arc-test-backend-methods b 'prompt)))
            (set-buffer-modified-p nil)
            (kill-buffer))
        (delete-directory dir t)))))

(provide 'test-arc-chat)
