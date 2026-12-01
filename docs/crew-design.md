# arc-crew — design

> **Note, 2026-12-01.** The sections below that mention agent-shell, the
> Python MCP server or the `agent-shell-crew-` prefix describe the layer before
> the crew moved into ARC. Members are now ARC sessions, the prefix is
> `arc-crew-`, and `arc crew-mcp` serves the tools. See
> `docs/superpowers/plans/2026-12-01-arc-crew.md`.

**Status:** 0.2.0. The queue, hand-offs, decisions and profiles (0.1.0), then
the health dot, stuck-member detection and recovery, the board with stages,
re-parking, stop and restart, and archiving -- each run against a live crew of
eight sessions before release.
**Date:** 2026-09-30

A small crew of [agent-shell](https://github.com/xenodium/agent-shell) sessions
that share a work queue: one agent builds, another checks it, a lead can split
work up, and anything that needs a human decision is parked for you — with the
evidence attached — and answered from Emacs.

## Why this exists

Running several coding agents at once works until they need to coordinate. The
failure is always the same: work is handed from one session to another in chat,
the hand-off is lost when the conversation moves on, two sessions pick up the
same task, and a question for the human sits unseen in a buffer nobody is
looking at.

Existing tools cover half of this each:

- **Terminal orchestrators** (for example OpenRig) have the right coordination
  model — a durable queue where every piece of work has exactly one owner, is
  handed off transactionally, and can be parked on a human with evidence — but
  they run agents in tmux panes. From Emacs that means agents you cannot see,
  permission prompts you cannot answer, and state you learn about late.
- **meta-agent-shell** keeps agents in agent-shell buffers, which is the right
  place, but coordinates them with free-form messages and notes: no owners, no
  hand-off, no "waiting on the human" state.

arc-crew is the queue model, native to agent-shell. It adds only the
queue and the few commands around it; visibility and permissions stay with
agent-shell and the packages that already do them well.

## What it is not

- Not an agent runner. Sessions are ordinary agent-shell sessions.
- Not a permission system. Permission prompts go through agent-shell (and any
  permission package you use) unchanged.
- Not a dashboard. The queue file is an Org file; Org is the view.
- No reminders, priorities, workflows, or cross-project items. A lead works
  within one project.

## Design rule: nothing personal in the package

Everything site-specific is a setting with a sensible default. The package
depends only on Emacs, agent-shell, and `python3` (for the MCP program). No user
paths, hosts, repositories, theme or tab-bar assumptions. The author's own
configuration is a consumer like any other.

## Concepts

- **Crew member** — an agent-shell session named `ROLE@PROJECT`
  (`owner@my-app`). The name is the identity.
- **Role** — a brief (what this kind of member does) plus which agent-shell
  agent runs it. Defaults: `lead`, `owner`, `check`.
- **Item** — one piece of work with exactly one owner at a time.
- **The human** — the member named `human`. Items parked on `human` are
  decisions waiting for you.

## The queue file

One Org file per project in `arc-crew-directory` (default:
`(locate-user-emacs-file "arc-crew/")`), named after the project and a
short hash of its full path: `my-app-1a2b3c.org`, so two projects in folders
with the same name never share a queue. It lives outside the project, so
nothing is written into the repository.

**Only Emacs writes it**, and a write that fails part-way is discarded, never
saved. Counting parked items reads the files on disk, skipping lock files and
sync-conflict copies, so a hand edit in one queue never breaks the others.
Agents act through the MCP tool, which calls into
Emacs, and Emacs is single-threaded — two agents cannot interleave a write.
Assumption: a project's crew runs on one machine at a time. (Syncing the
directory between machines is fine; running the same project's crew on two at
once is not supported.)

```org
#+TODO: PENDING ACTIVE PARKED | DONE HANDED CANCELED
* ACTIVE Validate the mapping against the live schema   :crew:
:PROPERTIES:
:CREW_ID:   c-0930-0912-3f2a
:OWNER:     owner@my-app
:FROM:      human
:PARENT:    c-0929-1843-9b1c
:EVIDENCE:  notes/mapping-options.md
:REF:       ISSUE-13
:END:
The brief: what to do, the limits, what counts as done.
** Log
- [2026-09-30 Wed 09:12] created by human for owner@my-app
- [2026-09-30 Wed 09:13] claimed by owner@my-app
```

