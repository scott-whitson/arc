# ARC sessions, step 4, self-improvement: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** An agent session can propose a change to any part of ARC. The session works in its own git worktree. When a turn ends with changes, the worktree diff goes through the widened gate in `arc-loop.el`, and the verdict appears in the session buffer. Pressing `A` on an accepted proposal patches the live checkout, commits the change, and reloads it into the running Emacs and the `arc` daemon. The last code task switches Scott's interactive Emacs to load ARC from the checkout.

**Architecture:** The gate stays in `arc-loop.el`, which proposals may never change, so every rule that decides a verdict lives there: which files are retrieval files, which changes are refused, when a test change needs Scott, and what "no regression" means. Its static, test and score gates are split into a command builder and a verdict reader. The existing synchronous `arc-loop-run` keeps calling them through `call-process`. The new `arc-loop-gate-proposal` runs the same commands through `make-process` and sentinels. `arc-self.el` is the session side. It makes the worktree, takes the candidate when a session goes `idle`, adds a `proposal` entry, and on `A` applies, commits and reloads. `arc-chat.el` draws the proposal entry and binds its keys. It calls a function the entry carries, the way conflict entries already work, so the chat buffer never requires `arc-self`.

**Tech Stack:** Emacs Lisp, Emacs 30.1 floor; `git` (worktree, diff, apply, commit, revert), GNU `patch`, `bwrap`, `emacsclient`; `make-process`, `load`, `unload-feature`, `server-running-p`; ERT.

**Spec:** `docs/superpowers/specs/2026-11-30-arc-sessions-design.md`, section "Self-improvement (`arc-self.el`)", items 1 to 8, with its Goals, Anti-goals, Constraints and Testing sections. Steps 1 to 3 are done (`docs/superpowers/plans/2026-11-30-arc-sessions-1-3.md`).

## Open questions

These need Scott. The plan proceeds with the recommended answer in each case.

1. **A self-improvement session's project is its worktree, not ARC.** Spec item 1 says "Its project is ARC, and its `cwd` is the worktree". A session has one `project` field, and `arc-acp.el` sends it as `cwd`, so the project must be the worktree path. The consequence is that the sessions pane, which groups by project, shows each self-improvement session under its own worktree heading instead of under `~/projects/arc`. The alternative is a new session field and a change to the pane's grouping. **Recommended:** keep project = worktree, and prefix the title with `self: ` so the rows are recognisable. This is the plan's answer.
2. **Remove the nix pin, or keep it as a fallback?** Item 7 switches the interactive Emacs to the checkout. The pinned `trivialBuild` in `~/dotfiles/home/scott/default.nix` can either be removed (its four dependencies stay installed), or stay as a fallback for hosts without `~/projects/arc`, shadowed by the checkout where one exists. The comment above the pin rejects a local-override seam because it lets someone believe a rebuild picked up an edit when it did not. **Recommended:** remove the pin and install `llm`, `async`, `plz` and `transient` directly. A host without the checkout then has no ARC, and `(require 'emanix-arc nil :no-error)` already fails soft. This is the plan's answer (Task 7).

## Rulings

The spec leaves these to the builder. Each is decided here and can be reopened.

- **Ruling: worktree location.** `arc-self-worktree-directory` defaults to `(expand-file-name "arc/self/" (xdg-cache-home))`. Each worktree is `self-%Y%m%d-%H%M%S` under it (a `-2`, `-3` suffix when the name exists), made with `git worktree add --detach DIR HEAD`. Detached, so no branch is left behind.
- **Ruling: which session is a self-improvement session.** A session whose expanded project lies under `arc-self-worktree-directory`. No new state is stored, and a stored session resumed after a restart is still recognised.
- **Ruling: which repository.** `arc-self-repository` defaults to nil, which means `(arc-loop--repo-root)`, the directory ARC was loaded from. `arc-self-new` refuses with a `user-error` when that directory has no `.git`. That is the case today, while the interactive Emacs loads the read-only nix build, so the command explains item 7 instead of failing later.
- **Ruling: the candidate.** At turn end, `git -C WT add -A`, then `git -C WT diff --cached --no-renames HEAD`. Staging first makes new files part of the diff. `--no-renames` keeps every header a plain `diff --git a/X b/X`, which GNU `patch` and the guardrails both read.
- **Ruling: one gate per session at a time.** A turn that ends while that session's gate runs records its diff as pending. When the gate finishes, the newest pending diff is gated. A diff `equal` to the last one gated is not gated again.
- **Ruling: a proposal is gated against the live checkout.** The scratch copy comes from the live checkout's working files, as `arc-loop-run` does today. A diff that no longer applies, because the checkout moved since the worktree was made, is `gated-out` with the note "does not apply to the live checkout".
- **Ruling: "settings only" proposals.** The spec's third row keeps today's rule for candidates built with `arc-loop-setting` or `arc-loop-settings`, which still go through `arc-loop-run` unchanged. A worktree diff is always a code proposal, even when it only edits a `defcustom`'s default.
- **Ruling: "changes or deletes an existing test".** For each file under `test/` that existed before the patch: when it is an `.el` file, every top-level form read from the old version must still appear, `equal`, in the new version; new forms may be added anywhere. Any other change to an existing file under `test/` (a fixture, a script) counts as a change. A file that does not read counts as a change. Comments and whitespace do not count, because `read` drops them. This catches an existing test edited, deleted, or weakened by an added `(ert-skip …)`, which a rule about removed diff lines would miss.
- **Ruling: "no regression".** The mirror image of the loop's gain rule. A proposal regresses when the baseline's objective is `arc-eval--better-p` than the candidate's **and** the baseline wins at least `arc-loop-resample-min-folds` (4) of `arc-loop-resample-folds` (5) folds. Otherwise it does not regress. The offline-agreement check runs for proposals exactly as it does for `arc-loop-run`.
- **Ruling: static gate scope.** One `batch-byte-compile` run over every root-level `*.el` file the proposal adds or changes. With none (a proposal that touches only tests or docs), the static gate is recorded as `"n/a"` and the test gate still runs. The test gate is `test/run.sh`, which byte-compiles everything again.
- **Ruling: a needs-you proposal still runs every gate.** It shows `needs-you` only when the gates pass. A proposal that fails a gate is `gated-out`, and there is nothing to approve.
- **Ruling: the session's status does not change for a proposal.** A `needs-you` proposal does not set the session to `needs-you`, because that status queues every prompt, and Scott must be able to ask the agent to revise.
- **Ruling: approval and apply keys.** On a proposal entry, `RET` shows the diff. `a` approves a `needs-you` proposal after `yes-or-no-p`. `A` applies, and is shown and active only on an `accepted` proposal or an approved one that is the session's newest proposal. An older proposal is marked superseded when a newer one is added.
- **Ruling: the order of `A`.** Patch, then commit, then reload. Spec item 6 says a reload error "reverts the commit", so the commit must exist before the reload. The steps:
  1. Refuse while the session is `working` or `needs-you`.
  2. Refuse when `git -C REPO status --porcelain -- FILES` is non-empty, so Scott's own uncommitted edits to those files are never committed or overwritten.
  3. `git -C REPO apply --index PATCHFILE`.
  4. `git -C REPO commit -m MSG -- FILES`. The pathspec keeps anything else Scott staged out of the commit.
  5. Reload in this Emacs, then in the daemon.
  6. On a reload error: `git -C REPO revert --no-edit HEAD`, reload the previous files, mark the journal row `apply-failed`, and add a notice. If the revert itself fails, the notice names the commit to revert by hand.
  7. On success: mark the row `applied`, then `git -C WT reset --hard SHA` with the new commit, so the worktree's next diff starts from what was applied. This loses nothing: the proposal was the whole worktree diff, and the session is idle.
