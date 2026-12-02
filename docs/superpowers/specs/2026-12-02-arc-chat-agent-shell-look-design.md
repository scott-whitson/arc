# ARC chat: agent-shell's look, in ARC's own code

**Date:** 2026-12-02
**Status:** design, approach C chosen; awaiting approval of this document; not built
**Amends:** the UI section of
[`2026-11-30-arc-sessions-design.md`](2026-11-30-arc-sessions-design.md). That
design gave ARC a chat buffer of its own (`arc-chat.el`, drawn with ewoc). This
one replaces how that buffer looks and behaves. The session model, the ACP
backend, the sessions pane, the crew and self-improvement stay.

## Why

Scott ran his first real ARC session on 2026-12-01 and found the chat buffer
unusable next to agent-shell, which he uses all day through `C-c p` (pi) and
`C-c C-'` (Claude). His words: the buffer "should look exactly like what I'm
typing in now". ARC should adopt his current UI before any more work on the
crew or self-improvement.

He also wants ARC independent of agent-shell. He weighed depending on
agent-shell for the chat buffer and rejected it. The parts of agent-shell that
make it look and feel the way it does move into ARC's code, so ARC owns them,
self-improvement can change them, and Scott can read them to learn Elisp.

## Goals

1. An ARC session's chat buffer looks and behaves like an agent-shell buffer
   with Scott's settings: the same blocks, labels, icons, faces, folding,
   markdown, prompt, history, keys, permission card and text header line.
2. ARC needs no agent-shell, acp.el or shell-maker package at load time or at
   run time.
3. Everything that already uses `arc-chat` keeps working: the sessions pane,
   the crew, self-improvement proposals and file conflicts.
4. Scott's agent-shell customizations have ARC equivalents, so his daily keys
   (`C-c C-'`, `C-c p`, `C-c r`, `s-S-<return>`, `C-c C-p`, `C-c g`) start and
   drive ARC sessions.

## Non-goals

- The graphical (SVG) header. Scott sets `agent-shell-header-style` to `text`.
- agent-shell features Scott does not use: the other agent providers, the
  devcontainer and worktree helpers, drag and drop, the dashboard package's own
  buffer, the viewport and the elicitation forms. Any of them can come later
  through self-improvement.
- Tracking upstream agent-shell. Once copied, the code is ARC's. Upstream fixes
  are pulled by hand, if ever.
- Removing agent-shell from Scott's setup. That stays step 6 of the sessions
  plan, after he has used the new buffer.

## Anti-goals

- A buffer that is "close". Any visible difference from agent-shell, in a case
  agent-shell handles, is a bug against this design.
- A second session system. agent-shell buffers do not become ARC sessions; ARC
  starts its own sessions on its own ACP client.
- Copying code that only works with agent-shell's state alist or acp.el. The
  copied files must be the self-contained display libraries; the wiring is
  written for ARC.

## Constraints

- agent-shell and shell-maker are GPL-3.0-or-later, the same licence as ARC.
  Copied files keep their copyright and licence headers, plus one line naming
  the upstream package, version and file they came from.
- Source versions: agent-shell `20261120.1305`, shell-maker `20261118.1212`,
  as installed under `/etc/profiles/per-user/scott/share/emacs/site-lisp/elpa/`.
- `agent-shell-permission-transient` (Jamie Cui, pinned rev `02db0bc` in
  `~/dotfiles/home/scott/default.nix`) states no licence and requires
  agent-shell. ARC must not copy it. ARC writes its own permission menu.
- ARC's existing rules hold: `lexical-binding`, no compile warnings, tests run
  by `test/run.sh`, no network at load time.
- Every `arc-chat` caller outside `arc-chat.el` keeps working. The public
  surface is `arc-chat-open`, `arc-chat-buffer`, `arc-chat-draft-p` and
  `arc-chat--proposal-applicable-p` (called by `arc-self.el:296`).
  Callers: `arc-sessions.el:96,239,242`, `arc-crew-list.el:159`,
  `arc-crew.el:705,805` and `arc-self.el:99,296`.