Rules:

- **The state is the TODO keyword**, so `org-agenda` shows it: `PARKED` items
  are the ones waiting on a human.
- **One owner per item.** A hand-off closes the item as `HANDED` and creates a
  new item for the recipient, linked by `:PARENT:`. History stays linear.
- **Parking** sets `:QUESTION:` (a summary with numbered options inline, e.g.
  `Options: (1) … ; (2) …`) and `:EVIDENCE:`. The human's answer is logged and
  stored in `:DECISION:`, and the item returns to `ACTIVE`.
- **The log is append-only.** Every transition adds a timestamped line with who
  did it. Nothing is rewritten.
- `:REF:` is free text — a ticket or roadmap id — for cross-referencing.

## The MCP tool

`bin/arc-crew-mcp`: Python, standard library only, speaking MCP over
stdio. Each crew session starts its own instance, attached through
agent-shell's per-session `:mcp-servers`, with its environment computed when
the session starts:

- `CREW_AGENT` — this member's identity (`owner@my-app`)
- `CREW_PROJECT` — the project root
- the Emacs server socket to reach

Tools:

| Tool | Effect |
|---|---|
| `crew_mine`, `crew_list` | Items I own / all items in this project |
| `crew_show(id)` | One item: brief, properties, log |
| `crew_create(title, brief, owner, evidence?, ref?, parent?, request_id?, allow_duplicate_ref?)` | New item for any member, or `human` |
| `crew_claim(id)` | `PENDING → ACTIVE` |
| `crew_note(id, text)` | Append a log line |
| `crew_handoff(id, to, summary, brief, request_id?)` | Close mine as `HANDED`; open a new item for `to` |
| `crew_checkpoint(id, text)` | Replace the item's one-line `:CHECKPOINT:`; logged |
| `crew_park(id, question, evidence)` | `→ PARKED` on `human` |
| `crew_done(id, reason, canceled?)` | `→ DONE` (owner), or `CANCELED` (owner, creator or human), cascading to open children |

**Request ids.** `crew_create` and `crew_handoff` carry a `request_id`; the
MCP program supplies a UUID when the agent gives none. The same id from the
same actor returns the first call's item, with no second nudge. On an
`emacsclient` timeout the program retries those two verbs, and the reads,
once with the same id: a call that landed but answered late (seen
2026-10-07) is found, not repeated. Other verbs are not retried.
`CREW_RPC_TIMEOUT` (seconds, default 30) sets the wait.

**One open item per ref.** `crew_create` with a `ref` that an open item
(PENDING, ACTIVE or PARKED) already carries is refused, naming that item and
its owner: a request id catches a retried call, not a second item for the
same work, and package 29 was claimed twice on 2026-09-28. A child of that
item (`parent`, a lead splitting it) and `allow_duplicate_ref` are allowed;
a hand-off closes its source before it opens the new item.

**The hand-off line.** The crew's protocol (`briefs/protocol.md`, sent after
every member's brief; `arc-crew-protocol`) makes agent-to-agent text
one line of fields: `ITEM <id> | <STATE> | branch … | sha … | tests … |
next: …`. `crew_handoff` to another member refuses a summary that is not in
that shape (`arc-crew-handoff-format`; nil turns it off) and the
refusal shows the shape, so the agent sends it again in it. A rule the tool
holds costs no prompt and survives a model that drifts; seven briefs once
carried their own copies of the protocol, and the copies drifted apart. A
summary for the human is prose and is never checked.

**A loop goes to the human.** `crew_handoff` refuses to give a member a
branch it has already held more than `arc-crew-max-returns` (4)
times since the human last decided on that branch, and tells the sender to
park the item instead (from CopilotKit's OpenBot, which caps bot hand-off
chains with `BOT_HANDOFF_MAX_DEPTH`). In pearl's queue and archive 8 of 459
branches went back to their owner 5 or more times, `crew/215` 11 times.
Replayed against the live queue on 2026-11-02, a limit of 4 tripped on one
branch. A decision on any item on the branch starts the count again; log
times are to the minute, so items from the decision's own minute are not
counted and the count errs low. Hand-offs to the human, work without a
branch and the archive are not counted.

