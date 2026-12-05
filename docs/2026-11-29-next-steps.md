# ARC next steps (2026-11-29)

This is the plan for making ARC the place where the agentic workflows on rafik
and whistle meet. The evidence behind it is in
[`2026-11-29-review-findings.md`](2026-11-29-review-findings.md).

## Status (2026-11-30)

| Phase | State | Where |
|---|---|---|
| 0: protect what exists | Done | `acda83a` |
| 1: fix `arc-agent` and the gate | Done | `2e0e980`, then `7d4d257`, `74f86a5`, `8643d33`, `edd281a` |
| 2: make the contract explicit | Done | `e119ea2`, config file in `arc-config.el` |
| 3: make CI prove it | Done; CI not yet seen green on GitHub | `0d56b96`, `1078862` |
| 4: the read path (option B) | Done, except the whistle latency measurement | `db10404`; unit in `~/dotfiles/home/scott/default.nix` |
| 5: merge the crew | Done on branch `feat/crew`; first manual test in `docs/2026-12-01-crew-first-test.md` | `feat/crew` |
| 6: per-host index, serving | Serving settled (llama.cpp on rafik); per-host plan not started | `046bc00`, `2a64959` |
| 7: one registry in dotfiles | Not started | |
| 8: deletions and structure | Not started | |
| Sessions, steps 1 to 3 (agent sessions in ARC: ACP backend, chat buffer, sessions pane, file conflicts) | Done on branch `feat/sessions`, not yet merged. Step 4 (self-improvement) done on `feat/self-improvement`; first manual test in `docs/2026-11-30-self-improvement-first-test.md`. Step 5 (the crew) done on `feat/crew`; step 6 (removals) done 2026-12-05: agent-shell, acp.el, shell-maker, pi-acp and their glue removed from emanix and dotfiles | `feat/sessions`, `feat/self-improvement` |

The phase sections below are the plan as written. Where a decision changed, the
decision table and phase 6 say so; the rest of the text was not rewritten.

## Decisions on record

Scott settled 2 to 5 on 2026-11-29. Decision 4 was reversed on 2026-11-30, and
1 and 6 were settled the same day.

| # | Question | Decision |
|---|---|---|
| 1 | Read path | Option B, a dedicated `arc` daemon. Built as `arc-serve.el` and `arc-serve.service`. `bin/arc` defaults to its socket. |
| 2 | How the crew relates to ARC | agent-shell-crew merges into ARC. |
| 3 | Hosts | One index per host. |
| 4 | Model serving | llama.cpp (gonk) on rafik, Ollama retired there. Reversed from "prefer Ollama": see phase 6. |
| 5 | `arc-agent` | Fix the seven findings. Done. |
| 6 | Emacs floor | 30.1. |
| 7 | Applying a patch from `*arc-agent*` | Only a row whose status is "accepted". Chosen as an assumption during phase 1; reopen if wanted. |

The next section records why option B was chosen.

## Decided: where ARC's read path runs

### The problem

An agent's search travels `bin/arc`, then `emacsclient -e`, then `arc-tool-*`,
on the main thread of the interactive Emacs. That thread also runs the UI, the
agent-shell session buffers, the crew, the watcher and any synchronous reindex.
Four consequences follow.

- A search embeds its query with a blocking call (`arc.el:364`), so the UI
  freezes for one embedding round trip per agent search.
- Searches from several agents queue one behind another.
- `emacsclient -e` has no timeout (`bin/arc:46`), so a busy Emacs hangs the
  caller and the MCP handshake.
- A pathological statement cannot be cancelled. The loop spec records one that
  held the daemon at 100% of a core for hours.

Whistle makes this concrete: the pearl crew runs about 14 sessions there.

### Option A: keep the interactive daemon and harden it

Changes:

- Wrap the `emacsclient` call in `bin/arc` with a timeout and return a distinct
  exit status for "daemon busy".
- Add `PRAGMA busy_timeout` in `arc-db.el`.

Cost: about a day. No new process and no new configuration.

What it leaves: the UI still freezes per search, agents still queue behind the
UI's own work, and a stuck statement still takes the desktop with it. The
embedding cannot be made asynchronous on this transport, because
`emacsclient -e` returns the value of the form it evaluates and has no way to
deliver a later reply.

### Option B: a second, dedicated Emacs daemon that only serves ARC

A systemd user unit runs `emacs --fg-daemon=arc` with a small init that loads
ARC and nothing else. `bin/arc` talks to it with `emacsclient -s arc`. The
interactive Emacs keeps the UI, the Org and Info parsing, the indexing and the
watcher.

