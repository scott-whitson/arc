# ARC sessions: an agent UI of ARC's own

**Date:** 2026-11-30
**Status:** design, approach A chosen; awaiting approval of this document; not built
**Supersedes:** the rule in [`docs/2026-11-29-next-steps.md`](../../2026-11-29-next-steps.md)
that the session UI stays in agent-shell, and phase 5's plan to move
agent-shell-crew into ARC unchanged.

## Why

Scott runs his agentic work through many separate open-source pieces:
agent-shell, acp.el, agent-shell-crew, the emanix agent-shell glue, pi-acp,
pi, Pi-Bolt, Claude Code, gonk and unidex. Keeping them all in mind has become
a burden. ARC is where they consolidate.

Three things make ARC worth building rather than configuring:

1. **ARC changes and improves itself.** This is the part of autolith that
   mattered to Scott. ARC already has the gate for it (`arc-loop.el`), limited
   to retrieval. This design widens it to all of ARC.
2. **ARC is how Scott learns Elisp.** The code should teach. Each file should
   demonstrate one part of Emacs, using what Emacs ships with.
3. **One UI.** Several sessions visible at once in a side pane, with a clean
   session buffer, in the style of autolith's session list. It is built from
   Emacs buffers and windows, not from a pane structure copied from a terminal
   UI.

## Goals

- Run pi and Claude Code sessions from ARC, over ACP, with no dependency on
  agent-shell or acp.el.
- A sessions pane listing every session and its status, plus one buffer per
  session.
- A session model of ARC's own, so a native agent loop (option 2: ARC calling
  gonk, OpenRouter or Anthropic directly) can be added later as a second
  backend without changing the UI.
- Self-improvement: an agent session can propose a change to any part of ARC.
  The gate checks it, and an accepted change is applied and reloaded into the
  running Emacs.
- Move agent-shell-crew onto ARC's sessions, then retire agent-shell, acp.el,
  agent-shell-crew, `emanix-agent-shell.el` and pi-acp.

## Non-goals

- **ARC's own agent loop.** It is option 2, which is later. This design only
  leaves room for it.
- **A terminal UI, images, or full Markdown rendering.** Agent text is shown as
  text, with code blocks highlighted.
- **Feature parity with agent-shell.** Features are added when Scott misses
  them.
- **Sandboxing pi or Claude.** Their own permission prompts stay the guard.

## Anti-goals

These would be failures even if everything worked.

- ARC grows into another 36,000-line package. agent-shell is that size. The
  target for the whole session layer is 2,000 to 3,000 lines.
- A change to ARC takes effect without passing the gate.
- Process I/O blocks the Emacs main thread. All agent traffic is asynchronous.
- A test needs a live model or a live agent. The suites must run on a machine
  with no model server; the `att-stats-reports-*` failures of 2026-11-30 are
  the example to avoid.

## Constraints

- Emacs 30.1 or newer. GPL-3.0-or-later, which allows copying pieces of
  agent-shell and acp.el, both GPL.
- No dependency outside Emacs itself. The parts used are `jsonrpc.el`, `ewoc`,
  `tabulated-list-mode`, `project.el`, `sqlite`, `cl-generic` and
  `display-buffer-in-side-window`.
- Sessions live in Scott's interactive Emacs, because that is where he reads
  them. Retrieval stays in the `arc` serving daemon (`arc-serve.el`). A
  session reaches retrieval the same way any agent does, through `arc mcp`.
- The interactive Emacs must load ARC from the checkout for self-improvement
  to work (see self-improvement, item 7).
- The agents launch as follows. Pi uses `pi-bolt --acp`, which is built into
  Pi-Bolt; whether the node build of pi accepts `--mode acp` is for the builder
  to check. Claude uses `claude-agent-acp`, which is on `PATH` on rafik.
- `claude-agent-acp` does not use ACP's client filesystem methods. It writes
  files itself, which is why `emanix-agent-shell.el` re-syncs buffers after a
  tool call completes.

## Approaches considered

**A. Build the session layer fresh in ARC (chosen).** ARC has its own session
model, an ACP adapter on `jsonrpc.el`, and a UI of plain buffers. Estimated at
2,000 to 3,000 lines. The native-loop seam exists from the start, Scott can
read every line, and the gate guards code that ARC and Scott understand. The
cost is rebuilding what agent-shell has as it is needed; its Markdown renderer
alone is 6,461 lines.

