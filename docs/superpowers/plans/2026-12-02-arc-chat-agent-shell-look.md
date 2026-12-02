# ARC chat with agent-shell's look: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** An ARC session's chat buffer looks and behaves exactly like Scott's agent-shell buffer, built from agent-shell's display code copied into ARC, with no agent-shell, acp.el or shell-maker dependency.

**Architecture:** Agent-shell's display libraries and shell-maker are copied into ARC and renamed: `agent-shell-` becomes `arc-`, and `shell-maker-` becomes `arc-shell-`. `arc-chat.el` is rewritten on top of them. It subscribes to `arc-session-events-functions` and turns entries into fragments by agent-shell's rules. The session owns every turn: the prompt only calls `arc-session-send`, and the prompt's busy flag follows session status. Parity tests replay the same scripted ACP transcript through agent-shell and through ARC, and compare buffer text and faces. The ARC output is kept as golden files.

**Tech Stack:** Emacs Lisp, Emacs 30.1 floor; comint, `transient`, `jsonrpc.el`; ERT; `test/fake-acp-agent.el`.

**Spec:** `docs/superpowers/specs/2026-12-02-arc-chat-agent-shell-look-design.md`, approved by Scott on 2026-12-02. Read it in full. It amends the UI section of `docs/superpowers/specs/2026-11-30-arc-sessions-design.md`.

**Upstream sources:** `AS=/etc/profiles/per-user/scott/share/emacs/site-lisp/elpa/agent-shell-20261120.1305` and `SM=/etc/profiles/per-user/scott/share/emacs/site-lisp/elpa/shell-maker-20261118.1212`. Line numbers below refer to `$AS/agent-shell.el` unless a file is named.

## Rulings

Each can be reopened.

- **Ruling: work happens in a worktree whose directory is named `arc`.** Create it with `git worktree add -b feat/chat-look ~/.cache/arc-wt/chat/arc main`. `package-get-version` reads the version from the file named after the directory.
- **Ruling: the rename is mechanical.** `agent-shell-` becomes `arc-` and `shell-maker-` becomes `arc-shell-`, everywhere in the copied files, private `--` names included. Examples: `agent-shell-ui-update-fragment` becomes `arc-ui-update-fragment`, the face `agent-shell-section-heading` becomes `arc-section-heading`, and `agent-shell-with-work-buffer` becomes `arc-with-work-buffer`. A copied name that collides with an existing `arc-` symbol takes `arc-chat-` instead. Task 2 checks for collisions.
- **Ruling: each copied file starts with its upstream header unchanged.** Then comes one line, `;; Copied into ARC from <package> <version>, <file>, and renamed.`, followed by the file's own `;;; Commentary:`. Upstream copyright lines stay.
- **Ruling: a copied file may change only for four reasons:**
  - the rename;
  - a byte-compile warning under `test/run.sh`;
  - a reference to `agent-shell.el` or acp.el, which becomes a `defvar` hook that `arc-chat.el` sets;
  - `agent-shell--state` access, in the six behaviour files of Task 7.

  Every other change waits for phase B.
- **Ruling: `agent-shell-work-buffer.el` (47 lines) is folded into `arc-ui.el`.** `arc-markdown.el` requires `arc-ui` for the macro.
- **Ruling: the existing `test/fake-acp-agent.el` is the spec's replay agent.** Its scenario format already scripts updates and requests. Task 1 extends it only if a transcript needs a step it lacks.
- **Ruling: goldens are `.eld` files under `test/golden/chat/`, one per scenario.** Each holds `(:text STRING :faces ((START END FACE) ...))`, built after normalization. Normalization replaces session ids with `SID`, ISO timestamps with `TS`, durations with `DUR`, and the buffer name with `BUF`. A face run lists the face or face list at each change of `face` or `font-lock-face`.
- **Ruling: the agent-shell side of a parity test skips itself when agent-shell is not loadable.** It uses `(skip-unless (locate-library "agent-shell"))`. The ARC side always runs against the goldens.
- **Ruling: the key switch is a patch, not an edit.** Task 9 writes `.private-history/chat-switch/` with patches for emanix and dotfiles plus an APPLY.md, as the crew switch did. Nothing outside this repository changes in this plan.

## Global Constraints