Changes:

- A serving init file, for example `arc-serve.el`, of a few dozen lines.
- A configuration file both Emacs processes read, holding the index plan, the
  enabled collections, the scopes and the embedding provider. The batch gate in
  `arc-loop.el` has the same need today and solves it by writing values into a
  generated driver, and it once measured the wrong corpus because a batch Emacs
  had the default `arc-enabled-collections`. One file closes both.
- `PRAGMA busy_timeout`, because two processes now open the database. WAL is
  already on.
- The timeout in `bin/arc`, and `Restart=on-failure` in the unit.
- A socket choice per verb in `bin/arc`: retrieval goes to the `arc` daemon,
  and crew tools go to the interactive Emacs, where the session buffers live.

Cost: two to three days, most of it the shared configuration file and its
tests. The retrieval code does not change, so the eval harness keeps measuring
the code agents run.

What it gives:

- The UI no longer freezes for agent searches.
- A stuck statement is `systemctl --user restart arc`.
- Blocking calls inside the serving daemon are acceptable, because it does
  nothing else.
- It is a real, restartable service with a known name, which is what an MCP
  server registration wants.

What it leaves: agents still queue behind one another on one thread, each for
one embedding round trip plus the SQL. It adds one Emacs process per host, which
matters on whistle's 11 GB. Its resident size has to be measured there.

### Option C: a standalone reader outside Emacs

A separate program (Python, like unidex, would be the natural choice) opens the
same sqlite file with sqlite-vec, embeds the query over HTTP, runs the fused
query and the rollup, and speaks MCP itself.

Cost: one to two weeks. It reimplements the fused query, RRF, the rollup, scope
normalisation and the priority rules, and replaces the MCP dispatcher in
`arc-tool.el`.

What it gives: real concurrency, no dependence on any Emacs, and a cold start
small enough to run per call.

What it costs beyond time: two implementations of retrieval. The loop's central
precondition is that the offline fusion reproduces the live top-k, and it found
three bugs by enforcing that. With a second implementation, the eval measures
elisp while agents run Python, unless the eval moves too. Every later change to
ranking has to land twice.

### Comparison

| | A: harden | B: dedicated daemon | C: standalone reader |
|---|---|---|---|
| UI freezes on agent search | Yes | No | No |
| Agents queue behind each other | Yes | Yes | No |
| Stuck statement is recoverable | No | Yes, restart the unit | Yes |
| Retrieval implementations | 1 | 1 | 2 |
| Eval measures what agents run | Yes | Yes | Only if the eval is ported |
| Extra memory per host | None | One Emacs | One small process |
| Estimated cost | 1 day | 2 to 3 days | 1 to 2 weeks |

### Recommendation

Choose B. In the review I recommended a standalone reader. Working through the
cost changed that: B removes the UI freeze and the unrecoverable daemon for a
few days of work and keeps one retrieval implementation, which is what the eval
discipline depends on. Everything A contains is also part of B, so A is the
first commit of B.

Move to C only if a measurement says B is too slow. The measurement is cheap
once B exists: run 14 concurrent `arc search` clients against the serving daemon
on whistle and record the median and 95th-percentile latency. If the 95th
percentile is unacceptable for a crew, the queue is the problem and C is
justified. The versioned contract in phase 2 is what would let C replace B
without any harness noticing.

## Phases

The order puts data safety first, then the fixes already decided, then the
contract that the later phases build on.

### Phase 0: protect what exists

Small changes that stand alone. Each one prevents a loss that is possible today.

1. **Make the embedding rebuild safe before any embedder change.**
   `arc-recalculate-embeddings` (`arc.el:946`) drops `data_embeddings` first.
   Build the new vectors into a second table and swap the tables in one
   transaction at the end. Check: a test that makes the embedder fail midway and
   asserts that the old vectors still answer a KNN query.
2. **Record the embedder in the database.** Store the model name and the
   dimension, and refuse a query whose embedder differs from the stored one.
   This also closes the gap `arc-loop--corpus-generation` documents, once the
   fingerprint includes it. Phase 5 needs it.
3. **Add `PRAGMA busy_timeout`** at `arc-db.el:332`.
4. **Add a timeout to `bin/arc`** (`bin/arc:46`) with its own exit status and
   message, and add `--` so a query can start with `-` (`bin/arc:134`).
5. **Commit or shelve the open work in `arc-loop.el`.** The tree has 88 changed
   lines for the v2 arm cache. Phase 1 edits the same file.

### Phase 1: fix `arc-agent` and the gate (decision 5)

One change per finding, each with the check that would have caught it.

