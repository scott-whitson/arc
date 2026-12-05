# ARC as the harness: the native loop

Date: 2026-12-05. Status: approved by Scott on 2026-12-05, after a builder check whose questions are answered below.

## Intent

Scott decided on 2026-12-05 that ARC itself contains the agent harness, as
autolith, pi and Claude Code each do. ARC runs the model loop: it sends the
conversation to a model, runs the tools the model asks for, and returns the
results until the turn ends. This reverses the earlier boundary "harness
internals stay out of ARC" (`docs/2026-11-29-next-steps.md`). It is the
"option 2, the native loop" that `2026-11-30-arc-sessions-design.md` deferred
until after step 6, the removals, which landed on 2026-12-05.

In Scott's words, ARC "takes everything pi used to have". pi-bolt and
`~/.pi/agent` retire once ARC covers what he uses from them.

## The one exception: Claude

Claude stays Claude Code, driven over ACP by `arc-acp.el` through
`claude-agent-acp`, exactly as today. Scott must use his Claude login for
Claude, and a Claude subscription login works only in Anthropic's own
clients. A loop ARC runs itself would need an API key billed per token.
Every other model, the local Gonk server and OpenRouter, runs through the
native loop.

## The work, in parts

The whole is several projects. This document designs part 1 in full. The
other parts are listed so part 1 leaves room for them, and each gets its own
design.

1. **The loop and the core tools** (this document). It replaces pi for daily
   use with Gonk and OpenRouter.
2. **MCP client**, the `unidex` skill and the unidex-memory recall. MCP servers
   to carry over: `unidex` only. The `arc` server is ARC itself and goes, and
   `reopenscad` was never used.
3. **Web access:** search, fetch and PDF text, replacing `pi-web-access`.
4. **Todo list and ask-user-question**, drawn in the chat buffer, replacing
   `rpiv-todo` and `rpiv-ask-user-question`.
5. **Subagents**, built on ARC sessions and the crew, replacing `pi-subagents`.
6. **Lens** through eglot and flymake, replacing `pi-lens`, and **intercom**
   through the crew queue, replacing `pi-intercom`. ARC's header line already
   covers pi's condensed footer.

pi-bolt is removed after part 2 or part 3, whichever Scott finds he needs
before he stops reaching for pi.

## Goals of part 1

- A Gonk or OpenRouter session in ARC works like a Claude session does: the
  sessions pane, the chat buffer, cancel, steering, the prompt queue,
  permissions, resume and the crew all behave the same.
- The model can read, write, edit and search files and run shell commands in
  the session's project.
- Any model on either provider can be picked from the `C-u` picker, and a
  new model on the Gonk server needs no ARC change.
- The loop works whatever the model's context window is.
- The code reads as a lesson in Elisp: processes, `plz`, buffers, timers.

## Non-goals of part 1

- MCP, web access, todo, ask-user-question, subagents, lens and intercom
  (parts 2 to 6).
- Claude through the native loop (see the exception above).
- Choosing or tuning Gonk's model. Scott has a new local model (Qwen at
  35B total, 3B active) in view. Serving it is a Gonk task, and ARC picks it up
  with no code change.
- Removing pi-bolt. That waits for part 2 or 3.

## Anti-goals

- The chat buffer, pane or crew learning which backend a session uses. They
  stay on the `arc-backend-*` generics and the session events.
- A dependency layer between ARC and the model API, such as `llm.el`'s chat
  and tool API. The sessions design rejected the same risk for acp.el.
- A loop that works only with large windows and fails on a small one.

## Constraints

- Emacs 30.1 is the floor, as for the rest of ARC.
- `plz` is already an ARC dependency and is the HTTP client. No new package.
- Gonk today serves Qwen3-30B-A3B through llama.cpp at
  `http://127.0.0.1:8080/v1`, with `--jinja` (so tool calls work) and
  `-c 8192`. The context limit may change at any time.
- OpenRouter needs an API key. pi keeps it in `~/.pi/agent/auth.json` today.
- The name `arc-loop` is taken by the self-improvement gate, so the backend
  needs another name. Proposed: `arc-native.el`.

## Approaches

**A. A native Elisp loop over `plz` (chosen by Scott).** It is a new backend
next to `arc-acp.el`, with a small client for the OpenAI chat-completions API
and tools written as Elisp functions. Scott can read every line, it teaches
Elisp, and the self-improvement gate guards it. Tools can use Emacs directly:
eglot for lens, buffers for edits, the crew for intercom. The cost is writing
each tool, because pi's npm packages cannot be reused.

**B. An ARC-owned helper process over ACP.** This is a small loop in
TypeScript or Python in the ARC repository, driven by `arc-acp.el`. It would
reuse the ACP code and get easy concurrency. It was rejected because it adds a
second language and runtime and teaches no Elisp, and pi's extensions still
could not be reused outside pi.

