;;; arc-chat.el --- one buffer per agent session, on arc-shell -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; The chat buffer is a view of one `arc-session'.  It reads the session's
;; public slots and subscribes to `arc-session-events-functions'; it never
;; calls a backend and never reads the session's `state'.  Actions go
;; through `arc-session-send', `-cancel', `-steer' and `-answer', so the
;; buffer works the same on any backend.
;;
;; The buffer is an `arc-shell' buffer, as agent-shell's is a shell-maker
;; one: `arc-chat-mode' comes from `arc-shell-define-major-mode', and the
;; prompt, its input ring and history search are arc-shell's.  The prompt
;; is the backend's name, as agent-shell's is: "Claude> ", "Pi> ".
;;
;; The session owns the turn.  Many `user' entries never pass through the
;; prompt: crew sends and steers, queued prompts sent when a turn ends, and
;; `session/load' replay.  So RET only hands the typed text to
;; `arc-session-send' and draws nothing, and the event wiring draws every
;; `user' entry, whatever sent it, the way comint's echo looks: the prompt
;; string, the input, and arc-shell's hidden end-of-prompt marker.
;; arc-shell's busy flag follows the session's status, and arc-shell's own
;; request ids and finish callbacks are not used.
;;
;; The prompt stays at the end of the buffer for the whole turn, as with
;; agent-shell's persistent prompt.  Every entry is drawn above it, so text
;; typed there while a reply streams stays where it is.
;;
;; Every other entry is drawn as agent-shell draws the ACP updates it was
;; made from (`agent-shell--on-notification'): `arc-ui' fragments with
;; agent-shell's block ids, labels, faces and fold defaults, bodies
;; rendered by `arc-markdown', tool calls, thoughts and permission
;; requests gathered in activity groups.  An entry holds every update
;; merged, so the chat keeps what agent-shell keeps per notification: how
;; much of a message it has drawn, and the tool calls it has seen.
;; Streamed text is batched as agent-shell batches it.  Conflict and
;; proposal entries are ARC's own; they are drawn in the permission card's
;; style with ARC's keys.
;;
;; While the session starts, the chat shows agent-shell's bootstrap block.
;; Entries added meanwhile, a `session/load' replay among them, are drawn
;; once the session is ready, below that block, as agent-shell draws a
;; replay once the load is done.
;;
;; The subscriber runs unprotected inside the session's own transitions, so
;; a drawing error here must not escape: it is reported with `message' and
;; the session carries on.

;;; Code:

(require 'cl-lib)
(require 'comint)
(require 'json)
(require 'map)
(require 'seq)
(require 'subr-x)
(require 'arc-faces)
(require 'arc-markdown)
(require 'arc-session)
(require 'arc-shell)
(require 'arc-styles)
(require 'arc-ui)

(defvar-local arc-chat--session nil "The session this buffer shows.")
(defvar-local arc-chat--subscriber nil "This buffer's function on the events hook.")
(defvar-local arc-chat--starts nil
  "Hash table from `user' entry id to a marker at the start of its drawing.")
(defvar-local arc-chat--drawn nil
  "Hash table from entry id to what is drawn of it, a plist.
`:namespace' and `:block' name its fragment and `:text' is the
message text the fragment holds.")
(defvar-local arc-chat--turn 0
  "The namespace of the fragments drawn now: one per `user' entry.
As agent-shell's request count.")
(defvar-local arc-chat--last-type nil
  "The ACP update type the last drawn entry stands for, or nil.
As agent-shell's `:last-entry-type'.")
(defvar-local arc-chat--chunk-count 0 "As agent-shell's `:chunked-group-count'.")
(defvar-local arc-chat--group-count 0 "As agent-shell's `:activity-group-count'.")
(defvar-local arc-chat--tool-calls nil
  "Alist from tool call id to the tool call, as agent-shell's `:tool-calls'.")
(defvar-local arc-chat--thoughts nil
  "Alist from activity group id to its number of thoughts.")
(defvar-local arc-chat--expanded-group nil
  "The activity group left expanded, (NAMESPACE . GROUP-ID), or nil.")
(defvar-local arc-chat--stream-pending nil
  "Streamed text not drawn yet: (NAMESPACE BLOCK-ID BODY CREATE-NEW).")
(defvar-local arc-chat--stream-timer nil "Timer that draws `arc-chat--stream-pending'.")
(defvar-local arc-chat--bootstrapped nil
  "Non-nil once the session left `starting': entries are drawn as they come.")
(defvar-local arc-chat--ready nil "Non-nil once the bootstrap block says Ready.")
(defvar-local arc-chat--startup-drawn 0
  "How many of the session's `startup' steps are drawn.")
(defvar-local arc-chat--starting-drawn nil
  "Non-nil once the \"Starting agent\" block is drawn.")

(defvar arc-chat-mode-map)

(defvar arc-chat-before-send-hook nil
  "Hook run in the chat buffer before its prompt text is sent or steered.")

(defcustom arc-chat-session-restore-verbosity 'minimal
  "How much of a resumed session's conversation the chat shows.
As `agent-shell-session-restore-verbosity', with the same values:

  `minimal'    none, when the agent can resume a session without
               replaying it; else as `first-last', with a warning.
  `last'       the last prompt turn, after a truncated-history note
               when earlier turns exist.
  `first-last' the first and last prompt turns, with a note between
               them when more than two turns exist.
  `full'       every turn.

ARC always loads the whole conversation, so the session keeps it;
this only chooses what is drawn."
  :type '(choice (const :tag "Title only (minimal)" minimal)
                 (const :tag "Last response (last)" last)
                 (const :tag "First prompt + last response (first-last)" first-last)
                 (const :tag "Full replay" full))
  :group 'arc)

(defvar arc-status-kind-label-function #'arc--icon-and-kind-status-kind-label
  "Function rendering a tool call's status and kind, as agent-shell's.
Called with STATUS and KIND, either nil; see arc-styles.el for others.")

(defvar arc-chat--stream-render-interval 0.05
  "Seconds to gather streamed chunks before drawing them, or nil.
As `agent-shell--stream-render-interval'.  Nil draws every chunk at once.")

(defconst arc-chat--thought-process-icon "✶"
  "The icon of a thought, as `agent-shell-thought-process-icon'.")

(defconst arc-chat--permission-icon "⚠"
  "The icon of a permission card, as `agent-shell-permission-icon'.")

(defconst arc-chat--activity-group-label "Activity"
  "Placeholder heading of an activity group before it has members.")

(defconst arc-chat--activity-run-types
  '("tool_call" "tool_call_update" "session/request_permission"
    "agent_thought_chunk")
  "Entry types that keep the current activity run open.")

(defconst arc-chat--tool-output-max-line-length 32768
  "Longest tool output line drawn whole.")

(defconst arc-chat--tool-output-context-length 200
  "Characters kept at each end of a cut tool output line.")

;;;; Small helpers, as agent-shell's

(defun arc-chat--image-directory ()
  "Return the image cache directory, creating it.
Images an agent sends are written here, and `arc-markdown' keeps the
remote images it fetches here."
  (let ((dir (expand-file-name "images/" arc-session-directory)))
    (make-directory dir t)
    dir))

(defun arc-chat--plist-p (value)
  "Return non-nil when VALUE is one JSON object, a plist."
  (and (consp value) (keywordp (car value))))

(defun arc-chat--items (value)
  "Return VALUE, a JSON array or one object, as a list of objects."
  (cond ((null value) nil)
        ((arc-chat--plist-p value) (list value))
        ((sequencep value) (append value nil))))

(defun arc-chat--command-string (command)
  "Return COMMAND, a string or an argv vector, as a display string."
  (cond ((stringp command) command)
        ((vectorp command) (combine-and-quote-strings (append command nil)))))

(defun arc-chat--raw-input-command (raw-input)
  "Return the command in RAW-INPUT as a display string, or nil."
  (arc-chat--command-string (or (plist-get raw-input :command)
                                (plist-get raw-input :command_line))))

(defun arc-chat--raw-input-file-path (raw-input)
  "Return the first non-empty file path in RAW-INPUT, or nil."
  (seq-find (lambda (path) (and (stringp path) (not (string-empty-p path))))
            (mapcar (lambda (key) (plist-get raw-input key))
                    '(:filepath :fileName :path :file_path))))

(defun arc-chat--shorten-paths (text)
  "Return TEXT with paths inside the session's project made relative."
  (when text
    (let ((cwd (string-remove-suffix "/" (arc-session-project arc-chat--session))))
      (replace-regexp-in-string (concat (regexp-quote cwd) "/") "" text))))

(defun arc-chat--status-kind-label (status &optional kind)
  "Return the label of STATUS and KIND."
  (funcall arc-status-kind-label-function status kind))

(defun arc-chat--align (rows separator joiner)
  "Return ROWS, lists of cells, aligned in columns.
Cells are joined by SEPARATOR and rows by JOINER, as
`agent-shell--align-alist'."
  (let ((widths (seq-reduce (lambda (acc row)
                              (seq-mapn #'max acc (mapcar (lambda (c) (length (or c ""))) row)))
                            rows
                            (make-list (length (car rows)) 0))))
    (mapconcat (lambda (row)
                 (string-trim-right
                  (string-join (seq-mapn (lambda (cell width)
                                           (format (format "%%-%ds" width) (or cell "")))
                                         row widths)
                               separator)))
               rows joiner)))

(cl-defun arc-chat--make-button (&key text help action keymap kind properties (boxed t))
  "Return TEXT acting as a button: RET or mouse-1 call ACTION.
HELP is its help echo, KIND its `button' property and PROPERTIES more
text properties.  KEYMAP is the parent of its keys.  BOXED draws it as
a button; nil leaves TEXT verbatim, as for a link whose text is also
prompt content.  As `agent-shell--make-button'."
  (let ((map (make-sparse-keymap)))
    (define-key map [mouse-1] action)
    (define-key map (kbd "RET") action)
    (define-key map [remap self-insert-command] 'ignore)
    (when keymap
      (set-keymap-parent map keymap))
    (apply #'arc--add-text-properties
           (apply #'arc--add-text-properties
                  (cond ((not boxed) text)
                        ((display-graphic-p) (format " %s " text))
                        (t (format "[ %s ]" text)))
                  (append (when boxed (list 'font-lock-face '(:box t) 'face '(:box t)))
                          (list 'help-echo help 'pointer 'hand 'keymap map
                                'button kind 'rear-nonsticky t)))
           properties)))

;;;; Content as markdown

(defun arc-chat--data-to-cache-file (data extension)
  "Write base64 DATA to the image cache as md5.EXTENSION; return its path.
Nil when DATA is not a string or EXTENSION not plain alphanumeric."
  (when-let* (((stringp data))
              ((stringp extension))
              ((string-match-p "\\`[a-z0-9]+\\'" extension))
              (file (expand-file-name (format "%s.%s" (md5 data) extension)
                                      (arc-chat--image-directory))))
    (unless (file-exists-p file)
      (let ((coding-system-for-write 'binary))
        (write-region (base64-decode-string data) nil file nil 'silent)))
    file))

(defun arc-chat--content-extension (mime-type)
  "Return a plain file extension for MIME-TYPE, or nil."
  (when-let* (((stringp mime-type))
              (extension (downcase (car (last (split-string mime-type "/")))))
              ((string-match-p "\\`[a-z0-9]+\\'" extension)))
    extension))

(defun arc-chat--image-data-to-file (data mime-type)
  "Write base64 image DATA of MIME-TYPE to the image cache; return its path."
  (when-let* (((stringp mime-type))
              (extension (pcase mime-type
                           ("image/svg+xml" "svg")
                           (_ (string-remove-prefix "image/" mime-type))))
              ((seq-contains-p image-file-name-extensions extension)))
    (arc-chat--data-to-cache-file data extension)))

(defun arc-chat--content-to-markdown (block)
  "Return markdown for the ACP content BLOCK, a plist.
As `agent-shell--content-block-to-markdown'."
  (pcase (plist-get block :type)
    ("text" (or (plist-get block :text) ""))
    ("image"
     (if-let* ((source (or (plist-get block :uri)
                           (arc-chat--image-data-to-file (plist-get block :data)
                                                         (plist-get block :mimeType)))))
         (format "\n\n![%s](%s)\n\n" (or (plist-get block :name) "image") source)
       ""))
    ("resource_link"
     (if-let* ((uri (plist-get block :uri)))
         (format "\n\n[%s](%s)\n\n" (or (plist-get block :name) uri) uri)
       (or (plist-get block :name) "")))
    ("audio"
     (if-let* ((extension (or (arc-chat--content-extension (plist-get block :mimeType)) "bin"))
               (file (arc-chat--data-to-cache-file (plist-get block :data) extension)))
         (format "\n\n[audio (%s)](%s)\n\n" extension file)
       ""))
    ("resource"
     (let ((resource (plist-get block :resource)))
       (if-let* ((text (plist-get resource :text)))
           (concat "\n\n" (mapconcat (lambda (line) (concat "> " line))
                                     (split-string text "\n") "\n")
                   "\n\n")
         (if-let* ((file (arc-chat--data-to-cache-file
                          (plist-get resource :blob)
                          (or (arc-chat--content-extension (plist-get resource :mimeType))
                              "bin"))))
             (format "\n\n[%s](%s)\n\n"
                     (if-let* ((uri (plist-get resource :uri)))
                         (file-name-nondirectory uri)
                       "resource")
                     file)
           (format "[unsupported content: %s]" (or (plist-get block :type) "resource"))))))
    (type (format "[unsupported content: %s]" (or type "unknown")))))

(defun arc-chat--entry-markdown (entry)
  "Return the markdown of chunked ENTRY: its blocks, else its text."
  (if-let* ((content (plist-get entry :content)))
      (mapconcat #'arc-chat--content-to-markdown content "")
    (or (plist-get entry :text) "")))

;;;; Fragments

(defun arc-chat--live-prompt-p ()
  "Return non-nil when the last prompt is live: only input follows it.
As `agent-shell--live-input-prompt-p': output after it would make it a
stale prompt, and the next one has to be printed."
  (when-let* ((prompt comint-last-prompt)
              (start (marker-position (car prompt)))
              (end (marker-position (cdr prompt)))
              ((< start end))
              ((<= end (point-max))))
    (not (text-property-any end (point-max) 'field 'output))))

(defun arc-chat--prompt-start ()
  "Return the live prompt's start marker, or nil.
Nil too when the buffer is already narrowed above it."
  (when-let* ((prompt comint-last-prompt)
              ((< (marker-position (car prompt)) (point-max)))
              ((arc-chat--live-prompt-p)))
    (car prompt)))

(defmacro arc-chat--above-prompt (&rest body)
  "Run BODY narrowed to the text above the live prompt.
As `agent-shell--with-buffer-narrowed-to': what BODY appends lands above
the prompt, and the prompt and any input typed after it move down.
Point keeps its place in the text."
  (declare (indent 0) (debug t))
  (let ((start (gensym "start")) (type (gensym "type")) (here (gensym "here")))
    `(let* ((,start (arc-chat--prompt-start))
            (,type (and ,start (marker-insertion-type ,start)))
            (,here (and ,start (copy-marker (point)))))
       (when ,start (set-marker-insertion-type ,start t))
       (unwind-protect
           (save-restriction
             (when ,start (narrow-to-region (point-min) (marker-position ,start)))
             ,@body)
         (when ,start (set-marker-insertion-type ,start ,type))
         (when ,here
           (goto-char ,here)
           (set-marker ,here nil))))))

(cl-defun arc-chat--render-markdown (&key (render-images t) (external-renderers t) complete)
  "Render markdown in the narrowed buffer, as `agent-shell--render-markdown'."
  (let ((arc-markdown-render-functions (when external-renderers
                                         arc-markdown-render-functions)))
    (arc-markdown-replace-markup :render-images render-images
                                 :highlight-blocks t
                                 :complete complete
                                 :image-cache-directory (arc-chat--image-directory))))

(defun arc-chat--tag-untagged-output (start end)
  "Mark the text from START to END as `field' `output', where it is not."
  (when-let* ((untagged (text-property-not-all start end 'field 'output)))
    (add-text-properties untagged end '(field output))))

(cl-defun arc-chat--update-fragment (&key namespace-id block-id label-left label-right
                                          body append create-new navigation expanded
                                          group-id group-label (group-expanded t)
                                          (markdown t))
  "Draw or update fragment BLOCK-ID above the prompt.
As `agent-shell--update-fragment', in the persistent prompt's buffer.
NAMESPACE-ID defaults to `arc-chat--turn'.  MARKDOWN nil leaves the
body as it is, for ARC's own blocks whose text carries their keys."
  (arc-chat--flush-stream)
  (when label-right
    (setq label-right (string-trim label-right)))
  ;; A multiline single-backtick span becomes a fence the renderer knows.
  (when (and label-right
             (not (string-match-p (rx "```") label-right))
             (string-match-p (rx "`" (* (not (any "\n`"))) "\n") label-right))
    (setq label-right
          (replace-regexp-in-string
           (rx "`" (group (* (not (any "\n`"))) "\n"
                          (*? (seq (* (not (any "\n"))) "\n"))
                          (* (not (any "\n`"))))
               "`")
           "Snippet\n\n```\n\\1\n```\n"
           label-right)))
  (let ((buffer-undo-list t))
    (arc-chat--above-prompt
      (arc-shell-with-auto-scroll-edit
       (when-let* ((range (arc-ui-update-fragment
                           (arc-ui-make-fragment-model
                            :namespace-id (or namespace-id arc-chat--turn)
                            :block-id block-id
                            :label-left label-left
                            :label-right label-right
                            :body body
                            :group-id group-id
                            :group-label group-label
                            :group-expanded group-expanded)
                           :navigation navigation
                           :append append
                           :create-new create-new
                           :expanded expanded
                           :no-undo t)))
         (save-restriction
           (let ((inhibit-read-only t))
             (arc-chat--tag-untagged-output
              (or (map-nested-elt range '(:padding :start))
                  (map-nested-elt range '(:block :start)))
              (or (map-nested-elt range '(:padding :end))
                  (map-nested-elt range '(:block :end))))
             (when (map-elt range :group-header)
               (arc-chat--tag-untagged-output
                (map-nested-elt range '(:group-header :start))
                (map-nested-elt range '(:group-header :end))))
             (when-let* ((markdown)
                         (body-start (map-nested-elt range '(:body :start)))
                         (body-end (map-nested-elt range '(:body :end))))
               (narrow-to-region body-start body-end)
               ;; A folded body is rendered when it is unfolded.
               (unless (arc-ui--body-invisible-p (point-min) (point-max))
                 (arc-chat--render-markdown))
               (widen))
             (when-let* ((start (map-nested-elt range '(:label-right :start)))
                         (end (map-nested-elt range '(:label-right :end))))
               (narrow-to-region start end)
               (arc-chat--render-markdown :render-images nil
                                          :external-renderers nil
                                          :complete t)
               (widen))))))))
  (arc-chat--reset-undo-history))

(defun arc-chat--delete-fragment (namespace-id block-id)
  "Delete fragment BLOCK-ID of NAMESPACE-ID."
  (let ((buffer-undo-list t))
    (arc-ui-delete-fragment :namespace-id namespace-id :block-id block-id :no-undo t))
  (arc-chat--reset-undo-history))

;;;; Streaming

(defun arc-chat--render-chunk (chunk)
  "Append CHUNK, (NAMESPACE BLOCK-ID BODY CREATE-NEW), to its fragment."
  (pcase-let ((`(,namespace ,block-id ,body ,create-new) chunk))
    (arc-chat--update-fragment :namespace-id namespace :block-id block-id
                               :body body :append t :create-new create-new
                               :navigation 'never)))

(defun arc-chat--flush-stream ()
  "Draw the streamed text not drawn yet."
  (when-let* ((pending arc-chat--stream-pending))
    (setq arc-chat--stream-pending nil)
    (when arc-chat--stream-timer
      (cancel-timer arc-chat--stream-timer)
      (setq arc-chat--stream-timer nil))
    (arc-chat--render-chunk pending)))

(defun arc-chat--stream (namespace block-id body create-new)
  "Append BODY to streamed fragment BLOCK-ID of NAMESPACE, batched.
As `agent-shell--update-streamed-fragment': chunks for one fragment are
gathered for `arc-chat--stream-render-interval' and drawn together."
  (let ((pending arc-chat--stream-pending))
    (cond
     ((not arc-chat--stream-render-interval)
      (arc-chat--render-chunk (list namespace block-id body create-new)))
     ((and pending (not create-new)
             (equal (nth 0 pending) namespace)
             (equal (nth 1 pending) block-id))
      (setf (nth 2 pending) (concat (nth 2 pending) body)))
     (t
      (arc-chat--flush-stream)
      (setq arc-chat--stream-pending (list namespace block-id body create-new))
      (let ((buffer (current-buffer)))
        (setq arc-chat--stream-timer
              (run-at-time arc-chat--stream-render-interval nil
                           (lambda ()
                             (when (buffer-live-p buffer)
                               (with-current-buffer buffer
                                 (setq arc-chat--stream-timer nil)
                                 (condition-case err
                                     (arc-chat--flush-stream)
                                   (error (message "arc-chat: %s"
                                                   (error-message-string err))))))))))))))

;;;; Activity groups

(defun arc-chat--group-current-id ()
  "Return the current activity group id, starting a new run when due."
  (unless (member arc-chat--last-type arc-chat--activity-run-types)
    (cl-incf arc-chat--group-count))
  (arc-chat--group-latest-id))

(defun arc-chat--group-latest-id ()
  "Return the id of the newest activity group."
  (format "activity-%s" arc-chat--group-count))

(defun arc-chat--save-tool-call (id fields)
  "Merge the non-nil FIELDS, an alist, into the tool call ID."
  (let ((old (alist-get id arc-chat--tool-calls nil nil #'equal))
        (new (seq-filter #'cdr fields)))
    (setf (alist-get id arc-chat--tool-calls nil nil #'equal)
          (if old (map-merge 'alist old new) new))))

(defun arc-chat--tool-call (id)
  "Return the tool call ID."
  (alist-get id arc-chat--tool-calls nil nil #'equal))

(defun arc-chat--tool-group-id (id)
  "Return tool call ID's activity group, assigning it on first sight."
  (or (map-elt (arc-chat--tool-call id) :group-id)
      (let ((group-id (arc-chat--group-current-id)))
        (arc-chat--save-tool-call id (list (cons :group-id group-id)))
        group-id)))

(defun arc-chat--group-members (group-id)
  "Return (ID . TOOL-CALL) pairs of GROUP-ID, in call order."
  (reverse (seq-filter (lambda (pair) (equal (map-elt (cdr pair) :group-id) group-id))
                       arc-chat--tool-calls)))

(defconst arc-chat--kind-phrases
  '(("execute" . ((:past . "ran") (:present . "run")
                  (:singular . "command") (:plural . "commands")))
    ("read" . ((:past . "read") (:present . "read")
               (:singular . "file") (:plural . "files")))
    ("edit" . ((:past . "edited") (:present . "edit")
               (:singular . "file") (:plural . "files")))
    ("delete" . ((:past . "deleted") (:present . "delete")
                 (:singular . "file") (:plural . "files")))
    ("move" . ((:past . "moved") (:present . "move")
               (:singular . "file") (:plural . "files")))
    ("search" . ((:past . "ran") (:present . "run")
                 (:singular . "search") (:plural . "searches")))
    ("fetch" . ((:past . "fetched") (:present . "fetch")
                (:singular . "resource") (:plural . "resources"))))
  "Per-kind phrasing of activity group headers.")

(defconst arc-chat--kind-phrase-default
  '((:past . "ran") (:present . "run")
    (:singular . "tool call") (:plural . "tool calls"))
  "Phrasing for kinds not in `arc-chat--kind-phrases'.")

(defun arc-chat--kind-phrase (kind count unfinished)
  "Return the phrase for COUNT calls of KIND, present tense when UNFINISHED."
  (let ((phrase (or (assoc-default kind arc-chat--kind-phrases)
                    arc-chat--kind-phrase-default)))
    (format "%s %s %s"
            (map-elt phrase (if unfinished :present :past))
            (if (= count 1) "a" (number-to-string count))
            (map-elt phrase (if (= count 1) :singular :plural)))))

(defun arc-chat--tool-call-file-paths (tool-call)
  "Return the file paths TOOL-CALL reports, or nil."
  (let ((valid (lambda (path) (and (stringp path) (not (string-empty-p path))))))
    (or (seq-filter valid (mapcar (lambda (diff) (map-elt diff :file))
                                  (map-elt tool-call :diffs)))
        (seq-filter valid (mapcar (lambda (location) (plist-get location :path))
                                  (arc-chat--items (map-elt tool-call :locations))))
        (when-let* ((path (arc-chat--raw-input-file-path (map-elt tool-call :raw-input))))
          (list path)))))

(defun arc-chat--group-descriptive-text (members thought)
  "Return the summary of MEMBERS, led by \"thought\" when THOUGHT.
As `agent-shell--activity-group-descriptive-text'."
  (let* ((member-kind (lambda (m) (or (map-elt (cdr m) :kind) "other")))
         (think-p (lambda (m) (equal (funcall member-kind m) "think")))
         (thought (or thought (seq-some think-p members)))
         (tools (seq-remove think-p members))
         (phrases
          (mapcar
           (lambda (kind)
             (let* ((of-kind (seq-filter (lambda (m) (equal (funcall member-kind m) kind)) tools))
                    (unfinished (seq-some (lambda (m) (member (map-elt (cdr m) :status)
                                                              '("pending" "in_progress")))
                                          of-kind))
                    (paths (when (member kind '("read" "edit" "delete"))
                             (mapcar (lambda (m) (arc-chat--tool-call-file-paths (cdr m)))
                                     of-kind))))
               (arc-chat--kind-phrase
                kind
                (if (and paths (not (memq nil paths)))
                    (length (seq-uniq (apply #'append paths)))
                  (length of-kind))
                unfinished)))
           (seq-uniq (mapcar member-kind tools))))
         (summary (string-join (if thought (cons "thought" phrases) phrases) ", ")))
    (if (string-empty-p summary)
        summary
      (concat (upcase (substring summary 0 1)) (substring summary 1)))))

(defun arc-chat--group-label (group-id)
  "Return GROUP-ID's header label, or nil while it is empty.
As `agent-shell-activity-group-descriptive-label', the default."
  (let ((members (arc-chat--group-members group-id))
        (thought (> (alist-get group-id arc-chat--thoughts 0 nil #'equal) 0)))
    (cond
     ((and (= (length members) 1) (not thought)
           (member (map-elt (cdar members) :kind) '(nil "other")))
      (map-elt (arc-chat--tool-call-label (caar members)) :title))
     ((or members thought)
      (propertize (arc-chat--group-descriptive-text members thought)
                  'font-lock-face 'arc-secondary)))))

(defun arc-chat--refresh-group-header (group-id)
  "Relabel GROUP-ID's header from its members."
  (when-let* ((label (arc-chat--group-label group-id)))
    (arc-chat--update-fragment :block-id group-id :label-left label)))

(defun arc-chat--collapse-expanded-group ()
  "Fold the activity group left expanded, if any."
  (when-let* ((group arc-chat--expanded-group))
    (let ((buffer-undo-list t))
      (arc-chat--above-prompt
        (arc-ui-set-group-collapsed-by-id :namespace-id (car group) :block-id (cdr group)
                                          :collapsed t :no-undo t)))
    (setq arc-chat--expanded-group nil)))

(defun arc-chat--sync-group-fold (group-id &optional namespace-id)
  "Leave GROUP-ID, when it is the newest, the only expanded activity group.
As agent-shell's `latest' default.  NAMESPACE-ID is its namespace."
  (when (and (equal group-id (arc-chat--group-latest-id))
             (not (equal group-id (cdr arc-chat--expanded-group))))
    (arc-chat--collapse-expanded-group)
    (setq arc-chat--expanded-group (cons (or namespace-id arc-chat--turn) group-id))))

;;;; Tool calls

(defun arc-chat--diff-items (tool-call)
  "Return the diff items, plists with :oldText :newText :path, of TOOL-CALL.
TOOL-CALL is an ACP tool call plist.  As `agent-shell--diff-items'."
  (let ((content (plist-get tool-call :content))
        (raw (plist-get tool-call :rawInput)))
    (cond
     ((and (arc-chat--plist-p content) (equal (plist-get content :type) "diff"))
      (list content))
     ((and content (not (arc-chat--plist-p content)) (sequencep content))
      (seq-filter (lambda (item) (equal (plist-get item :type) "diff")) content))
     ((and raw (plist-get raw :new_str))
      (list (list :oldText (or (plist-get raw :old_str) "")
                  :newText (plist-get raw :new_str)
                  :path (plist-get raw :path))))
     ;; ponytail: agent-shell also parses a unified diff in rawInput
     ;; (Copilot's `diff'); port `agent-shell--parse-unified-diff' when
     ;; an ARC backend sends one.
     ((and raw (plist-get raw :before))
      (list (list :oldText (or (plist-get raw :before) "")
                  :newText (plist-get raw :after)
                  :path (plist-get raw :path)))))))

(defun arc-chat--diff-infos (tool-call)
  "Return TOOL-CALL's diffs as agent-shell's diff infos, alists.
Each has :old, :new, :file and, when known, :line."
  (let ((locations (arc-chat--items (plist-get tool-call :locations))))
    (seq-keep
     (lambda (item)
       (when-let* ((new (plist-get item :newText))
                   ((stringp new))
                   (file (plist-get item :path)))
         (let ((old (plist-get item :oldText)))
           (append (list (cons :old (if (stringp old) old ""))
                         (cons :new new)
                         (cons :file file))
                   (when-let* ((line (or (plist-get item :line)
                                         (plist-get (seq-find (lambda (l) (equal (plist-get l :path) file))
                                                              locations)
                                                    :line))))
                     (list (cons :line line)))))))
     (arc-chat--diff-items tool-call))))

(defmacro arc-chat--with-diff (diff args &rest body)
  "Run BODY in a work buffer holding `diff-command' ARGS on DIFF's texts."
  (declare (indent 2))
  `(let ((old-file (make-temp-file "arc-old"))
         (new-file (make-temp-file "arc-new")))
     (unwind-protect
         (progn
           (with-temp-file old-file (insert (or (map-elt ,diff :old) "")))
           (with-temp-file new-file (insert (or (map-elt ,diff :new) "")))
           (arc-with-work-buffer
             (apply #'call-process diff-command nil t nil (append ,args (list old-file new-file)))
             (goto-char (point-min))
             ,@body))
       (delete-file old-file)
       (delete-file new-file))))

(defun arc-chat--format-diff (diff)
  "Return DIFF as `diff -U3' text with faces, as agent-shell's."
  (arc-chat--with-diff diff '("-U3")
    (when (looking-at "^---")
      (delete-region (point) (progn (forward-line 1) (point))))
    (when (looking-at "^\\+\\+\\+")
      (delete-region (point) (progn (forward-line 1) (point))))
    (goto-char (point-min))
    (while (not (eobp))
      (let ((face (cond ((looking-at "^-") 'diff-removed)
                        ((looking-at "^\\+") 'diff-added)
                        ((looking-at "^@@") 'diff-hunk-header))))
        (when face
          (add-text-properties (point) (line-end-position) (list 'font-lock-face face))))
      (forward-line 1))
    ;; Already rendered, so the markdown renderer leaves its lines alone.
    (add-text-properties (point-min) (point-max)
                         '(arc-markdown-frozen t rear-nonsticky (arc-markdown-frozen)))
    (buffer-string)))

(defun arc-chat--diff-box (label)
  "Return LABEL framed in a box, as `agent-shell--diff-box'."
  (let* ((text (concat " " label " "))
         (line (make-string (length text) ?─)))
    (concat "╭" line "╮\n" "│" text "│\n" "╰" line "╯")))

(defun arc-chat--format-diffs (diffs)
  "Return DIFFS as text, each under a box naming its file, or nil."
  (when-let* ((sections
               (seq-keep (lambda (diff)
                           (when-let* ((text (arc-chat--format-diff diff)))
                             (concat (arc-chat--diff-box
                                      (if-let* ((file (map-elt diff :file)))
                                          (arc-chat--shorten-paths file)
                                        "changes"))
                                     "\n\n" text)))
                         diffs)))
    (string-join sections "\n\n")))

(defun arc-chat--diffs-line-stats (diffs)
  "Return \"+N -M\" with faces for DIFFS, or nil when nothing changed."
  (when diffs
    (let ((added 0) (removed 0))
      (dolist (diff diffs)
        (arc-chat--with-diff diff '("-U0")
          (while (not (eobp))
            (cond ((looking-at "^\\+\\+\\+"))
                  ((looking-at "^---"))
                  ((looking-at "^\\+") (cl-incf added))
                  ((looking-at "^-") (cl-incf removed)))
            (forward-line 1))))
      (when (or (> added 0) (> removed 0))
        (string-join
         (delq nil (list (when (> added 0)
                           (propertize (format "+%d" added) 'font-lock-face 'diff-added))
                         (when (> removed 0)
                           (propertize (format "-%d" removed) 'font-lock-face 'diff-removed))))
         " ")))))

(defun arc-chat--truncate-tool-output (output)
  "Return OUTPUT with lines over the cap cut, keeping each end."
  (if (<= (length output) arc-chat--tool-output-max-line-length)
      output
    (mapconcat (lambda (line)
                 (if (<= (length line) arc-chat--tool-output-max-line-length)
                     line
                   (format "%s ... [%d characters omitted] ... %s"
                           (substring line 0 arc-chat--tool-output-context-length)
                           (- (length line) (* 2 arc-chat--tool-output-context-length))
                           (substring line (- arc-chat--tool-output-context-length)))))
               (split-string output "\n")
               "\n")))

(defun arc-chat--tool-output-markdown (tool)
  "Return the output of TOOL, an ACP tool call plist, as markdown."
  (let ((content (mapconcat #'arc-chat--content-to-markdown
                            (seq-keep (lambda (item) (plist-get item :content))
                                      (arc-chat--items (plist-get tool :content)))
                            "\n\n"))
        (raw-output (plist-get (plist-get tool :rawOutput) :formatted_output)))
    (cond ((not (string-empty-p content)) content)
          ((stringp raw-output) raw-output)
          (t ""))))

(defun arc-chat--format-tool-input (raw-input)
  "Return RAW-INPUT fenced: one string value bare, else as JSON."
  (if-let* (((= (length raw-input) 2))
            (value (cadr raw-input))
            ((and (stringp value) (not (string-empty-p value)))))
      (format "```\n%s\n```" value)
    (format "```json\n%s\n```"
            (arc-with-work-buffer
              (insert (json-encode raw-input))
              (json-pretty-print-buffer)
              (buffer-string)))))

(defun arc-chat--questionnaire-p (raw-input)
  "Return non-nil when RAW-INPUT is an ask-the-user questionnaire."
  (when-let* ((questions (plist-get raw-input :questions)))
    (not (seq-empty-p questions))))

(defun arc-chat--first-line (text)
  "Return TEXT's first line, with an ellipsis when more follow."
  (when-let* ((text (string-trim-right (or text "")))
              ((not (string-empty-p text))))
    (concat (car (split-string text "\n"))
            (when (string-search "\n" text) "…"))))

(defun arc-chat--fit-to-window-line (text reserved)
  "Return TEXT cut to fit one line of this buffer's window less RESERVED."
  (when-let* ((text)
              (available (- (window-body-width
                             (or (get-buffer-window (current-buffer) t)
                                 (frame-first-window)))
                            reserved)))
    (if (> (string-width text) available)
        (truncate-string-to-width text (max available 1) nil nil "…")
      text)))

(defun arc-chat--propertize-title (title kind)
  "Return TITLE faced `default', a read's line range dimmed."
  (let ((title (propertize title 'font-lock-face 'default)))
    (when (and (equal kind "read")
               (string-match "([0-9]+ *- *[0-9]+)\\s-*\\'" title))
      (put-text-property (match-beginning 0) (match-end 0)
                         'font-lock-face 'arc-section-annotation title))
    title))

(defun arc-chat--tool-call-label (id)
  "Return the labels of tool call ID: an alist of :status and :title.
As `agent-shell-make-tool-call-label'."
  (when-let* ((tool-call (arc-chat--tool-call id)))
    (let* ((kind (map-elt tool-call :kind))
           (status (arc-chat--status-kind-label
                    (map-elt tool-call :status)
                    (if (arc-chat--questionnaire-p (map-elt tool-call :raw-input))
                        "question"
                      kind)))
           (title (when-let* ((text (arc-chat--shorten-paths (map-elt tool-call :title)))
                              ((not (equal kind "execute"))))
                    (if (and kind
                             (string-match-p (concat "\\`" (regexp-quote kind) " ")
                                             (downcase text)))
                        (string-trim-left (substring text (length kind)))
                      text)))
           (description (or (arc-chat--shorten-paths (map-elt tool-call :description))
                            (when (equal kind "execute")
                              (arc-chat--fit-to-window-line
                               (arc-chat--first-line (map-elt tool-call :title))
                               (+ (string-width (or status "")) 5)))))
           (stats (arc-chat--diffs-line-stats (map-elt tool-call :diffs)))
           (unquote (lambda (s) (string-remove-prefix "`" (string-remove-suffix "`" (string-trim s)))))
           (label (cond ((and title description
                              (not (equal (funcall unquote title) (funcall unquote description))))
                         (concat (arc-chat--propertize-title title kind) " "
                                 (propertize description 'font-lock-face 'arc-section-annotation)))
                        (title (arc-chat--propertize-title title kind))
                        (description (propertize description 'font-lock-face 'default)))))
      (list (cons :status status)
            (cons :title (if (and label stats) (concat label " " stats) (or label stats)))))))

(defun arc-chat--tool-fields (tool)
  "Return the tool call fields of TOOL, an ACP tool call plist, as an alist."
  (let ((raw (plist-get tool :rawInput))
        (title (plist-get tool :title)))
    (append
     (list (cons :title (if (and (equal title "Skill") (plist-get raw :command))
                            (format "Skill: %s" (arc-chat--command-string (plist-get raw :command)))
                          title))
           (cons :status (plist-get tool :status))
           (cons :kind (plist-get tool :kind))
           (cons :command (arc-chat--raw-input-command raw))
           (cons :description (arc-chat--command-string (plist-get raw :description)))
           (cons :content (plist-get tool :content))
           (cons :locations (plist-get tool :locations))
           (cons :raw-input raw))
     (when-let* ((diffs (arc-chat--diff-infos tool)))
       (list (cons :diffs diffs))))))

(defun arc-chat--format-plan (entries)
  "Return plan ENTRIES as aligned status and step lines."
  (if (stringp entries)
      entries
    (arc-chat--align
     (mapcar (lambda (entry)
               (list (arc-chat--status-kind-label (plist-get entry :status))
                     (or (plist-get entry :content) (plist-get entry :step))))
             (append entries nil))
     " " "\n")))

(defun arc-chat--draw-tool-call (entry)
  "Draw tool ENTRY's first sight, as agent-shell's `tool_call'."
  (let* ((id (plist-get entry :toolCallId))
         (_ (arc-chat--save-tool-call id (arc-chat--tool-fields entry)))
         (labels (arc-chat--tool-call-label id))
         (group-id (arc-chat--tool-group-id id)))
    (arc-chat--update-fragment :block-id id
                               :label-left (map-elt labels :status)
                               :label-right (map-elt labels :title)
                               :group-id group-id
                               :group-label arc-chat--activity-group-label
                               :group-expanded t)
    (arc-chat--refresh-group-header group-id)
    (arc-chat--sync-group-fold group-id)
    (when-let* ((plan (plist-get (plist-get entry :rawInput) :plan)))
      (arc-chat--update-fragment :block-id (concat id "-plan")
                                 :label-left (propertize "Proposed plan" 'font-lock-face
                                                         'arc-section-heading)
                                 :body (arc-chat--format-plan plan)
                                 :expanded t))
    (setq arc-chat--last-type "tool_call")))

(defun arc-chat--draw-tool-update (entry)
  "Draw tool ENTRY's latest state, as agent-shell's `tool_call_update'."
  (let* ((id (plist-get entry :toolCallId))
         (newly-grouped (not (map-elt (arc-chat--tool-call id) :group-id))))
    (arc-chat--save-tool-call id (arc-chat--tool-fields entry))
    (when (map-elt (arc-chat--tool-call id) :permission)
      (arc-chat--draw-permission-card id))
    (when (member (plist-get entry :status) '("completed" "failed"))
      (arc-chat--delete-fragment arc-chat--turn (format "permission-%s" id)))
    (let* ((tool-call (arc-chat--tool-call id))
           (output (concat "\n\n" (arc-chat--tool-output-markdown entry) "\n\n"))
           (diff-text (arc-chat--format-diffs (map-elt tool-call :diffs)))
           (body-text (arc-chat--truncate-tool-output
                       (if diff-text (concat output "\n\n" diff-text) output)))
           (labels (arc-chat--tool-call-label id))
           (group-id (arc-chat--tool-group-id id))
           (command (map-elt tool-call :command))
           (kind (map-elt tool-call :kind))
           (input (map-elt tool-call :raw-input))
           (input-block (when (and (member kind '(nil "other")) input (not command)
                                   (not (arc-chat--questionnaire-p input)))
                          (arc-chat--format-tool-input input))))
      (arc-chat--update-fragment
       :block-id id
       :label-left (map-elt labels :status)
       :label-right (map-elt labels :title)
       :group-id group-id
       :group-label arc-chat--activity-group-label
       :group-expanded t
       :body (cond (command (concat "```console\n" command "\n```\n\n"
                                    (string-trim body-text)))
                   (input-block (concat input-block "\n\n" (string-trim body-text)))
                   (t (string-trim body-text))))
      (arc-chat--refresh-group-header group-id)
      (arc-chat--sync-group-fold group-id))
    (when newly-grouped
      (setq arc-chat--last-type "tool_call_update"))))

;;;; Permission requests

(defun arc-chat--permission-actions (options)
  "Return the actions of permission OPTIONS, in agent-shell's order.
Each is an alist of :label, :option, :char, :kind and :command."
  (let* ((order '("allow_once" "reject_once" "allow_always" "reject_always"))
         (reject (or (ignore-errors
                       (key-description (where-is-internal 'arc-chat-cancel arc-chat-mode-map t)))
                     "n"))
         (chars `(("allow_always" . "!") ("allow_once" . "y") ("reject_once" . ,reject)))
         (commands '(("allow_once" . arc-chat-allow) ("allow_always" . arc-chat-always)
                     ("reject_once" . arc-chat-deny) ("reject_always" . arc-chat-deny)))
         seen actions)
    (dolist (option (append options nil))
      (let* ((kind (plist-get option :kind))
             (char (unless (member kind seen) (cdr (assoc kind chars))))
             (name (plist-get option :name)))
        (when (assoc kind chars)
          (push (list (cons :label (if char (format "%s (%s)" name char) name))
                      (cons :option name)
                      (cons :char char)
                      (cons :kind kind)
                      (cons :command (cdr (assoc kind commands))))
                actions))
        (push kind seen)))
    (seq-sort-by (lambda (a) (or (seq-position order (map-elt a :kind)) (length order)))
                 #'< (nreverse actions))))

(defun arc-chat--append-title-detail (text detail)
  "Return TEXT with \" (DETAIL)\" appended, or DETAIL when TEXT is nil.
TEXT ending in a fence is returned as it is."
  (cond ((null text) detail)
        ((string-match-p "```[[:space:]]*\\'" text) text)
        (t (format "%s (%s)" text detail))))

(defun arc-chat--permission-title (tool-call)
  "Return the permission card's title for TOOL-CALL.
As `agent-shell--permission-title'."
  (let* ((title (map-elt tool-call :title))
         (raw-input (map-elt tool-call :raw-input))
         (command (arc-chat--raw-input-command raw-input))
         (filepath (arc-chat--raw-input-file-path raw-input))
         (url (seq-find #'stringp (list (plist-get raw-input :url))))
         (content-texts
          (delq nil (mapcar (lambda (item)
                              (when-let* ((text (plist-get (plist-get item :content) :text))
                                          ((stringp text))
                                          ((not (string-empty-p text))))
                                text))
                            (arc-chat--items (map-elt tool-call :content)))))
         (paths (delq nil (mapcar (lambda (loc)
                                    (when-let* ((path (plist-get loc :path))
                                                ((stringp path))
                                                ((not (string-empty-p path))))
                                      path))
                                  (arc-chat--items (map-elt tool-call :locations)))))
         (text (if (and (stringp title) (stringp command) (not (string-empty-p command))
                        (string-match-p (regexp-quote command) title))
                   title
                 (or command title))))
    (when-let* ((filename (and filepath (file-name-nondirectory filepath)))
                ((not (string-empty-p filename)))
                ((or (not text) (not (string-match-p (regexp-quote filename) text)))))
      (setq text (arc-chat--append-title-detail text filename)))
    (when-let* ((url)
                ((not (string-empty-p url)))
                ((or (not text) (not (string-match-p (regexp-quote url) text)))))
      (setq text (arc-chat--append-title-detail text url)))
    (when (and text (equal text command) (equal (map-elt tool-call :kind) "execute"))
      (setq text (concat "```console\n" text "\n```")))
    (when-let* (((member (map-elt tool-call :kind) '(nil "other")))
                ((null command))
                ((null filepath))
                ((= (length raw-input) 2))
                (value (cadr raw-input))
                ((stringp value))
                ((not (string-empty-p value)))
                ((or (not text) (not (string-match-p (regexp-quote value) text))))
                ((not (seq-find (lambda (c) (string-match-p (regexp-quote value) c))
                                content-texts))))
      (let ((fenced (arc-chat--format-tool-input raw-input)))
        (setq text (if text (concat text "\n\n" fenced) fenced))))
    (dolist (content-text content-texts)
      (unless (and text (string-match-p (regexp-quote content-text) text))
        (setq text (if text (concat text "\n\n" content-text) content-text))))
    (dolist (path paths)
      (when-let* ((basename (file-name-nondirectory path))
                  ((or (not text) (not (string-match-p (regexp-quote path) text))))
                  ((or (not text) (equal basename path) (string-empty-p basename)
                       (not (string-match-p (regexp-quote basename) text)))))
        (setq text (arc-chat--append-title-detail text path))))
    text))

(defun arc-chat--permission-button (action keymap)
  "Return the button of permission ACTION, its keys under KEYMAP."
  (let* ((char (map-elt action :char))
         (option (map-elt action :option))
         (button (arc-chat--make-button :text (map-elt action :label)
                                        :help (map-elt action :label)
                                        :kind 'permission
                                        :keymap keymap
                                        :action (map-elt action :command)))
         (trailing (if (display-graphic-p) 2 3))
         (from (- (length button) (+ trailing 1)))
         (to (- (length button) trailing)))
    ;; The button's own character is where point lands, as agent-shell's.
    (put-text-property from to 'arc-chat-permission-button t button)
    (put-text-property from to 'cursor-sensor-functions
                       (list (lambda (_window _old action)
                               (when (eq action 'entered)
                                 (if char
                                     (message "Press RET or %s to %s" char option)
                                   (message "Press RET to %s" option)))))
                       button)
    button))

(defun arc-chat--permission-text (tool-call)
  "Return the permission card for TOOL-CALL, as agent-shell draws it."
  (let* ((actions (map-elt tool-call :permission-actions))
         (diffs (map-elt tool-call :diffs))
         (keymap (let ((map (make-sparse-keymap)))
                   (dolist (action actions)
                     (when-let* ((char (map-elt action :char)))
                       (define-key map (kbd char) (map-elt action :command))))
                   (when diffs
                     (define-key map "v" #'arc-chat-view-diff))
                   (define-key map (kbd "C-c C-c") #'arc-chat-deny)
                   map))
         (title (arc-chat--permission-title tool-call))
         (view (when diffs
                 (arc-chat--permission-button
                  '((:label . "View (v)") (:option . "view diff") (:char . "v")
                    (:command . arc-chat-view-diff))
                  keymap))))
    (format "╭─

    %s %s %s%s


    %s%s


╰─"
            (propertize arc-chat--permission-icon 'font-lock-face 'arc-warning)
            (propertize "Tool Permission" 'font-lock-face 'arc-permission-title)
            (propertize arc-chat--permission-icon 'font-lock-face 'arc-warning)
            (if title
                (propertize (format "\n\n\n    %s" title) 'font-lock-face 'arc-input)
              "")
            (if view (concat view " ") "")
            (mapconcat (lambda (action) (arc-chat--permission-button action keymap))
                       actions " "))))

(defun arc-chat--draw-permission-card (id)
  "Draw or redraw the permission card of tool call ID."
  (arc-chat--update-fragment :block-id (format "permission-%s" id)
                             :body (arc-chat--permission-text (arc-chat--tool-call id))
                             :expanded t
                             :navigation 'never))

(defun arc-chat--draw-permission (entry)
  "Draw permission ENTRY: its card while it is unanswered.
As agent-shell's `session/request_permission'.  The answered card is
deleted, as agent-shell deletes it."
  (let* ((tool (plist-get entry :toolCall))
         (id (or (plist-get tool :toolCallId) (format "entry-%s" (plist-get entry :id)))))
    (if (plist-get entry :answer)
        (progn
          (when-let* ((call (arc-chat--tool-call id)))
            (setf (alist-get :permission call) nil))
          (arc-chat--delete-fragment arc-chat--turn (format "permission-%s" id)))
      (arc-chat--save-tool-call
       id (append (list (cons :title (or (plist-get tool :title) (plist-get entry :title)))
                        (cons :status (plist-get tool :status))
                        (cons :kind (plist-get tool :kind))
                        (cons :permission (plist-get entry :id))
                        (cons :permission-actions
                              (arc-chat--permission-actions (plist-get entry :options))))
                  (when-let* ((raw (plist-get tool :rawInput))) (list (cons :raw-input raw)))
                  (when-let* ((content (plist-get tool :content))) (list (cons :content content)))
                  (when-let* ((locations (plist-get tool :locations)))
                    (list (cons :locations locations)))
                  (when-let* ((diffs (arc-chat--diff-infos tool))) (list (cons :diffs diffs)))))
      (when-let* ((plan (plist-get (plist-get tool :rawInput) :plan)))
        (arc-chat--update-fragment :block-id (concat id "-plan")
                                   :label-left (propertize "Proposed plan" 'font-lock-face
                                                           'arc-section-heading)
                                   :body (arc-chat--format-plan plan)
                                   :expanded t))
      (arc-chat--draw-permission-card id)
      (setq arc-chat--last-type "session/request_permission"))))

;;;; ARC's own blocks

(defun arc-chat--card (title text keys)
  "Return a card in the permission card's style.
TITLE goes between the icons, TEXT below it and KEYS, a string, last."
  (format "╭─

    %s %s %s


    %s


    %s


╰─"
          (propertize arc-chat--permission-icon 'font-lock-face 'arc-warning)
          (propertize title 'font-lock-face 'arc-permission-title)
          (propertize arc-chat--permission-icon 'font-lock-face 'arc-warning)
          (propertize text 'font-lock-face 'arc-input)
          keys))

(defvar arc-chat--conflict-map
  (define-keymap
    "k" #'arc-chat-conflict-keep
    "t" #'arc-chat-conflict-take
    "d" #'arc-chat-conflict-diff)
  "Keys of a pending conflict entry, attached to its text.")

(defun arc-chat--draw-conflict (entry)
  "Draw conflict ENTRY: a card with ARC's keys while it is open."
  (let* ((id (plist-get entry :id))
         (path (or (plist-get entry :path) ""))
         (answer (plist-get entry :answer))
         (body (if answer
                   (propertize (format "✓ %s (%s)" path answer)
                               'font-lock-face 'arc-section-annotation)
                 (propertize
                  (arc-chat--card
                   "File Conflict"
                   (if (plist-get entry :after-the-fact)
                       (format "The agent wrote %s, which has your unsaved edits." path)
                     (format "The agent wants to write %s, which has unsaved edits or changed on disk."
                             path))
                   (mapconcat (lambda (key)
                                (arc-chat--make-button :text (car key) :help (car key)
                                                       :kind 'conflict
                                                       :keymap arc-chat--conflict-map
                                                       :action (cdr key)))
                              '(("Keep mine (k)" . arc-chat-conflict-keep)
                                ("Take theirs (t)" . arc-chat-conflict-take)
                                ("Diff (d)" . arc-chat-conflict-diff))
                              " "))
                  'keymap arc-chat--conflict-map))))
    (arc-chat--update-fragment :block-id (format "conflict-%s" id)
                               :body (propertize body 'arc-entry-id id)
                               :expanded t :navigation 'never :markdown nil)))

(defvar arc-chat--proposal-map
  (define-keymap
    "RET" #'arc-chat-proposal-diff
    "a" #'arc-chat-proposal-approve
    "A" #'arc-chat-proposal-apply)
  "Keys of a proposal entry, attached to its text.")

(defun arc-chat--proposal-applicable-p (entry)
  "Return non-nil when proposal ENTRY may be applied now."
  (let ((status (plist-get (plist-get entry :verdict) :status)))
    (and (or (equal status "accepted")
             (and (equal status "needs-you") (plist-get entry :approved)))
         (not (plist-get entry :superseded))
         (not (plist-get entry :applied)))))

(defun arc-chat--proposal-text (entry)
  "Return the body of proposal ENTRY: files, verdict, note and keys."
  (let* ((v (plist-get entry :verdict))
         (status (plist-get v :status))
         (before (car (plist-get v :before)))
         (after (car (plist-get v :after))))
    (concat
     (mapconcat #'identity (plist-get entry :files) ", ")
     "  "
     (if (equal status "gating")
         (format "gating (%s)…" (plist-get v :stage))
       (concat (format "static %s · test %s" (plist-get v :static) (plist-get v :test))
               (and before after (format " · score %s -> %s" before after))
               "  " (or status "")))
     (when-let* ((note (plist-get v :note))
                 ((not (string-empty-p note))))
       (concat "\n" (propertize (car (split-string note "\n"))
                                'font-lock-face 'arc-section-annotation)))
     "\n"
     (cond ((plist-get entry :applied)
            (propertize (format "✓ applied as %s" (plist-get entry :applied))
                        'font-lock-face 'arc-section-annotation))
           ((plist-get entry :superseded)
            (propertize "superseded by a newer proposal" 'font-lock-face 'arc-section-annotation))
           (t (concat "[RET] view diff"
                      (and (equal status "needs-you")
                           (not (plist-get entry :approved))
                           "  [a]pprove")
                      (and (arc-chat--proposal-applicable-p entry)
                           "  [A] apply + reload")))))))

(defun arc-chat--draw-proposal (entry)
  "Draw proposal ENTRY: a block headed \"Proposal to ARC\" with ARC's keys."
  (let ((id (plist-get entry :id)))
    (arc-chat--update-fragment
     :block-id (format "proposal-%s" id)
     :label-left (propertize "Proposal to ARC" 'font-lock-face 'arc-section-heading)
     :body (propertize (arc-chat--proposal-text entry)
                       'arc-entry-id id 'keymap arc-chat--proposal-map)
     :expanded t :markdown nil)))

;;;; Notices and errors

(defun arc-chat--error-text (code message raw)
  "Return agent-shell's error box for CODE and MESSAGE.
Its Details button shows RAW, the error as received."
  (format "╭─

  %s Error (%s) %s

  %s

  %s

╰─"
          (propertize "⚠" 'font-lock-face 'arc-error)
          (or code "?")
          (propertize "⚠" 'font-lock-face 'arc-error)
          (or message "¯\\_ (ツ)_/¯")
          (arc-chat--make-button
           :text "Details" :help "Details" :kind 'error
           :action (lambda ()
                     (interactive)
                     (let ((buffer (get-buffer-create "*acp error*")))
                       (with-current-buffer buffer
                         (let ((inhibit-read-only t))
                           (erase-buffer)
                           (pp raw (current-buffer)))
                         (read-only-mode 1))
                       (display-buffer buffer))))))

(defun arc-chat--draw-notice (entry)
  "Draw notice ENTRY: agent-shell's error box for an error, else its text."
  (if-let* ((err (plist-get entry :error)))
      (progn
        (arc-chat--collapse-expanded-group)
        (arc-chat--update-fragment
         :block-id (format "failed-%s-id:?-code:%s" arc-chat--turn
                           (or (plist-get err :code) "?"))
         :body (arc-chat--error-text (plist-get err :code) (plist-get err :message) err)
         :create-new t))
    (arc-chat--update-fragment
     :block-id (format "notice-%s" (plist-get entry :id))
     :body (propertize (or (plist-get entry :text) "")
                       'font-lock-face 'arc-section-annotation))))

;;;; Messages and thoughts

(defun arc-chat--draw-text (drawn markdown wrap)
  "Draw MARKDOWN, a message's text so far, in DRAWN's fragment.
DRAWN is the message's plist in `arc-chat--drawn'.  Text that extends
what is drawn is streamed; text that changed otherwise replaces the
body.  WRAP returns the text to draw from markdown.  Return DRAWN
updated."
  (let ((old (or (plist-get drawn :text) ""))
        (namespace (plist-get drawn :namespace))
        (block (plist-get drawn :block)))
    (cond ((equal markdown old))
          ((string-prefix-p old markdown)
           (arc-chat--stream namespace block (funcall wrap (substring markdown (length old)))
                             (plist-get drawn :fresh)))
          (t (arc-chat--update-fragment :namespace-id namespace :block-id block
                                        :body (funcall wrap markdown) :navigation 'never)))
    (plist-put (plist-put drawn :text markdown) :fresh nil)))

(defun arc-chat--draw-chunks (entry fresh)
  "Draw agent ENTRY's text not drawn yet; FRESH when ENTRY is new here."
  (let ((drawn (gethash (plist-get entry :id) arc-chat--drawn)))
    ;; Moving on to an answer ends the activity run.
    (arc-chat--collapse-expanded-group)
    (when fresh
      (cl-incf arc-chat--chunk-count)
      (setq drawn (list :namespace arc-chat--turn
                        :block (format "%s-agent_message_chunk"
                                       (or (plist-get entry :messageId) arc-chat--chunk-count))
                        :fresh t)))
    (puthash (plist-get entry :id)
             (arc-chat--draw-text drawn (arc-chat--entry-markdown entry) #'identity)
             arc-chat--drawn)
    (setq arc-chat--last-type "agent_message_chunk")))

(defun arc-chat--thought-body (text)
  "Return thought TEXT with the thought body face on both properties."
  (arc--add-text-properties text 'face 'arc-thought-body 'font-lock-face 'arc-thought-body))

(defun arc-chat--draw-thought (entry fresh)
  "Draw thought ENTRY's text not drawn yet; FRESH when ENTRY is new here.
Only the first draw makes the block with its labels and group; the rest
stream, as agent-shell draws a thought's later chunks."
  (let ((markdown (arc-chat--entry-markdown entry))
        (drawn (gethash (plist-get entry :id) arc-chat--drawn)))
    (if (not fresh)
        (setq drawn (arc-chat--draw-text drawn markdown #'arc-chat--thought-body))
      (let ((group-id (arc-chat--group-current-id))
            (icon (if (char-displayable-p (string-to-char arc-chat--thought-process-icon))
                      arc-chat--thought-process-icon
                    "◇")))
        (cl-incf arc-chat--chunk-count)
        (setq drawn (list :namespace arc-chat--turn
                          :block (format "%s-agent_thought_chunk" arc-chat--chunk-count)
                          :text markdown))
        (arc-chat--update-fragment
         :block-id (plist-get drawn :block)
         :label-left (concat icon " " (propertize "Thinking" 'font-lock-face 'arc-section-heading))
         :body (arc-chat--thought-body markdown)
         :group-id group-id
         :group-label arc-chat--activity-group-label
         :group-expanded t)
        (setf (alist-get group-id arc-chat--thoughts 0 nil #'equal)
              (1+ (alist-get group-id arc-chat--thoughts 0 nil #'equal)))
        (arc-chat--refresh-group-header group-id)
        (arc-chat--sync-group-fold group-id)))
    (puthash (plist-get entry :id) drawn arc-chat--drawn)
    (setq arc-chat--last-type "agent_thought_chunk")))

;;;; User entries

(defun arc-chat--insert-user (entry)
  "Insert user ENTRY as comint echoes a submitted input.
That is the prompt, the input, a newline, arc-shell's hidden
end-of-prompt marker and another newline, as arc-shell leaves them."
  (insert (propertize (arc-shell-prompt arc-shell--config)
                      'font-lock-face '(comint-highlight-prompt comint-highlight-prompt)
                      'field 'output)
          (propertize (or (plist-get entry :text) "")
                      'font-lock-face 'comint-highlight-input)
          "\n"
          (propertize "<arc-shell-end-of-prompt>"
                      'arc-shell--marker t
                      'invisible (not arc-shell--show-invisible-markers)
                      'field 'output)
          (propertize "\n" 'field 'output)))

(defun arc-chat--draw-user (entry)
  "Draw user ENTRY above the prompt, or redraw it in place.
Text typed at the prompt is left alone, and point keeps its place."
  (let* ((id (plist-get entry :id))
         (start (gethash id arc-chat--starts))
         (prompt (car comint-last-prompt))
         (type (marker-insertion-type prompt))
         (inhibit-read-only t))
    (unless start
      ;; A new prompt starts a new turn, as agent-shell's request count.
      (arc-chat--flush-stream)
      (cl-incf arc-chat--turn)
      (setq arc-chat--last-type nil))
    (save-restriction
      (widen)
      (let* ((from (if start (marker-position start) (marker-position prompt)))
             (to (if start
                     (next-single-property-change from 'arc-entry-id nil
                                                  (marker-position prompt))
                   from))
             (offset (and (<= from (point)) (< (point) to) (- (point) from)))
             (here (copy-marker (point) (>= (point) to)))
             (buffer-undo-list t))
        (set-marker-insertion-type prompt t)
        (unwind-protect
            (progn
              (delete-region from to)
              (goto-char from)
              (arc-chat--insert-user entry)
              (add-text-properties from (point) `(arc-entry-id ,id read-only t
                                                  front-sticky (read-only)
                                                  rear-nonsticky t))
              (if start
                  (set-marker start from)
                (puthash id (copy-marker from t) arc-chat--starts)))
          (set-marker-insertion-type prompt type)
          (goto-char (if offset (min (+ from offset) (point)) here))
          (set-marker here nil))))
    (arc-chat--reset-undo-history)))

;;;; Replayed prompts

(defun arc-chat--update-text (namespace block-id text create-new)
  "Draw plain TEXT as BLOCK-ID of NAMESPACE above the prompt.
As `agent-shell--update-text'; CREATE-NEW makes a new block."
  (arc-chat--flush-stream)
  (let ((buffer-undo-list t))
    (arc-chat--above-prompt
      (arc-shell-with-auto-scroll-edit
       (arc-ui-update-text :namespace-id namespace :block-id block-id :text text
                           :create-new create-new :no-undo t))))
  (arc-chat--reset-undo-history))

(defun arc-chat--draw-replayed-user (entry fresh)
  "Draw user ENTRY, which `session/load' replayed, as agent-shell draws one.
That is the prompt and the text, without comint's echo; the hidden
end-of-prompt marker comes with what follows, from
`arc-chat--close-replayed-prompt'.  FRESH when ENTRY is new here."
  (let ((drawn (gethash (plist-get entry :id) arc-chat--drawn)))
    (when fresh
      (arc-chat--flush-stream)
      (cl-incf arc-chat--turn)
      (cl-incf arc-chat--chunk-count)
      (setq drawn (list :namespace arc-chat--turn
                        :block (format "%s-user_message_chunk" arc-chat--chunk-count))))
    (arc-chat--update-text (plist-get drawn :namespace) (plist-get drawn :block)
                           (concat (propertize (arc-shell-prompt arc-shell--config)
                                               'font-lock-face '(arc-prompt comint-highlight-prompt)
                                               'field 'output)
                                   (propertize (or (plist-get entry :text) "")
                                               'font-lock-face 'arc-input))
                           fresh)
    (puthash (plist-get entry :id) drawn arc-chat--drawn)
    (setq arc-chat--last-type "user_message_chunk")))

(defun arc-chat--close-replayed-prompt (&optional last)
  "Put the end-of-prompt marker after a replayed prompt just drawn.
As agent-shell, which adds it with the next update.  LAST, when the
replay ends on the prompt, adds the blank line agent-shell adds then."
  (when (equal arc-chat--last-type "user_message_chunk")
    (let ((buffer-undo-list t)
          (inhibit-read-only t))
      (arc-chat--above-prompt
        (arc-shell-insert-end-of-prompt-marker)
        (when last
          (goto-char (point-max))
          (insert (propertize "\n\n" 'field 'output 'read-only t
                              'front-sticky '(read-only)
                              'rear-nonsticky '(field read-only))))))
    (setq arc-chat--last-type nil)
    (arc-chat--reset-undo-history)))

;;;; Drawing an entry

(defun arc-chat--reset-undo-history ()
  "Reset `buffer-undo-list' to undo the prompt's input only.
As `agent-shell--reset-undo-history': undo entries hold positions that
text drawn above the prompt makes stale, and everything but the input is
output, so the history becomes one insertion of the whole input, or
nothing when the input is empty.  No-op where undo is disabled."
  (unless (eq buffer-undo-list t)
    (setq buffer-undo-list
          (when-let* (((arc-chat--live-prompt-p))
                      (input-start (arc-chat--input-start))
                      ((< input-start (point-max))))
            (list (cons input-start (point-max)))))))

(defun arc-chat--draw (entry fresh)
  "Draw ENTRY, by type; FRESH when it is not drawn here yet.
A fresh tool entry that already has an outcome is drawn as its call
and then its update, as a replay of both would draw it."
  (pcase (plist-get entry :type)
    ('user (if (plist-get entry :replayed)
               (arc-chat--draw-replayed-user entry fresh)
             (arc-chat--draw-user entry)))
    ('agent (arc-chat--draw-chunks entry fresh))
    ('thought (arc-chat--draw-thought entry fresh))
    ('tool
     (if (not fresh)
         (arc-chat--draw-tool-update entry)
       (arc-chat--draw-tool-call entry)
       (when (and (eq fresh 'whole)
                  (or (member (plist-get entry :status) '("completed" "failed"))
                      (plist-get entry :content)))
         (arc-chat--draw-tool-update entry))))
    ('plan
     (arc-chat--update-fragment
      :block-id "plan"
      :label-left (propertize "Plan" 'font-lock-face 'arc-section-heading)
      :body (arc-chat--format-plan (plist-get entry :entries))
      :expanded t)
     (setq arc-chat--last-type "plan"))
    ('permission (arc-chat--draw-permission entry))
    ('notice (arc-chat--draw-notice entry))
    ('conflict (arc-chat--draw-conflict entry))
    ('proposal (arc-chat--draw-proposal entry))))

(defun arc-chat--render (entry &optional whole)
  "Draw ENTRY, or the change to it, above the prompt.
WHOLE draws an entry not seen here yet with all it holds, as for one
that was added before this buffer saw it.  Nothing is drawn while the
session starts: `arc-chat--bootstrap-done' draws those entries after
the bootstrap block, as agent-shell draws a replay after its load."
  (when (and arc-chat--bootstrapped
             ;; A replayed entry the restore verbosity leaves out.
             (not (plist-get (gethash (plist-get entry :id) arc-chat--drawn) :skipped)))
    (let* ((id (plist-get entry :id))
           (fresh (unless (or (gethash id arc-chat--drawn) (gethash id arc-chat--starts))
                    (if whole 'whole t))))
      (when fresh
        (puthash id (list :fresh t) arc-chat--drawn))
      (unless (eq (plist-get entry :type) 'user)
        (arc-chat--close-replayed-prompt))
      (arc-chat--draw entry (and fresh (if (memq (plist-get entry :type) '(agent thought))
                                           t
                                         fresh))))))

(defun arc-chat--render-deferred-markup ()
  "Render the markup streaming held back, the turn being over.
As `agent-shell--render-deferred-markup'."
  (save-excursion
    (goto-char (point-min))
    (let ((inhibit-read-only t)
          (buffer-undo-list t)
          (regexp (arc-markdown--link-markup-regexp :as-image? t))
          (match nil))
      (while (setq match (text-property-search-forward 'arc-ui-section 'body #'eq))
        (save-restriction
          (narrow-to-region (prop-match-beginning match) (prop-match-end match))
          (when (or (save-excursion
                      (goto-char (point-min))
                      (re-search-forward regexp nil t))
                    (save-excursion
                      (goto-char (point-max))
                      (beginning-of-line)
                      (and (looking-at arc-markdown--list-item-last-line-regexp)
                           (not (get-text-property (point) 'arc-markdown-list-rendered))
                           (not (arc-markdown--rendered-list-marker-p
                                 (match-beginning 2) (match-end 2)))))
                    (save-excursion
                      (goto-char (point-max))
                      (beginning-of-line)
                      (or (and (looking-at-p arc-markdown--blockquote-last-line-regexp)
                               (not (get-text-property (point) 'arc-markdown-frozen)))
                          (looking-at-p arc-markdown--header-last-line-regexp)))
                    (save-excursion
                      (goto-char (point-max))
                      (beginning-of-line)
                      (or (looking-at-p arc-markdown--table-line-regexp)
                          (and (get-text-property (point) 'arc-markdown-table-source)
                               (not (get-text-property (1- (point-max))
                                                       'arc-markdown-table-source))))))
            (arc-chat--render-markdown :complete t))))))
  (arc-chat--reset-undo-history))

(defun arc-chat--turn-over ()
  "Tidy up once nothing runs: as agent-shell at the end of a turn.
Streamed text is drawn, a replay ending on a prompt is closed, finished
tool calls are forgotten, the expanded activity group folds and
held-back markup renders."
  (arc-chat--flush-stream)
  (arc-chat--close-replayed-prompt t)
  (setq arc-chat--tool-calls
        (let ((unfinished (seq-filter (lambda (pair) (member (map-elt (cdr pair) :status)
                                                             '("pending" "in_progress")))
                                      arc-chat--tool-calls)))
          (seq-filter (lambda (pair)
                        (or (memq pair unfinished)
                            (when-let* ((group (map-elt (cdr pair) :group-id)))
                              (seq-find (lambda (o) (equal (map-elt (cdr o) :group-id) group))
                                        unfinished))))
                      arc-chat--tool-calls)))
  (arc-chat--collapse-expanded-group)
  (arc-chat--draw-stop-reason)
  (arc-chat--render-deferred-markup))

(defun arc-chat--stop-reason-description (stop-reason)
  "Return agent-shell's text for STOP-REASON."
  (pcase stop-reason
    ("end_turn" "Finished")
    ("max_tokens" "Max token limit reached")
    ("max_turn_requests" "Exceeded request limit")
    ("refusal" "Refused")
    ("cancelled" "Cancelled")
    (_ (format "Stop for unknown reason: %s" stop-reason))))

(defun arc-chat--draw-stop-reason ()
  "Draw the line for a turn that did not end with `end_turn', as agent-shell.
A turn that failed has its error box instead, and one with no stop
reason (a session made ready, a replay) draws nothing.  Drawn again in
place, so a second status change after the turn adds nothing."
  (when-let* ((reason (arc-session-stop-reason arc-chat--session))
              ((not (member reason '("end_turn" "error")))))
    (arc-chat--update-fragment :block-id (format "%s-stop-reason" arc-chat--turn)
                               :body (arc-chat--stop-reason-description reason))))

;;;; The bootstrap block

(defconst arc-chat--bootstrap-steps
  '("Creating client..." "Subscribing..." "Initializing..." "Creating session...")
  "The steps agent-shell lists for a new session before Ready.
Shown at once for a backend that reports no steps of its own.")

(defun arc-chat--bootstrap-label (status)
  "Return the \"Starting agent\" label with STATUS."
  (format "%s %s" (arc-chat--status-kind-label status)
          (propertize "Starting agent" 'font-lock-face 'arc-section-heading)))

(defun arc-chat--bootstrap-fragment (&rest args)
  "Call `arc-chat--update-fragment' with ARGS in the bootstrap namespace."
  (apply #'arc-chat--update-fragment :namespace-id "bootstrapping" args))

(defun arc-chat--boxed-message (text)
  "Return TEXT framed in a rounded box, as `agent-shell--make-boxed-message'."
  (let* ((lines (split-string text "\n"))
         (width (apply #'max 1 (mapcar #'string-width lines)))
         (rule (make-string (+ width 2) ?─)))
    (concat "╭" rule "╮\n"
            (mapconcat (lambda (line)
                         (concat "│ " line (make-string (- width (string-width line)) ?\s) " │"))
                       lines "\n")
            "\n╰" rule "╯")))

(defun arc-chat--split-camel (name)
  "Return NAME, a camelCase key, as words: \"loadSession\" gives \"load Session\"."
  (let ((case-fold-search nil))
    (replace-regexp-in-string "\\([a-z]\\)\\([A-Z]\\)" "\\1 \\2" name)))

(defun arc-chat--format-capabilities (capabilities)
  "Return the agent's CAPABILITIES, a plist, as agent-shell lists them.
As `agent-shell--format-agent-capabilities': a group lists what it
enables, and a top-level capability is named alone."
  (let ((rows nil))
    (cl-loop
     for (key value) on capabilities by #'cddr
     do (let ((group (downcase (replace-regexp-in-string
                                " Capabilities$" ""
                                (arc-chat--split-camel (substring (symbol-name key) 1))))))
          (if (arc-chat--plist-p value)
              (when-let* ((items (cl-loop for (k v) on value by #'cddr
                                          when (or (eq v t) (null v))
                                          collect (downcase (arc-chat--split-camel
                                                             (substring (symbol-name k) 1))))))
                (push (list (propertize group 'font-lock-face 'arc-list-name)
                            (propertize (if (= (length items) 1)
                                            (car items)
                                          (concat (string-join (butlast items) ", ")
                                                  " and " (car (last items))))
                                        'font-lock-face 'arc-secondary))
                      rows))
            (push (list (propertize group 'font-lock-face 'arc-list-name) nil) rows))))
    ;; ponytail: agent-shell also lists steering, from the initialize
    ;; reply's `_meta'; ARC keeps no such flag yet.
    (arc-chat--align (nreverse rows) "  " "\n")))

(defun arc-chat--setting-block (what)
  "Return the block id and label of setting a default WHAT."
  (if (equal what "model")
      '("set-model" "Setting model")
    '("set-session-mode" "Setting session mode")))

(defun arc-chat--draw-startup-step (step)
  "Draw STEP, one of the session's `startup' steps, as agent-shell draws it."
  (pcase step
    (`(:step ,text)
     (arc-chat--bootstrap-fragment :block-id "starting"
                                   :label-left (arc-chat--bootstrap-label "in_progress")
                                   :body (if arc-chat--starting-drawn (concat "\n\n" text) text)
                                   :append arc-chat--starting-drawn
                                   :create-new (not arc-chat--starting-drawn))
     (setq arc-chat--starting-drawn t))
    (`(:capabilities ,capabilities)
     (arc-chat--bootstrap-fragment :block-id "agent_capabilities"
                                   :label-left (propertize "Agent capabilities"
                                                           'font-lock-face 'arc-section-heading)
                                   :body (arc-chat--format-capabilities capabilities)))
    (`(:loading ,id)
     (arc-chat--draw-startup-step (list :step (format "Loading session %s..." id)))
     (let ((effective (arc-chat--effective-restore-verbosity)))
       (unless (eq effective arc-chat-session-restore-verbosity)
         (arc-chat--bootstrap-fragment
          :block-id "restore_fallback"
          :body (arc-chat--boxed-message
                 (format "Warning: %s unsupported. Using %s loading"
                         arc-chat-session-restore-verbosity effective))))))
    (`(:resumed ,id)
     (arc-chat--bootstrap-fragment :block-id "resumed_session"
                                   :label-left (format "%s %s"
                                                       (arc-chat--status-kind-label "completed")
                                                       (propertize "Resuming session"
                                                                   'font-lock-face
                                                                   'arc-section-heading))
                                   :expanded t
                                   :body (or id "")))
    (`(:ready . ,_) (arc-chat--draw-ready))
    (`(:setting ,what :value ,value)
     (pcase-let ((`(,id ,label) (arc-chat--setting-block what)))
       (arc-chat--bootstrap-fragment :block-id id
                                     :label-left (propertize label 'font-lock-face
                                                             'arc-section-heading)
                                     :body (format "Requesting %s..." value))))
    (`(:set ,what)
     (arc-chat--bootstrap-fragment :block-id (car (arc-chat--setting-block what))
                                   :body "\n\nDone" :append t))
    (`(:unapplied ,what :value ,value :message ,message)
     (arc-chat--bootstrap-fragment
      :block-id (concat (car (arc-chat--setting-block what)) "-unapplied")
      :body (arc-chat--boxed-message
             (format "Warning: Could not set %s to %s: %s" what value
                     (or message "agent gave no reason")))))))

(defun arc-chat--draw-startup ()
  "Draw the session's `startup' steps not drawn yet."
  (let ((steps (arc-session-startup arc-chat--session)))
    ;; A new start, as a resume, begins the list again.
    (when (< (length steps) arc-chat--startup-drawn)
      (setq arc-chat--startup-drawn 0))
    (dolist (step (nthcdr arc-chat--startup-drawn steps))
      (cl-incf arc-chat--startup-drawn)
      (arc-chat--draw-startup-step step))))

(defun arc-chat--format-modes (modes)
  "Return MODES, alists of :id :name :description, as agent-shell lists them."
  (mapconcat (lambda (mode)
               (let ((name (when (map-elt mode :name)
                             (propertize (format "%s (id: %s)" (map-elt mode :name)
                                                 (map-elt mode :id))
                                         'font-lock-face 'arc-list-name)))
                     (desc (when (map-elt mode :description)
                             (propertize (map-elt mode :description)
                                         'font-lock-face 'arc-secondary))))
                 (if desc (concat name "\n" desc) name)))
             modes
             "\n\n"))

(defun arc-chat--format-commands (commands)
  "Return COMMANDS, ACP command plists, as agent-shell lists them."
  (mapconcat (lambda (command)
               (concat (propertize (concat "/" (plist-get command :name))
                                   'font-lock-face 'arc-list-name)
                       "\n"
                       (propertize (or (plist-get command :description) "")
                                   'font-lock-face 'arc-secondary)))
             (append commands nil)
             "\n\n"))

(defun arc-chat--draw-commands ()
  "Draw the session's slash commands, as agent-shell's bootstrap block."
  (let ((commands (arc-session-commands arc-chat--session)))
    (arc-chat--update-fragment :namespace-id "bootstrapping"
                               :block-id "available_commands_update"
                               :label-left (propertize "Available /commands"
                                                       'font-lock-face 'arc-section-heading)
                               :body (and (not (seq-empty-p commands))
                                          (arc-chat--format-commands commands)))))

(defun arc-chat--config-options ()
  "Return the session's config options as agent-shell keeps them.
Alists of :id :name :description :category :type :current-value and
:options, each value an alist of :value :name :description and, from a
group, :group.  As `agent-shell--normalize-config-options'."
  (mapcar
   (lambda (option)
     `((:id . ,(plist-get option :id))
       (:name . ,(plist-get option :name))
       (:description . ,(plist-get option :description))
       (:category . ,(plist-get option :category))
       (:type . ,(plist-get option :type))
       (:current-value . ,(plist-get option :currentValue))
       (:options . ,(seq-mapcat
                     (lambda (entry)
                       (if (plist-get entry :group)
                           (mapcar (lambda (value)
                                     `((:value . ,(plist-get value :value))
                                       (:name . ,(plist-get value :name))
                                       (:description . ,(plist-get value :description))
                                       (:group . ,(plist-get entry :name))))
                                   (append (plist-get entry :options) nil))
                         (list `((:value . ,(plist-get entry :value))
                                 (:name . ,(plist-get entry :name))
                                 (:description . ,(plist-get entry :description))))))
                     (append (plist-get option :options) nil)))))
   (arc-session-config-options arc-chat--session)))

(defun arc-chat--config-option-by-category (options category)
  "Return the option of OPTIONS in CATEGORY, preferring one whose id is CATEGORY."
  (let ((matches (seq-filter (lambda (o) (equal category (map-elt o :category))) options)))
    (or (seq-find (lambda (o) (equal category (map-elt o :id))) matches)
        (car matches))))

(defun arc-chat--option-values (option keys)
  "Return OPTION's values as alists of KEYS, (ID-KEY NAME-KEY DESCRIPTION-KEY)."
  (mapcar (lambda (value)
            (list (cons (nth 0 keys) (map-elt value :value))
                  (cons (nth 1 keys) (map-elt value :name))
                  (cons (nth 2 keys) (map-elt value :description))))
          (map-elt option :options)))

(defun arc-chat--value-label (name id)
  "Return NAME annotated with ID, or ID alone when NAME adds nothing."
  (if (and name (not (equal name id)))
      (format "%s (id: %s)" name id)
    (format "%s" id)))

(defun arc-chat--format-config-options (options)
  "Return config OPTIONS as agent-shell lists them."
  (mapconcat
   (lambda (option)
     (let* ((prefix "values: ")
            (current (map-elt option :current-value))
            (name (concat (propertize (format "%s (id: %s)" (map-elt option :name)
                                              (map-elt option :id))
                                      'font-lock-face 'arc-list-name)
                          (when (map-elt option :description)
                            (concat ": " (map-elt option :description)))))
            (current-line
             (concat (propertize "current: " 'font-lock-face 'arc-secondary)
                     (arc-chat--value-label
                      (or (map-elt (seq-find (lambda (v) (equal current (map-elt v :value)))
                                             (map-elt option :options))
                                   :name)
                          current)
                      current)))
            (values (when-let* ((values (map-elt option :options)))
                      (concat (propertize prefix 'font-lock-face 'arc-secondary)
                              (mapconcat (lambda (v) (arc-chat--value-label (map-elt v :name)
                                                                            (map-elt v :value)))
                                         values
                                         (concat "\n" (make-string (length prefix) ?\s)))))))
       (string-join (delq nil (list name current-line values)) "\n")))
   options "\n\n"))

(defun arc-chat--format-models (models)
  "Return MODELS as agent-shell lists them.
Each is an alist of :model-id, :name and :description."
  (mapconcat (lambda (model)
               (let ((name (concat (when (map-elt model :name)
                                     (propertize (map-elt model :name)
                                                 'font-lock-face 'arc-list-name))
                                   (when (map-elt model :model-id)
                                     (propertize (format " (id: %s)" (map-elt model :model-id))
                                                 'font-lock-face 'arc-list-name))))
                     (desc (when (map-elt model :description)
                             (propertize (map-elt model :description)
                                         'font-lock-face 'arc-secondary))))
                 (if desc (concat name "\n" desc) name)))
             models "\n\n"))

(defun arc-chat--draw-session-options ()
  "Draw the agent's config options, models and modes.
As `agent-shell--display-session-options': models and modes come from
the config options of their category when there is one."
  (let* ((options (arc-chat--config-options))
         (model-option (arc-chat--config-option-by-category options "model"))
         (mode-option (arc-chat--config-option-by-category options "mode"))
         (models (if model-option
                     (arc-chat--option-values model-option '(:model-id :name :description))
                   (mapcar (lambda (m) `((:model-id . ,(plist-get m :modelId))
                                         (:name . ,(plist-get m :name))
                                         (:description . ,(plist-get m :description))))
                           (plist-get (arc-session-models arc-chat--session) :availableModels))))
         (modes (if mode-option
                    (arc-chat--option-values mode-option '(:id :name :description))
                  (mapcar (lambda (m) `((:id . ,(plist-get m :id))
                                        (:name . ,(plist-get m :name))
                                        (:description . ,(plist-get m :description))))
                          (plist-get (arc-session-modes arc-chat--session) :availableModes)))))
    (dolist (block `(("available_config_options" "Available config options"
                      ,options arc-chat--format-config-options)
                     ("available_models" "Available models" ,models arc-chat--format-models)
                     ("available_modes" "Available modes" ,modes arc-chat--format-modes)))
      (pcase-let ((`(,id ,label ,items ,format) block))
        (when items
          (arc-chat--update-fragment :namespace-id "bootstrapping" :block-id id
                                     :label-left (propertize label 'font-lock-face
                                                             'arc-section-heading)
                                     :body (funcall format items)))))))

(defun arc-chat--draw-ready ()
  "Say Ready in the bootstrap block, then list the agent's options.
As agent-shell once its session is ready, with the slash commands'
block, which later commands fill in place.  A backend that reported no
steps gets agent-shell's new-session steps first."
  (unless arc-chat--ready
    (setq arc-chat--ready t)
    (unless arc-chat--starting-drawn
      (dolist (step arc-chat--bootstrap-steps)
        (arc-chat--draw-startup-step (list :step step))))
    (arc-chat--bootstrap-fragment :block-id "starting"
                                  :label-left (arc-chat--bootstrap-label "completed")
                                  :body "\n\nReady"
                                  :append t)
    (arc-chat--draw-session-options)
    (arc-chat--draw-commands)))

(defun arc-chat--effective-restore-verbosity ()
  "Return the restore verbosity that applies to this agent.
As `agent-shell--effective-restore-verbosity': `minimal' needs an agent
that resumes without a replay, and the others one that loads."
  (let* ((capabilities (plist-get (seq-find (lambda (step) (eq (car step) :capabilities))
                                            (arc-session-startup arc-chat--session))
                                  :capabilities))
         (resume (plist-member (plist-get capabilities :sessionCapabilities) :resume))
         (load (eq (plist-get capabilities :loadSession) t)))
    (cond ((and (eq arc-chat-session-restore-verbosity 'minimal) (not resume) load)
           'first-last)
          ((and (memq arc-chat-session-restore-verbosity '(last first-last full)) (not load))
           'minimal)
          (t arc-chat-session-restore-verbosity))))

(defun arc-chat--replay-turns (entries)
  "Return replayed ENTRIES as prompt turns, lists of entries in order.
A user entry after the agent's activity begins a turn, as agent-shell
groups a replay."
  (let ((turns (list nil)) (answering nil))
    (dolist (entry entries)
      (pcase (plist-get entry :type)
        ('user (when answering (push nil turns) (setq answering nil)))
        ((or 'agent 'thought 'tool 'plan) (setq answering t)))
      (push entry (car turns)))
    (seq-filter #'identity (nreverse (mapcar #'reverse turns)))))

(defun arc-chat--draw-replay (entries)
  "Draw replayed ENTRIES as `arc-chat-session-restore-verbosity' says.
As `agent-shell--render-pending-restore'.  Entries left out are noted as
drawn, so nothing draws them later."
  (let* ((turns (arc-chat--replay-turns entries))
         (count (length turns))
         (note (lambda (text)
                 (arc-chat--bootstrap-fragment :block-id "restore_truncated_history"
                                               :body (arc-chat--boxed-message text))))
         (draw (lambda (turn) (dolist (entry turn) (arc-chat--render entry t)))))
    (pcase (arc-chat--effective-restore-verbosity)
      ('last
       (when (> count 1) (funcall note "Note: truncated history (last only)"))
       (funcall draw (car (last turns))))
      ('first-last
       (funcall draw (car turns))
       (when (> count 2) (funcall note "Note: truncated history (first and last only)"))
       (when (> count 1) (funcall draw (car (last turns)))))
      ('full (mapc draw turns)))
    (dolist (entry entries)
      (unless (gethash (plist-get entry :id) arc-chat--drawn)
        (puthash (plist-get entry :id) '(:skipped t) arc-chat--drawn)))))

(defun arc-chat--bootstrap-done (status)
  "Finish the bootstrap block for STATUS, then draw the entries held back.
A session that is `idle', `working' or `needs-you' started, so the
block says Ready if its backend has not said so.  One that `failed' or
is `done' did not: as agent-shell's, the block stops at the step it
reached.  Either way, entries added meanwhile are drawn, below it."
  (when (memq status '(idle working needs-you))
    (arc-chat--draw-ready))
  (unless arc-chat--bootstrapped
    (setq arc-chat--bootstrapped t)
    (let ((entries (arc-session-entries arc-chat--session)))
      (arc-chat--draw-replay (seq-filter (lambda (e) (plist-get e :replayed)) entries))
      (dolist (entry entries)
        (unless (plist-get entry :replayed)
          (arc-chat--render entry t))))))

;;;; Header

(defun arc-chat--header ()
  "Return the header line: backend, status and, when it has one, mode."
  (let* ((s arc-chat--session)
         (backend (arc-session-backend s)))
    (string-join (delq nil (list (arc-backend-name backend)
                                 (symbol-name (arc-session-status s))
                                 (arc-backend-mode backend s)))
                 " · ")))

;;;; Events

(defun arc-chat--follow-status ()
  "Make the buffer follow the session's status.
Leaving `starting' finishes the bootstrap block.  `working' sets
arc-shell's busy flag.  Any other status ends the turn as agent-shell
does: the turn is tidied up and the busy flag cleared, and the prompt
comes back, as `agent-shell--finish-output' brings it: a live prompt is
kept, so only `arc-shell-finish-output-hook' runs."
  (let ((status (arc-session-status arc-chat--session)))
    (unless (eq status 'starting)
      (arc-chat--bootstrap-done status))
    (pcase status
      ('working (setq arc-shell--busy t))
      ('starting)
      (_
       (unless (eq status 'needs-you)
         (arc-chat--turn-over))
       (setq arc-shell--busy nil)
       (unless (arc-chat--live-prompt-p)
         (arc-shell--output-filter (arc-shell--process)
                                   (arc-shell-prompt arc-shell--config)))
       (run-hooks 'arc-shell-finish-output-hook)))))

(defun arc-chat--handle (event entry)
  "Update this buffer for session EVENT and ENTRY."
  (pcase event
    ((or 'entry-added 'entry-updated) (arc-chat--render entry))
    ('status-changed (arc-chat--follow-status) (force-mode-line-update))
    ('info-changed
     (arc-chat--draw-startup)
     ;; As agent-shell: slash commands fill their block whenever they
     ;; come.  Options and modes are listed once, at Ready; later changes
     ;; show in the header only.
     (when (or arc-chat--ready
               (not (seq-empty-p (arc-session-commands arc-chat--session))))
       (arc-chat--draw-commands))
     (force-mode-line-update))
    ('ended (force-mode-line-update))))

(defun arc-chat--make-subscriber (buffer session)
  "Return the hook function that feeds BUFFER with events of SESSION."
  (lambda (changed event entry)
    (when (and (eq changed session) (buffer-live-p buffer))
      (condition-case err
          (with-current-buffer buffer (arc-chat--handle event entry))
        (error (message "arc-chat: %s: %s" (buffer-name buffer)
                        (error-message-string err)))))))

(defun arc-chat--unsubscribe ()
  "Stop listening for events; the session lives on."
  (remove-hook 'arc-session-events-functions arc-chat--subscriber))

;;;; Commands

(defun arc-chat--input-start ()
  "Return where the text typed at the prompt begins."
  (marker-position (cdr comint-last-prompt)))

(defun arc-chat--input ()
  "Return the text typed at the prompt, trimmed, or nil when it is blank."
  (let ((text (string-trim (buffer-substring-no-properties
                            (arc-chat--input-start) (point-max)))))
    (unless (string-empty-p text) text)))

(defun arc-chat--expand-truncated-regions (prompt)
  "Return PROMPT with each `arc-chat-region-id' span replaced by its full text.
As `agent-shell--expand-truncated-regions': a region quoted into the
prompt shows at most five lines, and the full text is what is sent."
  (arc-with-work-buffer
    (insert prompt)
    (goto-char (point-min))
    (let (match)
      (while (setq match (text-property-search-forward
                          'arc-chat-region-id nil (lambda (_ val) val)))
        (when-let* ((full-text (get-text-property (prop-match-beginning match)
                                                  'arc-chat-region-text))
                    (beg (prop-match-beginning match)))
          (delete-region beg (prop-match-end match))
          (goto-char beg)
          (insert full-text))))
    (buffer-string)))

(defun arc-chat--take-input ()
  "Clear the prompt and return its text, or signal when it is blank.
Truncated regions in it are expanded.  `arc-chat-before-send-hook' runs
first, and the text joins the input ring."
  (unless (arc-chat--input) (user-error "The prompt is empty"))
  (let ((text (string-trim
               (substring-no-properties
                (arc-chat--expand-truncated-regions
                 (buffer-substring (arc-chat--input-start) (point-max)))))))
    (run-hooks 'arc-chat-before-send-hook)
    (comint-add-to-input-history text)
    (arc-shell--write-input-ring-history arc-shell--config)
    (delete-region (arc-chat--input-start) (point-max))
    text))

(defconst arc-chat--builtins '("help" "clear" "config")
  "Inputs arc-shell handles itself while idle, as shell-maker does.")

(defun arc-chat-send (&optional steer)
  "Send the prompt text to the session, which queues it while busy.
The session draws the prompt as its `user' entry.  With a prefix
argument STEER, steer instead, as \\[arc-chat-steer].

While idle, as with agent-shell's `shell-maker-submit', a blank prompt
and the inputs in `arc-chat--builtins' go to `arc-shell-submit' and are
not sent.  \"clear\" erases the buffer's text, not the session's entries:
an entry updated afterwards is drawn anew above the prompt.  While busy
they are queued like any prompt."
  (interactive "P")
  (let ((text (arc-chat--input)))
    (cond (steer (arc-chat-steer))
          ((and text (or (arc-shell-busy) (not (member text arc-chat--builtins))))
           (arc-session-send arc-chat--session (arc-chat--take-input)))
          ((not (arc-shell-busy))
           (arc-shell-submit)
           (when (equal text "clear")
             (maphash (lambda (_id marker) (set-marker marker nil)) arc-chat--starts)
             (clrhash arc-chat--starts)
             (clrhash arc-chat--drawn)
             ;; The cleared transcript is not the input's to bring back.
             (arc-chat--reset-undo-history))))))

(defun arc-chat-steer ()
  "Redirect the running turn with the prompt text, and clear the prompt."
  (interactive)
  (arc-session-steer arc-chat--session (arc-chat--take-input)))

(defun arc-chat-cancel ()
  "Cancel the session's running turn."
  (interactive)
  (arc-session-cancel arc-chat--session))

(defun arc-chat-toggle ()
  "Expand or collapse the block at point."
  (interactive)
  (arc-ui-toggle-fragment))

(defun arc-chat--answer (choice)
  "Answer the head permission request with CHOICE."
  (arc-session-answer arc-chat--session choice))

(defun arc-chat-allow () "Allow the requested action once." (interactive) (arc-chat--answer 'allow))
(defun arc-chat-always () "Allow the requested action from now on." (interactive) (arc-chat--answer 'always))

(defun arc-chat-deny ()
  "Deny the requested action and cancel the turn.
As agent-shell's Reject: the agent does not know why it was refused, so
the turn stops for the person to say."
  (interactive)
  (arc-chat--answer 'deny)
  (arc-session-cancel arc-chat--session))

(defun arc-chat-view-diff ()
  "Show the diffs of the permission request at point's tool call."
  (interactive)
  (let* ((id (cl-find-if (lambda (pair) (map-elt (cdr pair) :permission))
                         arc-chat--tool-calls))
         (text (and id (arc-chat--format-diffs (map-elt (cdr id) :diffs)))))
    (unless text (user-error "No diff to show"))
    (with-current-buffer (get-buffer-create "*arc diff*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert text))
      (diff-mode)
      (view-mode 1)
      (display-buffer (current-buffer)))))

(defun arc-chat--resolve (choice)
  "Resolve the conflict at point with CHOICE."
  (if-let* ((id (get-text-property (point) 'arc-entry-id)))
      (arc-session-resolve-conflict arc-chat--session id choice)
    (user-error "Not on a conflict")))

(defun arc-chat-conflict-keep () "Keep the unsaved edits; the agent's write is refused." (interactive) (arc-chat--resolve 'keep))
(defun arc-chat-conflict-take () "Replace the buffer with the agent's text, and save it." (interactive) (arc-chat--resolve 'take))
(defun arc-chat-conflict-diff () "Show the buffer against the agent's text; the conflict stays open." (interactive) (arc-chat--resolve 'diff))

(defun arc-chat--proposal-act (action)
  "Call the proposal at point's :act with ACTION."
  (let* ((id (get-text-property (point) 'arc-entry-id))
         (entry (and id (arc-session--entry arc-chat--session id))))
    (unless (and entry (eq (plist-get entry :type) 'proposal))
      (user-error "Not on a proposal"))
    (when (and (eq action 'apply) (not (arc-chat--proposal-applicable-p entry)))
      (user-error "This proposal cannot be applied"))
    (funcall (plist-get entry :act) action)))

(defun arc-chat-proposal-diff () "Show the proposal's diff." (interactive) (arc-chat--proposal-act 'diff))
(defun arc-chat-proposal-approve () "Approve the proposal at point." (interactive) (arc-chat--proposal-act 'approve))
(defun arc-chat-proposal-apply () "Apply the proposal at point and reload ARC." (interactive) (arc-chat--proposal-act 'apply))

;;;; Sending a region

(defun arc-chat--file-link (label file line-start line-end)
  "Return LABEL as a link opening FILE at lines LINE-START to LINE-END.
As `agent-shell--make-file-link' with the hint \"open file\"."
  (arc-chat--make-button
   :text label
   :boxed nil
   :action (lambda ()
             (interactive)
             (arc-markdown-visit-file :file file :line-start line-start
                                      :line-end line-end))
   :properties (list 'font-lock-face 'arc-link 'face 'arc-link
                     'cursor-sensor-functions
                     (list (lambda (_window _old-pos action)
                             (when (eq action 'entered)
                               (message "Press RET to open file")))))))

(defun arc-chat--substring-with-faces (start end)
  "Return the text from START to END with only its face properties."
  (let ((text (buffer-substring start end)))
    (set-text-properties 0 (length text) nil text)
    (dolist (prop '(face font-lock-face) text)
      (let ((pos start))
        (while (< pos end)
          (let ((next (next-single-property-change pos prop nil end)))
            (when-let* ((value (get-text-property pos prop)))
              (put-text-property (- pos start) (- next start) prop value text))
            (setq pos next)))))))

(defun arc-chat--numbered-region (from to cap)
  "Return the lines from FROM to TO numbered, as agent-shell previews them.
Past CAP lines, the rest is behind an \"Expand...\" button."
  (save-excursion
    (let* ((first (line-number-at-pos from))
           (last (progn (goto-char to)
                        (when (and (bolp) (not (bobp))) (backward-char))
                        (line-number-at-pos)))
           (lines (progn
                    (goto-char (point-min))
                    (forward-line (1- first))
                    (cl-loop for n from first to last
                             collect (concat (format "   %d: " n)
                                             (arc-chat--substring-with-faces
                                              (line-beginning-position)
                                              (line-end-position)))
                             do (forward-line 1)))))
      (if (<= (length lines) cap)
          (string-join lines "\n")
        (let ((full (string-join lines "\n"))
              (id (gensym "arc-chat-region-")))
          (arc--add-text-properties
           (concat (string-join (seq-take lines cap) "\n")
                   "\n\n   "
                   (arc-chat--make-button
                    :text "Expand..."
                    :help "RET to expand"
                    :action (lambda ()
                              (interactive)
                              (save-excursion
                                (goto-char (point-min))
                                (when-let* ((match (text-property-search-forward
                                                    'arc-chat-region-id id t))
                                            (inhibit-read-only t))
                                  (delete-region (prop-match-beginning match)
                                                 (prop-match-end match))
                                  (goto-char (prop-match-beginning match))
                                  (insert full))))))
           'arc-chat-region-id id
           'arc-chat-region-text full))))))

(defun arc-chat--region-text (start end project)
  "Return the text from START to END as `agent-shell-send-region' sends it.
As `agent-shell--get-region-context': in a file buffer, a link labelled
with the file, relative to PROJECT when inside it, and its lines, then
the text numbered and capped at five lines, or with its faces and no
numbers when it is one line.  Elsewhere, the plain text."
  (let ((file (buffer-file-name)))
    (if (not file)
        (buffer-substring-no-properties start end)
      (let* ((first (line-number-at-pos start))
             (last (save-excursion
                     (goto-char end)
                     (when (and (bolp) (not (bobp))) (backward-char))
                     (line-number-at-pos)))
             (path (if (file-in-directory-p file project)
                       (file-relative-name file project)
                     file)))
        (concat (arc-chat--file-link (if (= first last)
                                         (format "%s:%d" path first)
                                       (format "%s:%d-%d" path first last))
                                     file first last)
                "\n\n"
                (if (= (count-lines start end) 1)
                    (arc-chat--substring-with-faces start end)
                  (arc-chat--numbered-region start end 5)))))))

(defun arc-chat--region-target ()
  "Return the chat buffer a region goes to.
The most recently used one whose session's project holds this buffer's
directory, else the most recently used one."
  (let ((chats (cl-remove-if-not (lambda (b) (eq (buffer-local-value 'major-mode b)
                                                 'arc-chat-mode))
                                 (buffer-list))))
    (or (cl-find-if (lambda (b)
                      (file-in-directory-p
                       default-directory
                       (arc-session-project (buffer-local-value 'arc-chat--session b))))
                    chats)
        (car chats)
        (user-error "No ARC chat buffer"))))

(defun arc-chat-send-region (start end)
  "Quote the text from START to END into a session's prompt.
As `agent-shell-send-region': nothing is sent, and the chat buffer is
shown with point after the text.  The session is the one
`arc-chat--region-target' picks."
  (interactive "r")
  (let* ((buffer (arc-chat--region-target))
         (text (arc-chat--region-text
                start end
                (arc-session-project (buffer-local-value 'arc-chat--session buffer)))))
    (deactivate-mark)
    (pop-to-buffer buffer)
    (goto-char (point-max))
    (insert "\n\n" text)))

;;;; The mode

(defvar-keymap arc-chat-mode-map
  :parent arc-shell-mode-map
  :doc "Keys of the session buffer."
  "<remap> <comint-send-input>" #'arc-chat-send
  "<remap> <comint-delchar-or-maybe-eof>" #'delete-char
  "<remap> <comint-history-isearch-backward-regexp>" #'arc-shell-search-history
  "C-c C-c" #'arc-chat-cancel
  "M-RET" #'arc-chat-steer
  "M-<return>" #'arc-chat-steer)

(defconst arc-chat--shell-name "arc-chat"
  "The arc-shell config name: it names `arc-chat-mode' and its map.")

;; RET is `arc-chat-send', so no input reaches arc-shell's `execute-command'.
(arc-shell-define-major-mode (make-arc-shell-config :name arc-chat--shell-name)
                             arc-chat-mode-map)
(declare-function arc-chat-mode "arc-chat")

(defun arc-chat--prompt (backend-name)
  "Return the prompt for a backend named BACKEND-NAME, as agent-shell's.
\"claude\" gives \"Claude> \" and \"pi\" gives \"Pi> \"."
  (concat (capitalize backend-name) "> "))

;;;; Entry points

(defun arc-chat-buffer (session)
  "Return the live chat buffer of SESSION, or nil."
  (cl-find-if (lambda (b) (eq (buffer-local-value 'arc-chat--session b) session))
              (buffer-list)))

(defun arc-chat-draft-p (session)
  "Return non-nil when SESSION's chat buffer holds unsent prompt text."
  (when-let* ((buffer (arc-chat-buffer session)))
    (with-current-buffer buffer (and (arc-chat--input) t))))

(defun arc-chat-open (session)
  "Return SESSION's chat buffer, creating it and drawing its entries first."
  (or (arc-chat-buffer session)
      (with-current-buffer
          (generate-new-buffer (format "*arc: %s*" (arc-session-title session)))
        (arc-chat-mode)
        (let ((prompt (arc-chat--prompt
                       (arc-backend-name (arc-session-backend session)))))
          (setq-local arc-shell--buffer-name-override (buffer-name)
                      arc-shell-prompt-before-killing-buffer nil)
          (arc-shell--initialize (make-arc-shell-config
                                  :name arc-chat--shell-name
                                  :prompt prompt
                                  :prompt-regexp (regexp-quote prompt))))
        ;; As agent-shell: the prompt arc-shell printed goes, and the
        ;; prompt comes back after its hidden failed-command marker.
        (let ((inhibit-read-only t))
          (erase-buffer))
        (set-marker (process-mark (arc-shell--process)) (point-max))
        (setq arc-chat--session session
              arc-chat--starts (make-hash-table)
              arc-chat--drawn (make-hash-table)
              header-line-format '(:eval (arc-chat--header)))
        (arc-ui-mode +1)
        (add-hook 'arc-ui-post-expand-fragment-at-point-hook
                  #'arc-chat--render-markdown nil t)
        (arc-shell-finish-output :config arc-shell--config :success nil)
        (let ((arc-shell-inhibit-auto-scroll t)
              (status (arc-session-status session)))
          (arc-chat--draw-startup)
          (unless (eq status 'starting)
            ;; Draws every entry, with all it holds.
            (arc-chat--bootstrap-done status))
          (unless (memq status '(starting working needs-you))
            (arc-chat--turn-over)))
        (setq arc-shell--busy (eq (arc-session-status session) 'working))
        (setq arc-chat--subscriber (arc-chat--make-subscriber (current-buffer) session))
        (add-hook 'arc-session-events-functions arc-chat--subscriber)
        (add-hook 'kill-buffer-hook #'arc-chat--unsubscribe nil t)
        (set-buffer-modified-p nil)
        (goto-char (point-max))
        (arc-chat--reset-undo-history)
        (current-buffer))))

(provide 'arc-chat)
;;; arc-chat.el ends here