**Cancelling owned work.** The creator of an item (its `:FROM:`) and the
human may cancel it, not only its owner, so a lead can withdraw work it
slated. A cancel walks `:PARENT:` links and cancels every open item below,
deepest first, each logged "canceled with parent"; every owner who lost
work is told. Closed items are never touched.

**Into Emacs.** Each call becomes one `emacsclient` invocation of a single fixed
function, `arc-crew-rpc`, whose one argument is the request as
**base64-encoded JSON**. No Lisp is constructed from text, and nothing needs
escaping. Emacs decodes the request, checks the verb against a fixed table,
and dispatches.

**Enforced in Emacs:**

- The actor is always `CREW_AGENT` from the MCP process environment, never a
  field in the request.
- Only an item's owner may claim, hand off, park or close it.
- `to` must be a member of this project's crew, or `human`.
- Every call is logged in the item.

**Limit, stated plainly:** this prevents mistakes, not a hostile agent. An
agent with shell access can call `emacsclient` itself — as it already can with
agent-shell today.

**Errors** — Emacs unreachable, unknown item, not the owner, bad arguments —
return as MCP tool errors with a plain message, so the agent can see why and
correct itself.

## Sessions

`arc-crew-roles` maps each role to a brief (file or string) and an
agent-shell config maker (default: Claude Code). Any ACP agent that accepts MCP
servers works.

**`arc-crew-start`** — pick a directory (a project root, or a worktree
you made) and roles. For each role it calls `agent-shell-start` with a config
from the role's maker, setting `:buffer-name` to `ROLE@PROJECT` and adding the
crew MCP server to `:mcp-servers`; then sends the role's brief as the first
prompt. Every member is a **new** session (`agent-shell-session-strategy` is
bound to `new`), never a resumed one. Nudges that arrive while a session is
starting wait until its brief has been sent. The package does not manage git:
bring your own worktree.

**Restart and fork.** agent-shell's restart and fork reuse a member's config.
A restarted session — nobody else holds the identity — is adopted again. A fork
made while the member is still running is left untracked, so there is never a
second owner.

Project rules (build, test, conventions) come from the repository's own
`AGENTS.md`/`CLAUDE.md`, not from crew. The shipped briefs are generic.

## Nudges

When an item is created for, or handed to, a member, Emacs sends that session
the item: *"New crew item c-… for you: TITLE."*, then its brief and its
checkpoint, so the member starts without a `crew_show` call (about one per
item before, measured 2026-10-16). A brief longer than
`arc-crew-nudge-max-chars` (4000) is cut there with "Call crew_show
with id c-… for the rest." A decision nudge carries the question it answers.

- **Busy session:** held by the crew until the turn ends, then everything
  held goes as ONE prompt ("3 crew messages arrived while you worked: …").
  Nothing is typed into a running turn. Not agent-shell's busy queue, which
  makes each nudge a turn of its own: a gate that claims every ready item at
  once spent the rest of a bundle's nudges on turns that found nothing, each
  re-reading its context. A member due a fresh session is refreshed first
  and the held nudges move across, so new work starts in a fresh context.
  The watch tick delivers nudges an idle member still holds, in case a turn
  end never reached the buffer.
- **Idle session with an empty input:** `agent-shell-insert` with `:submit t
  :no-focus t`.
- **Idle session whose input is not empty** (a human is mid-draft): queue it
  instead. `agent-shell-insert` appends at the end of the input and would submit
  the draft with it.
- **No such session:** the item waits `PENDING`; `arc-crew-start` tells
  each member what it already owns when it starts.

## Profiles: one crew across several worktrees

*Added 2026-09-30, for running parallel lanes on one project.*

A crew is one project root and one queue, but its members need not share a
working directory. The motivating case: three lanes, each an owner and a
checker in its own git worktree, plus a lead and a gate, all coordinating
through one queue. Three separate crews would mean three queues that cannot
see each other.