**C. The loop on `llm.el`'s chat and tool calling.** It would mean less code
at first. It was rejected because streaming, tool calls and thinking levels
would then follow a library's abstractions, which is the risk the anti-goals
name.

## Design of part 1

### Providers

`config.eld` gains a `:providers` list. Each entry has a name, a base URL, an
optional key source, and an optional context size:

```elisp
:providers (("gonk" :url "http://127.0.0.1:8080/v1")
            ("openrouter" :url "https://openrouter.ai/api/v1"
             :key (:file "~/.pi/agent/auth.json" :path ("openrouter" "key"))
             :models ("deepseek/deepseek-v4.1-flash" "openai/gpt-5.4-mini")))
```

The exact key-source shape is the builder's call. It must read a secret
without the secret ever appearing in `config.eld`, which is synced and
readable. A provider without `:models` lists what `GET /models` returns.
OpenRouter keeps an explicit list, because its `/models` returns hundreds.

**The provider is the backend, and the model is a session setting** (my
call). Today `arc-session-backends` maps a name to a command, and
`arc-session-make-backend`, `arc-session--installed-p` and
`arc-session-backend-resolver` all assume an ACP program on `PATH`. Part 1
teaches them that a name in `:providers` makes an `arc-native` backend, which
counts as installed when its provider is configured. The `sessions` table
gains a `model` column, so a resumed native session knows which model to
call. `arc-session-default-backend` stays `"pi"` until pi is removed.

The `C-u` picker then shows entries such as `gonk · qwen3-30b-a3b` and
`openrouter · deepseek/deepseek-v4.1-flash`, and the last-used rule of
`arc-session-new` applies unchanged. **Model lists are fetched in the
background** (my call): at Emacs start and at each native session start, each
provider's list goes into the agent cache that the picker already reads. The
picker never waits on the network, and a new Gonk model appears once the list
has refreshed.

### The backend

`arc-native.el` implements the `arc-backend-*` generics:

- **start:** builds the system prompt and becomes `idle`. No process starts.
- **prompt:** adds the user message and runs a turn.
- **cancel:** stops the HTTP request and any running tool, and ends the turn.
- **answer:** resolves a pending permission request and continues the turn.
- **stop:** cancels, then marks the session `done`.
- **resume:** reloads the session's message log (see "Sessions and the
  crew") and continues where it stopped.
- **set-mode, set-model, set-config-option:** apply at once; there is no
  agent to ask. The backend fills `arc-session-modes` and a config option of
  category `thought_level` in the shapes ACP uses, and its permission
  options carry the ACP kinds `allow_once`, `allow_always` and
  `reject_once`. The chat buffer reads modes, thinking and the `y`, `!` and
  `n` keys from those shapes, so `arc-chat.el` does not change (my call).
- **steer:** returns non-nil and appends the text as a user message before
  the next model request in the running turn. That keeps the sessions
  design's guarantee that steering arrives before the agent's next action.
  A running tool finishes first. An open permission prompt is answered with
  deny, and then the message is delivered (my call).

**After a cancel** (my call), the message list keeps the partial reply text,
and every tool call without a result gets the result "cancelled by the user".
The OpenAI API rejects a history in which a tool call has no result, so this
keeps a cancelled session resumable.

### A turn

1. Send the messages, the tool definitions and the reasoning setting to
   `POST /chat/completions` with `stream: true`.
2. Read the server-sent events through `plz`, add text as an agent message
   entry and reasoning as a thought entry, updating each as chunks arrive.
3. If the reply ends with tool calls, run each in order. Each call is a tool
   entry whose status goes from pending to running to completed or failed.
   A call that needs permission adds a permission entry and sets the
   session to `needs-you` until it is answered.
4. Append the tool results and go back to step 1.
5. When a reply ends with no tool calls, the turn ends and the session is
   `idle`. A provider error ends the turn with an error entry and `idle`;
   the session does not fail, so the next prompt can retry.

The entries use the same shapes `arc-acp.el` produces (documented at the top
of `arc-session.el`), so the chat buffer draws them unchanged. An edit's tool
entry carries a diff, so the chat buffer shows it as it does for Claude.

### Tools

| Tool | Does | Permission |
|---|---|---|
| `read` | Reads a file, optionally a line range, with line numbers | never asks |
| `write` | Creates or replaces a file | asks unless the mode allows edits |
| `edit` | Replaces one exact string in a file, failing if it is absent or not unique | asks unless the mode allows edits |
| `shell` | Runs a command in the project with a timeout and returns output and exit code | asks unless the mode allows everything |
| `grep` | Searches file contents in the project (ripgrep when present) | never asks |
| `find` | Lists files matching a glob in the project | never asks |