- Emacs 30.1 or newer. GPL-3.0-or-later. No dependency outside Emacs and what ARC already uses, plus `transient`, which ships with Emacs.
- No `arc*.el` file requires or calls `agent-shell`, `acp` or `shell-maker`. Task 2 adds a test that pins this.
- Every `arc*.el` byte-compiles with warnings fatal under `bash test/run.sh`.
- Public surface kept with the same arguments and meaning: `arc-chat-open SESSION`, `arc-chat-buffer SESSION`, `arc-chat-draft-p SESSION`, `arc-chat--proposal-applicable-p ENTRY`, and the commands `arc-chat-send`, `arc-chat-cancel`, `arc-chat-steer`, `arc-chat-toggle`, `arc-chat-allow`, `arc-chat-always`, `arc-chat-deny`, `arc-chat-conflict-keep`, `arc-chat-conflict-take`, `arc-chat-conflict-diff`, `arc-chat-proposal-diff`, `arc-chat-proposal-approve` and `arc-chat-proposal-apply`.
- Callers that must keep passing their tests: `arc-sessions.el`, `arc-crew.el`, `arc-crew-list.el` and `arc-self.el`.
- Any visible difference from agent-shell, in a case agent-shell handles, is a bug. The only allowed differences are the conflict and proposal blocks.
- Agent-shell display settings that the parity tests fix:
  - `agent-shell-header-style` `text`;
  - `agent-shell-thought-process-expand-by-default` nil;
  - `agent-shell-tool-use-expand-by-default` nil;
  - `agent-shell-activity-group-expand-by-default` `latest`;
  - the default `agent-shell-status-kind-label-function`.
- No test needs a live model or agent.
- Commits in this repository carry no `Co-Authored-By` trailer.

## Review Focus

1. **Typing in the prompt while a reply streams.** Expected: the draft stays where it is, point stays in it, and nothing is sent. `arc-chat-draft-p` is true. The test is in Task 5.
2. **A long streamed reply of 2,000 chunks.** Expected: the final text matches the joined chunks, and the render time stays under 2 seconds in batch. Streaming is batched, not re-rendered for each chunk. The test is in Task 5.
3. **An unclosed code fence mid-stream.** Expected: no error, and the block renders correctly once the closing fence arrives. The test is in Task 5.
4. **Opening the chat buffer of a session that already has 300 entries,** as the crew and the pane do. Expected: every entry is drawn once, in order, with the same goldens as a live run. The test is in Task 5.
5. **A permission request in a session whose window is not selected.** Expected: the menu does not open and focus does not move. Selecting that window opens it. The test is in Task 8.

---

### Task 1: Transcripts and agent-shell goldens

**Files:** Create `test/fixtures/chat/*.eld` (scenarios), `test/arc-chat-parity.el` (helpers), `test/test-arc-chat-parity.el`, and `test/golden/chat/*.eld`. Modify `test/fake-acp-agent.el` only if needed.

**Interfaces:**
- Produces:
  - `arc-chat-parity-normalize BUFFER` returns `(:text :faces)` as the golden ruling describes;
  - `arc-chat-parity-agent-shell SCENARIO` runs agent-shell against `fake-acp-agent` with SCENARIO and the fixed settings, sends the scenario's prompt, waits for the turn to end, and returns the normalized buffer;
  - `arc-chat-parity-read-golden NAME`.
- Scenarios, one file each:
  - `message` (two agent messages with different `messageId`s, markdown with a fence, a table and a link);
  - `thought`;
  - `tools` (one `tool_call` and a completing `tool_call_update` for each of the kinds `read`, `edit`, `execute`, `search`, `fetch` and `other`, with one `failed`);
  - `edit-diff` (a diff content item);
  - `plan`;
  - `permission` (a request with a diff, answered `allow_once` by the test);
  - `error` (the prompt answered with a JSON-RPC error);
  - `usage` (a `usage_update` and a `current_mode_update`);
  - `image` (an image content block in a message).

- [ ] **Step 1:** Write the scenarios from the ACP schema. Builders may run a short real session through `arc-acp` with logging on, to check shapes.
- [ ] **Step 2:** Write `arc-chat-parity-agent-shell`. Start agent-shell with a config whose command is `emacs -Q -batch -l test/fake-acp-agent.el SCENARIO LOG`. If agent-shell cannot run in batch, record why in the test file's commentary, and capture once from an interactive Emacs with `emacsclient --eval`, with the capture script kept in `test/`.
- [ ] **Step 3:** Generate `test/golden/chat/<scenario>.eld` from agent-shell for every scenario. Read each by eye against a live agent-shell buffer, and note any surprise in the ledger.
- [ ] **Step 4:** Test `atcp-agent-shell-matches-golden` (one ERT test per scenario, which skips without agent-shell) re-runs agent-shell and compares. `bash test/run.sh` passes.
- [ ] **Step 5:** Commit `test(chat): scripted transcripts and agent-shell goldens`.