1. **Apply only what passed every gate.** At `arc-agent.el:292` and `:384`,
   require `:static-gate` and `:test-gate` to be `"pass"` and `:status` to be
   something other than `"gated-out"` or `"crashed"`. Decide whether a rejected
   patch (gates pass, no measured gain) should be installable, and write the
   answer in the docstring. Check: a render test with static pass and test fail
   that asserts no button.
2. **Give the model the file it must patch.** For a code proposal the prompt
   needs the content of the target, or of the region around the function named
   in the task. Gonk's context is 8192 tokens and the spec measured 9.6 tokens
   per second at 17.7k, so send one function or one region, never a whole file.
   Until that exists, the honest behaviour is to ask for settings only. Check:
   an end-to-end test with a stubbed model that returns a diff against the
   supplied region and applies in the scratch copy.
3. **Parse a multi-line fence.** Replace `\\(.*?\\)` at `arc-agent.el:211` with
   a form that crosses newlines, such as `\\(\\(?:.\\|\n\\)*?\\)`. Check: the
   existing fenced test with JSON spread over several lines.
4. **Enforce the allow-list and quote the value.** In `arc-agent--candidate`,
   refuse a `target` that is missing or is not a member of `arc-agent-settings`,
   using `intern-soft` so that no new symbol is created. In `arc-loop.el:718`
   and `:767`, emit `(setq SYMBOL (quote VALUE))`. Check: a proposal naming
   `arc-db-directory` is refused, and a candidate whose value is a list reaches
   the gate process as data.
5. **Sandbox the three gates.** Run the static gate, the test gate and the batch
   driver under `bwrap`: the scratch directory writable, the database directory
   bound read-only, the rest of the home directory unreachable, and no network
   except the embedding endpoint the score gate needs. Open the database
   read-only in the driver as well. Keep the regular-expression guard as a cheap
   first refusal and stop describing it as the protection. Check: a candidate
   that calls `delete-file` on a path outside the scratch directory fails its
   gate, and the file survives.
6. **Offer an undo that touches only the patch.** In `arc-agent-apply-last`,
   refuse to apply when `git status --porcelain -- FILE` is non-empty, or keep
   the diff and undo with `patch -R`. Either one makes the printed undo true.
   Check: apply onto a file with an uncommitted edit and assert the edit
   survives the undo.
7. **Remove the dead `kind` variable** at `arc-agent.el:354`, with its pattern.
8. **Read the HTTP status** in `arc-agent-ask`, so the docstring's promise about
   a non-200 answer holds.

`arc-agent-step` should also stop blocking the interactive Emacs for minutes.
Under option B it can run in the serving daemon or as a batch process. Leave
that until the read path is decided.

### Phase 2: make the contract explicit

Every later phase adds callers, so this comes before them.

1. Add `schema_version` to every JSON payload and take `serverInfo.version` from
   the package version (`arc-tool.el:816`).
2. Return tool failures as results with `isError: true`, and internal errors as
   `-32603` with the request's id (`arc-tool.el:741`, `:826`).
3. Document each tool's JSON shape in `docs/mcp.md`.
4. Move the plan, the enabled collections, the scopes and the provider into one
   configuration file that a process can read without the operator's init. This
   is the same file option B needs.
5. Correct the `fused` docstring at `arc-tool.el:325` and the
   `arc-reindex-cancel` docstring at `arc-index.el:1395`.

### Phase 3: make CI prove it

1. Install sqlite-vec in `.github/workflows/melpa.yml` and fail the job when a
   suite skips.
2. Add one test that starts a real Emacs daemon on a scratch socket and sends a
   search and an MCP `initialize` through `bin/arc`.
3. Raise the declared floor to Emacs 30, or add an Emacs 29 job and replace
   `with-sqlite-transaction` at `arc-index.el:271` with explicit begin and
   rollback. Raising the floor is less work, and no host here runs 29.

### Phase 4: the read path

Done on rafik: `arc-serve.el` is the serving init, `arc-serve.service` runs it
as `emacs --fg-daemon=arc` (defined in `~/dotfiles/home/scott/default.nix`), and
`bin/arc` uses the `arc` socket unless `ARC_SOCKET` names another. The default
moved on 2026-11-30, after Claude Code's ARC entry, which sets no
`ARC_SOCKET`, kept reaching the interactive Emacs and failing there.

Still open: the 14-client latency measurement on whistle, which decides whether
option C is ever needed, and the unit on whistle itself.

### Phase 5: merge agent-shell-crew into ARC (decision 2)