**Paths outside the project (Scott's decision).** Every tool asks before it
touches a path outside the session's project, in every mode, Auto included.
Inside the project, `read`, `grep` and `find` never ask, and `write`, `edit`
and `shell` follow the mode. This keeps cross-project work possible, and a
model reading a secret such as `~/.ssh` or the OpenRouter key file always
reaches Scott first. `shell` cannot be confined to a directory, so a command
run in Auto can still reach anywhere. Claude Code has the same limit.
`arc-acp-fs-resolve` allows absolute paths anywhere, so the native tools need
their own check.

Paths resolve against the session's project. `write` and `edit` go through a
buffer when the file is visited and to disk when it is not, so an open buffer
never goes stale and the existing conflict entry covers a buffer with unsaved
changes, as `arc-acp-fs.el` does for Claude. Long tool output is cut to a
size that fits the window (see below).

### Modes

There are three modes, with ids `ask`, `edit` and `auto`, switched with
`C-c C-m` and shown in the header:

- **Ask** (the default): asks before `write`, `edit` and `shell`.
- **Edit**: edits run without asking, and `shell` asks.
- **Auto**: nothing asks.

`config.eld`'s `:session-default-modes` sets the default per provider, as it
does for Claude now. `!` in the permission menu allows that tool for the rest
of the session.

### Thinking level

`C-c C-t` offers off, low, medium and high. OpenRouter receives it as
`reasoning.effort`. llama.cpp serving Qwen has only on and off, through
`chat_template_kwargs.enable_thinking`: off turns thinking off, and low,
medium and high all turn it on (my call). On a provider that ignores the
setting, nothing breaks.

### Instructions

The system prompt is ARC's own: who the agent is, the tools, and the rules
for editing. After it come, in order: Scott's global instructions, then the
project's `AGENTS.md` or `CLAUDE.md` if one exists. `~/.claude/CLAUDE.md` and
`~/.pi/agent/AGENTS.md` both resolve to
`~/dotfiles/home/scott/agent-rules.md`. Part 1 reads that file through a
setting in `config.eld`, so the pi copy can go with pi.

### Context

The loop learns the window from the provider entry's `:context`, else from
the server (llama.cpp reports it at `/props`), else from a default of 8,192.
Before each request it estimates the size of the messages. When they pass
about 80 % of the window, it asks the same model to summarize the older
history and replaces it with that summary (my calls follow):

- The instructions are never trimmed. If the system prompt, tool definitions
  and instructions alone do not fit, the turn stops with an error entry that
  says so. Today's global rules are about 3,500 tokens, so an 8,192 window
  leaves room for little else.
- The unit kept whole is the newest model reply with its tool results. One
  user turn can hold many replies, and older replies inside that turn may be
  summarized too.
- History larger than the window is summarized in pieces that each fit, and
  the piece summaries are then combined. Tool output over a fixed share of the window is cut, keeping its
start and end, with a note saying how much was cut. The thresholds are the
builder's call. A summary is added as a notice entry, so Scott sees that it
happened.

### Sessions and the crew

**The message log** (my call). ARC stores no entries today: an ACP agent
replays its own history through `session/load`, and ARC keeps only a
`sessions` row and a markdown transcript. A native session has no agent to
replay it, so each one gets a log of its raw API messages under
`arc-session-directory`, appended after every model reply and every tool
result. Resume reads the log, rebuilds the entries from it with the
`:replayed` flag ACP replay uses, and continues. Because the log is written
during the turn, a crash loses at most the reply in flight.

**The crew** (my calls). The crew can run a native member like any session.
Crew tools reach Claude members through `arc crew-mcp`, which learns the
member from the server entry's environment (`CREW_AGENT`, `CREW_PROJECT`). A
native member gets the same tools as Elisp functions that call
`arc-crew--mcp-call` in process, with the identity set in an explicit session
slot. That path keeps the crew's validation and fires
`arc-crew-rpc-heard-function`, so stuck detection works. The backend fills
`arc-session-usage` (`:used`, `:size`, and `:cost` where OpenRouter reports
it; Gonk reports none), so the crew's cost per item works. Part 2 does not
have to change this.

## Testing

- A fake OpenAI-compatible server, in the style of `test/fake-acp-agent.el`,
  plays scripted streamed replies with tool calls. The tests drive turns,
  permissions, cancel, steering, resume and compaction against it.
- Each tool has unit tests for paths outside the project, missing files, a
  non-unique `edit`, a shell timeout and output cutting.
- The chat parity goldens get native scenarios, so the native backend draws
  the same blocks as ACP.
- One live test, skipped when Gonk is not running, runs a short read and edit
  turn against the real server.

## Left to the builder

- File and function names inside `arc-native.el`, and whether the HTTP
  client is its own file.
- Whether to read server-sent events with `plz-event-source`, which is
  already installed as an `llm` dependency, or parse them directly.
- The message log's file format.
- The key-source shape, within the rule above.
- Compaction thresholds, the size estimate, and the output-cutting share.
- The wording of ARC's system prompt.
- How ripgrep's absence is handled in `grep`.