- **Ruling: the commit message.**

  ```
  self: TITLE

  Proposal from ARC session ID, journal row N.
  Gate: static S, test T, score SCORE.
  ```

  SCORE is `n/a` for a proposal with no retrieval file, else `BEFORE -> AFTER`, using `arc-loop--primary`. A `needs-you` proposal adds the line `Approved by hand: it changes an existing test.` No trailer.
- **Ruling: reload.**
  - A root-level `.el` file the proposal adds or changes is reloaded with `(load FILE nil t)` from the live checkout.
  - A deleted one is unloaded with `(unload-feature FEATURE t)` when its feature is loaded.
  - Test files, docs and `bin/` are not reloaded.
  - `ponytail:` `load` does not re-evaluate a `defvar` or `defcustom` that is already bound, so a changed default takes effect at the next restart. The upgrade is a `makunbound` of the variables the diff names before loading.
- **Ruling: the daemon reload.** Only for retrieval files. Skipped with a notice when `(server-running-p "arc")` is nil: the daemon loads the checkout when it starts (`~/dotfiles/home/scott/default.nix:124`), so it will pick up the change. The command is `arc-self-daemon-command`, default `("emacsclient" "-s" "arc" "--eval")`, with the form appended as one argument. A non-zero exit is a reload error.
- **Ruling: journal rows for proposals.**
  - `kind` is `"proposal"`.
  - `class` is `"b"` when the score gate runs, else `"-"`.
  - `target` is the files joined by `", "`.
  - `eval_set_hash` is `"-"` when no score gate runs.
  - `status` is one of `accepted`, `needs-you`, `refused`, `gated-out`, `rejected` or `crashed`.
  - `A` later sets it to `applied` or `apply-failed`.
- **Ruling: the worktree outlives its session.** Ending a self-improvement session does not delete its worktree, which may hold work not yet applied. `ponytail:` remove one by hand with `git worktree remove PATH`; a cleanup command can come when the directory grows.
- **Ruling: where the gate's rules live, given that `arc-self.el` is not forbidden.** A proposal may change `arc-self.el` or `arc-chat.el`, including the code that shows `A`. That is acceptable because such a change is itself gated and applied only when Scott presses `A` after reading its diff. Every rule that produces a verdict is in `arc-loop.el`, which no proposal may touch.

## Global Constraints

- **Emacs 30.1 minimum.** No dependency outside Emacs itself. `xdg.el`, `server.el` and `diff-mode` are built in.
- **No process I/O blocks the main thread.** Every `git`, gate, score-batch and `emacsclient` process started from `arc-self.el` or `arc-loop-gate-proposal` runs with `make-process` and finishes in a sentinel. The existing synchronous `arc-loop-run` keeps `call-process`, because it is a batch tool and is not changed in behaviour. Short local work stays synchronous: the scratch copy, `patch`, reading test forms, `load`, and the journal insert.
- **Size budget.** The session layer is about 2,150 lines against a 2,000 to 3,000 line budget. Step 4 lands under 600 lines of non-test code. The estimate is about 230 in `arc-loop.el`, 280 in `arc-self.el`, 45 in `arc-chat.el`, and 5 across `arc-session.el` and `arc-sessions.el`. Reuse `arc-loop.el`'s gate functions; do not write parallel ones.
- **The byte-compile gate treats any `Warning:` as a failure** (`test/run.sh`).
- **No test may need a model server, a live agent, the live checkout or the `arc` daemon.**
  - Self-improvement tests build a throwaway git repository in a temp directory, with `arc-self-repository` and `arc-self-worktree-directory` bound to temp paths.
  - They set `GIT_CONFIG_GLOBAL=/dev/null`, `GIT_CONFIG_NOSYSTEM=1` and the four `GIT_AUTHOR_*` and `GIT_COMMITTER_*` variables in `process-environment`, so a host's signing or hook config cannot affect them.
  - They stub `arc-loop--sandbox` to return nil and `arc-loop--sandbox-available-p` to return t, so the gates run unconfined inside the scratch copy of the fixture. One test exercises real `bwrap` and skips without it.
  - The score batch is stubbed; its decision is tested as a pure function.
  - Every database write goes through `arc-test-with-temp-db`.
- **No hardcoded home paths and no private content in the repo.** Derive paths from `xdg-cache-home` and `(getenv "HOME")`.
- **Commit messages follow the repo: `type(scope): summary`, normal prose, no `Co-Authored-By` or AI-attribution trailer.** Branch `feat/self-improvement`. Commit after every task.
- Run one suite: `emacs -Q -batch -L . --eval "(progn (require 'package) (package-initialize))" -l test/stub-embedder.el -l test/test-X.el -f ert-run-tests-batch-and-exit`. Run all: `bash test/run.sh`.

## Review Focus

These conditions are likely in real use, and no feature test covers them. Each one gets its own test in the task that owns the code.

1. **Two turns end while one gate runs.** Only the newest diff is gated next, once. Owned by Task 4: `ase-a-turn-during-a-gate-queues-only-the-newest-diff`.
2. **Scott has uncommitted edits to a file the proposal touches.** `A` refuses and changes nothing, neither the checkout nor the index. Owned by Task 6: `ase-apply-refuses-over-uncommitted-edits`.
3. **Scott has unrelated files staged when he presses `A`.** The commit holds only the proposal's files, and his staged file stays staged. Owned by Task 6: `ase-the-commit-holds-only-the-proposals-files`.
4. **A reload signals.** The commit is reverted, the previous definitions are live again, and the row says `apply-failed`. Owned by Task 6: `ase-a-reload-error-reverts-the-commit`.
5. **A proposal disguises a test change.** An added `(ert-skip "x")` inside an existing `ert-deftest`, with no removed line, is `needs-you`. Owned by Task 2: `alo-an-added-skip-inside-an-existing-test-needs-you`.
6. **A proposal deletes a forbidden file.** A `+++ /dev/null` header still names the file, and the proposal is refused. Owned by Task 2: `alo-deleting-a-forbidden-file-is-refused`.