**B. Fork agent-shell and acp.el into ARC and trim.** This gives parity on day
one, but it inherits about 36,000 lines of agent-shell and 1,820 of acp.el.
ACP runs through all of it, so the seam would have to be cut in later, and the
learning would come from deleting code. Rejected.

**A variant: a fresh UI over a folded-in acp.el.** This saves about a week,
but it ties the core to the API the plan already flagged as unstable.
Rejected. acp.el is a reference to read, and pieces may be copied from it.

## Design

### Files

Each file covers one concept. These names are proposals; the builder may
adjust them.

| File | Concept | Emacs parts it teaches |
|---|---|---|
| `arc-session.el` | The session model: what a session is, its status, its transcript, and the events others subscribe to | `cl-defstruct`, `cl-defgeneric`, hooks |
| `arc-acp.el` | The ACP backend: launch an agent, speak JSON-RPC to it, and translate its updates into session events | `jsonrpc.el`, processes |
| `arc-sessions.el` | The sessions pane | `tabulated-list-mode`, side windows |
| `arc-chat.el` | The session buffer: the transcript and the prompt | `ewoc`, text properties, keymaps |
| `arc-self.el` | Self-improvement: a session on ARC itself, the gate, apply and reload | `git`, `load`, `unload-feature` |
| `arc-crew*.el` | The crew, moved from agent-shell-crew onto `arc-session` | (existing code) |

### Session model (`arc-session.el`)

A session has:

- an ARC id;
- the backend's own session id;
- a backend;
- a project root;
- a title;
- a status;
- a transcript, which is a list of entries;
- at most one pending permission request.

The statuses are `working`, `needs-you`, `idle`, `done` and `failed`.

Transcript entries are typed: a user message, an agent message, an agent
thought, a tool call (with its status, title, file paths and diff), a plan, a
permission request with its answer, and a proposal to ARC (see
self-improvement).

The backend protocol is a set of generic functions, which is the seam for
option 2. The names are the builder's to choose:

- start a session;
- send a prompt;
- cancel the current turn;
- answer a permission request;
- stop a session;
- resume a stored session, if the backend can;
- steer a running turn, if the backend can.

`arc-acp.el` implements them for ACP. A later native backend implements the
same functions.

Two crew behaviours live in the model so every backend has them:

- **Queued prompts.** A prompt sent while a turn is running waits in the
  session's queue and is sent when the turn ends. The queue belongs to the
  session, not to the backend.
- **Steering.** An urgent message into a running turn. A backend that cannot
  steer falls back to cancelling the turn and sending the message as a new
  prompt. agent-shell-crew added steering after a rule change reached members
  too late on 2026-10-07, so the fallback must keep that guarantee: the message
  arrives before the agent's next action. (Builder's call; recorded here.)

Others learn about a session through one public hook. It is called with the
session and an event: entry added, entry updated, status changed. The UI and
the crew both subscribe to it. The crew must never read a session's private
fields. Today agent-shell-crew reads `agent-shell--state`, and that coupling
is exactly what this design removes.

### ACP backend (`arc-acp.el`)

- One `jsonrpc-process-connection` per agent process, with one ACP session per
  process at first.
- `initialize`: advertise the client filesystem capability (read and write
  text files) and no terminal capability. The agents run their own commands.
- `session/new` passes the project root as `cwd` and the MCP servers every
  session gets, as listed in the config file below. That is `arc mcp` at
  least, so every agent can search ARC.
- `session/prompt`, `session/cancel`.
- `session/update` notifications become transcript entries: message chunks,
  thought chunks, tool calls and their updates, plans. Available commands and
  mode changes are stored on the session and shown in the buffer header.
- `session/request_permission` sets the status to `needs-you`, adds a
  permission entry, and answers when Scott presses a key.
- `fs/read_text_file` reads the live buffer if one visits the file, otherwise
  the disk. This replaces the buffer-coherence glue in `emanix-agent-shell.el`
  for agents that use these methods.
- `fs/write_text_file`:
  - No visiting buffer: write to disk.
  - A visiting buffer with no unsaved edits: replace its contents and save it.
  - A visiting buffer with unsaved edits: never overwrite (Scott's decision).
    The write waits, the session goes to `needs-you`, and the transcript offers
    three keys: keep mine (the agent's write fails with an error the agent can
    read), take the agent's (Scott's edits are replaced), and show the diff.