## Approaches considered

| | A. Copy everything | B. Rewrite selectively | C. Copy the look, write the wiring |
|---|---|---|---|
| What moves into ARC | The display libraries plus the event, permission and header code from `agent-shell.el` | Nothing is copied. `arc-chat` is rewritten feature by feature, with agent-shell as the reference | The display libraries, copied and renamed. ARC writes the code connecting them to `arc-session` events, the permission card and the header |
| Looks the same | Yes | Only as close as each rewrite | Yes, because the blocks, faces, markdown and prompt are the same code |
| Fit with ARC | Poor: the copied event code expects agent-shell's state and acp.el | Best | Good: the wiring uses ARC's existing session events |

**Chosen: C now, then B gradually.** Scott: "C for the immediate step, then
gradually phase into B once we're on ARC (as a part of ARC's self-improvement
loop)". C gets the exact look soonest. Afterwards, self-improvement proposals
rewrite the copied files piece by piece into smaller ARC-native code. The
parity tests below are the guard on every such rewrite.

## Design

### Files

Copied files, renamed from the `agent-shell-` and `shell-maker-` prefixes to
`arc-`:

| New file | From | Lines | What it does |
|---|---|---|---|
| `arc-ui.el` | `agent-shell-ui.el` and `agent-shell-work-buffer.el` | 1,880 + 47 | Foldable fragments and groups, block motion, toggling |
| `arc-markdown.el` | `agent-shell-markdown.el` | 6,461 | Markdown rendering, including fenced code, tables and images |
| `arc-faces.el` | `agent-shell-faces.el` | 219 | The 28 faces |
| `arc-styles.el` | `agent-shell-styles.el` | 235 | Status and kind labels and icons |
| `arc-shell.el` | `shell-maker.el` | 2,404 | The comint-based prompt, input ring, submit and busy state |

`markdown-overlays.el` is not copied: agent-shell renders only through
`agent-shell-markdown`.