---

### Task 1: Gate commands that can run asynchronously

**Files:**
- Modify: `arc-loop.el`
- Modify: `test/test-arc-loop.el`

**Interfaces:**
- Consumes: `arc-loop--static-gate`, `arc-loop--test-gate`, `arc-loop--run-batch`, `arc-loop--scratch-copy`, `arc-loop--apply-diff`, all as they exist.
- Produces: `(arc-loop--start NAME COMMAND CALLBACK &optional ENVIRONMENT)`. It runs COMMAND, a list, with `make-process` (`:connection-type 'pipe`, `:noquery t`, stdout and stderr into one buffer named `" *arc-loop-NAME*"`). On exit its sentinel calls `(funcall CALLBACK EXIT-CODE OUTPUT)` and kills the buffer. ENVIRONMENT, when given, is prepended to `process-environment`. It returns the process. A program that cannot start calls CALLBACK with `127` and the error message instead of signalling.
- Produces: `(arc-loop--static-command SCRATCH FILES)`. It returns the sandboxed `batch-byte-compile` command for FILES, which are relative to SCRATCH. `(arc-loop--static-verdict EXIT OUTPUT)` returns `(:status "pass"|"fail" :output TAIL)`; it passes only when EXIT is 0 and OUTPUT has no `Warning:`. TAIL is the last 2000 characters.
- Produces: `(arc-loop--test-command SCRATCH)` and `(arc-loop--test-verdict EXIT OUTPUT)`. The verdict returns `(:status :summary :failures :output)`, exactly as `arc-loop--test-gate` builds it today.
- Produces: `(arc-loop--batch-prepare ROOT CACHE-FILE APPLY-FORM &optional SANDBOXED)`. It does everything `arc-loop--run-batch` does before the process: write the driver and copy the cache in. It returns `(:command CMD :environment ENV :driver D :result R :cache C :cache-file CF :sandboxed S)`. `(arc-loop--batch-finish PREP EXIT OUTPUT)` does everything after: copy the cache out, read the result or build `(:ok nil :error …)`, and delete the driver and result files.
- Produces, changed: `arc-loop--static-gate`, `arc-loop--test-gate` and `arc-loop--run-batch` become thin synchronous wrappers. Each runs its command with `call-process` and returns its verdict reader's value. `arc-loop--static-gate`'s TARGET may now be a list of files. Their return values are unchanged.
- Produces, changed: `(arc-loop--scratch-copy &optional ROOT)`. ROOT defaults to `(arc-loop--repo-root)`.
- Produces, changed: `(arc-loop--apply-diff SCRATCH TARGET DIFF)`. A nil TARGET skips the check that TARGET exists, so a multi-file diff that adds and deletes files can be applied.

- [ ] **Step 1: Write the failing tests** in `test/test-arc-loop.el`.
  - `alo-start-calls-back-with-the-exit-and-the-output`: `(arc-loop--start "t" '("sh" "-c" "echo hi; exit 3") cb)`. Wait with `arc-test-wait-until`. Assert `(equal exit 3)` and `(string-match-p "hi" output)`, and that no buffer named `" *arc-loop-t*"` remains.
  - `alo-start-reports-a-missing-program`: the command `'("alo-no-such-program")` calls back with exit `127`. Nothing signals.
  - `alo-static-verdict-fails-on-a-warning`: `(plist-get (arc-loop--static-verdict 0 "x.el:1:1: Warning: foo") :status)` is `"fail"`; `(arc-loop--static-verdict 0 "")` is `"pass"`; `(arc-loop--static-verdict 1 "")` is `"fail"`.
  - `alo-test-verdict-names-the-failures`: `(arc-loop--test-verdict 1 "   FAILED  a\narc test summary: 2 test(s)\n")` has `:status "fail"`, `:failures ("   FAILED  a")` and `:summary "arc test summary: 2 test(s)"`.
  - `alo-scratch-copy-takes-a-root`: make a temp root holding `arc-x.el`, `README.org` and empty `test/`, `bin/` and `docs/`. `(arc-loop--scratch-copy root)` holds `arc-x.el`. Bind `arc-loop-scratch-directory` to a temp directory.
  - `alo-apply-diff-without-a-target-adds-and-deletes`: in a scratch holding `arc-a.el`, a `git diff`-style patch that deletes `arc-a.el` and adds `arc-b.el` applies with TARGET nil. Afterwards `arc-a.el` is absent and `arc-b.el` exists.
  - `alo-batch-prepare-and-finish-round-trip`: prepare with a temp scratch directory. Write `(:ok t :objective (0.5))` to the prepared `:result` path. `(arc-loop--batch-finish prep 0 "")` returns that plist, and the driver file is gone.

- [ ] **Step 2: Run** the `test/test-arc-loop.el` suite. Expected: FAIL, `arc-loop--start` and the other new functions are undefined.

- [ ] **Step 3: Implement** the split in `arc-loop.el`. The sync wrappers must produce the same plists as before; every existing `alo-*` test still passes unchanged. Keep the docstrings' reasons, moving each to the half it describes.

- [ ] **Step 4: Run** the suite. Expected: PASS. Then run `bash test/run.sh`. Expected: exit 0.

- [ ] **Step 5: Commit** `refactor(loop): each gate is a command and a verdict, so it can run without blocking`.

---

### Task 2: The guardrails for a whole-worktree proposal

**Files:**
- Modify: `arc-loop.el`
- Modify: `test/test-arc-loop.el`

**Interfaces:**
- Produces, changed: `arc-loop-forbidden-targets` becomes `'("arc-loop.el" "test/run.sh" "test/arc-test-helpers.el" "test/arc-test-vec0.el")`. Its docstring adds why the test runner and helpers are on it: changing them changes what "the suite passes" means.
- Produces: `(defconst arc-loop-retrieval-files '("arc.el" "arc-search.el" "arc-index.el" "arc-db.el" "arc-chunk.el" "arc-source*.el" "arc-scope.el" "arc-rollup.el" "arc-eval.el"))`. These are glob patterns, matched with `wildcard-to-regexp`. The list is the spec's table, verbatim.
- Produces: `(arc-loop-proposal-files DIFF)`. It returns the distinct files DIFF names, in order, read from its `diff --git a/X b/Y` lines (both X and Y).
- Produces: `(arc-loop-retrieval-p FILES)`. Non-nil when any of FILES matches `arc-loop-retrieval-files`.
- Produces: `(arc-loop-proposal-refusal DIFF)`. It returns a string naming the first rule DIFF breaks, or nil:
  - `"empty diff"`;
  - `"file F"` for a forbidden file, whether added, changed or deleted;
  - `"symbol S"` for a grader symbol on a changed line, using the existing `arc-loop--diff-changes` and `arc-loop-forbidden-symbols`.