Superseded by `docs/superpowers/plans/2026-12-01-arc-crew.md`, which moved the
crew onto ARC sessions instead of declaring an agent-shell dependency (so step 8
no longer applies). Steps 5 and 6 stay open; see the follow-up below.

The crew is five elisp files (about 3,200 lines without tests), a 186-line
Python MCP server, four role briefs and a design document. Its last commit is
2026-11-03.

**What merging means.** The crew becomes an optional part of the ARC package.
ARC's core must load without `agent-shell`, in the same way that
`arc-search-ui.el` is optional today.

Steps, in order:

1. **Bring the history in.** `git subtree add --prefix=crew` from the crew
   repository keeps its log. Then move the files to the top level as
   `arc-crew.el`, `arc-crew-queue.el`, `arc-crew-rpc.el`, `arc-crew-list.el` and
   `arc-crew-board.el`, the briefs to `crew/briefs/`, and the tests to `test/`.
2. **Rename the prefix** from `agent-shell-crew-` to `arc-crew-` in one commit,
   and update `~/docs/org/work/agents/crew-profiles.el`, the key bindings in
   dotfiles, and the MCP tool names the briefs mention. There is one user, so
   compatibility aliases are unnecessary.
3. **Replace the Python MCP server with the shim.** `bin/arc` already turns a
   line of JSON-RPC into one `emacsclient` call. A second verb, `arc crew-mcp`,
   dispatches the eleven `crew_*` tools the same way and deletes the Python file
   and its base64 reply decoding.
4. **Keep the two MCP surfaces apart.** The loop spec sets a rule: the mutation
   channel stays off ARC's MCP surface, because indexed text is input. The crew
   tools write (`crew_claim`, `crew_handoff`, `crew_done`). So `arc mcp` stays
   five read-only tools registered in every harness, and `arc crew-mcp` is
   registered only for crew members. This is a second server entry per harness
   and it preserves the rule.
5. **Index the crew's records.** The Org queue files stay the state store,
   because a person edits them. Add them, with the archive, as a `crew`
   collection outside the default scope, so a member can recall how an earlier
   item was resolved without that churn entering every search.
6. **Give members recall.** Add one line to `briefs/protocol.md` telling a
   member to search ARC before starting an item. This is the link that is
   missing today.
7. **Keep the self-tuning loop off the crew code.** `arc-loop--scratch-copy`
   copies `arc*.el`, so crew files will be compiled and tested in every gate.
   That is fine. Add the crew files to the files `arc-agent` may not target,
   because no eval measures them.
8. **Declare the dependency.** The crew modules need `agent-shell`. CI and the
   gate's batch Emacs must have it installed, or the crew suites must skip
   loudly. Phase 3 makes a silent skip a failure, so settle this first.
9. **Remove the duplicate protocol text.** After the merge, the hand-off line
   format lives in `crew/briefs/protocol.md`, and `agent-rules.md` points to it.

**Open follow-up: crew recall (steps 5 and 6).** Indexing the crew's records,
and telling members to search them, did not ship. The queue files are not
org-roam nodes (they carry no ID), and the `vault` collection is index kind
`org`, which takes org-roam nodes, so `vault` skips them: none of
`~/docs/org/work/agents/` is indexed. A `crew` collection needs a
crew-directory setting that the `arc` daemon can see, because the daemon, not
the interactive Emacs, runs the indexer. Until then `protocol.md` carries no
`arc_search` line.

**Later, and only when wanted.** The crew's `check` role and `arc-loop`'s gate
do the same job by different means. Once both live in one repository, a crew
item's outcome can be journaled in `arc.sqlite` next to the loop's trials, and a
check can call the static and test gates instead of repeating them in prose.
Build that when a crew actually needs a measured verdict.

**Risk.** The crew runs in the interactive Emacs because the session buffers are
there. Under option B the crew tools keep using the default socket while
retrieval uses the `arc` socket. A merged package that serves from two processes
needs that split written down in `docs/mcp.md`.

### Phase 6: one index per host (decision 3), and model serving (decision 4)

**Per-host indexes.**

1. Each host builds its own index from its own plan. Key the plan by hostname in
   dotfiles, as `emanix-arc.el` already does for the provider.
2. Use the same embedder and dimension on both hosts, so one configuration and
   one accepted baseline apply to both. Whistle embeds on CPU in 11 GB, so
   whistle's capacity picks the model.
3. Rafik is the measurement host. The eval set names sources in rafik's corpus,
   so the loop runs there, and whistle receives the accepted baseline through
   dotfiles. `arc-loop-baseline-file` needs a path that dotfiles can deploy.
4. Cross-host recall of documents is out of scope. Beliefs already cross hosts
   through `unidex merge`.