**A profile** is a named list of member specs:

```elisp
(setq arc-crew-profiles
      '(("my-app"
         :root "~/src/my-app/"
         :members ((:role "lead"  :directory "~/src/my-app-lead/")
                   (:role "owner" :name "owner-1" :directory "~/src/my-app-lane-1/")
                   (:role "check" :name "check-1" :directory "~/src/my-app-lane-1/")
                   (:role "gate"  :directory "~/src/my-app-gate/" :brief "~/briefs/gate.md")))))
```

- `:root` is the crew's project root: it names the queue file and the
  `@PROJECT` part of every member name. Members' sessions run in their own
  `:directory`, but act on this one queue (`CREW_PROJECT` is the root).
- `:name` defaults to `:role`, so a lane member is `owner-1@my-app`.
- `:brief` overrides the role's brief for this member only, so a profile can
  carry project-specific instructions without the package knowing the project.
  A role not in `arc-crew-roles` is allowed when the member has its own
  `:brief` (the example's `gate`).
- **Membership** of a profiled crew is `human` plus the members of every
  profile with that root (a one-lane dry-run profile is usually a subset of
  the full one); hand-offs and new items may target any of them.

**`arc-crew-start-profile`** starts every member of a profile that is
not already running. `arc-crew-start` is unchanged: a crew without a
profile behaves exactly as before, every member in the root.

The package still does not manage git. Creating the worktrees, and anything
that should be true of them (database ports, local permission rules), is the
user's own setup.

## The board: where each piece of work stands

The crew list shows who is doing what *now*. Once the queue is empty it shows
nothing, which is exactly when a human asks "so what got done?". The board
answers that: one row per piece of work, how far it has got, and one sentence
on whether it worked.

**A piece of work is a ref.** Items already carry an optional `REF`, kept
across hand-offs; every item sharing a ref is one row. An item with no ref is
its own row. The package gives refs no meaning: a ticket number, a package
number, a branch name, anything.

**Each item may record its state in one sentence.** `crew_create`,
`crew_handoff`, `crew_park` and `crew_done` take an optional `status`: one
sentence saying what state the work is in and whether it succeeded ("Built and
gated, merged to main; not deployed, live check not reached."). It is stored as
the item's `STATUS` property. The package never writes one itself -- it runs no
model -- so a row with no status shows the reason or summary of its latest
event instead. The human can rewrite any row's sentence from the board.

**Each item may record its branch.** The same tools take an optional `branch`,
stored as `BRANCH` and carried across hand-offs. With a branch, the board asks
git whether it has reached the crew's trunk (`:trunk` in a profile, otherwise
`arc-crew-trunk`, default `main`).

**Stages, later.** A crew will be able to declare further stages -- some
recorded by a member or the human with evidence (`crew_stage`), some answered
by a project-supplied check that runs in the background, never in a status bar
render -- each owned by a role or the human. The health dot then reads grey
only when nothing waits at a stage the human owns. Stages show; they never
act: a board with a deploy button is where a project's risk would creep into a
shared package.

## A fresh context per item

Every model call re-reads its whole session, so a member that has done
twenty items carries all twenty into the twenty-first. On 2026-10-07 the
pearl crew re-read 1.47 billion tokens, at 258k to 814k per call; what the
agents wrote was 0.3% of it.

`:fresh-per-item t`, on a profile or one member (the member's wins), gives a
member a new session after each item it closes or hands off. When the RPC
closes an item it marks the member due; at the member's next `turn-complete`
the crew kills the session and starts it again from the same spec, so the
new one gets its brief plus, from the intro, the items it still owns with
their checkpoints. Nudges the old buffer held move across. It waits while
the member is busy, at a permission prompt, holding a draft or holding
messages queued in agent-shell, and tries again at the next turn end.

Checkpoints make that safe: a member writes `crew_checkpoint` at each task
boundary, so a restart (or a usage-limit cut-off) resumes from the last
phase instead of re-reading a transcript. Off by default; a lead that keeps
context across items should leave it off.

## Urgent messages: steering

A nudge normally waits for the member's turn to end. On 2026-10-07 a rule
change reached two members only after they had built what it forbade. A
cancel notice ("Crew item X was canceled ... Stop work on it.") and a
`crew_create` with `urgent: true` are **steered** into the running turn
instead (`agent-shell-prompt-steer`), when the agent supports steering, the
session is busy and ready, and it is not waiting on a permission answer.
Anything else, or a steer that errors, falls back to the ordinary queue.
Kept to messages where stopping is the point: an agent that declines a
steer has its turn interrupted.

## What each item cost

agent-shell keeps each session's running cost (`:usage :cost-amount`).
When a member closes or hands off an item, the crew records on that item
what the session spent since the member's previous close: `:COST:` (added
to, so a reopened chain sums) and a log line "usage: 1.23, context 46k".
The board's Cost column sums a piece of work's items. With a fresh context
per item the figure is the item's own; without it, it is the spend between
two closes.

Beside it go `:BRIEF_VERSION:` (eight hex digits of the sha1 of the brief
and protocol text the member started with) and `:MODEL:` (the session's
model id), so a brief edit or a cheaper model can be judged by what the
items it touched cost and how often they came back, instead of by date.
Reporting is left to the project's own scripts.

## Trying a change: the pass rule comes first

A setting, a brief rule or a new behaviour is tried on a crew before it is
kept. Write the trial's pass rule before it starts, in the plan that
introduces it: the measure (an item's `:COST:`, the context logged at close,
items handed back by a checker, red gates), the bar, what it is compared
against (the same crew before the change, or a member left without it over
the same days), and what happens on a fail (turn it off). Then record the
result in that plan, pass or fail. A failed trial stays written down, so it
is not tried again by someone who never saw it.

A rule written after an incident is a change like any other. Without a
measure it is never re-checked, and briefs only grow.

## Health, stuck members and recovery

One dot answers "is the crew all right?" without opening anything: red
stalled, amber waiting on the human, green working, grey idle, worst state
across running crews first. It costs a stat per crew per redraw: the queue is
reread only when its file changes, and stage checks never run in the redraw.

**Stuck is its own state** because the failure is invisible from inside
agent-shell. Measured 2026-09-30: a gate's turn ended at 22:10, the end never
reached its buffer, and the buffer read "busy" until 07:49 -- with two of the
human's decisions queued behind it and the dot green. A member busy and
silent past `arc-crew-stall-minutes`, or idle with a queue an
interrupt paused, is stuck. The watcher warns once per episode, in the echo
area as well as `*Warnings*`. Recovery (opt-in) is the two steps that fixed
it by hand -- interrupt, then resume the queue -- and only when messages are
waiting, never at a permission prompt, since an interrupt rejects the prompt.
Messages the crew holds count as waiting. An interrupted member is also
told its last action may not have finished, so it checks git status and its
checkpoint rather than taking a cut-off commit or test run as done.
It reads two of agent-shell's internal state keys; `make api-check` fails if
they are renamed.

**Two more kinds of stuck need the human, not recovery** (from a review of
HKUDS/AutoSwarm, 2026-10-30, whose rule is "native submission does not
prove that a model has answered"):

- *Its crew tools never answered.* A member whose MCP server failed to load
  looks exactly like one with nothing to do. The MCP program says `hello`
  once the agent has listed its tools, and any crew request counts too; a
  member that ends a turn without either is stuck. Sessions adopted before
  this existed count as heard.
- *It left work it was told about untouched.* New work and decisions are
  expected: the item counts the member's turns from the first prompt
  submitted after the nudge (a nudge held behind a busy turn has not been
  seen yet), and any crew request naming the item clears it. Past
  `arc-crew-ack-turns`, while the member is idle and has no other
  item `ACTIVE` -- an owner working A over several turns may leave B -- it
  is stuck. Cancel notices are not expected; closed items are forgotten.

**Each answered permission is logged** on the member's `ACTIVE` item touched
last, as `permission for <member>: <tool> -> <option>` (from CopilotKit's
OpenDuet, where every action passes a gateway that writes an audit record).
The item's log then shows what its owner was allowed to do, which is the
evidence for pre-allowing a tool per role. On by default, unlike most
settings, because it is a log line and changes nothing a member does.

## Human commands

| Command | Does |
|---|---|
| `arc-crew-new` | Create an item for a member: title, brief, optional evidence |
| `arc-crew-decide` | Answer a `PARKED` item: evidence opened alongside, the item's numbered options offered as completions, free text allowed |
| `arc-crew-open` | Open the project's queue file |

## Integration points

The package draws nothing by default. It exposes:

- `arc-crew-parked` — the items waiting on a human, across projects
- `arc-crew-changed-hook` — run after every queue change

and ships one optional display, `arc-crew-mode-line-mode` (off by
default), showing `crew:N` in the mode line when N items wait. Users with their
own status display use the function and hook instead. `PARKED` items appear in
`org-agenda` once `arc-crew-directory` is in `org-agenda-files`.

## Settings

| Setting | Default |
|---|---|
| `arc-crew-directory` | `(locate-user-emacs-file "arc-crew/")` |
| `arc-crew-roles` | `lead`, `owner`, `check` with shipped briefs, Claude Code |
| `arc-crew-mcp-program` | the package's `bin/arc-crew-mcp` |
| `arc-crew-python` | `"python3"` |
| `arc-crew-protocol` | the package's `briefs/protocol.md`, sent after every brief |
| `arc-crew-handoff-format` | the protocol's line of fields; nil turns the check off |
| `arc-crew-max-returns` | `4`; times a branch may return to one member before the human decides; nil never checks |
| `arc-crew-ack-turns` | `2`; turns a member may leave told-about work untouched; nil never checks |
| `arc-crew-log-permissions` | `t`; log each answered permission on the member's working item |

## Packaging

GPLv3, like agent-shell. Standard package header with `Package-Requires`;
byte-compile-clean and `checkdoc`-clean, as MELPA review expects. `make check`
runs byte-compilation, checkdoc and every test. README with install, a
five-minute walkthrough, and the settings.

## Tests

| Layer | How |
|---|---|
| Queue | ERT on temporary files: create, claim, hand off, park, decide, done. The log only grows; only the owner may act; a hand-off creates a linked item; parking requires a question; unknown ids error clearly |
| RPC | Only known verbs; actor from the environment never the request; malformed base64 or JSON returns a clean error, not a backtrace |
| MCP program | `unittest` with piped JSON and `emacsclient` stubbed: handshake, tool list, each tool's call-through, unreachable Emacs → tool error |
| Sessions and nudges | ERT with agent-shell stubbed: buffer naming, MCP attachment with the right identity, brief sent; busy session queued; non-empty input queued, not submitted |
| agent-shell API | A test that the agent-shell functions crew relies on still exist |
| Acceptance | One real task end to end: create → claim → hand off → park → decide → done |

## Alternatives considered

- **Keep a terminal orchestrator, mirror it into Emacs.** Rejected: the agents
  stay outside Emacs, and state arrives second-hand and late.
- **Patch a terminal orchestrator to run agents as agent-shell buffers** (a
  relay in each tmux pane). Rejected: tmux remains underneath, plus a daemon,
  for a coordination model small enough to write natively.
- **Plain CLI commands instead of MCP.** Rejected: agents follow instructions
  rather than calling typed tools, and a mistyped command fails silently.
- **An MCP server inside Emacs over HTTP.** Rejected: a network listener on
  Emacs's main thread — and on some setups Emacs is the window manager.
- **Queue files inside each repository.** Rejected: tooling that writes into the
  project is the thing users most object to in orchestrators.
- **One global queue file.** Rejected: every agent on every machine writing one
  file is where sync conflicts come from.
- **A durable harness (pi-durable, 2026-10-07).** Its commit-before-show
  transcript, per-task checkpoints and storage-backed resume are a different
  layer: agent-shell owns the conversation here. Taken from it instead: reset
  to a handoff note (fresh context per item), checkpoints, `requestId`
  de-duplication and bottom-up cancel of owned work.