- Produces: `(arc-loop--test-forms FILE)`. It returns FILE's top-level forms as a list, or the symbol `unreadable` when reading signals anything other than `end-of-file`.
- Produces: `(arc-loop-test-snapshot DIR FILES)`. For each of FILES under `test/` that exists in DIR, it records `.el` forms or the raw text of other files. It returns an alist of `(FILE . SNAPSHOT)`.
- Produces: `(arc-loop-changes-existing-tests-p BEFORE DIR)`. BEFORE is a snapshot taken before patching. It returns the first file whose old content is not preserved in DIR, by the Ruling above, or nil.
- Produces: `(arc-loop-no-regression-p BASE CAND)`. BASE and CAND are batch results. The rule is the Ruling above, built on `arc-eval--better-p`, `arc-loop--folds-won` and `arc-loop-resample-min-folds`.

- [ ] **Step 1: Write the failing tests.**
  - `alo-proposal-files-reads-every-diff-header`: a diff with `diff --git a/arc-a.el b/arc-a.el` and `diff --git a/test/test-new.el b/test/test-new.el` gives `("arc-a.el" "test/test-new.el")`.
  - `alo-retrieval-files-follow-the-spec`: `(arc-loop-retrieval-p '("arc-source-org.el"))` and `'("arc.el")` are non-nil. `'("arc-chat.el" "README.org")` and `'("arc-self.el")` are nil.
  - `alo-the-test-runner-is-forbidden`: a diff naming `test/run.sh` is refused with `"file test/run.sh"`.
  - `alo-deleting-a-forbidden-file-is-refused` (Review Focus 6): `diff --git a/test/arc-test-helpers.el b/test/arc-test-helpers.el` with `deleted file mode`, `--- a/test/arc-test-helpers.el` and `+++ /dev/null` is refused.
  - `alo-a-grader-symbol-in-any-file-is-refused`: a `+` line containing `arc-eval--objective` in `arc-search.el` is refused with `"symbol arc-eval--objective"`.
  - `alo-an-ordinary-proposal-is-not-refused`: a change to `arc-chat.el` returns nil.
  - `alo-adding-a-test-does-not-need-you`: the old file holds one `ert-deftest`; the new one holds it and a second. The result is nil.
  - `alo-editing-a-test-needs-you`: one `should` changed inside an existing `ert-deftest`. The result is `"test/test-x.el"`.
  - `alo-an-added-skip-inside-an-existing-test-needs-you` (Review Focus 5): `(ert-skip "x")` is inserted as the first body form; no line is removed. The result is the file.
  - `alo-a-comment-only-change-to-a-test-is-fine`.
  - `alo-a-new-test-file-is-fine`: the snapshot has no entry for a file that did not exist, so the result is nil.
  - `alo-changing-a-fixture-needs-you`: `test/fixtures/a.txt` changed; the result is that file.
  - `alo-no-regression-mirrors-the-gain-rule`, with `arc-eval--better-p` stubbed to compare first elements:
    - the candidate worse on the objective and losing 4 of 5 folds regresses;
    - the candidate worse on the objective but losing only 3 of 5 folds does not;
    - the candidate equal to the baseline does not.

    `:folds` is a list of five numbers, one per fold, which is what `arc-loop--folds-won` compares pairwise.

- [ ] **Step 2: Run** the suite. Expected: FAIL, undefined functions.

- [ ] **Step 3: Implement.** `arc-loop--forbidden-hit` keeps working for single-target candidates; the longer forbidden list only adds refusals.

- [ ] **Step 4: Run** the suite, then `bash test/run.sh`. Expected: PASS.

- [ ] **Step 5: Commit** `feat(loop): guardrails for a proposal that spans the whole tree`.

---

### Task 3: Gate a proposal asynchronously, and journal it

**Files:**
- Modify: `arc-loop.el`
- Create: `test/test-arc-self.el`, holding the throwaway-repository helper used by Tasks 3, 4 and 6.

