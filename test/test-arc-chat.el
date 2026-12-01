;;; test-arc-chat.el --- the session buffer -*- lexical-binding: t; -*-
(require 'ert)
(defvar ach-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path ach-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'cl-lib)
(require 'arc-chat)
(require 'arc-test-helpers)

(defmacro ach--with-chat (vars &rest body)
  "Run BODY with (SESSION BACKEND BUFFER) bound by VARS, the buffer current.
The hook is bound to nil so no other subscriber sees the events."
  (declare (indent 1))
  `(let* ((arc-session-events-functions nil)
          (,(cadr vars) (make-arc-test-backend))
          (,(car vars) (arc-session-create ,(cadr vars) "/proj" "t"))
          (,(caddr vars) (arc-chat-open ,(car vars))))
     (unwind-protect (with-current-buffer ,(caddr vars) ,@body)
       (when (buffer-live-p ,(caddr vars)) (kill-buffer ,(caddr vars))))))

(defun ach--text ()
  "Return the buffer text without properties."
  (buffer-substring-no-properties (point-min) (point-max)))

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
    (should (equal (buffer-substring-no-properties arc-chat--prompt-start (point-max))
                   "typed"))))

(ert-deftest ach-the-prompt-keeps-point-as-the-transcript-grows ()
  (ach--with-chat (s b buf)
    (goto-char (point-max))
    (insert "abc")
    (arc-session-add-entry s '(:type agent :text "more"))
    (should (= (point) (point-max)))
    (should (equal (buffer-substring-no-properties arc-chat--prompt-start (point-max))
                   "abc"))))

(ert-deftest ach-send-takes-the-prompt-text-and-clears-it ()
  (ach--with-chat (s b buf)
    (setf (arc-session-status s) 'idle)
    (goto-char (point-max))
    (insert "do the thing")
    (arc-chat-send)
    (should (equal (buffer-substring-no-properties arc-chat--prompt-start (point-max)) ""))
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

(provide 'test-arc-chat)