### Task 2: Copy the display libraries

**Files:** Create `arc-ui.el` (from `$AS/agent-shell-ui.el` and `agent-shell-work-buffer.el`), `arc-markdown.el` (`$AS/agent-shell-markdown.el`), `arc-faces.el` (`$AS/agent-shell-faces.el`), `arc-styles.el` (`$AS/agent-shell-styles.el`) and `arc-shell.el` (`$SM/shell-maker.el`). Test files: `test/test-arc-ui.el` and `test/test-arc-no-agent-shell.el`.

**Interfaces:**
- Produces: the renamed APIs.
  - `arc-ui-make-fragment-model` (keys `:namespace-id :block-id :label-left :label-right :body :group-id :group-label :group-expanded`).
  - `arc-ui-update-fragment MODEL &key append create-new on-post-process navigation expanded no-undo`, and `arc-ui-delete-fragment`, `arc-ui-toggle-fragment`, `arc-ui-forward-block` and `arc-ui-backward-block`.
  - `arc-markdown-replace-markup`, with the hooks `arc-markdown-open-file-function`, `arc-markdown-image-scale-increase-command`, `arc-markdown-image-scale-decrease-command` and `arc-markdown-image-scale-reset-command`. These replace the three key lookups at `agent-shell-markdown.el:5335`.
  - `arc--status-config` and `arc--icon-and-kind-status-kind-label` (styles), and the 28 `arc-` faces.
  - `arc-shell-define-major-mode CONFIG MAP` and `make-arc-shell-config`, with `:execute-command`, `:prompt` and `:prompt-regexp`; also `arc-shell-busy` and `arc-shell-submit`.

- [ ] **Step 1: Failing tests.**
  - `atui-no-agent-shell-require`: no `arc*.el` contains `(require 'agent-shell`, `(require 'acp` or `(require 'shell-maker`, and loading every `arc*.el` in a fresh batch Emacs leaves `(featurep 'agent-shell)`, `(featurep 'acp)` and `(featurep 'shell-maker)` all nil.
  - `atui-fragment-roundtrip`: create a fragment with a label and body, collapse it, then expand it. The body becomes invisible, then visible.
  - `atui-markdown-matches-upstream`: for the `message` scenario's markdown, `arc-markdown-replace-markup` produces the same normalized text and faces as `agent-shell-markdown-replace-markup`. It skips without agent-shell.
  - `atui-no-symbol-collision`: every symbol defined by the five files was unbound before they loaded.
- [ ] **Step 2:** `bash test/run.sh` fails.
- [ ] **Step 3:** Copy, rename and add the headers. Fix only compile warnings and the outside references the ruling allows.
- [ ] **Step 4:** `bash test/run.sh` passes with no warnings.
- [ ] **Step 5:** Commit `feat(chat): copy agent-shell's display libraries and shell-maker`.

### Task 3: Data the backend must keep

**Files:** Modify `arc-acp.el`, `arc-session.el`, `test/fake-acp-agent.el` (if needed), `test/test-arc-acp.el` and `test/test-arc-session.el`.