**Interfaces:**
- Consumes: Task 1's commands and verdicts, Task 2's guardrails, `arc-loop--preconditions`, `arc-loop--cache-file`, `arc-loop--baseline-apply-form`, `arc-loop--offline-agrees-p` (through the batch result's `:agrees`), and `arc-loop--journal-insert`.
- Produces: `(arc-loop-gate-proposal REPO DIFF CALLBACK)`. It gates DIFF against the live checkout REPO and calls `(funcall CALLBACK VERDICT)` after each stage and once at the end. It returns nil at once; everything after the first `make-process` happens in sentinels. VERDICT is a plist:
  - `:status` is `"gating"` until the end, then one of `accepted`, `needs-you`, `refused`, `gated-out`, `rejected` or `crashed`;
  - `:stage` is one of `"static"`, `"test"` or `"score"` while gating;
  - `:files`, `:retrieval`, `:static`, `:test`, `:before`, `:after`, `:note`;
  - `:journal`, the row id, on the final call only.

  The stages run in order, and the first failure ends the gate:
  1. `arc-loop-proposal-refusal`; a hit is `refused`.
  2. `arc-loop--sandbox-available-p`; without it, `gated-out` with "no sandbox: install bubblewrap".
  3. `arc-loop--scratch-copy` from REPO, then `arc-loop-test-snapshot`, then `arc-loop--apply-diff` with TARGET nil. A failed patch is `gated-out` with "does not apply to the live checkout".
  4. Remember `(arc-loop-changes-existing-tests-p …)` for the end.
  5. The static gate over the root-level `.el` files that exist in the scratch after the patch, or `"n/a"` when there are none.
  6. The test gate.
  7. When `:retrieval`: run `arc-loop--preconditions` in a `condition-case`, where an error is `crashed`. Then the baseline batch, unsandboxed, from REPO, with the class `"b"` baseline cache. Then the candidate batch, sandboxed, from the scratch, with its own class `"b"` cache. Each batch runs through `arc-loop--batch-prepare`, `arc-loop--start` and `arc-loop--batch-finish`.
     - Either batch not `:ok`: `crashed`.
     - Offline disagreement: `gated-out`, with the same note text `arc-loop-run` uses.
     - `(not (arc-loop-no-regression-p base cand))`: `rejected`.
  8. Otherwise `needs-you` when step 4 found a file, with the note "changes an existing test: FILE", else `accepted`.

  At the end it writes one journal row (see the Ruling) and deletes the scratch directory.
- Produces: `(arc-loop-journal-set-status ID STATUS NOTE)`. It updates one row's `status`, and appends NOTE to its `note` on a new line when NOTE is non-nil.

The throwaway repository, `ase--with-repo`, a macro in `test/test-arc-self.el`:
- It binds `arc-self-repository` (`defvar`'d in the test file until Task 4 defines it), `arc-self-worktree-directory` and `arc-loop-scratch-directory` to temp directories. It binds `process-environment` with the git variables from Global Constraints.
- It stubs `arc-loop--sandbox` to `(lambda (&rest _) nil)` and `arc-loop--sandbox-available-p` to `(lambda () t)`.
- It wraps everything in `arc-test-with-temp-db`.
- The repository is made with `git init -q` and one commit, and holds:
  - `arc-demo.el`, which is `(defun arc-demo-value () 1)` and `(provide 'arc-demo)` with a lexical-binding cookie;
  - `test/run.sh`: `#!/bin/sh` / `if grep -q FAILME arc-demo.el; then echo "   FAILED  ademo-fails"; echo "arc test summary: 1 test(s)"; exit 1; fi` / `echo "arc test summary: 1 test(s)"`;
  - `test/test-demo.el` with `(ert-deftest ademo-one () (should t))`;
  - `bin/.keep`, `docs/.keep` and `README.org`.
- `(ase--diff REPO EDITS)` returns a `git diff` for EDITS, an alist of `(FILE . CONTENT-OR-nil)`. It makes the edits in a second clone, runs `git add -A` and `git diff --cached --no-renames HEAD`, and does not touch REPO. Synchronous `call-process` is fine in tests.

- [ ] **Step 1: Write the failing tests** in `test/test-arc-self.el`. Each one waits for the final verdict with `(arc-test-wait-until (lambda () (and final …)) 60)`.
  - `ase-gate-accepts-a-passing-change`: `arc-demo.el` returns 2. The final `:status` is `"accepted"`, with `:static "pass"`, `:test "pass"` and `:retrieval nil`. One `mutations` row exists, with kind `"proposal"`, class `"-"`, eval_set_hash `"-"` and status `"accepted"`.
  - `ase-gate-reports-each-stage`: the callback saw `:stage "static"` and then `:stage "test"` before the final call.
  - `ase-gate-outs-a-failing-suite`: the content contains `FAILME`. The result is `"gated-out"`, `:test "fail"`, and a note containing `ademo-fails`.
  - `ase-gate-outs-a-compile-warning`: `arc-demo.el` gains a `(defun arc-demo-x () free-var)`. The result is `"gated-out"`, with `:static "fail"`.
  - `ase-gate-refuses-a-forbidden-file`: the diff edits `test/run.sh`. The result is `"refused"`, with a note naming `test/run.sh`, and no scratch directory remains.
  - `ase-gate-needs-you-for-an-edited-test`: `ademo-one` becomes `(should (= 1 1))`. The result is `"needs-you"`.
  - `ase-gate-outs-a-diff-that-does-not-apply`: the diff is made, then REPO's `arc-demo.el` is changed and committed. The result is `"gated-out"`, with "does not apply to the live checkout".
  - `ase-a-retrieval-proposal-runs-the-score-gate`: the fixture gains `arc-search.el` (committed), and the diff changes it. `arc-loop--preconditions` is stubbed to `ignore`, and `arc-loop--start` is wrapped so a command containing `"-l"` and a `driver-` file name calls back at once after writing a canned result to the prepared path. The canned results are `(:ok t :objective (0.50) :agrees (45 45) :folds …)` for the baseline and `(:ok t :objective (0.40) :agrees (45 45) :folds …)` for the candidate, with the candidate losing 5 of 5 folds. Also stub `arc-loop--cache-file` and `arc-eval--better-p` (compare first elements). The result is `"rejected"`, and the row's class is `"b"`. A second run where the candidate equals the baseline is `"accepted"`.
  - `ase-the-gate-runs-under-bwrap-when-present`: `(skip-unless (executable-find "bwrap"))`. The same as the accepting test, with the sandbox stubs removed. The result is `"accepted"`.
  - `ase-journal-set-status-appends-the-note`: insert a row, set `applied` with note `"sha abc"`. The row's status is `"applied"`, and its note ends with `"\nsha abc"`.

- [ ] **Step 2: Run** `test/test-arc-self.el`. Expected: FAIL, `arc-loop-gate-proposal` undefined.

- [ ] **Step 3: Implement `arc-loop-gate-proposal`** as a chain of small named stage functions, each taking a state plist. Do not nest lambdas eight deep. The file's commentary gains one paragraph: proposals are gated here so the forbidden list protects the whole decision, and they run asynchronously because the interactive Emacs must stay usable for the two to three minutes a suite and a cold score gate take.

- [ ] **Step 4: Run** the suite, then `bash test/run.sh`. Expected: PASS.

- [ ] **Step 5: Commit** `feat(loop): gate a whole-tree proposal without blocking, and journal every one`.

---

### Task 4: Self-improvement sessions and their candidates

**Files:**
- Create: `arc-self.el`
- Modify: `arc-session.el` (the entry-shape comment only)
- Modify: `arc-sessions.el` (the `I` key)
- Modify: `test/test-arc-self.el`

**Interfaces:**
- Consumes: `arc-session-create`, `arc-session-add-entry`, `arc-session-update-entry`, `arc-session-events-functions`, `arc-backend-start`, `arc-chat-open`, `arc-session--choose-backend` and `arc-session--backend` (both in `arc-sessions.el`), `arc-loop--repo-root`, `arc-loop--start` and `arc-loop-gate-proposal`.
- Produces: `defcustom arc-self-repository` (default nil), `defcustom arc-self-worktree-directory`, and `(arc-self-repository)`, which returns the resolved root with a trailing slash. All three are defined after `(require 'arc-config)` so `config.eld` can set them; no new config keys.
- Produces: `(arc-self-session-p SESSION)`.
- Produces: `(arc-self-new &optional ASK-BACKEND)`, an interactive, autoloaded command.
  - It checks for `.git` in the repository, else signals `user-error` "ARC is not loaded from a git checkout (%s); see the self-improvement section of the README".
  - It reads the title with `read-string "Change to ARC: "`; the session title becomes `"self: TITLE"`.
  - It chooses the backend as `arc-session-new` does, for the repository's project, so the per-project default for ARC applies, and `C-u` asks.
  - It runs `git -C REPO worktree add --detach WT HEAD` through `arc-loop--start`. On success it creates the session with project WT, starts the backend and pops to the chat buffer. On failure it signals nothing (it runs in a sentinel) and shows a `message` with git's output.
- Produces: `arc-self--on-event`, on `arc-session-events-functions`. On `status-changed` to `idle` for a self-improvement session, it takes the candidate (see the Ruling), asynchronously. A non-empty diff that is not `equal` to the last one gated starts a gate, or becomes the pending diff while one runs.
- Produces: the `proposal` entry, added when the gate starts and updated on each callback:

  ```elisp
  (:type proposal :diff DIFF :files FILES :verdict VERDICT-PLIST
   :approved nil :applied nil :superseded nil :act FUNCTION)
  ```

  Adding a proposal sets `:superseded t` on the session's previous proposal entry. `:act` is a closure over the session and the entry id, taking one of `diff`, `approve` or `apply`. Task 5 calls it, and Task 6 implements `apply`. In this task, `diff` and `approve` work, and `apply` signals `user-error` "not yet".
  - `diff` shows the diff in a buffer `"*arc proposal ID*"` in `diff-mode`, read-only, with `default-directory` set to the worktree so `diff-goto-source` finds the files.
  - `approve` works only on `needs-you`. It asks `yes-or-no-p` "This proposal changes an existing test. Approve it? " and sets `:approved t`.
- Per-session gate state is in `arc-self--gates`, a hash table from session id to `(:running BOOL :pending DIFF :last DIFF)`. It is private to this file.
- `arc-session.el`'s entry-shape comment gains `proposal :diff :files :verdict :approved :applied :superseded :act`.
- `arc-sessions-mode-map` binds `I` to `arc-self-new`. Its `require` is `(autoload 'arc-self-new "arc-self" nil t)` in `arc-sessions.el`, so the pane does not load the gate until it is used.

- [ ] **Step 1: Write the failing tests**, using `ase--with-repo`, the stub backend from `test/arc-test-helpers.el`, and `arc-self--on-event` called through `arc-session-set-status`.
  - `ase-new-refuses-outside-a-git-checkout`: `arc-self-repository` is bound to a temp directory with no `.git`. The command signals `user-error`.
  - `ase-new-makes-a-worktree-under-the-directory`: stub `read-string` and the backend choice. Wait for a session whose project starts with `arc-self-worktree-directory`. `git -C PROJECT rev-parse HEAD` equals REPO's `HEAD`. The title is `"self: demo"`, and the stub backend logged `start`.
  - `ase-session-p-is-the-worktree-prefix`.
  - `ase-an-idle-turn-with-changes-adds-a-proposal`: write `arc-demo.el` returning 2 into the worktree, then set the session `working`, then `idle`. Wait for a `proposal` entry whose `:verdict` `:status` is `"accepted"`; its `:files` is `("arc-demo.el")`.
  - `ase-a-new-file-is-part-of-the-candidate`: an untracked `arc-new.el` (with `provide` and a lexical-binding cookie) appears in `:files`.
  - `ase-an-idle-turn-without-changes-adds-nothing`: after 1 second of `accept-process-output`, no `proposal` entry exists.
  - `ase-the-same-diff-is-not-gated-twice`: go `working` then `idle` twice with no edit in between. Exactly one `proposal` entry exists.
  - `ase-a-turn-during-a-gate-queues-only-the-newest-diff` (Review Focus 1): while the first gate runs, two more turns end with two different edits. When everything settles there are exactly two proposals, the second holding the last edit. The first is `:superseded t`.
  - `ase-a-plain-session-is-ignored`: a session whose project is the repository itself, going `idle` with changes, gets no proposal.
  - `ase-approve-needs-confirmation`: on a `needs-you` proposal with `yes-or-no-p` stubbed to nil, `:approved` stays nil; stubbed to t, it is t. On an `accepted` proposal, `approve` signals `user-error`.
  - `asp-capital-i-starts-a-self-session`: `(lookup-key arc-sessions-mode-map "I")` is `arc-self-new`. This test goes in `test/test-arc-sessions.el`.

- [ ] **Step 2: Run** `test/test-arc-self.el` and `test/test-arc-sessions.el`. Expected: FAIL.

- [ ] **Step 3: Implement `arc-self.el`.** The commentary states spec item 8 plainly: a worktree keeps the live checkout from being the agent's working copy, and it does not confine the agent. It also teaches the three Emacs parts the spec names for this file (git through processes, `load`, `unload-feature`).

- [ ] **Step 4: Run** both suites, then `bash test/run.sh`. Expected: PASS.

- [ ] **Step 5: Commit** `feat(self): a session on ARC works in its own worktree, and each turn's changes are gated`.

---

### Task 5: The proposal entry in the session buffer

**Files:**
- Modify: `arc-chat.el`
- Modify: `test/test-arc-chat.el`

**Interfaces:**
- Consumes: the `proposal` entry shape from Task 4. Nothing from `arc-self.el`; the chat buffer only calls `:act`.
- Produces: `arc-chat--insert-proposal`, which `arc-chat--draw` calls for `proposal`. It draws:

  ```
  ── proposal to ARC ─────────────────────────────
   FILES  static S · test T[ · score BEFORE -> AFTER]  STATUS
   NOTE (first line, shadow)
   [RET] view diff  [a]pprove  [A] apply + reload
  ```

  - While `:status` is `"gating"`, STATUS is `gating (STAGE)…` and only `[RET] view diff` is offered.
  - `[a]pprove` appears only on an unapproved `needs-you` proposal.
  - `[A] apply + reload` appears only when the proposal is applicable: `accepted`, or `needs-you` with `:approved`, and not `:superseded` and not `:applied`.
  - An applied proposal shows `✓ applied as SHA`; a superseded one shows `superseded by a newer proposal` in `shadow`.
- Produces: `(arc-chat--proposal-applicable-p ENTRY)`. The chat buffer uses it to draw the key, and the `A` command uses it to refuse.
- Produces: `arc-chat--proposal-map`, attached as the `keymap` text property, as `arc-chat--permission-map` is: `RET` → `arc-chat-proposal-diff`, `a` → `arc-chat-proposal-approve`, `A` → `arc-chat-proposal-apply`. Each command finds the entry at point through the `arc-entry-id` text property and calls `(funcall (plist-get entry :act) ACTION)`. `A` on an entry that is not applicable signals `user-error` "This proposal cannot be applied" and does not call `:act`.

- [ ] **Step 1: Write the failing tests**, with the stub backend and hand-built proposal entries whose `:act` pushes its argument onto a list.
  - `ach-a-gating-proposal-offers-only-the-diff`: the buffer text contains `gating (static)` and `[RET] view diff`, and does not contain `[A]`.
  - `ach-an-accepted-proposal-offers-apply`: it contains `[A] apply + reload`, and `A` at the entry calls `:act` with `apply`.
  - `ach-a-needs-you-proposal-offers-approve-not-apply`: it contains `[a]pprove` and not `[A]`; `A` signals `user-error` and `:act` was not called.
  - `ach-an-approved-proposal-offers-apply`.
  - `ach-a-superseded-proposal-offers-nothing`: `A` signals `user-error`.
  - `ach-ret-on-a-proposal-asks-for-the-diff`: `RET` at the entry calls `:act` with `diff`.
  - `ach-a-retrieval-verdict-shows-the-score`: a verdict with `:before (0.5406)` and `:after (0.5412)` draws `score 0.5406 -> 0.5412`.

- [ ] **Step 2: Run** `test/test-arc-chat.el`. Expected: FAIL.

- [ ] **Step 3: Implement.**

- [ ] **Step 4: Run** the suite, then `bash test/run.sh`. Expected: PASS.

- [ ] **Step 5: Commit** `feat(chat): a proposal to ARC shows its verdict, and A applies it`.

---

### Task 6: Apply, commit and reload, and revert on failure

**Files:**
- Modify: `arc-self.el`
- Modify: `test/test-arc-self.el`
- Modify: `README.org`, adding a "Self-improvement" subsection to the "Sessions" section

**Interfaces:**
- Consumes: `arc-loop--start`, `arc-loop-journal-set-status`, `arc-loop-retrieval-p`, `arc-loop--primary`, and the proposal entry.
- Produces: `defcustom arc-self-daemon-command`, default `("emacsclient" "-s" "arc" "--eval")`.
- Produces: `(arc-self-apply SESSION ENTRY-ID)`. It is the `apply` action of `:act`, and runs the Ruling's steps as a chain of `arc-loop--start` calls.
  - It refuses with `user-error` and changes nothing when:
    - the session is `working` or `needs-you`;
    - the entry is not applicable (`arc-chat--proposal-applicable-p`);
    - `git status --porcelain -- FILES` in the repository is non-empty.
  - On success it updates the entry with `:applied SHA` and the journal row to `applied`, with note `sha SHA`, and adds a `notice` "Applied as SHA and reloaded: FILES".
  - When `git commit` fails, `git apply -R --index` undoes the apply. When a reload fails, `git revert --no-edit HEAD` undoes the commit. `git reset --hard` is never run on the live checkout. Either way the journal row becomes `apply-failed`, with the error, and a `notice` says what happened.
- Produces: `(arc-self--reload FILES)`. It loads changed root-level `.el` files and unloads deleted ones, in this Emacs, and returns nil or the first error message. A `condition-case` around each `load` collects the error without stopping the others.
- Produces: `(arc-self--reload-daemon FILES CALLBACK)`. It does nothing, and calls back with nil and a notice, when `(server-running-p "arc")` is nil or FILES has no retrieval file. Otherwise it runs `arc-self-daemon-command` with the form `(progn (load "ABS" nil t) …)` for each retrieval file, and calls back with nil or the output on a non-zero exit.

- [ ] **Step 1: Write the failing tests.** Each test makes a self session through `arc-self-new`, edits the worktree, ends a turn, and waits for the `accepted` proposal; a helper `ase--accepted-proposal` does this. Bind `arc-self-daemon-command` to `(list "sh" "-c" "printf '%s\n' \"$1\" >> LOG" "sh")`, with `server-running-p` stubbed to t where the daemon matters.
  - `ase-apply-patches-commits-and-reloads`: `arc-demo.el` returns 2. After `A`:
    - `(arc-demo-value)` is 2 in this Emacs; load the fixture's `arc-demo.el` from REPO first, so the old definition is live;
    - `git -C REPO log -1 --format=%s` is `"self: demo"`;
    - the body contains `journal row`;
    - the journal row's status is `"applied"`;
    - the entry's `:applied` is the new `HEAD`;
    - `git -C WT diff HEAD` is empty.
  - `ase-the-commit-message-carries-the-verdict`: the body contains `Gate: static pass, test pass, score n/a.` and no `Co-Authored-By`.
  - `ase-apply-refuses-over-uncommitted-edits` (Review Focus 2): REPO's `arc-demo.el` has an uncommitted edit. `A` signals `user-error`; `git -C REPO status --porcelain` is unchanged and no commit was made.
  - `ase-the-commit-holds-only-the-proposals-files` (Review Focus 3): REPO has a staged, unrelated `notes.txt`. After `A`, `git show --name-only HEAD` lists only `arc-demo.el`, and `notes.txt` is still staged.
  - `ase-a-reload-error-reverts-the-commit` (Review Focus 4): the proposal adds a top-level `(when (boundp 'ase--explode) (error "boom"))` to `arc-demo.el` and changes the value to 2. Before `A`, bind `ase--explode`. After `A`:
    - `git -C REPO log -2 --format=%s` shows the revert above the `self:` commit;
    - `(arc-demo-value)` is 1 again;
    - the row is `"apply-failed"` with `boom` in its note;
    - a `notice` names the failure;
    - the entry has no `:applied`.
  - `ase-a-retrieval-file-is-reloaded-in-the-daemon`: the fixture's committed `arc-search.el` is changed, with the gate's score stage stubbed as in Task 3. After `A`, LOG holds one line containing `(load ` and the absolute path of `arc-search.el` in REPO.
  - `ase-a-missing-daemon-is-skipped-with-a-notice`: `server-running-p` is stubbed to nil. `A` succeeds, LOG is absent, and a notice mentions the daemon.
  - `ase-a-daemon-reload-failure-reverts`: `arc-self-daemon-command` is `("sh" "-c" "exit 1" "sh")` with `server-running-p` stubbed to t. The row is `"apply-failed"` and the commit is reverted.
  - `ase-apply-refuses-while-working`.

- [ ] **Step 2: Run** `test/test-arc-self.el`. Expected: FAIL.

- [ ] **Step 3: Implement**, and replace Task 4's "not yet" `apply` with `arc-self-apply`.

- [ ] **Step 4: Write the README subsection.** It covers:
  - what a self-improvement session is, and `I` in the pane or `M-x arc-self-new`;
  - where worktrees live;
  - the verdict table from the spec, and what is refused or needs Scott;
  - the keys `RET`, `a` and `A`;
  - what `A` does, in order, and how to undo it (`git revert` of its commit);
  - that the interactive Emacs must load ARC from the checkout.

  Keep it under 40 lines.

- [ ] **Step 5: Run** the suite, then `bash test/run.sh`. Expected: PASS.

- [ ] **Step 6: Commit** `feat(self): A applies a proposal, commits it, and reloads it, or reverts`.

---

### Task 7: Load ARC from the checkout in the interactive Emacs (dotfiles)

This task edits files under `~/dotfiles` only. It does **not** run `home-manager switch`, `nixos-rebuild switch`, or any build, and it does not commit in `~/dotfiles`. Activating it is left to Scott (Task 8, step 1).

**Files:**
- Modify: `~/dotfiles/home/scott/default.nix`, around lines 549 to 577, the `arc` `trivialBuild` block.
- Modify: `~/dotfiles/home/scott/emacs/personal.el`, around lines 1082 to 1088, the "arc: the retrieval assistant glue" block.

**Interfaces:**
- Consumes: nothing from ARC.
- Produces: in the interactive Emacs, `(locate-library "arc")` returns `~/projects/arc/arc.el`, on hosts that have the checkout.

- [ ] **Step 1: Edit `default.nix`** per Open question 2.
  - Replace the `emacsPkgs.trivialBuild { pname = "arc"; … }` element with `emacsPkgs.llm emacsPkgs.async emacsPkgs.plz emacsPkgs.transient`. These are exactly the old `packageRequires`, so the checkout's `require`s still resolve.
  - Rewrite the comment above it to say that ARC loads live from `~/projects/arc`, because self-improvement reloads changed files into the running Emacs and a store path is read-only, and that only ARC's dependencies are installed here.
  - Keep the line about `personal.el` adding the profile's elpa directories to `load-path`.

- [ ] **Step 2: Edit `personal.el`.** Immediately before `(require 'emanix-arc nil :no-error)`, add the block below, written in the same shape as the agent-shell-crew block at line 1110. Update the block's header comment: ARC is no longer "pinned in home/scott/default.nix"; it loads from the checkout, like agent-shell-crew, and the `arc` daemon already does the same (`default.nix:124`).

  ```elisp
  (let ((arc (expand-file-name "~/projects/arc")))
    (when (file-directory-p arc)
      (add-to-list 'load-path arc)))
  ```

- [ ] **Step 3: Check without activating.**
  - `nix-instantiate --parse ~/dotfiles/home/scott/default.nix > /dev/null` exits 0.
  - `emacs -Q -batch --eval '(with-temp-buffer (insert-file-contents "~/dotfiles/home/scott/emacs/personal.el") (goto-char (point-min)) (condition-case nil (while t (read (current-buffer))) (end-of-file (princ "ok"))))'` prints `ok`.
  - `grep -rn 'trivialBuild' -A3 ~/dotfiles/home/scott/default.nix | grep -c 'pname = "arc"'` prints `0`.
  - `grep -rn '"arc"' ~/dotfiles/checks/` shows that no check depends on the removed derivation. If one does, report it in the task report and change nothing further.

- [ ] **Step 4: Do not commit in `~/dotfiles`** (Safety: never commit unless asked). Leave the two files modified, and list them in the task report with `git -C ~/dotfiles diff --stat`.

---

### Task 8: The first manual test, for Scott

**Files:**
- Create: `docs/2026-11-30-self-improvement-first-test.md`
- Modify: `docs/2026-11-29-next-steps.md`, the status table row for sessions: step 4 done on `feat/self-improvement`, steps 5 and 6 not started.

**Interfaces:** none.

The document is the exact script below, in normal prose with numbered steps, one action each. Write it as Scott will run it, on rafik, after this branch is merged or checked out at `~/projects/arc`.

- [ ] **Step 1: Write the script.** Its steps:
  1. **Activate the dotfiles change (Task 7).** `cd ~/dotfiles && git diff --stat`, read the two files, then run the usual switch (`sudo nixos-rebuild switch --flake ~/dotfiles#rafik`, or `home-manager switch` if that is how this host is managed). Restart the interactive Emacs.
  2. **Confirm the checkout is loaded.** `M-: (locate-library "arc")` returns `~/projects/arc/arc.el`. `M-: (featurep 'arc-self)` may be nil; it autoloads.
  3. **Make sure the checkout is clean.** `git -C ~/projects/arc status --short` is empty. `bwrap --version` prints a version.
  4. **Open the pane.** `M-x arc-sessions`.
  5. **Start a self-improvement session.** Press `I`. Answer `Change to ARC:` with `first test`, and pick pi with `C-u I` if the default is not wanted. The chat buffer `*arc: self: first test*` opens. The pane shows the session under a heading in `~/.cache/arc/self/`.
  6. **Ask for a small, safe change.** Send (`C-c C-c`): `In arc-chat.el, change the docstring of arc-chat-cancel to say "Cancel the agent's current turn." Change nothing else, and do not run the tests.`
  7. **Answer its permission prompts** with `y` until the turn ends and the status returns to `idle`.
  8. **Watch the gate.** A `proposal to ARC` entry appears with `gating (static)…`, then `gating (test)…`. The full suite takes a few minutes. Emacs stays usable meanwhile: switch buffers and type to confirm it.
  9. **Read the verdict.** Expected: `arc-chat.el  static pass · test pass  accepted`, with no score, because `arc-chat.el` is not a retrieval file. Press `RET` on the entry to read the diff.
  10. **Press `A`.** Expected: a notice `Applied as SHA and reloaded: arc-chat.el`.
  11. **Check the result.**
      - `git -C ~/projects/arc log -1` shows `self: first test` and a `Gate:` line.
      - `C-h f arc-chat-cancel` shows the new docstring without a restart.
      - `M-x arc-loop-journal` lists the row as `applied`.
  12. **Undo it if wanted.** `git -C ~/projects/arc revert HEAD`, then `M-x load-file ~/projects/arc/arc-chat.el`.
  13. **If something fails, record it.** Note the step, the verdict line and the note shown under it, and the `*Messages*` buffer.

  Also list what this first test does not cover, so a second test can be chosen deliberately: a retrieval file (score gate, about 155 s cold, and the daemon reload), a needs-you test change, and a reload failure.

- [ ] **Step 2: Update the next-steps status table.**

- [ ] **Step 3: Run** `bash test/run.sh`. Expected: exit 0.

- [ ] **Step 4: Commit** `docs(self): a first manual test of self-improvement`.

---

## What this plan does not do

- **The crew** (spec step 5) and the **removals** (spec step 6). Each gets its own plan.
- **Activating the dotfiles change.** Task 7 edits the files; Scott runs the switch.
- **A cleanup command for old worktrees** (Ruling above).
- **Re-evaluating changed `defvar` and `defcustom` defaults on reload** (Ruling above).
