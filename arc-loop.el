;;; arc-loop.el --- gate a change to arc against a held-out measurement -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; The contract is docs/superpowers/specs/2026-11-28-self-improvement-loop-design.md.
;; Read that first; this file is the smallest thing that satisfies it.
;;
;; What this is: a candidate change, a gate, a verdict, and a journal row.  What
;; this is NOT, yet, is a proposer.  A candidate comes from a plist a human
;; writes, so the gate can be made trustworthy before a model is plugged into it.
;; Every interesting failure of a loop like this is a gate failure, and a gate
;; failure found by a model is a gate failure found late and expensively.
;;
;; Three decisions here are load-bearing, and each one was chosen against the
;; cheaper alternative:
;;
;;   - Every gate runs in a BATCH process, never in the daemon.  `bin/arc' is
;;     right that a batch CLI would be the wrong transport for retrieval, but a
;;     gate is the opposite case: it needs a disposable image.  The daemon's
;;     image cannot be snapshotted (`dump-emacs-portable' has no way to capture a
;;     live session with a sqlite handle and a running server), so any in-daemon
;;     revert would be a reload at best and a restart at worst.  The daemon is
;;     therefore never mutated at all before a candidate is accepted, and in this
;;     version not even then.
;;
;;   - Nothing here writes to the repository unless a candidate is accepted, and
;;     in this version an acceptance is only recorded.  Installing is a human
;;     step.  That makes the whole loop safe to run against a live arc today,
;;     which is worth more right now than an automatic install whose revert
;;     semantics have never been exercised.
;;
;;   - A class A candidate is scored by `arc-eval-fuse' -- the OFFLINE fusion --
;;     against a cached pair of arms.  So a class A candidate must live in
;;     arc-eval.el's fusion path or in one of the two RRF settings, or the
;;     measurement is of code the live query never runs.  That restriction is
;;     enforced mechanically rather than trusted, and the harness's own
;;     offline-reproduces-live check is a precondition for acceptance.
;;
;; A self-improvement session's proposal, a diff over the whole tree, is gated
;; here too, by `arc-loop-gate-proposal', so the forbidden list protects the
;; whole decision: no proposal can change the rules that judge it.  That gate
;; runs asynchronously, because the interactive Emacs must stay usable for the
;; two to three minutes a suite and a cold score gate take.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'arc)
(require 'arc-eval)

(defgroup arc-loop nil
  "Gate a change to arc against a held-out measurement."
  :group 'arc)

(defcustom arc-loop-emacs (expand-file-name invocation-name invocation-directory)
  "Emacs used for the gate processes.
The binary running this session, so the gate and the session agree on a
version, and a Nix-provided Emacs is found without naming a store path."
  :type 'file :group 'arc-loop)

(defcustom arc-loop-eval-split 'dev
  "Split the score gate measures on.
`dev' and never `test': a tuning loop that reads `test' once has spent
it, and there is no path back to an honest number."
  :type '(choice (const dev) (const test)) :group 'arc-loop)

(defcustom arc-loop-scratch-directory
  (expand-file-name "arc-loop" temporary-file-directory)
  "Directory holding candidate copies, arm caches and batch drivers.
A STABLE path, not a per-process one, and the reason is the cache: an arm
cache costs 155-158 seconds to build and 0.09 seconds to reuse, so a
directory that moved with the process id would make every session rebuild
it.  Reusing a stale cache is not a risk the path has to prevent -- the
file name is a hash of the eval set and the corpus generation, so a cache
from a different corpus is not found, not mistaken for current.  The
values in `temporary-file-directory' are cleared on reboot."
  :type 'directory :group 'arc-loop)

(defconst arc-loop-forbidden-targets
  '("arc-loop.el" "test/run.sh" "test/arc-test-helpers.el" "test/arc-test-vec0.el")
  "Files a candidate may never change.
`arc-loop.el' is here because a loop that can rewrite its own gate is a
loop whose verdicts cannot be trusted, which defeats the point of having
one.  The test runner and the test helpers are here for the same reason:
changing them changes what \"the suite passes\" means.")

(defconst arc-loop-forbidden-symbols
  '(arc-eval-set-file arc-eval-question-split arc-eval-split
    arc-eval-metrics arc-eval--objective arc-eval--better-p
    arc-eval--group-rank arc-eval--expect-sql arc-eval-k
    arc-eval-read-set)
  "Symbols a candidate may never change.
These are the grader.  `arc-eval-question-split' is the entry that would
otherwise look harmless: changing its hash reshuffles which questions are
held out while leaving the eval set and every metric byte-identical.

Checked as a regular expression over the diff text, so this is a cheap
first refusal and not the protection: a name built at run time walks past
it.  The protection is the sandbox -- see `arc-loop-bwrap-program'.")

(defconst arc-loop-class-a-targets '("arc-eval.el")
  "Files a class A candidate may change.
Class A reuses a cached pair of arms, so it can only measure code that
runs after the arms exist -- the offline fusion in arc-eval.el.")

(defconst arc-loop-class-a-settings '(arc-rrf-k arc-rrf-semantic-weight)
  "Settings a class A candidate may change.
The two fusion weights, and nothing else.  A setting that changes the
arms themselves -- `arc-knn-candidates', for instance -- is class B,
because reusing a cache built under the old value would score the
candidate against arms it never produced.")

;;; Candidates ---------------------------------------------------------------

(defun arc-loop-setting (setting &optional class)
  "Return a one-setting candidate.
SETTING is a cons of (SYMBOL . VALUE).  CLASS defaults to \"a\"."
  (arc-loop-settings (list setting) class))

(defun arc-loop-settings (settings &optional class)
  "Return a candidate that binds SETTINGS.
SETTINGS is an alist of (SYMBOL . VALUE), applied with `setq' in the gate
process before scoring.  CLASS defaults to \"a\".

The target names the value as well as the symbol -- `arc-search-pool=300'
-- because the journal's target is what decides whether a candidate has
already been accepted, and a bare symbol name cannot tell 300 from 600."
  (list :kind "setting" :class (or class "a")
        :target (mapconcat (lambda (c) (format "%s=%S" (car c) (cdr c))) settings ", ")
        :settings settings))

(defun arc-loop-code (target diff &optional class)
  "Return a code candidate patching TARGET with DIFF.
TARGET is a file name relative to the repository root.  DIFF is a unified
diff applied with `patch -p1'.  CLASS defaults to \"a\"."
  (list :kind "code" :class (or class "a") :target target :diff diff))

(defun arc-loop--null-candidate ()
  "Return the null mutation: settings at the values they already hold."
  (arc-loop-settings (list (cons 'arc-rrf-k arc-rrf-k)
                           (cons 'arc-rrf-semantic-weight arc-rrf-semantic-weight))))

;;;###autoload
(defun arc-loop-null-trial ()
  "Run the null mutation: settings at the values they already hold.
Every number the gate produces must be identical, so the verdict must be
`rejected'.  If a no-op candidate is ever accepted, the gate is broken
somewhere -- a cache leaking between the two runs, a diff that did not
apply, a stale corpus generation -- and the generation it happened in is
void.  It is the cheapest check available and the only one that tests the
decision rather than the metric."
  (interactive)
  (arc-loop-run (arc-loop--null-candidate)))

;;; Preconditions ------------------------------------------------------------

(defun arc-loop--repo-root ()
  "Return the directory the running arc was loaded from."
  (file-name-directory (locate-library "arc")))

(defun arc-loop--eval-set-hash ()
  "Return the sha256 of the eval set file's bytes."
  (with-temp-buffer
    (insert-file-contents-literally arc-eval-set-file)
    (secure-hash 'sha256 (current-buffer))))

(defun arc-loop--corpus-generation ()
  "Return a fingerprint of the indexed corpus.
Sources, their newest `indexed_at', the chunk count, and the stored
embedder -- cheap facts that together move when anything a trial depends
on moves.

The embedder is there because `arc-recalculate-embeddings' replaces every
stored vector without touching `sources': without it a trial spanning a
re-embed would be scored against arms built from the old vectors.  A
re-embed with the SAME model and width still does not move it, and does
not need to: the vectors it writes are the ones it replaced."
  (let ((row (car (sqlite-select
                   (arc-db)
                   "SELECT count(*), max(indexed_at),
                           (SELECT count(*) FROM data) FROM sources;")))
        (embedder (arc-stored-embedder)))
    (format "%s-%s-%s-%s:%s" (nth 0 row) (nth 1 row) (nth 2 row)
            (nth 0 embedder) (nth 1 embedder))))

(defun arc-loop--preconditions ()
  "Signal unless the loop can produce a comparable measurement.
Check the eval set against the corpus before anything is scored: an
expectation naming a source the corpus does not contain is
indistinguishable from a retrieval failure, and a round of analysis went
into exactly that once."
  ;; State the scope, before anything is measured.  An unscoped question means
  ;; `arc-enabled-collections' -- see `arc-scope-normalize' -- and a batch Emacs
  ;; loads no operator config, so the default (one collection, `builtin manuals')
  ;; can be in force in a process while the gates themselves use the plan.  That
  ;; mismatch is how this loop once reported a 0.3257 baseline over a corpus
  ;; narrower than the one it named.
  ;;
  ;; It now REPORTS rather than refuses, which is a reversal worth its reason: the
  ;; gate is immune by construction -- the driver settles the scope and the cache
  ;; key is the plan's -- so refusing would block honest batch runs to guard nothing.
  ;; Saying it out loud is what stops the output being read as a figure about a
  ;; corpus this process cannot see.
  (unless (arc-eval-scope-consistent-p)
    (message "arc-loop: `arc-enabled-collections' here is %S but the plan is %S -- \
the gate uses the plan, so the measurement is unaffected, but this process's own \
arc calls are not seeing the plan's corpus"
             arc-enabled-collections (mapcar #'car arc-index-plan)))
  (unless (file-exists-p arc-eval-set-file)
    (error "arc-loop: no eval set at %s" arc-eval-set-file))
  (let ((bad (length (arc-eval-validate))))
    (when (> bad 0)
      (error "arc-loop: %d eval expectation(s) name a source the corpus lacks; \
run M-x arc-eval-check and fix the SET, not arc" bad))))

;;; The guardrails -----------------------------------------------------------

(defun arc-loop--diff-targets (diff)
  "Return the files DIFF claims to patch, read from its +++ headers."
  (let (files)
    (dolist (line (split-string diff "\n"))
      (when (string-match "\\`+++ [ab]/\\(.+?\\)\\(?:\t.*\\)?\\'" line)
        (push (match-string 1 line) files)))
    (nreverse files)))

(defun arc-loop--diff-changes (diff)
  "Return the lines of DIFF that change something: its `+' and `-' lines.
Context is not a change, and three lines of it can quote a definition the
guardrails name: `arc-eval--rr' sits immediately above `arc-eval-metrics', so
a patch to the first was refused as though it touched the second.  What the
guardrail is for is a candidate that ALTERS the grader, and an alteration is
on one of these lines -- as is a call added to one, which is the case the
cheap first refusal is really for."
  (let ((in-header t) changes)
    ;; `---' and `+++' are headers only between a `diff --git' line (or the
    ;; start) and that file's first `@@'.  In a hunk they are content, so an
    ;; added line "+++ (arc-eval--objective)" is a change like any other.
    (dolist (line (split-string diff "\n"))
      (cond
       ((string-prefix-p "diff --git " line) (setq in-header t))
       ((string-prefix-p "@@" line) (setq in-header nil))
       ((and in-header (or (string-prefix-p "+++ " line)
                           (string-prefix-p "--- " line))))
       ((or (string-prefix-p "+" line) (string-prefix-p "-" line))
        (push line changes))))
    (mapconcat #'identity (nreverse changes) "\n")))

(defun arc-loop--forbidden-hit (candidate)
  "Return a description of the first guardrail CANDIDATE violates, or nil.
The `+++' headers are checked against the declared `:target' because the
guardrails above name files and symbols in the TARGET, while `patch -p1'
applies whatever the diff names.  Without this, a candidate could declare
arc-eval.el and patch arc-search.el, passing the class A restriction and
the forbidden list on its way to being measured as something it is not."
  (let* ((target (or (plist-get candidate :target) ""))
         (diff (or (plist-get candidate :diff) ""))
         (declared (arc-loop--diff-targets diff))
         (settings (plist-get candidate :settings)))
    (cond
     ((member target arc-loop-forbidden-targets) (format "file %s" target))
     ((cl-loop for sym in arc-loop-forbidden-symbols
               when (string-match-p (format "\\_<%s\\_>" (regexp-quote (symbol-name sym)))
                                    (arc-loop--diff-changes diff))
               return (format "symbol %s" sym)))
     ((cl-loop for cell in settings
               when (memq (car cell) arc-loop-forbidden-symbols)
               return (format "symbol %s" (car cell))))
     ;; A headerless diff is not checked here: it cannot patch anything, and
     ;; `arc-loop--apply-diff' reports it as a gate failure.  This clause is
     ;; for a diff that names one file while the candidate claims another.
     ((and declared (not (equal declared (list target))))
      (format "the diff patches %S but the candidate declares %S" declared target)))))

(defun arc-loop--class-a-compatible-p (class candidate)
  "Return non-nil when a class A CANDIDATE is measurable as class A.
See `arc-loop-class-a-targets' and `arc-loop-class-a-settings' for why
this is enforced rather than trusted."
  (or (not (equal class "a"))
      (pcase (plist-get candidate :kind)
        ("code" (member (plist-get candidate :target) arc-loop-class-a-targets))
        ("setting" (cl-every (lambda (cell) (memq (car cell) arc-loop-class-a-settings))
                             (plist-get candidate :settings)))
        (_ nil))))

;;; Guardrails for a proposal that is a whole-worktree diff -----------------

(defconst arc-loop-retrieval-files
  '("arc.el" "arc-search.el" "arc-index.el" "arc-db.el" "arc-chunk.el"
    "arc-source*.el" "arc-scope.el" "arc-rollup.el" "arc-eval.el")
  "Glob patterns for the files that decide what retrieval returns.
A proposal that changes one of these is scored against the baseline.")

(defconst arc-loop--header-regexp "\\`diff --git a/\\(.+?\\) b/\\(.+\\)\\'"
  "Matches a plain `diff --git' preamble.")

(defun arc-loop-proposal-files (diff)
  "Return the distinct files DIFF names, in order, from its `diff --git' lines."
  (let (files)
    (dolist (line (split-string diff "\n"))
      (when (string-match arc-loop--header-regexp line)
        (dolist (f (list (match-string 1 line) (match-string 2 line)))
          (cl-pushnew f files :test #'equal))))
    (nreverse files)))

(defun arc-loop-retrieval-p (files)
  "Non-nil when any of FILES matches `arc-loop-retrieval-files'."
  (cl-some (lambda (f)
             (cl-some (lambda (glob) (string-match-p (wildcard-to-regexp glob) f))
                      arc-loop-retrieval-files))
           files))

(defun arc-loop-proposal-refusal (diff)
  "Return a string naming the first rule DIFF breaks, or nil.
Checks, in order: an empty diff, a forbidden file (added, changed or
deleted), and a grader symbol on a changed line."
  (let ((files (arc-loop-proposal-files diff)))
    (cond
     ;; Fail closed: a header this file cannot parse could name a forbidden
     ;; file, and git quotes paths holding unusual bytes.
     ((cl-loop for line in (split-string diff "\n")
               when (and (string-prefix-p "diff --git " line)
                         (or (string-search "\"" line)
                             (not (string-match arc-loop--header-regexp line))))
               return (format "unparsed header: %s" line)))
     ((or (null files) (string-blank-p diff)) "empty diff")
     ((cl-loop for f in files
               when (member f arc-loop-forbidden-targets) return (format "file %s" f)))
     ((cl-loop for sym in arc-loop-forbidden-symbols
               when (string-match-p (format "\\_<%s\\_>" (regexp-quote (symbol-name sym)))
                                    (arc-loop--diff-changes diff))
               return (format "symbol %s" sym))))))

(defun arc-loop--test-forms (file)
  "Return FILE's top-level forms, or `unreadable' when reading fails.
End of file is the normal end; any other error means the file does not read."
  (condition-case nil
      (with-temp-buffer
        (insert-file-contents file)
        (let (forms)
          (condition-case nil
              (while t (push (read (current-buffer)) forms))
            (end-of-file nil))
          (nreverse forms)))
    (error 'unreadable)))

(defun arc-loop-test-snapshot (dir files)
  "Record, for each of FILES under test/ that exists in DIR, its content.
An `.el' file is recorded as its forms, any other file as its raw text.
Return an alist of (FILE . SNAPSHOT)."
  (cl-loop for f in files
           for path = (expand-file-name f dir)
           when (and (string-prefix-p "test/" f) (file-regular-p path))
           collect (cons f (if (string-suffix-p ".el" f)
                               (arc-loop--test-forms path)
                             (with-temp-buffer
                               (insert-file-contents-literally path)
                               (buffer-string))))))

(defun arc-loop--redefines-p (old new)
  "Non-nil when a form in NEW, absent from OLD, defines a name OLD defines.
A second `ert-deftest' of the same name replaces the first when loaded."
  (let* ((kinds '(ert-deftest defun defmacro defvar defconst defcustom cl-defun))
        (key (lambda (f) (and (consp f) (memq (car f) kinds) (consp (cdr f))
                              (cons (car f) (cadr f))))))
    (cl-some (lambda (f)
               (and (not (member f old))
                    (funcall key f)
                    (cl-some (lambda (o) (equal (funcall key o) (funcall key f))) old)))
             new)))

(defun arc-loop-changes-existing-tests-p (before dir)
  "Return the first file in BEFORE whose old content DIR does not preserve.
BEFORE comes from `arc-loop-test-snapshot'.  An `.el' file keeps its old
forms when each still appears, `equal', in the new file: added forms are
fine, and comments and whitespace are not forms.  Any other file must be
byte-identical.  A file that is gone or does not read counts as changed."
  (cl-loop for (f . old) in before
           for path = (expand-file-name f dir)
           unless (and (file-regular-p path)
                       (if (string-suffix-p ".el" f)
                           (let ((new (arc-loop--test-forms path)))
                             (and (listp old) (listp new)
                                  (cl-every (lambda (form) (member form new)) old)
                                  (not (arc-loop--redefines-p old new))))
                         (equal old (with-temp-buffer
                                      (insert-file-contents-literally path)
                                      (buffer-string)))))
           return f))

(defun arc-loop-no-regression-p (base cand)
  "Non-nil when the proposal CAND does not regress against BASE.
The mirror of the gain rule: it regresses only when BASE beats CAND on the
objective and wins at least `arc-loop-resample-min-folds' folds."
  (not (and (arc-eval--better-p (plist-get base :objective)
                                (plist-get cand :objective))
            (>= (arc-loop--folds-won cand base) arc-loop-resample-min-folds))))

;;; The scratch copy ---------------------------------------------------------

(defun arc-loop--ensure-scratch-directory ()
  "Create `arc-loop-scratch-directory' if it does not exist.
Top-level rather than a side effect inside `arc-loop--cache-file', which
is named for computing a path and is called from tests that should not be
creating directories."
  (make-directory arc-loop-scratch-directory t))

(defconst arc-loop--gated-directories '("test" "bin" "docs" "crew")
  "Directories the scratch copy carries whole, besides the root `arc*.el' files.
Several suites read bin/arc, README.org, docs/ and the crew briefs;
without them the test gate failed every candidate, the null one too.")

(defun arc-loop--gated-file-p (file)
  "Non-nil when FILE, relative to the repository, is in the scratch copy.
A root-level `arc*.el' file, README.org, or a file under one of
`arc-loop--gated-directories'.  `arc-loop--scratch-copy' copies exactly
these, so a proposal touching anything else cannot be gated."
  (or (and (not (string-search "/" file))
           (or (equal file "README.org")
               (string-match-p (wildcard-to-regexp "arc*.el") file)))
      (member (car (split-string file "/")) arc-loop--gated-directories)))

(defun arc-loop--scratch-copy (&optional root)
  "Return a fresh copy of ROOT, default the repo root, to patch and gate in.
Copying beats a git worktree here: the gates need a directory that a
patched file can be compiled and tested in, this package is a few hundred
kilobytes of elisp, and a worktree would make an accepted candidate
indistinguishable from an unrelated branch."
  (arc-loop--ensure-scratch-directory)
  (let ((dst (make-temp-file (file-name-concat arc-loop-scratch-directory "candidate-") t))
        (root (or root (arc-loop--repo-root))))
    (dolist (f (file-expand-wildcards (expand-file-name "arc*.el" root)))
      (copy-file f (expand-file-name (file-name-nondirectory f) dst) t))
    (dolist (d arc-loop--gated-directories)
      (copy-directory (expand-file-name d root) (expand-file-name d dst) t nil))
    (copy-file (expand-file-name "README.org" root) (expand-file-name "README.org" dst) t)
    dst))

(defun arc-loop--apply-diff (scratch target diff)
  "Apply DIFF for TARGET inside SCRATCH.  Return non-nil on success.
TARGET is already known to be the only file DIFF names -- see
`arc-loop--forbidden-hit' -- so this is `patch -p1' and a check that the
patch really touched the file it claimed to.  A nil TARGET skips that check,
for a multi-file diff that adds and deletes files."
  (let ((patchfile (make-temp-file "arc-loop-patch" nil ".diff")))
    (unwind-protect
        (progn
          (with-temp-file patchfile
            (insert diff)
            (unless (string-suffix-p "\n" diff) (insert "\n")))
          (and (or (null target) (file-exists-p (expand-file-name target scratch)))
               (zerop (call-process "patch" nil nil nil "-N" "-f" "-p1" "-d" scratch "-i" patchfile))))
      (ignore-errors (delete-file patchfile)))))

;;; The sandbox --------------------------------------------------------------

(defcustom arc-loop-bwrap-program "bwrap"
  "Bubblewrap, which every gate that runs a CODE candidate runs under.
Model-written code is compiled -- which runs its macros and
`eval-when-compile' forms -- tested, and loaded by the score gate.  As the
user, with the home directory writable, that is arbitrary code against the
operator's files and the live index.  The forbidden-symbol guard is a
regular expression over the diff text, a cheap first refusal and nothing
more: `(intern (concat ...))' walks past it.  The sandbox is the protection.

When this is not found a code candidate is gated out, never run bare.  A
setting candidate needs no sandbox: it runs arc's own code with a value."
  :type 'string :group 'arc-loop)

(defun arc-loop--sandbox-available-p ()
  "Non-nil when `arc-loop-bwrap-program' can be run."
  (executable-find arc-loop-bwrap-program))

(defun arc-loop--sandbox (scratch &rest needs)
  "The bwrap command prefix confining a code candidate to SCRATCH.
Read-only: /nix and the system paths Emacs and test/run.sh need, and
`package-user-dir' and the vec0 extension wherever they live.  Read-write:
SCRATCH and a private /tmp.  The home directory is not mounted, so none of
it is readable from in here.

What bwrap does create is the mount-point directories it is handed a
destination for, `package-user-dir' among them, and those are writable
directories on the sandbox's own root rather than the operator's.  A
candidate that writes to a path under one therefore does not fail: the
write is accepted, lands in there, and goes away with the sandbox.  A path
whose parent no mount point created -- anything under the repository, for
instance -- does fail, and the static gate reports that as a failed
compile.  What the sandbox guarantees either way is the part that matters:
nothing outside SCRATCH reaches the host.

NEEDS may hold `:index', which mounts the database directory and the eval
set read-only for the score gate, and `:net'.  The network is the
tradeoff: bwrap shares all of it or none, and both the score gate (which
re-embeds every question when it builds an arm cache) and the suite
(several tests embed through the live endpoint) need the embedding
endpoint.  A candidate's code can therefore reach the network in those two
gates; it can write nothing but SCRATCH.  The static gate gets no network.

The operator's configuration file (`arc-config-file'), when it exists,
is mounted read-only at its own path and named in ARC_CONFIG: HOME is
SCRATCH in here, so the default path would resolve to a file that is not
there, and a gate that loads arc without the operator's plan, collections
and embedder measures a different corpus from the one the operator
searches.

Reading the database read-only needs its -wal and -shm files to exist,
which they do while another connection holds it open -- and the caller of
`arc-loop-run' always does, since its preconditions query the index.

Signal when bwrap is missing: an unsandboxed fallback is the one thing
this function must never return."
  (let ((bwrap (or (arc-loop--sandbox-available-p)
                   (error "arc-loop: no sandbox: install bubblewrap")))
        (ro (lambda (path) (when (and path (file-exists-p path))
                             (list "--ro-bind" path path)))))
    (append
     (list bwrap "--unshare-all")
     (when (memq :net needs) (list "--share-net"))
     (list "--die-with-parent" "--new-session"
           "--ro-bind" "/nix" "/nix" "--ro-bind" "/etc" "/etc")
     (mapcan (lambda (p) (list "--ro-bind-try" p p))
             '("/run/current-system" "/usr" "/bin" "/lib" "/lib64"))
     (list "--dev" "/dev" "--proc" "/proc" "--tmpfs" "/tmp"
           "--bind" scratch scratch
           "--chdir" scratch
           "--setenv" "HOME" scratch
           ;; The Emacs running this session first, so test/run.sh's bare
           ;; `emacs' resolves even when the user's profile is under the
           ;; (unmounted) home directory.
           "--setenv" "PATH" (concat (file-name-directory arc-loop-emacs) ":"
                                     (or (getenv "PATH") "")))
     (funcall ro (expand-file-name package-user-dir))
     (funcall ro arc-sqlite-vec-path)
     (when-let* ((config (and arc-config-file (expand-file-name arc-config-file)))
                 ((file-exists-p config)))
       (list "--ro-bind" config config "--setenv" "ARC_CONFIG" config))
     (when (memq :index needs)
       (append (funcall ro arc-db-directory)
               (funcall ro arc-eval-set-file)))
     (list "--"))))

;;; The static and test gates ------------------------------------------------

(defun arc-loop--tail (string &optional n)
  "Return the last N characters of STRING, the whole of it when shorter."
  (if (and n (> (length string) n)) (substring string (- (length string) n)) string))

(defun arc-loop--start (name command callback &optional environment)
  "Run COMMAND, a list, without blocking; return the process.
Output and errors go to one buffer, \" *arc-loop-NAME*\".  When the process
exits, CALLBACK is called with the exit code and the output, and the buffer
is killed.  ENVIRONMENT is prepended to `process-environment'.  A program
that cannot start calls CALLBACK with 127 and the error message, so a
caller has one path to handle rather than a signal and a callback."
  (let ((buf (generate-new-buffer (format " *arc-loop-%s*" name)))
        (process-environment (append environment process-environment)))
    (condition-case err
        (make-process
         :name (format "arc-loop-%s" name) :buffer buf :command command
         :connection-type 'pipe :noquery t
         :sentinel
         (lambda (proc _event)
           (unless (process-live-p proc)
             (let ((out (with-current-buffer buf (buffer-string))))
               (kill-buffer buf)
               (funcall callback (process-exit-status proc) out)))))
      (error
       (kill-buffer buf)
       (funcall callback 127 (error-message-string err))
       nil))))

(defun arc-loop--run-sync (command &optional environment)
  "Run COMMAND, a list, and return (EXIT . OUTPUT).
The synchronous half of `arc-loop--start', for the batch tools."
  (let ((process-environment (append environment process-environment)))
    (with-temp-buffer
      (let ((status (apply #'call-process (car command) nil t nil (cdr command))))
        (cons status (buffer-string))))))

(defun arc-loop--static-command (scratch files)
  "The sandboxed command that byte-compiles FILES, relative to SCRATCH."
  (append (arc-loop--sandbox scratch)
          (list arc-loop-emacs "-Q" "-batch" "-L" scratch
                "--eval" "(progn (require 'package) (package-initialize))"
                "-f" "batch-byte-compile")
          (mapcar (lambda (f) (expand-file-name f scratch)) files)))

(defun arc-loop--static-verdict (exit output)
  "Return (:status :output) for a static gate that exited EXIT with OUTPUT.
The standard is the package's own: `test/run.sh' already fails a build on any
`Warning:' line, and a loop that negotiated a weaker one for itself would be
measuring a different package than CI builds."
  (list :status (if (and (zerop exit) (not (string-match-p "Warning:" output)))
                    "pass" "fail")
        :output (arc-loop--tail output 2000)))

(defun arc-loop--static-gate (scratch target)
  "Byte-compile TARGET, a file or a list of files, inside SCRATCH.
Return a plist with :status and :output; see `arc-loop--static-command' and
`arc-loop--static-verdict'.  Synchronous."
  (let ((r (arc-loop--run-sync
            (arc-loop--static-command scratch (ensure-list target)))))
    (arc-loop--static-verdict (car r) (cdr r))))

(defconst arc-loop-failures-limit 10
  "Failing tests recorded from a suite run before the list is cut.
A note is read by whoever decides what to do next; ten names say whether this
is one mistake or a broken tree, and the hundredth name does not.")

(defun arc-loop--test-failures (output)
  "Return the FAILED lines of a `test/run.sh' OUTPUT, at most the limit.
Its own function so it can be tested without running a suite.  The gate used
to read its suite output only through `arc-loop--tail', which keeps the last
few thousand characters, so a suite that failed early was exactly the case
that went unrecorded: `test-arc-search-consult' failed thirty lines from the
end of a 52-suite run, the journal kept only the summary line, and the reason
had to be reproduced by hand."
  (seq-take (seq-filter (lambda (line) (string-match-p "\\`[ \t]*FAILED" line))
                        (split-string (or output "") "\n"))
            arc-loop-failures-limit))

(defun arc-loop--test-command (scratch)
  "The sandboxed command that runs the package's suite inside SCRATCH.
With the network -- see `arc-loop--sandbox'.  `test/run.sh' rather than a
reimplementation: it already byte-compiles everything, runs every suite, and
fails when a suite opens the operator's real database.  Reusing it means the
gate and CI cannot drift apart."
  (append (arc-loop--sandbox scratch :net)
          (list (executable-find "bash") (expand-file-name "test/run.sh" scratch))))

(defun arc-loop--test-verdict (exit output)
  "Return :status, :summary, :failures and :output for a suite run.
The failing names are taken from the WHOLE OUTPUT while :output stays a tail:
a suite that fails early is otherwise discarded along with the text that
names it."
  (let* ((out (arc-loop--tail output 4000))
         (summary (car (last (seq-filter (lambda (line)
                                           (string-match-p "arc test summary" line))
                                         (split-string out "\n"))))))
    (list :status (if (zerop exit) "pass" "fail")
          :summary (or summary (format "no summary line; exit %s" exit))
          :failures (arc-loop--test-failures output)
          :output out)))

(defun arc-loop--test-gate (scratch)
  "Run the package's own suite inside SCRATCH.  Synchronous.
Interrupting it is C-g; a hung gate is a candidate worth discarding."
  (let ((r (arc-loop--run-sync (arc-loop--test-command scratch))))
    (arc-loop--test-verdict (car r) (cdr r))))

;;; The score gate -----------------------------------------------------------

(defun arc-loop--cache-file (class candidate &optional baseline-p code)
  "Return the arm cache file for CLASS and CANDIDATE.
Keyed by the eval set hash and the corpus generation, which are the same
two facts the journal records per trial: the cache key and the
comparability check are one mechanism, not two.  The scope is in the key
too, and it is THE PLAN's list rather than `arc-enabled-collections': an
unscoped question means the latter (see `arc-scope-normalize'), and the
gate driver settles the latter from the former, so keying on the plan is
keying on what the arms were actually built under.  Keying on this
process's ambient value would make the key depend on who launched it.

A class A candidate shares one cache, because class A is defined as not
changing the arms.  A class B candidate changes them, so it gets its own --
and the BASELINE-P run needs a third, because the baseline's arms are the
ones the candidate is measured against and they are built from the
baseline's settings.  Building both under one key would score the candidate
against its own arms and call the result a comparison.

CODE, when non-nil, is a hash of the baseline's retrieval code; see
`arc-loop--retrieval-hash'.  The proposal gate passes it so that an
applied retrieval change invalidates the baseline arms."
  (arc-loop--ensure-scratch-directory)
  (let ((key (mapconcat #'identity
                        (delq nil (list (arc-loop--eval-set-hash)
                                        (arc-loop--corpus-generation)
                                        "v2"
                                        (mapconcat #'identity
                                                   (mapcar #'car arc-index-plan) ",")
                                        class
                                        (unless (equal class "a")
                                          (if baseline-p
                                              "baseline"
                                            (secure-hash 'sha1 (format "%S" candidate))))
                                        code))
                        "-")))
    (expand-file-name (concat (secure-hash 'sha1 key) ".eld") arc-loop-scratch-directory)))

(defun arc-loop--retrieval-hash (root)
  "Hash the root-level files of ROOT that match `arc-loop-retrieval-files'."
  (with-temp-buffer
    (dolist (f (directory-files root nil "\\.el\\'"))
      (when (arc-loop-retrieval-p (list f))
        (insert f "\0")
        (insert-file-contents-literally (expand-file-name f root))
        (goto-char (point-max))))
    (secure-hash 'sha1 (current-buffer))))

(defun arc-loop--cache-entries (cache)
  "The arm entries in CACHE, which is the stored plist.
Behind an accessor because the file also carries the fusion config the arms were
fetched under, and every reader wants only the entries."
  (plist-get cache :entries))

(defun arc-loop--cache-config (cache)
  "The fusion config the arms in CACHE were fetched under, or nil."
  (plist-get cache :config))

(defun arc-loop--folds-won (base cand)
  "Folds of the dev set where CAND's document nDCG@10 beats BASE's.
Dev is 45 questions, which is few enough that a change can improve it by
accident -- `arc-rrf-semantic-weight=0.5' lifts dev from 0.5406 to 0.5783 and
drops the held-out split from 0.6574 to 0.6292. This is what stops the gate
being a machine for fitting 45 questions."
  (let ((b (plist-get base :folds))
        (c (plist-get cand :folds)))
    (if (and b c (= (length b) (length c)))
        (cl-count-if (lambda (pair) (> (nth 1 pair) (nth 0 pair)))
                     (cl-mapcar #'list b c))
      0)))

(defun arc-loop--arm-cache (file)
  "Return the arm cache in FILE as (:config CONFIG :entries ENTRIES).
Building it re-embeds every question and sweeps both arms over the whole pool,
which measured 155-158 seconds; rescoring a candidate against it measured 0.09.
That is why it is a file: one build per generation, shared by every candidate.

The config is stored because the arms carry a `:live-ids' reference produced by
the live query under the config in force when they were fetched. A candidate
that changes the fusion changes its own config, so an agreement check that used
the candidate's config compared two different measurements -- and refused a
legitimate class A candidate for it."
  (if (file-exists-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (let ((stored (read (current-buffer))))
          (if (eq (car-safe stored) :config)
              stored
            ;; pre-v2: a bare list of entries, no config recorded.
            (list :config nil :entries stored))))
    (let* ((config (arc-eval-shipped-config))
           (entries (arc-eval-cache-arms (arc-eval-read-set arc-eval-set-file))))
      (with-temp-file file
        (let ((print-length nil) (print-level nil))
          (prin1 (list :config config :entries entries) (current-buffer))))
      (list :config config :entries entries))))

(defcustom arc-loop-resample-folds 5
  "Folds the dev set is split into for the acceptance test.
The gate measures on dev and dev is 45 questions, which is few enough that a
change can improve it by accident. A candidate is accepted only if its gain also
wins most folds -- see `arc-loop-resample-min-folds'."
  :type 'natnum :group 'arc-loop)

(defcustom arc-loop-resample-min-folds 4
  "Folds a candidate must win, of `arc-loop-resample-folds'.
Measured, this is the difference between a gate and a machine for fitting 45
questions: `arc-rrf-semantic-weight=0.5' lifts dev from 0.5406 to 0.5783 and
drops the held-out split from 0.6574 to 0.6292."
  :type 'natnum :group 'arc-loop)

(defun arc-loop--fold-metrics (cache config)
  "Document nDCG@10 per fold for CACHE at CONFIG, one number per fold.
Folds are cut by a hash of the question text, so the baseline and the candidate
-- separate processes -- partition the questions identically."
  (let* ((folds arc-loop-resample-folds)
         (kmax (apply #'max arc-eval-k))
         (buckets (make-vector folds nil)))
    (dolist (entry (arc-loop--cache-entries cache))
      ;; The same entries `arc-eval-score-config' scores: positive, and in the
      ;; split being measured.  Folds over held-out questions would let the
      ;; acceptance test read the split the gate is never allowed to see.
      (when (and (not (plist-get (plist-get entry :q) :negative))
                 (eq (plist-get entry :split) arc-loop-eval-split))
        (let* ((text (or (plist-get (plist-get entry :q) :question) ""))
               (index (mod (string-to-number (substring (secure-hash 'sha1 text) 0 8) 16)
                           folds)))
          (aset buckets index (cons entry (aref buckets index))))))
    (cl-loop for bucket across buckets
             collect (let ((m (arc-eval-metrics
                               (mapcar (lambda (e)
                                         (arc-eval--entry-ranks e config 'document))
                                       bucket))))
                       (or (alist-get kmax (plist-get m :ndcg)) 0.0)))))

(defun arc-loop--offline-agrees-p (cache)
  "Return (AGREE TOTAL) for CACHE's positive questions.
Counts the questions whose live top-k the offline `rrf' at the shipped
settings reproduces, the same check `arc-eval-report-string' reports.
Class A scores are computed by the offline fusion, so a corpus where the
two disagree is a corpus where class A is measuring code the live query
does not run, and accepting anything there would be an accident."
  (let ((kmax (apply #'max arc-eval-k))
        ;; The config the arms were fetched under, NOT this process's: a
        ;; candidate that changes the fusion would otherwise be checked against
        ;; a reference taken under a different one.
        (shipped (or (arc-loop--cache-config cache) (arc-eval-shipped-config)))
        (total 0) (agree 0))
    (dolist (entry (arc-loop--cache-entries cache))
      (unless (plist-get (plist-get entry :q) :negative)
        (setq total (1+ total))
        (when (equal (plist-get entry :live-ids)
                     (take kmax (mapcar #'car
                                        (arc-eval-fuse entry shipped
                                                       most-positive-fixnum))))
          (setq agree (1+ agree)))))
    (list agree total)))

(defun arc-loop--batch-main (cache-file result-file apply-form)
  "Score a candidate and write the result to RESULT-FILE.
Entry point of the generated batch driver: by the time this runs, the
driver has already put the candidate's directory on `load-path', so
`arc-eval' and everything it uses come from the candidate's copy."
  (let ((result
         (condition-case err
             (progn
               (require 'arc-eval)
               ;; The apply FORM runs BEFORE the arms are fetched, because a
               ;; class B candidate changes the arms themselves: its effect has
               ;; to be in place when `arc-eval-cache-arms' asks
               ;; `arc-search--effective-pool' how deep to look.  Applying it
               ;; afterwards -- which the first version did -- scores every
               ;; class B candidate against unmodified arms and finds that
               ;; nothing changed, which is a silent no-op rather than a bug
               ;; that announces itself.
               (when apply-form (eval apply-form t))
               (let* ((cache (arc-loop--arm-cache cache-file))
                      (entries (arc-loop--cache-entries cache))
                      (config (arc-eval-shipped-config))
                      (agrees (arc-loop--offline-agrees-p cache))
                      (score (arc-eval-score-config entries config arc-loop-eval-split))
                      (objective (arc-eval--objective score)))
                 (list :ok t :objective objective :agrees agrees
                       :shipped config
                       :folds (arc-loop--fold-metrics cache config)
                       :document (plist-get score :document))))
           (error (list :ok nil :error (format "%S" err))))))
    (with-temp-file result-file
      (let ((print-length nil) (print-level nil))
        (prin1 result (current-buffer))))))

(defun arc-loop--driver-source (root cache-file result-file apply-form)
  "Return the source of the generated batch driver.
The driver is generated rather than parametrised because it has to be
loaded from ROOT before anything else is: for a code candidate, ROOT is
the patched copy, and the whole point is that the patched arc is the arc
that gets measured."
  (let ((print-length nil) (print-level nil))
    (format ";;; generated by arc-loop -- do not edit\n\
(setq package-user-dir %S)
(require 'package)
(package-initialize)
(setq arc-sqlite-vec-path %S
      arc-db-directory %S
      ;; The operator's embedder, not the compiled default: a batch Emacs
      ;; loads no init file, and `arc-check-embedder' refuses a query from a
      ;; model the vectors were not made with.  A provider is a struct and
      ;; prints readably, as `arc--async-do' relies on too.
      arc-embeddings-provider '%S
      arc-embedding-size %S
      arc-db-read-only t
      arc-eval-set-file %S
      arc-loop-eval-split '%S)
(add-to-list 'load-path %S)
(require 'arc-loop)
;; An unscoped question means `arc-enabled-collections'.  A batch Emacs has
;; the DEFAULT for it -- one collection on this host, `builtin manuals' -- not
;; the operator's plan, so without this line the gate measures a corpus nobody
;; searches and reports percentages about the whole index.  That is the worst
;; bug this loop has had; see the section of the spec on the gate measuring the
;; wrong corpus.
(setq arc-enabled-collections (mapcar #'car arc-index-plan))
(arc-loop--batch-main %S %S '%S)
"
            package-user-dir arc-sqlite-vec-path arc-db-directory
            arc-embeddings-provider arc-embedding-size arc-eval-set-file
            arc-loop-eval-split root cache-file result-file apply-form)))

(defun arc-loop--batch-prepare (root cache-file apply-form &optional sandboxed)
  "Write the driver for APPLY-FORM's candidate and stage its cache.
Return (:command :environment :driver :result :cache :cache-file :sandboxed)
for `arc-loop--batch-finish'.  The batch loads arc from ROOT.

SANDBOXED runs it under `arc-loop--sandbox' with ROOT, a candidate's
scratch copy, as the only writable directory.  The driver, its result and
the arm cache then live in ROOT: the cache is copied in when it exists, so
a class A candidate cannot rewrite the shared one."
  (arc-loop--ensure-scratch-directory)
  (let* ((dir (if sandboxed root arc-loop-scratch-directory))
         (driver (make-temp-file (file-name-concat dir "driver-") nil ".el"))
         (result (concat driver ".result"))
         (cache (if sandboxed
                    (expand-file-name (file-name-nondirectory cache-file) root)
                  cache-file)))
    (when (and sandboxed (file-exists-p cache-file))
      (copy-file cache-file cache t))
    (with-temp-file driver
      (insert (arc-loop--driver-source root cache result apply-form)))
    (list :command (append (and sandboxed (arc-loop--sandbox root :index :net))
                           (list arc-loop-emacs "-Q" "-batch" "-l" driver))
          ;; The batch Emacs reads the configuration file this session read,
          ;; even when `arc-config-file' was set in init rather than through
          ;; ARC_CONFIG.  The sandbox sets it again, to the same path, only
          ;; when it mounts it.
          :environment (and arc-config-file
                            (list (concat "ARC_CONFIG="
                                          (expand-file-name arc-config-file))))
          :driver driver :result result :cache cache
          :cache-file cache-file :sandboxed sandboxed)))

(defun arc-loop--batch-finish (prep exit output)
  "Collect the result of the batch PREP started, which exited EXIT with OUTPUT.
Return the process's result plist, or (:ok nil :error STRING) when it died
before writing one.  The cache is copied out when the run built it, which
only a sandboxed class B candidate does and only under its own key.  The
driver and result files are deleted."
  (let ((result (plist-get prep :result))
        (cache (plist-get prep :cache))
        (cache-file (plist-get prep :cache-file)))
    (unwind-protect
        (progn
          (when (and (plist-get prep :sandboxed)
                     (not (file-exists-p cache-file)) (file-exists-p cache))
            (copy-file cache cache-file))
          (if (file-exists-p result)
              (with-temp-buffer
                (insert-file-contents result)
                (read (current-buffer)))
            (list :ok nil :error (format "batch exited %s with no result\n%s"
                                         exit (arc-loop--tail output 2000)))))
      (ignore-errors (delete-file (plist-get prep :driver)))
      (ignore-errors (delete-file result)))))

(defun arc-loop--run-batch (root cache-file apply-form &optional sandboxed)
  "Score APPLY-FORM's candidate in a batch process loading arc from ROOT.
Synchronous; see `arc-loop--batch-prepare' and `arc-loop--batch-finish'."
  (let ((prep (arc-loop--batch-prepare root cache-file apply-form sandboxed))
        done)
    (unwind-protect
        (let ((r (arc-loop--run-sync (plist-get prep :command)
                                     (plist-get prep :environment))))
          (setq done t)
          (arc-loop--batch-finish prep (car r) (cdr r)))
      ;; C-g or a signal during the run skips `arc-loop--batch-finish', which
      ;; would leave the driver and result files behind.
      (unless done
        (ignore-errors (delete-file (plist-get prep :driver)))
        (ignore-errors (delete-file (plist-get prep :result)))))))

;;; The journal --------------------------------------------------------------

(defun arc-loop--primary (objective)
  "Return OBJECTIVE's first element, the scalar the journal sorts on.
The tuple is what the decision uses; the scalar is what a human scans.  A
journal nobody can read is a table nobody queries, and then the loop
retries the same failed mutation forever."
  (car objective))

(defun arc-loop--journal-insert (row)
  "Insert ROW, a plist, into the mutations table.  Return its id."
  (sqlite-execute
   (arc-db)
   (format "INSERT INTO mutations (created_at, class, kind, target, diff,
                                  eval_set_hash, corpus_generation, static_gate,
                                  test_gate, objective_before, objective_after,
                                  dev_before, dev_after, status, note)
            VALUES (%d, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s);"
           (truncate (float-time))
           (arc--sql-quote (plist-get row :class))
           (arc--sql-quote (plist-get row :kind))
           (arc--sql-quote (plist-get row :target))
           (arc--sql-quote (plist-get row :diff))
           (arc--sql-quote (plist-get row :eval-set-hash))
           (arc--sql-quote (plist-get row :corpus-generation))
           (arc--sql-quote (plist-get row :static-gate))
           (arc--sql-quote (plist-get row :test-gate))
           (arc--sql-quote (plist-get row :objective-before))
           (arc--sql-quote (plist-get row :objective-after))
           (let ((v (plist-get row :dev-before))) (if v (format "%s" v) "NULL"))
           (let ((v (plist-get row :dev-after))) (if v (format "%s" v) "NULL"))
           (arc--sql-quote (plist-get row :status))
           (arc--sql-quote (plist-get row :note))))
  (caar (sqlite-select (arc-db) "SELECT last_insert_rowid();")))

(defun arc-loop--journal-row-to-plist (row)
  "Convert a mutations ROW to a plist."
  (list :id (nth 0 row) :created-at (nth 1 row) :class (nth 2 row)
        :kind (nth 3 row) :target (nth 4 row) :diff (nth 5 row)
        :eval-set-hash (nth 6 row) :corpus-generation (nth 7 row)
        :static-gate (nth 8 row) :test-gate (nth 9 row)
        :objective-before (nth 10 row) :objective-after (nth 11 row)
        :dev-before (nth 12 row) :dev-after (nth 13 row)
        :status (nth 14 row) :note (nth 15 row)))

;;;###autoload
(defun arc-loop-journal (&optional limit)
  "Show the last LIMIT mutations, newest first.
LIMIT defaults to 30."
  (interactive "P")
  (let ((rows (sqlite-select
               (arc-db)
               (format "SELECT id, created_at, class, kind, target, diff,
                               eval_set_hash, corpus_generation, static_gate,
                               test_gate, objective_before, objective_after,
                               dev_before, dev_after, status, note
                        FROM mutations ORDER BY id DESC LIMIT %d;"
                       (or limit 30)))))
    (with-current-buffer (get-buffer-create "*arc-loop-journal*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format "%-4s %-17s %-3s %-8s %-9s %-6s %-6s %s\n"
                        "id" "created" "cl" "status" "dev" "static" "test" "target"))
        (dolist (row rows)
          (let ((p (arc-loop--journal-row-to-plist row)))
            (insert (format "%-4d %-17s %-3s %-8s %-6s %-6s %-6s %s\n"
                            (plist-get p :id)
                            (format-time-string "%F %R" (seconds-to-time
                                                         (plist-get p :created-at)))
                            (plist-get p :class)
                            (plist-get p :status)
                            (if (plist-get p :dev-after)
                                (format "%.4f" (plist-get p :dev-after)) "-")
                            (or (plist-get p :static-gate) "-")
                            (or (plist-get p :test-gate) "-")
                            (plist-get p :target)))))
        (goto-char (point-min))
        (special-mode))
      (pop-to-buffer (current-buffer)))))

(defun arc-loop-journal-set-status (id status note)
  "Set row ID's status to STATUS, and append NOTE to its note on a new line.
A nil NOTE leaves the note as it is."
  (sqlite-execute (arc-db)
                  "UPDATE mutations SET status = ?,
                          note = CASE WHEN ? IS NULL THEN note
                                      ELSE coalesce(note, '') || char(10) || ? END
                   WHERE id = ?;"
                  (list status note note id)))

(defun arc-loop--journal-row (row before after)
  "Return ROW, a journal plist, with the objectives BEFORE and AFTER added."
  (append row
          (list :objective-before (and before (format "%S" before))
                :objective-after (and after (format "%S" after))
                :dev-before (and before (arc-loop--primary before))
                :dev-after (and after (arc-loop--primary after)))))

(defun arc-loop--test-note (verdict)
  "The journal note for a failed suite VERDICT: its summary and failing names."
  (if (plist-get verdict :failures)
      (format "%s\n%s" (plist-get verdict :summary)
              (string-join (plist-get verdict :failures) "\n"))
    (plist-get verdict :summary)))

(defun arc-loop--crash-note (base cand)
  "The journal note when the BASE or CAND score batch did not finish."
  (format "baseline %S candidate %S"
          (or (plist-get base :error) (plist-get base :objective))
          (or (plist-get cand :error) (plist-get cand :objective))))

(defun arc-loop--disagreement-note (agrees)
  "The journal note when the offline fusion reproduces only AGREES live top-k.
AGREES is (AGREE TOTAL), from `arc-loop--offline-agrees-p'."
  (format "the offline fusion reproduces the live top-k for only %d of %d \
questions, so every score this loop can compute is of a retriever the caller does \
not run; a candidate accepted here would be an accident"
          (car agrees) (cadr agrees)))

;;; The loop ----------------------------------------------------------------

;;;###autoload
(defun arc-loop-run (candidate)
  "Gate CANDIDATE, record the outcome in the journal, and return the row.
CANDIDATE is a plist built by `arc-loop-setting', `arc-loop-settings' or
`arc-loop-code', by hand or by `arc-loop-propose-pool-sweep'.

Nothing is written to the repository or to the running daemon.  An accepted
SETTING is appended to `arc-loop-baseline-file', which every later trial
applies before it scores -- so an acceptance moves the thing the next
candidate is measured against, rather than being re-offered forever.  An
accepted CODE candidate has no installer yet, and its note says so."
  (interactive (list (eval (read-from-minibuffer
                            "Candidate: " "(arc-loop-setting '(arc-rrf-k 60))"
                            read-expression-map t)
                           t)))
  (arc-loop--preconditions)
  (let ((class (or (plist-get candidate :class) "a"))
        (kind (plist-get candidate :kind))
        (target (or (plist-get candidate :target) "-"))
        (eval-set-hash (arc-loop--eval-set-hash))
        (corpus-generation (arc-loop--corpus-generation))
        (static "n/a") (test "n/a") (note "")
        (before nil) (after nil) (scratch nil) status)
    (cl-block gate
      (let ((hit (arc-loop--forbidden-hit candidate)))
        (when hit
          (setq status "gated-out" note (format "forbidden: %s" hit))
          (cl-return-from gate)))
      (unless (arc-loop--class-a-compatible-p class candidate)
        (setq status "gated-out" note "a class A candidate may change only arc-eval.el or the two RRF settings")
        (cl-return-from gate))
      (unless (member kind '("code" "setting"))
        (setq status "gated-out" note (format "unknown candidate kind %S" kind))
        (cl-return-from gate))
      (when (equal kind "code")
        (unless (arc-loop--sandbox-available-p)
          (setq status "gated-out" note "no sandbox: install bubblewrap")
          (cl-return-from gate))
        (setq scratch (arc-loop--scratch-copy))
        (unless (arc-loop--apply-diff scratch target (or (plist-get candidate :diff) ""))
          (setq status "gated-out" note "diff did not apply")
          (cl-return-from gate))
        (let ((g (arc-loop--static-gate scratch target)))
          (setq static (plist-get g :status))
          (unless (equal static "pass")
            (setq status "gated-out" note (format "byte-compile:\n%s" (plist-get g :output)))
            (cl-return-from gate)))
        (let ((g (arc-loop--test-gate scratch)))
          (setq test (plist-get g :status))
          (unless (equal test "pass")
            ;; The summary says a suite failed; the names say which, which is
            ;; the difference between a note somebody can act on and one they
            ;; have to reproduce.
            (setq status "gated-out" note (arc-loop--test-note g))
            (cl-return-from gate))))
      (let* ((base-cache (arc-loop--cache-file class candidate :baseline))
             (cand-cache (arc-loop--cache-file class candidate))
             (base (arc-loop--run-batch (arc-loop--repo-root) base-cache
                                        (arc-loop--baseline-apply-form)))
             ;; Not run when the baseline failed.  For class A the two share
             ;; a cache key, so a sandboxed candidate would build the shared
             ;; cache itself and every later baseline would read its arms.
             (cand (if (plist-get base :ok)
                       (arc-loop--run-batch (or scratch (arc-loop--repo-root)) cand-cache
                                            (arc-loop--combined-apply-form candidate)
                                            (and scratch t))
                     (list :ok nil :error "not run: the baseline failed"))))
        (cond
         ((not (and (plist-get base :ok) (plist-get cand :ok)))
          (setq status "crashed" note (arc-loop--crash-note base cand)))
         (t
          (setq before (plist-get base :objective)
                after (plist-get cand :objective))
          (let ((agrees (plist-get cand :agrees)))
            ;; Unconditional, not just for class A: every class is scored by
            ;; `arc-eval-score-config', which ranks with the offline fusion.
            ;; A class B candidate that changes the live query path would
            ;; change `:live-ids' and diverge here for the right reason.
            (if (not (equal (car agrees) (cadr agrees)))
                (setq status "gated-out" note (arc-loop--disagreement-note agrees))
              (setq status (if (and (arc-eval--better-p after before)
                                    (>= (arc-loop--folds-won base cand)
                                        arc-loop-resample-min-folds))
                               "accepted" "rejected")
                    note (format "%s; shipped %S; offline agrees %d/%d"
                                 (or (arc-loop--install candidate status)
                                     (format "no accepted gain (%d/%d folds, %d to accept)"
                                             (arc-loop--folds-won base cand)
                                             arc-loop-resample-folds
                                             arc-loop-resample-min-folds))
                                 (plist-get cand :shipped)
                                 (car agrees) (cadr agrees)))))))))
    (let ((row (arc-loop--journal-row
                (list :class class :kind kind :target target :diff (or (plist-get candidate :diff) "")
                      :eval-set-hash eval-set-hash :corpus-generation corpus-generation
                      :static-gate static :test-gate test :status status :note note)
                before after)))
      (arc-loop--journal-insert row)
      (message "arc-loop: %s  %s%s" status target
               (if (and before after)
                   (format "  %s -> %s" (arc-loop--primary before) (arc-loop--primary after))
                 ""))
      row)))

;;; A proposal, gated without blocking -------------------------------------

;; Each stage below takes the gate's STATE and either ends the gate with
;; `arc-loop--gate-end' or starts a process whose callback runs the next stage
;; through `arc-loop--gate-step'.  STATE is one plist for the whole gate, and
;; `arc-loop-gate-proposal' creates every key in it, so `plist-put' always
;; updates it in place: a stage that fails sees everything an earlier one
;; recorded, the scratch copy above all.

(defun arc-loop--gate-step (state fn &rest args)
  "Call FN with STATE and ARGS; a signal ends the gate as `crashed'.
This runs inside a process sentinel, where an uncaught signal is only a
message and the caller would wait for a final verdict forever."
  (condition-case err
      (apply fn state args)
    (error (arc-loop--gate-end state "crashed" (error-message-string err)))))

(defun arc-loop--gate-verdict (state status)
  "The verdict plist for STATE with STATUS."
  (append (list :status status)
          (cl-loop for k in '(:stage :files :retrieval :head :static :test :before :after
                                     :note)
                   append (list k (plist-get state k)))))

(defun arc-loop--gate-report (state stage)
  "Tell STATE's caller that STAGE has begun.  Return STATE with STAGE set."
  (let ((state (plist-put state :stage stage)))
    (funcall (plist-get state :callback) (arc-loop--gate-verdict state "gating"))
    state))

(defun arc-loop--gate-run (state name command next)
  "Start COMMAND, called NAME, in STATE's scratch copy.
When it exits, call NEXT with STATE, the exit code and the output."
  (let ((default-directory (file-name-as-directory (plist-get state :scratch))))
    (arc-loop--start name command
                     (lambda (exit output)
                       (arc-loop--gate-step state next exit output)))))

(defun arc-loop--gate-end (state status &optional note)
  "End the gate in STATE with STATUS and NOTE: journal it, clean up, report.
The scratch copy goes first, so no later failure can leave it behind.  A
journal or callback error is reported as a message rather than signalled,
because the caller must still get exactly one final verdict."
  (when-let* ((scratch (plist-get state :scratch)))
    (ignore-errors (delete-directory scratch t)))
  (let* ((state (plist-put (plist-put state :stage nil) :note note))
         (scored (plist-get state :scored))
         (id (condition-case err
                 (arc-loop--journal-insert
                  (arc-loop--journal-row
                   (list :class (if scored "b" "-") :kind "proposal"
                         :target (string-join (plist-get state :files) ", ")
                         :diff (plist-get state :diff)
                         :eval-set-hash (if scored (plist-get state :eval-set-hash) "-")
                         :corpus-generation (and scored (plist-get state :corpus-generation))
                         :static-gate (plist-get state :static)
                         :test-gate (plist-get state :test)
                         :status status :note note)
                   (plist-get state :before) (plist-get state :after)))
               (error (message "arc-loop: proposal not journaled: %s"
                               (error-message-string err))
                      nil))))
    (condition-case err
        (funcall (plist-get state :callback)
                 (append (arc-loop--gate-verdict state status) (list :journal id)))
      (error (message "arc-loop: proposal callback: %s" (error-message-string err))))))

;;;###autoload
(defun arc-loop-gate-proposal (repo diff callback)
  "Gate DIFF, a whole-worktree proposal, against the live checkout REPO.
Call CALLBACK with a verdict plist when each stage begins, with :status
\"gating\" and :stage, and once at the end with the final :status and the
journal row's :journal.  The verdict's :head is REPO's HEAD when the gate
began, so an apply can tell that the checkout moved since.  Return nil at
once: every gate runs in a process."
  (let* ((files (arc-loop-proposal-files diff))
         (state (list :repo repo :diff diff :callback callback
                      :files files :retrieval (and (arc-loop-retrieval-p files) t)
                      :head nil :stage nil :static nil :test nil :before nil :after nil
                      :note nil :scratch nil :changed-test nil :scored nil
                      :eval-set-hash nil :corpus-generation nil)))
    ;; HEAD is read before the scratch copy, so a commit in between makes
    ;; the recorded HEAD older than the gated code, and the apply refuses.
    (arc-loop--start
     "gate-head" (list "git" "-C" repo "rev-parse" "HEAD")
     (lambda (exit output)
       (arc-loop--gate-step
        state (lambda (state)
                (if (zerop exit)
                    (arc-loop--gate-prepare (plist-put state :head (string-trim output)))
                  (arc-loop--gate-end state "crashed"
                                      (format "git rev-parse HEAD failed: %s"
                                              (string-trim output)))))))))
  nil)

(defun arc-loop--gate-prepare (state)
  "Refuse, or copy REPO and apply the diff, then go on to the static gate."
  (let* ((diff (plist-get state :diff))
         (files (plist-get state :files))
         (refusal (arc-loop-proposal-refusal diff))
         (outside (cl-find-if-not #'arc-loop--gated-file-p files)))
    (cond
     (refusal (arc-loop--gate-end state "refused" refusal))
     (outside (arc-loop--gate-end state "refused"
                                  (format "outside the gated tree: %s" outside)))
     ((not (arc-loop--sandbox-available-p))
      (arc-loop--gate-end state "gated-out" "no sandbox: install bubblewrap"))
     (t
      (let* ((scratch (arc-loop--scratch-copy (plist-get state :repo)))
             (state (plist-put state :scratch scratch))
             (before (arc-loop-test-snapshot scratch files)))
        (if (not (arc-loop--apply-diff scratch nil diff))
            (arc-loop--gate-end state "gated-out" "does not apply to the live checkout")
          (arc-loop--gate-static
           (plist-put state :changed-test
                      (arc-loop-changes-existing-tests-p before scratch)))))))))

(defun arc-loop--gate-static (state)
  "Byte-compile the root-level `.el' files the proposal leaves in the scratch."
  (let* ((scratch (plist-get state :scratch))
         (els (cl-remove-if-not
               (lambda (f) (and (string-suffix-p ".el" f) (not (string-search "/" f))
                                (file-exists-p (expand-file-name f scratch))))
               (plist-get state :files))))
    (if (null els)
        (arc-loop--gate-test (plist-put state :static "n/a"))
      (arc-loop--gate-run (arc-loop--gate-report state "static") "static"
                          (arc-loop--static-command scratch els)
                          #'arc-loop--gate-static-done))))

(defun arc-loop--gate-static-done (state exit output)
  "Record the static gate's EXIT and OUTPUT, then run the suite or stop."
  (let* ((g (arc-loop--static-verdict exit output))
         (state (plist-put state :static (plist-get g :status))))
    (if (equal (plist-get g :status) "pass")
        (arc-loop--gate-test state)
      (arc-loop--gate-end state "gated-out" (format "byte-compile:\n%s" (plist-get g :output))))))

(defun arc-loop--gate-test (state)
  "Run the package's suite in the scratch copy."
  (arc-loop--gate-run (arc-loop--gate-report state "test") "test"
                      (arc-loop--test-command (plist-get state :scratch))
                      #'arc-loop--gate-test-done))

(defun arc-loop--gate-test-done (state exit output)
  "Record the suite's EXIT and OUTPUT, then score a retrieval change or decide."
  (let* ((g (arc-loop--test-verdict exit output))
         (state (plist-put state :test (plist-get g :status))))
    (cond ((not (equal (plist-get g :status) "pass"))
           (arc-loop--gate-end state "gated-out" (arc-loop--test-note g)))
          ((plist-get state :retrieval) (arc-loop--gate-score state))
          (t (arc-loop--gate-decide state)))))

(defun arc-loop--gate-batch (state root cache-file sandboxed next)
  "Start the score batch loading arc from ROOT, with CACHE-FILE.
SANDBOXED confines it to ROOT.  Call NEXT with STATE and the result."
  (let ((prep (arc-loop--batch-prepare root cache-file (arc-loop--baseline-apply-form)
                                       sandboxed)))
    (arc-loop--start (if sandboxed "score-candidate" "score-baseline")
                     (plist-get prep :command)
                     (lambda (exit output)
                       (arc-loop--gate-step
                        state (lambda (state)
                                (funcall next state
                                         (arc-loop--batch-finish prep exit output)))))
                     (plist-get prep :environment))))

(defun arc-loop--gate-score (state)
  "Check the preconditions, then score the baseline from the live checkout.
A precondition that signals is `crashed', through `arc-loop--gate-step'."
  (arc-loop--preconditions)
  (plist-put state :eval-set-hash (arc-loop--eval-set-hash))
  (plist-put state :corpus-generation (arc-loop--corpus-generation))
  (plist-put state :scored t)
  (arc-loop--gate-batch (arc-loop--gate-report state "score") (plist-get state :repo)
                        (arc-loop--cache-file "b" nil :baseline
                                              (arc-loop--retrieval-hash (plist-get state :repo)))
                        nil #'arc-loop--gate-baseline-done))

(defun arc-loop--gate-baseline-done (state base)
  "Given the baseline's result BASE, score the candidate in its sandbox."
  (if (not (plist-get base :ok))
      (arc-loop--gate-end state "crashed"
                          (arc-loop--crash-note
                           base '(:ok nil :error "not run: the baseline failed")))
    (arc-loop--gate-batch (plist-put state :before (plist-get base :objective))
                          (plist-get state :scratch)
                          (arc-loop--cache-file "b" (plist-get state :diff)) t
                          (lambda (state cand)
                            (arc-loop--gate-candidate-done state base cand)))))

(defun arc-loop--gate-candidate-done (state base cand)
  "Decide on the score gate from the results BASE and CAND."
  (let ((state (plist-put state :after (plist-get cand :objective)))
        (agrees (plist-get cand :agrees)))
    (cond ((not (plist-get cand :ok))
           (arc-loop--gate-end state "crashed" (arc-loop--crash-note base cand)))
          ((not (equal (car agrees) (cadr agrees)))
           (arc-loop--gate-end state "gated-out" (arc-loop--disagreement-note agrees)))
          ((not (arc-loop-no-regression-p base cand))
           (arc-loop--gate-end state "rejected"
                               (format "regresses: the baseline wins %d of %d folds"
                                       (arc-loop--folds-won cand base)
                                       arc-loop-resample-folds)))
          (t (arc-loop--gate-decide state)))))

(defun arc-loop--gate-decide (state)
  "End a gate every stage passed: `needs-you' when an existing test changed."
  (if-let* ((file (plist-get state :changed-test)))
      (arc-loop--gate-end state "needs-you" (format "changes an existing test: %s" file))
    (arc-loop--gate-end state "accepted")))

(defun arc-loop--apply-form (candidate)
  "Return the form that applies CANDIDATE in a gate process, or nil.
Settings are applied by name, after arc has loaded; a code candidate is
already in place, because the gate process loaded arc from its patched
copy.  Settings are therefore a special case of a patch, not a parallel
mechanism."
  (when (equal (plist-get candidate :kind) "setting")
    (cons 'progn (mapcar (lambda (cell)
                           (list 'setq (car cell) (list 'quote (cdr cell))))
                         (plist-get candidate :settings)))))

;;; The baseline -------------------------------------------------------------

(defcustom arc-loop-baseline-file
  (expand-file-name "baseline.eld" arc-loop-scratch-directory)
  "File holding the settings this loop has accepted.
Every trial applies it before it scores, so a candidate is measured against
the current accepted baseline rather than against the shipped defaults.
Without it an acceptance moves nothing, the next generation re-measures the
same baseline, and the same candidate is accepted again.

A file rather than a value in memory, because the gate runs in another
process and the driver has no way back to this one.  It is also what makes a
baseline inspectable: `arc-loop-baseline' shows it, and deleting the file
returns the loop to the shipped values."
  :type 'file :group 'arc-loop)

(defun arc-loop-baseline ()
  "Return the accepted baseline as an alist of (SYMBOL . VALUE).
An absent file and an empty one both mean nothing has been accepted yet -- an
empty file is what `make-temp-file' leaves, and reading it unguarded signals
`end-of-file' instead of answering the question."
  (if (file-exists-p arc-loop-baseline-file)
      (with-temp-buffer
        (insert-file-contents arc-loop-baseline-file)
        (goto-char (point-min))
        (unless (eobp) (read (current-buffer))))
    nil))

(defun arc-loop--baseline-apply-form ()
  "Return the form that applies the accepted baseline, or nil."
  (let ((base (arc-loop-baseline)))
    (when base
      (cons 'progn (mapcar (lambda (cell) (list 'setq (car cell) (list 'quote (cdr cell))))
                           base)))))

(defun arc-loop--baseline-append (candidate)
  "Add CANDIDATE's settings to the baseline.  Return the merged alist.
A later value for the same symbol wins: the baseline is one setting per name,
not a history.  The history is the journal."
  (let* ((base (arc-loop-baseline))
         (new (plist-get candidate :settings))
         (merged (append (cl-remove-if (lambda (cell) (assq (car cell) new)) base)
                         new)))
    (arc-loop--ensure-scratch-directory)
    (with-temp-file arc-loop-baseline-file
      (let ((print-length nil) (print-level nil))
        (prin1 merged (current-buffer))))
    merged))

(defun arc-loop--current-value (symbol)
  "Return SYMBOL's accepted value if the baseline has one, else its value now."
  (let ((cell (assq symbol (arc-loop-baseline))))
    (if cell (cdr cell) (symbol-value symbol))))

(defun arc-loop--combined-apply-form (candidate)
  "Return the form applying the baseline and then CANDIDATE, or nil.
Candidate last, so its setting wins over a baseline entry of the same name --
which is how a candidate can propose moving a knob the baseline already set."
  (let ((base (arc-loop--baseline-apply-form))
        (own (arc-loop--apply-form candidate)))
    (cond ((and base own) (list 'progn base own))
          (t (or own base)))))

(defun arc-loop--install (candidate status)
  "Install CANDIDATE when STATUS accepted it, and describe what happened.
Return a short note, or nil when there is nothing to say.  A setting is
installed by appending it to the baseline, so the next trial's baseline
includes it.

A code candidate is NOT installed, and saying so plainly is the point: there
is no installer, so the baseline would not move, and the note is what stops
that being invisible.  `arc-loop--already-accepted-p' is the second half of
that guard."
  (when (equal status "accepted")
    (if (equal (plist-get candidate :kind) "setting")
        (progn
          (arc-loop--baseline-append candidate)
          (format "installed into the baseline: %s" (plist-get candidate :target)))
      "ACCEPTED BUT NOT INSTALLED: code candidates have no installer, so the baseline did not move")))

(defun arc-loop--already-accepted-p (candidate)
  "Non-nil when CANDIDATE was already accepted against this corpus generation.
Asked of the journal rather than of the baseline, because an accepted CODE
candidate never reaches the baseline: without this guard the next generation
would measure it against an unmoved baseline and accept it again, for ever.

The identity is kind plus target plus diff.  That is exact because a settings
candidate's target carries its value -- see `arc-loop-settings'."
  (let ((generation (arc-loop--corpus-generation)))
    (cl-some (lambda (row)
               (let ((p (arc-loop--journal-row-to-plist row)))
                 (and (equal (plist-get p :status) "accepted")
                      (equal (plist-get p :corpus-generation) generation)
                      (equal (plist-get p :kind) (plist-get candidate :kind))
                      (equal (plist-get p :target) (plist-get candidate :target))
                      (equal (plist-get p :diff) (or (plist-get candidate :diff) "")))))
             (sqlite-select (arc-db) "SELECT * FROM mutations WHERE status = 'accepted';"))))

;;; The proposer -------------------------------------------------------------

(defcustom arc-loop-propose-pool-values '(100 300 400 600)
  "Pool depths `arc-loop-propose-pool-sweep' tries, in order.
Deeper pooling is the first thing to try on a retriever whose misses are
total: `recall@5' equals `recall@10' exactly on the 2026-11-28 corpus, which
says the expected sources are absent from the candidate set rather than
ranked too low.  No amount of fusion fixes a candidate that was never there."
  :type '(repeat integer) :group 'arc-loop)

(defcustom arc-loop-propose-knn-values '(60 100)
  "KNN candidate counts `arc-loop-propose-pool-sweep' tries, in order."
  :type '(repeat integer) :group 'arc-loop)

(defun arc-loop-propose-pool-sweep ()
  "Return class B candidates that change how deep retrieval looks.
Mechanical on purpose.  A grid over the knobs that decide the candidate set is
the honest first proposer for a retriever that misses outright; the model
belongs where a grid cannot reach, which is why this exists before any model
does.

Each candidate is class B because it changes the arms, so each one costs a
fresh cache build.  Candidates that cannot change the arms are dropped: a
no-op costs the same 156 seconds and proves nothing that
`arc-loop-null-trial' does not prove for free.

There are two kinds of no-op.  One is a value equal to the effective one.  The
other is structural: `arc-search--effective-pool' is
`(max arc-search-pool arc-knn-candidates)', so an `arc-knn-candidates' at or
below `arc-search-pool' cannot move the pool at all, and for a scope on the
brute-force branch it cannot move the plan either.  Measured on the first
pool-sweep generation: `arc-knn-candidates=60' and `=100' each spent 156
seconds to reproduce the baseline objective to seventeen decimal places."
  (let* ((pool (arc-loop--current-value 'arc-search-pool))
         (candidates
          (append
           (mapcar (lambda (v) (arc-loop-settings (list (cons 'arc-search-pool v)) "b"))
                   arc-loop-propose-pool-values)
           (mapcar (lambda (v) (arc-loop-settings (list (cons 'arc-knn-candidates v)) "b"))
                   (cl-remove-if (lambda (v) (<= v pool)) arc-loop-propose-knn-values)))))
    (cl-remove-if
     (lambda (candidate)
       (cl-some (lambda (cell) (equal (cdr cell) (arc-loop--current-value (car cell))))
                (plist-get candidate :settings)))
     candidates)))

;;; A generation ------------------------------------------------------------

;;;###autoload
(defun arc-loop-generation (candidates &optional label)
  "Gate CANDIDATES in order and stop at the first acceptance.
Return the accepting trial's row, or nil when none was accepted.

Stopping is not an optimisation.  Every trial in a generation measures the
baseline it started with, so a second acceptance would be a verdict about a
baseline that no longer exists.  One accept moves the baseline and the
generation ends; the next generation re-baselines.

Candidates already accepted against this corpus generation are skipped, which
matters because an accepted code candidate leaves the baseline where it was."
  (interactive (list (arc-loop-propose-pool-sweep)))
  (arc-loop--preconditions)
  (let ((started (float-time)) (tried 0) (skipped 0) (total (length candidates))
        (accepted nil))
    (cl-block done
      (dolist (candidate candidates)
        (if (arc-loop--already-accepted-p candidate)
            (setq skipped (1+ skipped))
          (setq tried (1+ tried))
          (message "arc-loop: %s trial %d/%d -- %s" (or label "-") tried total
                   (plist-get candidate :target))
          (let ((row (arc-loop-run candidate)))
            (when (equal (plist-get row :status) "accepted")
              (setq accepted row)
              (cl-return-from done))))))
    (message "arc-loop: %s -- %d tried, %d skipped, %s, %.1f min"
             (or label "-") tried skipped
             (if accepted
                 (format "accepted %s" (plist-get accepted :target))
               "nothing accepted")
             (/ (- (float-time) started) 60.0))
    accepted))

;;; Diagnostics ---------------------------------------------------------------
;;
;; These live here rather than in arc-eval.el because they read THIS module's
;; cache: `arc-loop--cache-file` and `arc-loop--arm-cache`.  arc-eval.el cannot
;; hold them -- arc-loop requires arc-eval, so calling back the other way is a
;; cycle -- and the cache is the loop's, so this is also the honest home.

(defun arc-loop--rank-buckets (ranks)
  "RANKS bucketed for printing: (TOTAL 1-5 6-10 11-20 21-50 51-200 absent)."
  (let (buckets)
    (dolist (r ranks)
      (push (cond ((null r) 'absent) ((<= r 5) 'a1) ((<= r 10) 'a2)
                  ((<= r 20) 'a3) ((<= r 50) 'a4) (t 'a5))
            buckets))
    (cons (length ranks)
          (mapcar (lambda (k) (cl-count k buckets)) '(a1 a2 a3 a4 a5 absent)))))

;;;###autoload
(defun arc-loop-rank-distribution ()
  "Show where the expected sources actually land, by rank bucket.
Chunk level and document level, read out of a cached pair of arms, so it
costs no embedding.  This is the diagnostic that turned one number into
the next: recall@10 0.48 became 39% of groups outside the candidate set,
which became those groups being outside the scope being searched."
  (interactive)
  ;; The buckets below reach 200, so the measurement must reach 200.  Without
  ;; this the run reports "0% at rank 11-200" having only ever looked at the
  ;; top ten -- an empty bucket that reads as a finding, which is how a
  ;; diagnostic becomes a source of wrong numbers rather than of evidence.
  (let* ((arc-eval-k (sort (delete-dups (append arc-eval-k '(200))) #'<))
         (cache (arc-loop--arm-cache (arc-loop--cache-file "b" nil :baseline)))
         (shipped (arc-eval-shipped-config))
         (dev (cl-remove-if-not
               (lambda (e) (and (not (plist-get (plist-get e :q) :negative))
                                (eq 'dev (plist-get e :split))))
               (arc-loop--cache-entries cache))))
    (arc-eval--diagnose-scope)
    (princ (format "%d positive dev questions\n\n" (length dev)))
    (dolist (level '(chunk document))
      (let* ((ranks (apply #'append
                           (mapcar (lambda (e) (arc-eval--entry-ranks e shipped level)) dev)))
             (h (arc-loop--rank-buckets ranks))
             (n (float (car h))))
        (princ (format "%s level, %d expectation groups\n" level (car h)))
        (cl-loop for label in '("rank 1-5" "rank 6-10" "rank 11-20" "rank 21-50"
                                "rank 51-200" "absent")
                 for value in (cdr h)
                 do (princ (format "  %-12s %4d  %5.1f%%\n" label value
                                   (if (zerop n) 0.0 (* 100 (/ value n))))))
        (princ "\n")))))

;;;###autoload
(defun arc-loop-arm-depth ()
  "Compare the arms at `arc-knn-candidates' with the arms at the scope's pool.
`arc-eval-cache-arms' binds `arc-knn-candidates' to the pool, and that
binding moves the PLAN as well as the LIMIT: `arc-scope-vector-plan'
computes its vec0 k from the value it sees, as ceil(k * total / n).  So
the depth the metrics are computed at changes which neighbours vec0 is
asked for, not merely how many are kept.  Printing the two plans side by
side is what made that visible rather than assumed."
  (interactive)
  (let ((cache (arc-loop--arm-cache (arc-loop--cache-file "b" nil :baseline)))
        (tested 0))
    (arc-eval--diagnose-scope)
    (dolist (e (take 25 (arc-loop--cache-entries cache)))
      (let* ((q (plist-get e :q))
             (text (plist-get q :question))
             (scope (arc-scope-normalize (plist-get q :scope))))
        (when (and text scope)
          (setq tested (1+ tested))
          (let* ((pool (arc-search--effective-pool scope))
                 (vec (arc-vector-to-sqlite (llm-embedding arc-embeddings-provider text)))
                 (shallow (let ((arc-knn-candidates arc-knn-candidates))
                            (sqlite-select (arc-db) (arc-eval--arm-sql-semantic scope vec))))
                 (deep (let ((arc-knn-candidates pool))
                         (sqlite-select (arc-db) (arc-eval--arm-sql-semantic scope vec)))))
            (princ (format "%-52s pool %-5d plan@%d %-14S plan@pool %-14S rows %d vs %d\n"
                           (substring text 0 (min 50 (length text))) pool
                           arc-knn-candidates
                           (let ((arc-knn-candidates arc-knn-candidates))
                             (arc-scope-vector-plan scope))
                           (let ((arc-knn-candidates pool)) (arc-scope-vector-plan scope))
                           (length shallow) (length deep)))))))
    (princ (format "\n%d question(s)\n" tested))))

;;; Which expectation groups are missed, and why --------------------------------

(defun arc-loop--absent-expected-ids (group)
  "Source ids GROUP's clauses expect.
GROUP is a LIST OF CLAUSES: `arc-eval--groups' normalizes every group,
including (:any ...), to that shape before any caller sees it."
  (let (ids)
    (dolist (clause group)
      (setq ids
            (append ids
                    (mapcar #'car
                            (sqlite-select
                             (arc-db)
                             (format "SELECT id FROM sources WHERE %s;"
                                     (arc-eval--expect-sql clause)))))))
    (delete-dups ids)))

(defun arc-loop--absent-label (group)
  "A short name for what GROUP's first clause asks for."
  (let ((clause (car group)))
    (or (plist-get clause :option-name)
        (plist-get clause :path-suffix)
        (plist-get clause :info-node)
        (plist-get clause :path)
        "(by kind only)")))

(defun arc-loop--pool-source-ids (source-table)
  "Source ids present in the arms, read from the cache's own table.
Membership in that table IS membership in the arms, so there is no second
id space to confuse -- which is how two earlier attempts at this went wrong."
  (let (ids)
    (maphash (lambda (_data-id source) (push (plist-get source :source-id) ids))
             source-table)
    (delete-dups (delq nil ids))))

(defun arc-loop--best-arm-rank (rows source-table expected)
  "Lowest arm rank in ROWS belonging to one of EXPECTED, or nil.
An arm row is (ID RANK SCORE), so the rank is already in the cache and
nothing has to be re-derived to ask this."
  (let (best)
    (dolist (row rows)
      (let ((sid (plist-get (gethash (car row) source-table) :source-id)))
        (when (and sid (memq sid expected))
          (let ((rank (nth 1 row)))
            (when (or (null best) (< rank best)) (setq best rank))))))
    best))

(defun arc-loop--fused-position (entry expected)
  "Return (POSITION TOTAL) for the first fused row belonging to EXPECTED."
  (let* ((source-table (plist-get entry :sources))
         (rows (arc-eval-fuse entry (arc-eval-shipped-config) most-positive-fixnum))
         (position 0)
         (found nil))
    (dolist (row rows)
      (setq position (1+ position))
      (let ((sid (plist-get (gethash (car row) source-table) :source-id)))
        (when (and (not found) sid (memq sid expected)) (setq found position))))
    (list found position)))

;;;###autoload
(defun arc-loop-absent-groups ()
  "Classify every missed `dev' group, and say which arm is failing.
Five classes, mutually exclusive, each pointing at a different fix: a source
the corpus lacks (a grader defect), a source with no content, an answer
outside its own question's scope, a source the arms never surface, and a
source in the pool but ranked below the cutoff.

The last class carries the arm ranks, because ranked-low is not a fix until
you know whether the rank is low in the semantic arm, the keyword arm, or
both: those are different levers, and only one of them is a query problem."
  (interactive)
  (arc-eval--diagnose-scope)
  (let* ((file (arc-loop--cache-file "b" nil :baseline))
         (existed (file-exists-p file))
         (cache (arc-loop--arm-cache file))
         (shipped (arc-eval-shipped-config))
         (tally (make-hash-table :test #'eq))
         (absent 0)
         (rows nil))
    (princ (format "cache %s (%s)\n%-13s %-30s %-8s %-8s %-9s %s\n\n"
                   (file-name-nondirectory file)
                   (if existed "reused" "built")
                   "class" "question" "sem" "kw" "fused" "expects"))
    (dolist (entry (arc-loop--cache-entries cache))
      (let ((q (plist-get entry :q)))
        (unless (or (plist-get q :negative)
                    (not (eq 'dev (arc-eval-question-split q))))
          (let* ((src (plist-get entry :sources))
                 (pred (arc-scope-predicate (arc-scope-normalize (plist-get q :scope))))
                 (groups (arc-eval--groups q))
                 (ranks (arc-eval--entry-ranks entry shipped 'chunk)))
            (dotimes (i (length groups))
              (when (null (nth i ranks))
                (setq absent (1+ absent))
                (let* ((g (nth i groups))
                       (ids (arc-loop--absent-expected-ids g))
                       (list-sql (and ids (arc-sqlite-format-int-list ids)))
                       (chunks (if list-sql
                                   (caar (sqlite-select
                                          (arc-db)
                                          (format "SELECT count(*) FROM data WHERE source_id IN %s;"
                                                  list-sql)))
                                 0))
                       (in-scope (if (zerop chunks)
                                     0
                                   (caar (sqlite-select
                                          (arc-db)
                                          (format "SELECT count(*) FROM data d
                                                   JOIN sources s ON s.id = d.source_id
                                                   WHERE s.id IN %s AND (%s);"
                                                  list-sql pred)))))
                       (pool (arc-loop--pool-source-ids src))
                       (in-pool (cl-some (lambda (sid) (memq sid pool)) ids))
                       (sem (arc-loop--best-arm-rank (plist-get entry :semantic) src ids))
                       (kw (arc-loop--best-arm-rank (plist-get entry :keyword) src ids))
                       (fused (arc-loop--fused-position entry ids))
                       (class (cond ((null ids) 'no-source)
                                    ((zerop chunks) 'no-chunks)
                                    ((zerop in-scope) 'out-of-scope)
                                    ((not in-pool) 'not-in-pool)
                                    (t 'ranked-low))))
                  (puthash class (1+ (gethash class tally 0)) tally)
                  (push (format "%-13s %-30s %-8s %-8s %-9s %s"
                                class
                                (substring (plist-get q :question) 0
                                           (min 28 (length (plist-get q :question))))
                                (or sem "-")
                                (or kw "-")
                                (format "%s/%s" (or (nth 0 fused) "-") (nth 1 fused))
                                (arc-loop--absent-label g))
                        rows))))))))
    (princ (format "missed groups: %d\n" absent))
    (dolist (class '(no-source no-chunks out-of-scope not-in-pool ranked-low))
      (princ (format "  %-14s %d\n" class (gethash class tally 0))))
    (princ "\n")
    (dolist (row (reverse rows)) (princ (concat row "\n")))))

(provide 'arc-loop)
;;; arc-loop.el ends here