- For an agent that writes files itself, which today means `claude-agent-acp`,
  ARC learns of the write only after it happened, when a tool call that names
  the path completes.
  - A visiting buffer with no unsaved edits is reverted.
  - A buffer with unsaved edits is not reverted. The session goes to
    `needs-you` with the same three choices: keep mine saves Scott's buffer
    over the agent's file, take the agent's reverts, and show the diff.

### UI

```
┌─ ARC sessions ─────────┬─ arc: fix stats tests (pi) ─────────────────────┐
│ arc                    │ you  Stub the embedder in the att-stats tests.  │
│  ● fix stats tests  pi │                                                 │
│  ◐ crew: lead   claude │ pi   I'll add a stub to arc-test-helpers.el.    │
│ unidex                 │  ▸ read  test/arc-test-helpers.el               │
│  ○ distill review   pi │  ▸ edit  test/test-arc-tool.el   (+14 −2)       │
│ minne                  │  ? run   bash test/run.sh   [y]es [n]o [a]lways │
│  ✓ etf report   claude │                                                 │
│                        │ ── proposal to ARC ──────────────────────────── │
│ ● working  ◐ needs you │  arc-search.el  static pass · test pass         │
│ ○ idle     ✓ done      │  [RET] view diff  [A] apply + reload            │
│                        │                                                 │
│ c new  RET open  k end │ > _                                             │
└────────────────────────┴─────────────────────────────────────────────────┘
```

**Sessions pane.**

- A side window shown with `display-buffer-in-side-window`, so it stays in
  place while Scott switches sessions.
- The list is a `tabulated-list-mode` buffer, grouped by project. Each row
  shows the title, the backend and a status mark.
- `needs-you` sorts first.
- Crew members are listed as ordinary sessions labelled with their role.
- Keys: `c` new session, `RET` open, `k` end the session, `g` refresh.

**Session buffer.**

- One buffer per session. The transcript is an `ewoc`, with one node per entry.
- Text from the user and the agent is plain, with code blocks highlighted.
- A tool call is one line, and TAB expands it to show its input, output or
  diff.
- A permission request is answered inline with `y`, `n` or `a`.
- The prompt is at the end of the buffer.
- A keymap holds send, cancel and expand.

**New session.** The backend comes from the project, through a per-project
default in the config file. `C-u` asks for one instead. This was Scott's call
when the question was left open.

### Persistence

- Sessions get a table in `arc.sqlite`. It holds the ARC id, the backend
  session id, the backend, the project, the title, the status and the
  timestamps. This is a schema migration in the existing style.
- Each transcript is also written as a Markdown file under one directory, by
  default `~/.local/share/arc/sessions/`. An ARC collection indexes it, so
  past sessions become searchable through ARC. That replaces today's empty
  `agent-shell` collection.
- When Emacs restarts, the pane lists past sessions. Opening one resumes it
  with ACP `session/load` or `session/resume` if the agent advertises that.
  Otherwise the transcript opens read-only.

### Self-improvement (`arc-self.el`)

This is the autolith idea in ARC's terms. A session working on ARC never
edits the live checkout.

1. A self-improvement session starts in a fresh git worktree of the ARC
   repository. Its project is ARC, and its `cwd` is the worktree.
2. When the agent ends a turn and the worktree has changes, ARC takes
   `git diff` of the worktree as a candidate.