**Interfaces:**
- Produces:
  - `agent` entries carry `:messageId`. Non-text content blocks are kept in `:content`, a list of the ACP content blocks in arrival order, while `:text` stays the joined text.
  - `permission` entries carry `:toolCall` (the request's full `toolCall` plist).
  - The new public slots `arc-session-modes` (the `modes` plist from `session/new` or `session/load`) and `arc-session-config-options` (a list of `configOptions` plists, updated by `config_option_update`).
  - `session_info_update` sets `arc-session-title` and runs `info-changed`.
  - `arc-session-usage-summary SESSION` returns `(:used N :size N :cost FLOAT-OR-NIL)`, by `$AS/agent-shell-usage.el`'s rules.
  - New generics `arc-backend-set-mode`, `arc-backend-set-model`, `arc-backend-set-config-option` (BACKEND SESSION VALUE, or BACKEND SESSION ID VALUE for the last), wrapped by `arc-session-set-mode`, `-set-model` and `-set-config-option`. On ACP they send `session/set_mode` or `session/set_config_option`. The thought level is the config option whose category is `thought_level`.
  - `arc-session-default-modes`, a defcustom alist of backend name to mode id. It is applied after start and set by `:session-default-modes` in `config.eld`.
  - The session queue merges: when a turn ends, all queued prompts are sent as one, joined with `"\n\n"`. `arc-session-queue` stays a list of strings.

- [ ] **Step 1: Failing tests.**
  - `aacp-message-id-splits`: two chunks with different `messageId`s make two `agent` entries.
  - `aacp-image-content-kept`.
  - `aacp-permission-keeps-tool-call`: the entry's `:toolCall :kind` is "edit" and its diff content is present.
  - `aacp-session-info-title`.
  - `aacp-config-option-update`.
  - `aacp-modes-kept`.
  - `aacp-empty-title-kept`: an update with `:title ""` leaves the old title.
  - `aacp-set-mode-sends`.
  - `aacp-set-thought-level-sends`.
  - `aacp-default-mode-applied`: `arc-session-default-modes` `(("claude" . "auto"))` sends `set_mode` "auto" after `session/new`.
  - `asess-usage-summary`: a payload with `used` 68000, `size` 1000000 and a cost amount of 0.42 gives `(:used 68000 :size 1000000 :cost 0.42)`.
  - `asess-queue-merges`: three prompts queued during a turn reach the backend as one prompt, "a\n\nb\n\nc".
  - `asess-crew-still-combines`: the existing crew tests pass unchanged.
- [ ] **Step 2:** `bash test/run.sh` fails.
- [ ] **Step 3:** Implement in `arc-acp--chunk`, `arc-acp--hold-permission`, the `pcase` at `arc-acp.el:549`, the `session/new` and `session/load` handlers, and `arc-session-turn-ended`. Add `:session-default-modes` to `arc-config--keys`.
- [ ] **Step 4:** `bash test/run.sh` passes with no warnings.
- [ ] **Step 5:** Commit `feat(session): keep the data agent-shell renders`.

### Task 4: The mode and the prompt

**Files:** Rewrite `arc-chat.el`; its first half lands here. Test: `test/test-arc-chat.el`, replaced.

**Interfaces:**
- Consumes: Task 2's `arc-shell-define-major-mode`, and Task 3's slots.
- Produces:
  - `arc-chat-mode`, defined through `arc-shell-define-major-mode`;
  - `arc-chat-open SESSION`, which creates or reuses the buffer, named as before, and replays every existing entry through `arc-chat--render ENTRY`;
  - `arc-chat-buffer SESSION`;
  - `arc-chat-draft-p SESSION`, true when the prompt has non-whitespace text;
  - `arc-chat-send`, the prompt's execute-command, which calls `arc-session-send` and draws nothing;
  - `arc-chat-steer` (`M-RET`) and `arc-chat-cancel` (`C-c C-c`);
  - `arc-chat-before-send-hook`, run in the chat buffer before a prompt is sent;
  - `arc-chat-send-region START END`, which quotes the region into the session's prompt, like `agent-shell-send-region`;
  - the busy rule: `working` makes `arc-shell-busy` true, and any other status clears it and redraws the prompt.
- The prompt string is `Claude> ` for backend `claude` and `Pi> ` for `pi`; check pi's string against agent-shell-pi's config and use that. For other backends it is `"<Name>> "`.

- [ ] **Step 1: Failing tests** (on `arc-test-backend`):
  - `achat-submit-calls-session-send`;
  - `achat-user-entry-drawn-once`: a typed prompt, a crew `arc-session-send` and a queued prompt each appear exactly once;
  - `achat-busy-follows-status`;
  - `achat-draft-survives-stream` (Review Focus 1);
  - `achat-before-send-hook-runs`;
  - `achat-send-region`;
  - `achat-public-surface`: every symbol in the Global Constraints list is `fboundp`.
- [ ] **Step 2:** `bash test/run.sh` fails.
- [ ] **Step 3:** Implement. Draw `user` entries as comint's echo would appear, in `arc-input` after the prompt string.
- [ ] **Step 4:** `bash test/run.sh` passes. Callers' tests (sessions, crew, crew-list, self) pass.
- [ ] **Step 5:** Commit `feat(chat): arc-chat on arc-shell; the session owns the turn`.

### Task 5: From entries to blocks

**Files:** Modify `arc-chat.el`. Test: `test/test-arc-chat.el`, and the ARC side of `test/test-arc-chat-parity.el`.

**Interfaces:**
- Consumes: Task 2's fragment and markdown API, and Task 3's entry fields.
- Produces: `arc-chat--render ENTRY` for every entry type, following the spec's table and `agent-shell--on-notification` (`agent-shell.el:3466-3990`), `--update-fragment` (`:5785`), `--update-streamed-fragment` (`:5758`), `agent-shell-make-tool-call-label` (`:5097`), `--format-plan` (`:5157`), `--format-diffs-as-text` and `--truncate-tool-output-lines` (32,768-character line cap, 200 characters kept at each end), the permission card (`:10470-10650`), and activity groups (`:3116`). Block ids follow agent-shell's: `<messageId>-agent_message_chunk`, the toolCallId, `permission-<toolCallId>`, `plan` and `<tcid>-plan`. The conflict block uses keys `k`, `t` and `d`, and the proposal block is headed "Proposal to ARC" with keys `RET`, `a` and `A`. Both keep their current commands.

- [ ] **Step 1: Failing tests.**
  - `atcp-arc-matches-golden`: one test per Task 1 scenario. ARC runs the scenario through `arc-acp` and `fake-acp-agent`, and the normalized buffer equals the golden.
  - `achat-long-stream-batched` (Review Focus 2).
  - `achat-unclosed-fence` (Review Focus 3).
  - `achat-reopen-300-entries` (Review Focus 4).
  - `achat-permission-reject-cancels`.
  - `achat-conflict-keys`.
  - `achat-proposal-keys`: the existing self-improvement proposal tests, moved to the new buffer.
  - `achat-load-replay-matches-live`: the `message` scenario replayed through `session/load` (its `:load-updates`) gives the same normalized buffer as the live run, `user` entries included.
  - `achat-image-cached`: the `image` scenario writes its image under `(expand-file-name "images/" arc-session-directory)`, which is the image cache directory `arc-markdown` is given.
- [ ] **Step 2:** `bash test/run.sh` fails.
- [ ] **Step 3:** Implement one entry type at a time, checking against the goldens.
- [ ] **Step 4:** `bash test/run.sh` passes with no warnings.
- [ ] **Step 5:** Commit `feat(chat): render entries as agent-shell does`.

### Task 6: Header line, keymap and session settings

**Files:** Modify `arc-chat.el`. Create `arc-chat-usage.el` (from `$AS/agent-shell-usage.el`) and `arc-chat-heartbeat.el` (from `$AS/agent-shell-heartbeat.el`), with state access rewritten to read the session. Test: `test/test-arc-chat.el`.

**Interfaces:**
- Consumes: Task 3's `arc-session-usage-summary`, `-modes`, `-config-options` and the setters.
- Produces:
  - the text header line, as `agent-shell.el:6457-6990` builds it in text style: buffer name, model, thought level, mode with "(+N more options)", project, session id, context ("68k/1m (7%)"), cost and the busy frame, joined by " ➤ ". Model, thought level and mode are clickable;
  - `arc-chat-mode-map` with every binding in the spec's keymap table;
  - the commands `arc-chat-set-mode`, `arc-chat-cycle-mode`, `arc-chat-set-model`, `arc-chat-set-thought-level`, `arc-chat-set-config-option` and `arc-chat-other-buffer`.

- [ ] **Step 1: Failing tests.** `achat-header-text` (against the `usage` golden's header) and `achat-keymap-complete` (each key in the table maps to the named command), plus `achat-set-mode-command` and `achat-set-model-command` on the fake agent.
- [ ] **Step 2:** `bash test/run.sh` fails.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** `bash test/run.sh` passes with no warnings.
- [ ] **Step 5:** Commit `feat(chat): header line, keymap, mode and model commands`.

### Task 7: Motion, diff view, queue and completion

**Files:** Create `arc-chat-motion.el` (from `$AS/agent-shell-block-motion.el`), `arc-chat-diff.el` (`agent-shell-diff.el`), `arc-chat-queue.el` (`agent-shell-prompt-queue.el`) and `arc-chat-completion.el` (`agent-shell-completion.el`). Each has its state access rewritten to read the session. Modify `arc-chat.el`. Test: `test/test-arc-chat.el`.

**Interfaces:**
- Produces:
  - `n`, `p`, `TAB` and `C-M-u` motion;
  - `arc-chat-diff-view` for the permission card's `v` and the menu's `v`, with accept and reject callbacks that answer the permission;
  - the pending-prompts block, showing `arc-session-queue`, with `arc-chat-queue-remove`;
  - `@` file-mention and `/` command completion, at the prompt, from the session's project and the stored `:commands`.

- [ ] **Step 1: Failing tests.** `achat-motion-next-item`, `achat-diff-view-accept-answers`, `achat-pending-block-shows-queue`, `achat-queue-remove`, `achat-at-completion-lists-project-files` and `achat-slash-completion-lists-commands`. Where the parity scenarios show a pending block, extend a golden.
- [ ] **Step 2:** `bash test/run.sh` fails.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** `bash test/run.sh` passes with no warnings.
- [ ] **Step 5:** Commit `feat(chat): block motion, diff view, prompt queue and completion`.

### Task 8: ARC's permission menu

**Files:** Create `arc-chat-permission.el`. Test: `test/test-arc-chat-permission.el`.

**Interfaces:**
- Consumes: `arc-session-answer`, Task 3's `:toolCall` on permission entries, and Task 7's `arc-chat-diff-view`.
- Produces:
  - `arc-chat-permission-mode`, a global minor mode. When on, cards draw without buttons and requests join a global queue;
  - `arc-chat-permission-menu`, a Transient with `y` (allow once), `!` (allow always), `n` (reject, which also cancels the turn), `v` (view the diff) and `q` (defer);
  - an overlay reminder in the session buffer of a deferred request;
  - the menu opens only when the requesting session's buffer is in the selected window, checked from `window-selection-change-functions`. It never moves focus.

  The behaviour follows the upstream package's README and the spec. That package's code is not read or copied, because its licence is unstated.

- [ ] **Step 1: Failing tests.** `achat-perm-menu-not-unselected` (Review Focus 5), `achat-perm-opens-on-select`, `achat-perm-queue-order`, `achat-perm-defer-overlay` and `achat-perm-reject-cancels`.
- [ ] **Step 2:** `bash test/run.sh` fails.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** `bash test/run.sh` passes with no warnings.
- [ ] **Step 5:** Commit `feat(chat): ARC's own permission menu`.

### Task 9: The switch, prepared but not applied

**Files:** Create `.private-history/chat-switch/APPLY.md`, `emanix.patch` and `dotfiles.patch`. These are git-ignored and outside the commit. Modify `arc-sessions.el`.

**Interfaces:**
- Produces:
  - `arc-session-new` takes an optional backend argument and skips the title prompt when called non-interactively with one;
  - `arc-session-new-claude` and `arc-session-new-pi`, the commands the keys bind. With `C-u`, they ask for a directory.
- The patches cover every row of the spec's customization table:
  - the keys `C-c C-'`, `C-c p`, `C-c r` and `s-S-<return>`;
  - `C-c C-p` and `arc-chat-permission-mode`;
  - the save-before-prompt function on `arc-chat-before-send-hook`;
  - the mode-line title and cost;
  - meow's `insert` state for `arc-chat-mode`;
  - no line numbers;
  - `:session-default-modes (("claude" . "auto"))` for both hosts' `config.eld`;
  - `scott-agents.el` on ARC events (`status-changed` to `idle` is turn-complete, to `working` is input-submitted, `ended` is clean-up, `needs-you` is blocked);
  - the GUI-only image re-render advice on `arc-markdown-rerender-images`.

- [ ] **Step 1: Failing tests.** `asess-new-claude-no-title-prompt` and `asess-new-c-u-asks-directory`.
- [ ] **Step 2:** Implement. Write the patches against the current checkouts, and check them with `git -C ~/projects/emanix apply --check` and `git -C ~/dotfiles apply --check`. Run the dotfiles `scott-agents` suite with the patch applied in a temporary copy.
- [ ] **Step 3:** `bash test/run.sh` passes.
- [ ] **Step 4:** Commit `feat(sessions): one-key Claude and pi sessions`, which covers the `arc-sessions.el` change only.

### Task 10: First-test document

**Files:** Create `docs/2026-12-02-chat-look-first-test.md`.

- [ ] **Step 1:** Write numbered steps, in the style of `docs/2026-12-01-crew-first-test.md`.
  - Open an agent-shell Claude buffer and an ARC Claude session (`M-x arc-session-new-claude`) side by side.
  - Give both the same prompt, one that reads a file, edits one with a permission, and runs a command.
  - Compare the blocks, the folding, the header, the keys, the permission menu, queueing a prompt while busy, steering with `M-RET`, and `@` completion.
  - Repeat with pi.
  - Each step has an expected result and a verdict line.
- [ ] **Step 2:** Commit `docs(chat): first test of the agent-shell look`.