Six smaller agent-shell files carry visible behaviour, so they are in scope.
They read `agent-shell--state`, so each is copied and its state access is
rewritten to read the `arc-session` instead (designer's call). Their headers
are kept as for the five files above.

| New file | From | Lines | What it does |
|---|---|---|---|
| `arc-chat-motion.el` | `agent-shell-block-motion.el` | 199 | `n`, `p`, `TAB`, `C-M-u` |
| `arc-chat-diff.el` | `agent-shell-diff.el` | 482 | The `v` side-by-side diff, from the card and the menu |
| `arc-chat-usage.el` | `agent-shell-usage.el` | 299 | Context used, size and cost |
| `arc-chat-heartbeat.el` | `agent-shell-heartbeat.el` | 114 | The header's busy indicator |
| `arc-chat-queue.el` | `agent-shell-prompt-queue.el` | 647 | The pending-prompts block and its commands |
| `arc-chat-completion.el` | `agent-shell-completion.el` | 294 | `@` file mentions and `/` command completion in the prompt |

A hook point in the copies that pointed at `agent-shell.el` becomes a
`defvar` or `defcustom` that `arc-chat.el` sets. Two are known: the
markdown file-open function (`agent-shell.el:602`) and the image-scale
commands (`+`, `-`, `0`).

Rewritten by ARC:

- `arc-chat.el`: the mode, the wiring from session entries to fragments, the
  permission card, the conflict and proposal blocks, the header line, the
  keymap and the public surface above. It replaces the ewoc buffer.
- `arc-chat-permission.el`: ARC's own Transient permission menu, replacing
  `agent-shell-permission-transient`.
- `arc-acp.el` and `arc-session.el`: the data additions under "Data the
  backend must keep".

### The mode and the prompt

`arc-chat-mode` is defined through `arc-shell`'s major-mode macro, as
agent-shell defines its mode through shell-maker (`agent-shell.el:2789`). Its
`execute-command` calls `arc-session-send`. The prompt string follows
agent-shell's: `Claude> ` for the `claude` backend, and pi's prompt for `pi`.
The input ring, history search and the hidden end-of-prompt marker come from
`arc-shell` unchanged.

**The session owns the turn** (designer's call). Many `user` entries never
pass through the prompt: crew sends and steers, queued prompts drained at turn
end, and `session/load` replay. So `arc-session` is the only source of turns:

- `execute-command` only calls `arc-session-send` and draws nothing.
- The wiring draws every `user` entry, whatever sent it, in the place and face
  comint's echo would have used.
- `arc-shell`'s busy flag follows the session's status. `working` sets it,
  and any other status clears it and redraws the prompt. `arc-shell`'s own
  request ids and finish callbacks are not used for ACP turns.

The alternative, routing programmatic sends through the prompt's submit, was
rejected because the prompt could not tell a crew send from a person's and
would need a guard against sending twice.

Busy submission matches agent-shell: `RET` while the session is working
queues the prompt. `M-RET`, or `RET` with a prefix, steers
(`arc-session-steer`).

**Queued prompts behave as in agent-shell** (designer's call). Prompts queued
while a turn runs show in a pending-prompts block, can be removed, and are
sent together as one turn when it ends (`agent-shell-prompt-queue-merge`
defaults to `t`). This changes `arc-session`'s queue from one prompt per turn
to all queued prompts joined, in order, with a blank line between them. The
crew is unaffected: it already combines its own pending messages
(`arc-crew--combine`) and yields to the session's queue.

### Keymap

`arc-chat-mode-map` copies `agent-shell-mode-map` (`agent-shell.el:2764`), on
top of `arc-shell`'s map and `comint-mode-map`:

| Key | Command |
|---|---|
| `TAB`, `n` / `<backtab>`, `p` | next / previous item |
| `C-M-u` | up to the enclosing item |
| `r` | quote the region into the prompt |
| `+`, `-`, `0` | image scale |
| `C-<tab>`, `C-c C-m` | cycle or set the session mode |
| `C-c C-v` | set the model |
| `C-c C-t` | set the thought level |
| `C-c C-s` | set a config option |
| `C-c C-o` | another ARC session buffer |
| `C-c C-c` | cancel the turn |
| `C-c C-p` | the permission menu (Scott's binding, `personal.el:1154`) |
| `yank` remap | yank, with agent-shell's image and file handling |
| `comint-send-input` remap | submit |
| `M-RET` | steer |

Single-letter keys work because the transcript is read-only, as in
agent-shell. `RET` and `mouse-1` on a block header toggle it.

### From entries to blocks

The wiring subscribes to `arc-session-events-functions` and turns each entry
into fragments with the same block ids, labels, faces and expand defaults as
`agent-shell--on-notification` (`agent-shell.el:3466-3990`). Streaming text
is batched as in `agent-shell--update-streamed-fragment` (`:5758`).

| Entry | Rendered as (agent-shell's rule) |
|---|---|
| `user` | The prompt text in `arc-input`, as comint leaves it after submit |
| `agent` | A label-less block, body rendered as markdown, a new block per agent message |
| `thought` | "⚹ Thinking" block in the activity group, body in `arc-thought-body`, collapsed by default |
| `tool` | Label left: status icon and short kind ("✓ Command"). Label right: the title, de-prefixed and with paths shortened; for execute tools, the description; for edits, a "+N -M" stat. Body: a `console` fence with the command, then the output, then each diff as a boxed header and `diff -U3`. Output lines over 32,768 characters keep 200 characters at each end. Collapsed by default, in the activity group |
| `plan` | "Plan" block, an aligned table of status and step, expanded |
| `permission` | The card: a framed "⚠ Tool Permission ⚠", the title, then `[ View (v) ] [ Allow (y) ] [ Reject (C-c C-c) ] [ Always Allow (!) ]`. `v` only when the tool call has diffs. Rejecting also cancels the turn. The card is deleted once answered |
| `notice` | agent-shell's "Error" block for errors; plain notices use the same block with `arc-section-annotation` |
| `conflict` | A block in the permission card's style with ARC's keys `k`, `t`, `d` |
| `proposal` | A block headed "Proposal to ARC", with files, the verdict and key hints, keeping ARC's keys `RET`, `a`, `A` |

**Activity groups.** Tool calls, thoughts and permission requests in one run
share a collapsible group headed "<glyph> Activity done/total", whose glyph is
the worst status (failed, then in progress, then pending, then completed). The
current group is expanded, and it folds when the agent moves on to a message
or the turn ends. This is agent-shell's `latest` default
(`agent-shell--activity-group-header-label`, `:3116`).

**Replay.** Resuming keeps today's mechanism: the agent replays the session
through `session/load` (`arc-acp.el:259-299`), and the replayed updates pass
through the same wiring as live ones. Replayed `user_message_chunk` updates
become `user` entries, drawn as agent-shell draws them during a load
(`agent-shell.el:3695`). ARC does not store structured entries for replay.

### Header line

The text style, as Scott has it (`personal.el:768`): buffer name, then model,
thought level, mode with "(+N more options)", project, session id, context
used ("68k/1m (7%)"), cost, and the busy indicator, separated by " ➤ ". Model,
thought level and mode are clickable and open the same menus as their keys.

### Permission menu (`arc-chat-permission.el`)

ARC's own replacement for `agent-shell-permission-transient`, with the same
behaviour Scott uses:

- Requests from all sessions queue globally.
- When a requesting session's window is selected, a Transient menu opens with
  `y` (allow once), `!` (allow always), `n` (reject), `v` (view diff) and `q`
  (defer). It never steals focus from another window.
- An overlay in the session buffer reminds him of a deferred request.
- Answers go through `arc-session-answer`.
- `C-c C-p` reopens it.

The menu replaces the inline card's prompt in the same way the upstream
package does: when the menu is enabled, the card is drawn without its buttons.

### Data the backend must keep

The scout found data that `arc-acp.el` drops but agent-shell renders. The port
needs all of it:

1. **Message boundaries.** Keep `messageId` on `agent` entries and start a new
   entry when it changes.
2. **Non-text content.** Keep image, resource and resource_link blocks on
   `agent` entries, so `arc-markdown` can render them. Images are written to a
   cache directory under `arc-session-directory`.
3. **The tool call behind a permission request.** Copy the request's
   `toolCall` (kind, rawInput, content, locations, diffs) onto the
   `permission` entry.
4. **Session updates.** Handle `session_info_update` (the title) and
   `config_option_update` (model, thought level and other options), and keep
   the `modes` and `configOptions` lists from `session/new` and `session/load`,
   so the header and the set-mode, set-model and set-thought-level commands
   have names to show.
5. **Usage.** Parse the stored `usage_update` payload into context used, size
   and cost, with agent-shell-usage's rules.
6. **Titles.** An empty title in `tool_call_update` does not overwrite the
   existing one.

New backend generics cover what the commands need: setting a mode, a model,
a thought level and a config option, through ACP `session/set_mode` and
`session/set_config_option`.

### Scott's customizations

| Today (agent-shell) | ARC equivalent |
|---|---|
| `C-c C-'` and `C-c p` (`emanix/agent-shell-claude`, `-pi`; `C-u` asks for a directory) | `arc-session-new` with the `claude` or `pi` backend, same `C-u` behaviour, no title prompt |
| `C-c r` (`agent-shell-send-region`) | `arc-chat-send-region` |
| `s-S-<return>` in `ewm-mode-map` | a new Claude session |
| `C-c C-p` and `agent-shell-permission-transient-mode` | `arc-chat-permission` |
| Save modified project buffers before a prompt (`emanix/agent-shell-save-before-prompt`) | `arc-chat-before-send-hook`, with the emanix function on it |
| Mode-line "Session: <title>" and "Cost: $x" | Read from `arc-session-title` and the parsed usage |
| meow starts `agent-shell-mode` in insert state (`config.el:420`) | Add `arc-chat-mode` to `meow-mode-state-list` |
| No line numbers (`personal.el:668`) | The same hook on `arc-chat-mode-hook` |
| Default session mode `auto` for Claude (`personal.el:702`) | `arc-session-default-modes`, an alist of backend to mode id, applied at start |
| "New Home Shell" location (`personal.el:825-842`) | Covered by `C-u` and the default directory |
| `scott-agents.el`: turn-complete, input-submitted, clean-up, blocked count, `C-c g` | ARC session events. `status-changed` to `idle` is turn-complete, to `working` is input-submitted, `ended` is clean-up, `needs-you` is blocked |
| Image re-render only on GUI frames (`scott-agents.el:217`) | The same advice, on `arc-markdown`'s function |
| Tool-call file sync (`emanix/agent-shell--install`) | Already done by `arc-acp-fs.el` |

These changes land in emanix and dotfiles, not in ARC, except the hook and
variables ARC must provide. The agent-shell keys move to ARC only after Scott
has used the new buffer and agrees. Until then, ARC's commands are reached
through `M-x` and the sessions pane.

### Testing

- **Parity tests, the acceptance bar.** These use scripted ACP transcripts
  that cover every row of the entry table: message, thought, each tool kind,
  an edit with a diff, a plan, a permission, an error, usage and a mode
  change.
  - A small replay agent, `test/fake-acp-agent`, speaks ACP on standard
    input and output and plays one transcript file. Both agent-shell and ARC
    run it as their agent command, so neither needs a real model.
  - The builder writes the transcripts by hand from the ACP schema. They may
    capture short real sessions to check the shapes, at their own small API
    cost; no step waits on Scott.
  - The agent-shell side runs with Scott's display settings set explicitly in
    the test, because `test/run.sh` loads no init file:
    `agent-shell-header-style` `text`, the expand defaults
    (`agent-shell-thought-process-expand-by-default` nil,
    `agent-shell-tool-use-expand-by-default` nil,
    `agent-shell-activity-group-expand-by-default` `latest`), and the default
    status-label function.
  - While agent-shell is still installed, the test runs the same transcript
    through agent-shell and through ARC, then compares buffer text and face
    runs. Session ids, timestamps and buffer names are normalized first. The
    two must match, except for the documented differences: ARC's conflict and
    proposal blocks.
  - The ARC side's output is saved as golden files in `test/`, so the test
    still runs after agent-shell is removed.
- The copied files bring their upstream tests where they have them, renamed.
- The existing tests of `arc-chat` callers (sessions pane, crew, self) keep
  passing.
- A manual first-test doc, like the earlier ones: Scott runs a Claude session
  and a pi session and compares them with agent-shell side by side.

### Phase B: shrinking the copies

After Scott has switched, self-improvement may rewrite the copied files into
smaller ARC-native code. Each such proposal must keep the golden parity tests
passing. The copied files are not in `arc-loop-forbidden-targets`, so the
existing gate already allows this. No B work is in this design's plan.

## Order of work

1. Record the transcripts and write the agent-shell side of the parity test,
   while agent-shell is installed.
2. Copy and rename the five display files, with their tests. ARC loads
   without agent-shell.
3. Close the data gaps in `arc-acp.el` and `arc-session.el`.
4. Rewrite `arc-chat.el` on the copies, entry by entry, until the parity
   tests pass. Keep the public surface.
5. Header line, keymap, mode and model commands.
6. `arc-chat-permission.el`.
7. The emanix and dotfiles changes, behind ARC's own commands; the key
   switch waits for Scott.
8. The first-test doc.

## Left to the builder

- How the copied files split or merge, as long as each keeps its upstream
  header.
- The exact form of the golden files.
- Which upstream tests are worth copying.
- Whether `arc-chat-permission.el` is a separate file or part of
  `arc-chat.el`.
- Internal names in the wiring.