**Serving (settled 2026-11-30).** The plan first said to prefer Ollama. It was
reversed on measurement: gonk's `moe` profile (Qwen3-30B-A3B on `ik_llama.cpp`)
decodes at 25.80 tok/s best-of-2 and 23.8 tok/s sustained
(`~/projects/gonk/BENCH.md`, `NEXT.md`), and Ollama cannot run the `ik_llama`
build. On rafik today:

| Endpoint | Unit | Serves | Consumers |
|---|---|---|---|
| `:8080` | `gonk@moe.service` | Qwen3-30B-A3B | `arc-agent`, pi's `gonk` provider |
| `:8081` | `gonk-embed.service` | `nomic-embed-text-v1.5` F16 | ARC embeddings, as `:provider openai-compatible` in `~/.config/arc/config.eld` |
| `:11435` | `ollama-shim.service` | Ollama's `/api/chat` over `:8080` | Built for unidex distill; nothing points at it yet |

The embedder stays `nomic-embed-text` at 768 dimensions, the model the stored
vectors were made with, so no re-embed was needed. Whistle still embeds with
Ollama's `nomic-embed-text` on CPU; the same model on both hosts is what keeps
one configuration and one accepted baseline valid for both.

Remaining work here:

1. Point unidex distill at `:11435`. It defaults to `http://127.0.0.1:11434`
   (`~/projects/unidex/unidex/distill.py:40`), and nothing on rafik answers
   there since Ollama was stopped, so distill is broken on rafik today.
2. Write whistle's `config.eld` with the Ollama provider, and key the index plan
   by host.

### Phase 7: one registry in dotfiles

1. Generate `~/.pi/agent/mcp.json` and the MCP block of `~/.claude.json` from
   one nix definition. Both are hand-edited today, and pi's directory holds two
   backup copies from earlier edits.
2. Keep one `spec-trace` agent source and render it for both harnesses, as
   `agent-commands/` already is.
3. Rebuild the `agent-shell` collection, which holds 0 chunks against 152
   transcript files, and add a census check that fails when a planned collection
   with a non-empty directory has no chunks.
4. Install unidex's `fastembed` extra, or accept that its recall is lexical and
   record that.

### Phase 8: deletions and structure

These wait because nothing depends on them.

1. Delete `arc-find-similar` (`arc.el:423`), then `arc--async-do`, the `async`
   dependency and `test-arc-async-injection.el`, once
   `arc-async-recalculate-embeddings` runs another way.
2. Delete the `arc-split-semantically` cluster (`arc.el:505`) and
   `arc-tar-executable`.
3. Drop the `kinds` table and `arc-kinds` (`arc-db.el:88`).
4. Delete `arc-tool-search` and `arc-tool--legacy-arm` (`arc-tool.el:329`) after
   a grep of dotfiles confirms no caller.
5. Fix the smaller core items: `arc-embed-locator` on the async path
   (`arc-index.el:1105`), the per-path generation guard in `arc-watch.el:143`,
   `delay-mode-hooks` in `arc-source-org.el:174`, an async `nix build` in
   `arc-source-nixopt.el:32`, and `-F -e` in `arc-source.el:80`.
6. Move the retrieval SQL out of `arc.el` and split `arc-index.el` into its five
   responsibilities.

## What stays out of ARC

- **Harness internals.** Provider and credential configuration, sandboxing,
  subagent machinery and live sessions belong to pi and Claude Code. ARC indexes
  their records.
- **unidex.** It keeps its store, its write gateway and its eval set. The
  bridge is that both are registered in every harness.
- **Skills as instructions.** A retrieved skill is a citation. Each harness
  decides what it adopts.
- **A general agent runtime.** The crew, once merged, is the orchestration.
  `arc-agent` stays a tuner for ARC's own settings.

## Test debt found on 2026-11-30

Three suites in `test/test-arc-tool.el` (`att-stats-reports-*`) index a fixture
through the configured embedder, which defaults to Ollama on `:11434`. Rafik no
longer runs Ollama, so they fail there with `plz-curl-error` while CI may pass.
Several other suites also embed through a live endpoint. The fix is a stub
embedder in `arc-test-helpers.el` for every suite that is not explicitly an
integration test.

## Decisions still needed from Scott

1. Whether the crew repository is archived after the merge.
2. Whether to drive pi in agent-shell through `pi-bolt --acp` directly, or keep
   the current `pi-acp` adapter (installed on rafik, with
   `PI_ACP_PI_COMMAND=pi-bolt` in `personal.el`). Both work today; the first
   removes one process and one package.