3. The gate in `arc-loop.el` is widened from retrieval to any ARC file. Every
   proposal must pass the static gate (byte-compile) and the test gate (the
   suite), both sandboxed with `bwrap` as today. Then (Scott's decision):

   | Proposal touches | Accepted when |
   |---|---|
   | No retrieval file | Static and test gates pass |
   | A retrieval file: `arc.el`, `arc-search.el`, `arc-index.el`, `arc-db.el`, `arc-chunk.el`, `arc-source*.el`, `arc-scope.el`, `arc-rollup.el`, `arc-eval.el` | Static and test gates pass, and the score gate shows no regression |
   | Settings only | Today's rule: the score gate shows a strict gain |

   A retrieval code change runs the score gate as class B, about 155 s when
   the arm cache is cold. "No regression" means the candidate's objective is
   not worse than the baseline's under the same fold rule the loop uses for
   gains. Requiring a gain would reject every refactor.

4. Some proposals are never accepted automatically. They are marked
   `needs-you` and wait for Scott (Scott's decision):

   - Forbidden outright: `arc-loop.el`, the grader symbols, `test/run.sh` and
     the test helpers (`test/arc-test-helpers.el`, `test/arc-test-vec0.el`).
     A proposal touching them is refused.
   - `needs-you`: a proposal that changes or deletes an existing test. Adding
     new tests, or new test files, is allowed without review.

   The gate's single-target rule (one file per candidate) goes; a proposal is
   the whole worktree diff, and the guardrails check every file it touches.

5. The verdict appears in the session buffer as a proposal entry. Only an
   accepted proposal, or a `needs-you` proposal Scott has approved, gets the
   apply key `A`.

6. `A` does three things (Scott's decision):
   - patches the live checkout;
   - reloads each changed file into the running Emacs, and into the `arc`
     serving daemon for retrieval files (through `emacsclient -s arc`);
   - commits the change on the current branch. The commit message names the
     session and carries the gate verdict. Pressing `A` is Scott's explicit
     request for that one commit; nothing else in ARC commits.

   If a reload signals an error, ARC reverts the commit, reloads the previous
   files, and records the failure. Undoing an applied change later is
   `git revert` of its commit. Every proposal, applied or not, is a journal row.

7. This needs Scott's interactive Emacs to load ARC from the checkout
   (`~/projects/arc`), the way `personal.el` already loads agent-shell-crew.
   Today it loads a nix build pinned to `2a64959`
   (`~/dotfiles/home/scott/default.nix:566`), which is read-only, so a reload
   there would change nothing. Switching it is a dotfiles change and part of
   step 4 of the order of work. The `arc` daemon already loads the checkout.

8. A worktree does not confine pi or Claude. They can write anywhere their own
   permissions allow. The worktree keeps the live checkout from being the
   agent's working copy; it is not a security boundary.

### The crew

The crew's queue (Org files), its hand-off and parking model, its briefs and
its eleven `crew_*` tools stay as they are. What changes is the layer beneath
them:

- Starting a member, prompting it, steering it, interrupting it and watching
  its status go through `arc-session` and its hook.
- agent-shell-crew uses 15 distinct agent-shell entry points. Each maps to a
  session function or event.
- The Python MCP server is replaced by `arc crew-mcp` in `bin/arc`, as phase 5
  already planned. It is registered only for crew members, so `arc mcp` stays
  read-only.
- The crew's board becomes the sessions pane.

### Configuration

The per-project default backend, the agent launch commands, and the MCP
servers every session gets go in `~/.config/arc/config.eld`. That file is
already read as data by every process that loads ARC. New keys follow the
rules of `arc-config.el`: an unknown key is an error, and values set in init
win.

### Testing

- A fake ACP agent: a small script, in Python or batch Emacs, that speaks the
  protocol and replays a scripted conversation. That includes a permission
  request, a tool call with a diff, and a file write through `fs/`. Every
  session, UI and crew test runs against it.
- One integration test per real agent, which runs only when that agent is on
  `PATH` and an environment variable opts in. CI does not run it.
- Self-improvement tests use a throwaway git repository, never the live
  checkout.

## Order of work

My call: the order puts first what Scott can use every day, and then what he
values most.

1. One pi session in one buffer: prompt, stream, cancel, permissions. Scott
   can use pi from ARC from this point.
2. The sessions pane, several sessions at once, the Claude backend,
   persistence, and transcripts as a collection.
3. File coherence through the ACP `fs/` methods and reverts, with diffs shown
   inline.
4. Self-improvement through worktrees, the widened gate, apply, reload and
   commit, and the dotfiles change that loads ARC from the checkout.
5. The crew moved onto `arc-session`, `arc crew-mcp`, and agent-shell-crew
   retired.
6. agent-shell, acp.el, `emanix-agent-shell.el` and pi-acp removed from
   dotfiles.

Option 2, the native loop, comes after step 6 and is a separate design.

## Left to the builder

- File and function names, and the internal layout of each file.
- The exact rendering: faces, marks, and how code blocks are highlighted.
- The fake agent's language and how scenarios are scripted.
- Which ACP fields to store beyond those named here.
- How the transcript Markdown is laid out on disk.
