# ARC sessions, steps 1 to 3: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Run pi and Claude Code sessions from ARC's own Emacs UI over ACP: a session model, an ACP backend on `jsonrpc.el`, a session buffer, a sessions pane, persistence, and file coherence. This covers steps 1 to 3 of the spec's order of work.

**Architecture:** `arc-session.el` owns what a session is and announces every change through one hook. Backends implement a set of generic functions. `arc-acp.el` is the first backend, built on a newline-framed subclass of `jsonrpc-process-connection`. `arc-chat.el` (one `ewoc` buffer per session) and `arc-sessions.el` (a `tabulated-list-mode` side window) only read sessions and subscribe to the hook. Every test talks to a fake ACP agent written in batch Emacs, never to a live model.

**Tech Stack:** Emacs Lisp, Emacs 30.1 floor; `jsonrpc.el`, `ewoc`, `tabulated-list-mode`, `project.el`, `sqlite`, `cl-generic`; ERT.

**Spec:** `docs/superpowers/specs/2026-11-30-arc-sessions-design.md`. Self-improvement (step 4), the crew (step 5) and the removals (step 6) each get their own plan later.

## Global Constraints

- **Emacs 30.1 minimum.** CI runs 30.1 and this host runs 31. `jsonrpc.el` is 1.0.29 on 31 and older on 30.1, so do not call `jsonrpc-convert-to-endpoint` or `jsonrpc-convert-from-endpoint` directly. Build and read message plists yourself.
- **No dependency outside Emacs itself.** No `markdown-mode`, no `acp.el`, no `agent-shell`.
- **The byte-compile gate treats any `Warning:` as a failure** (`test/run.sh`).
- **No test may need a live model or a live agent.** Real agents are exercised only by Task 11's opt-in integration test.
- **No hardcoded home paths and no private content in code, tests or docs.** The repo is public. Derive paths from `(getenv "HOME")`, `xdg-data-home` and `xdg-config-home`.
- **Commit messages follow the repo: `type(scope): summary`, and carry no `Co-Authored-By` or AI-attribution trailer.**
- **Branch `feat/sessions`, cut from `serve-on-llamacpp-embedder` at `0a01316`.** Commit after every task.
- **All agent I/O is asynchronous.** Nothing in this plan calls `jsonrpc-request` (which blocks) from a command a person runs, except during startup handshakes that Task 3 runs with a timeout.
- Session-related defcustoms are in files that `(require 'arc-config)` before defining them, so `~/.config/arc/config.eld` can set them (see `arc-config.el`'s unbound-variable rule).
- Run one suite: `emacs -Q -batch -L . --eval "(progn (require 'package) (package-initialize))" -l test/<file>.el -f ert-run-tests-batch-and-exit`. Run all: `bash test/run.sh`.

## Review Focus

These conditions are likely to meet real use, and no feature test covers them. Each one gets its own test in the task that owns the code.

1. **An agent process dies mid-turn.** It crashes, is OOM-killed or exits. The session becomes `failed`, any pending permission is cleared, queued prompts are kept, and the transcript says what happened. Owned by Task 3: `aac-a-dead-agent-fails-the-session`.
2. **Framing edge cases on stdout.** A message is split across two process chunks, or a UTF-8 character is split at the chunk boundary. Two messages arrive in one chunk. A line that is not JSON appears (pi logging to stdout). Each message is handled exactly once, and a junk line becomes a notice, never an error. Owned by Task 1: `arf-*`.
3. **Two permission requests at once.** ACP agents can run tool calls in parallel. The second request must wait behind the first and never replace it. Owned by Task 3: `aac-a-second-permission-waits-its-turn`.
4. **Sending before the agent is ready.** A prompt typed while `initialize` or `session/new` is still in flight is queued and sent once the session exists. It is never dropped. Owned by Task 3: `aac-a-prompt-before-the-session-exists-is-queued`.
5. **Killing buffers and Emacs.** Killing a session buffer does not end the session; the pane reopens it. Ending a session kills its process. `kill-emacs` stops every agent process, so none is left behind. Owned by Task 7: `asp-killing-the-buffer-keeps-the-session`, `asp-kill-emacs-leaves-no-agent-process`.

---

### Task 1: A newline-framed JSON-RPC connection, and a fake agent to talk to

**Files:**
- Create: `arc-acp-connection.el`
- Create: `test/fake-acp-agent.el`
- Create: `test/test-arc-acp-connection.el`
- Modify: `test/arc-test-helpers.el` (append the fake-agent helpers)

**Interfaces:**
- Produces: `(defclass arc-acp-connection (jsonrpc-process-connection) ...)`. Create it like its parent, with `:name`, `:process`, `:request-dispatcher`, `:notification-dispatcher` and `:on-shutdown`. `jsonrpc-async-request`, `jsonrpc-request`, `jsonrpc-notify` and dispatcher replies then work unchanged.
- Produces: `(arc-test-fake-agent SCENARIO-FILE LOG-FILE)`, which returns a process command list (`emacs -Q -batch -l test/fake-acp-agent.el SCENARIO LOG`) for `make-process`. Also `(arc-test-fake-log LOG-FILE)`, which returns the list of message plists the fake received, in order.
- Produces: the scenario format below, which every later task's tests use.

The fake agent reads one JSON object per line from stdin and writes one per line to stdout. It appends every message it receives, as `prin1` plists, to LOG-FILE. The scenario file is one plist:

```elisp
(:capabilities (:loadSession t)      ; sent in the initialize result as agentCapabilities
 :turns                              ; one list of steps per session/prompt, in order
 (((:update (:sessionUpdate "agent_message_chunk"
             :content (:type "text" :text "Hello")))
   (:request "session/request_permission"           ; waits for the client's reply
    (:toolCall (:toolCallId "t1" :title "run tests")
     :options [(:optionId "ok" :name "Allow" :kind "allow_once")
               (:optionId "no" :name "Deny" :kind "reject_once")]))
   (:request "fs/write_text_file" (:path "FILE" :content "new"))
   (:raw "not json")                                ; emitted verbatim
   (:split (:sessionUpdate "agent_message_chunk"    ; one message, written in two
            :content (:type "text" :text "a—b")))   ; halves, split inside "—"
   (:sleep 0.2)
   (:stop "end_turn"))))                            ; reply to session/prompt
```

The session id is always `"fake-1"`. It replies to `initialize` with `(:protocolVersion 1 :agentCapabilities CAPS)`, to `session/new` and `session/load` with `(:sessionId "fake-1")`, and replays nothing on `session/load`. The `:exit CODE` step exits immediately. When `session/cancel` arrives, the turn's remaining steps are skipped and the prompt is answered with `(:stopReason "cancelled")`. `"FILE"` inside a step is replaced by the env var `FAKE_ACP_FILE`. Batch Emacs must flush stdout after each line. If `princ` buffers, write with `send-string-to-terminal` and verify it with the tests below.

- [ ] **Step 1: Write the failing tests** in `test/test-arc-acp-connection.el`.
  - `arf-a-request-gets-its-reply`: initialize through `jsonrpc-request` against the fake. The result's `:protocolVersion` is `1`.
  - `arf-two-messages-in-one-chunk-are-both-handled`: feed the connection's filter one string holding two notification lines. The notification dispatcher is called twice, in order.
  - `arf-a-message-split-across-chunks-is-handled-once`: feed one line in two halves. The dispatcher is called exactly once, after the second half.
  - `arf-a-character-split-across-chunks-decodes`: split the bytes of `"a—b"` inside the em dash. The dispatched text `equal`s `"a—b"`.
  - `arf-a-junk-line-is-a-notice-not-an-error`: the line `not json` signals nothing. It calls `arc-acp-connection-junk-function`, a variable holding a function of (CONN LINE) that defaults to `ignore`, with the line, and later messages still arrive.
  - `arf-sends-one-line-per-message`: the fake's log shows the client's `initialize` as one message with `:jsonrpc "2.0"`.

- [ ] **Step 2: Run** `emacs -Q -batch -L . … -l test/test-arc-acp-connection.el -f ert-run-tests-batch-and-exit`. Expected: FAIL, `arc-acp-connection` undefined.

- [ ] **Step 3: Implement `arc-acp-connection`.**
  - Add an `initialize-instance :after` method that replaces the process filter, set by the parent, with `arc-acp-connection--filter`.
  - The filter appends the bytes to a unibyte slot, splits on `"\n"`, `decode-coding-string`s each complete line as `utf-8`, and parses it with `json-parse-string` using `:object-type 'plist :null-object nil :false-object :json-false`. It passes the result to `jsonrpc-connection-receive`.
  - A `jsonrpc-connection-send` method for this class builds the message plist with `:jsonrpc "2.0"`. It converts a symbol or keyword method to a string, as the parent does, and writes `(json-serialize msg)` followed by `"\n"`.
  - The file commentary explains why the subclass exists: ACP frames one message per line, while `jsonrpc.el` frames with `Content-Length` headers.

- [ ] **Step 4: Write `test/fake-acp-agent.el`** to the scenario format above, and add the two helpers to `test/arc-test-helpers.el`.

- [ ] **Step 5: Run** the suite from Step 2. Expected: all `arf-*` pass. Then run `bash test/run.sh`. Expected: exit 0, apart from the three known `att-stats-reports-*` failures on a host with no Ollama.

- [ ] **Step 6: Commit** `feat(acp): a newline-framed jsonrpc connection, and a fake agent for tests`.

---

### Task 2: The session model

**Files:**
- Create: `arc-session.el`
- Create: `test/test-arc-session.el`

**Interfaces:**
- Produces: `(cl-defstruct (arc-session (:constructor arc-session--make)) id backend backend-id project title status entries queue permissions state created)`.
  - `status` is one of `starting`, `working`, `needs-you`, `idle`, `done` or `failed`.
  - `entries` is a list of plists, oldest first.
  - `queue` holds pending prompt strings.
  - `permissions` lists the pending permission requests, oldest first; only the head is shown.
  - `state` is a plist private to the backend.
  - `created` is a float from `float-time`.
- Produces: entry plists. Each has `:id` (unique within the session) and `:type`, one of `user`, `agent`, `thought`, `tool`, `plan`, `permission`, `conflict` or `notice`.
  - `user`, `agent`, `thought` and `notice` carry `:text`.
  - `tool` carries `:tool-id :title :kind :status :paths :content`. `:content` is the list of ACP content items as received.
  - `plan` carries `:items`.
  - `permission` carries `:request :title :options :answer`. `:request` is opaque to the model.
  - `conflict` carries `:path :answer` (Task 9).
- Produces: `defvar arc-session-events-functions`, an abnormal hook called with `(SESSION EVENT ENTRY)`. EVENT is one of `created`, `entry-added`, `entry-updated`, `status-changed` or `ended`; ENTRY is nil for anything but entry events.
- Produces the functions:
  - `(arc-session-create BACKEND PROJECT TITLE)` returns a session, registers it, and runs `created`.
  - `(arc-session-get ID)` returns a session.
  - `(arc-session-all)` returns a list of sessions.
  - `(arc-session-add-entry S PLIST)` returns the entry with its `:id` assigned.
  - `(arc-session-update-entry S ID PLIST)` merges PLIST into that entry.
  - `(arc-session-last-entry S TYPE)` returns the newest entry of TYPE.
  - `(arc-session-set-status S STATUS)` runs `status-changed` only on a change.
  - `(arc-session-send S TEXT)`.
  - `(arc-session-steer S TEXT)`.
  - `(arc-session-cancel S)`.
  - `(arc-session-turn-ended S STOP-REASON)`.
  - `(arc-session-end S)`.
  - `(arc-session-request-permission S PLIST)`, called by backends, and `(arc-session-answer S CHOICE)`, where CHOICE is `allow`, `always` or `deny`.
- Produces the backend generics:
  - `(arc-backend-start BACKEND S)`.
  - `(arc-backend-prompt BACKEND S TEXT)`.
  - `(arc-backend-cancel BACKEND S)`.
  - `(arc-backend-answer BACKEND S REQUEST CHOICE)`.
  - `(arc-backend-stop BACKEND S)`.
  - `(arc-backend-resume BACKEND S)`; the default signals `user-error`.
  - `(arc-backend-steer BACKEND S TEXT)`; the default returns nil, meaning it cannot steer.
  - `(arc-backend-name BACKEND)` returns a string.

Behaviour, which the tests pin:

- `arc-session-send` behaves in two ways:
  - **While the session is `starting`, `working` or `needs-you`:** the text is appended to `queue`.
  - **Otherwise:** it adds a `user` entry, sets `working` and calls `arc-backend-prompt`.
- `arc-session-turn-ended` sets `idle`, then sends the head of the queue if there is one. A STOP-REASON of `"refusal"` also adds a `notice`.
- `arc-session-steer` behaves in two ways:
  - **When `arc-backend-steer` returns non-nil:** the steer is done, and it adds a `user` entry.
  - **Otherwise:** it pushes TEXT onto the front of the queue and calls `arc-session-cancel`. The message is then the next prompt, sent before the agent acts again.
- `arc-session-request-permission`:
  - Appends the request to `permissions`.
  - Adds the entry only when the request is at the head of `permissions`, so later requests wait.
  - Sets `needs-you`.
- `arc-session-answer`:
  - Records `:answer` and calls `arc-backend-answer` for the head request.
  - Pops it, then shows the next request or restores `working`.
- `arc-session-cancel` answers every pending permission `deny` without calling the backend for each one; the backend's cancel covers them. It then calls `arc-backend-cancel`.

- [ ] **Step 1: Write the failing tests.** Add a stub backend to `test/arc-test-helpers.el`: `(cl-defstruct arc-test-backend calls)`, whose `arc-backend-*` methods push `(METHOD . ARGS)` onto `calls`. Task 4 uses it too.
  - `ases-create-runs-the-created-event`.
  - `ases-send-while-idle-prompts-the-backend`.
  - `ases-send-while-working-queues`: after `turn-ended`, the queued text is prompted, and `queue` is empty.
  - `ases-status-changed-fires-only-on-change`.
  - `ases-a-refusal-adds-a-notice`.
  - `ases-steer-falls-back-to-cancel-and-front-of-queue`: the steer text is the next prompt, ahead of an earlier queued one.
  - `ases-steer-uses-the-backend-when-it-can`.
  - `ases-a-second-permission-waits`: two requests; one `permission` entry exists until the first is answered.
  - `ases-cancel-clears-pending-permissions`.
  - `ases-end-runs-ended-and-stops-the-backend`.

- [ ] **Step 2: Run** `test/test-arc-session.el`. Expected: FAIL, undefined functions.

- [ ] **Step 3: Implement `arc-session.el`** to the interfaces above. Store the registry in a hash table keyed by id. Ids are `"s"` plus the creation time in milliseconds plus a counter, which is unique within one Emacs. The commentary explains the hook-as-the-only-window rule, and why `state` is private: the crew must never read it, as agent-shell-crew read `agent-shell--state`.

- [ ] **Step 4: Run** the suite. Expected: PASS. Then run `bash test/run.sh`, with the same expectation as Task 1.

- [ ] **Step 5: Commit** `feat(session): what a session is, and the hook that is its only window`.

---

### Task 3: The ACP backend

**Files:**
- Create: `arc-acp.el`
- Create: `test/test-arc-acp.el`

**Interfaces:**
- Consumes: `arc-acp-connection` (Task 1), and everything in `arc-session.el` (Task 2).
- Produces: `(cl-defstruct arc-acp-backend name command)`, where COMMAND is the argument list for `make-process`. Produces the methods for every `arc-backend-*` generic. `arc-backend-steer` is not specialised, because ACP has no steering.
- Produces: `defcustom arc-session-mcp-servers` (defined here, in `arc-acp.el`), a list of plists `(:name STRING :command STRING :args (STRING…) :env ((NAME . VALUE)…))`. The default is one entry: name `"arc"`, command `"arc"`, args `("mcp")`, env `(("ARC_SOCKET" . "arc"))`.
- Produces: `(arc-acp-capabilities S)`, which returns the `agentCapabilities` plist recorded at `initialize`.

The protocol values are fixed by ACP:

- **`initialize`** sends `(:protocolVersion 1 :clientCapabilities (:fs (:readTextFile t :writeTextFile t) :terminal :json-false) :clientInfo (:name "arc" :version ,arc-version))`.
- **`session/new`** sends `(:cwd PROJECT :mcpServers VECTOR)`. Each server goes on the wire as `(:name :command :args VECTOR :env [(:name N :value V)…])`. The result's `:sessionId` goes into `backend-id`.
- **`session/prompt`** sends `(:sessionId ID :prompt [(:type "text" :text TEXT)])`. The result's `:stopReason` goes to `arc-session-turn-ended`.
- **`session/cancel`** is a notification, `(:sessionId ID)`.
- **`session/update` notifications**, by `:sessionUpdate`:
  - `agent_message_chunk` and `agent_thought_chunk` append to the newest `agent` or `thought` entry of the current turn, or start one.
  - `user_message_chunk` does the same for `user` entries (replay on load).
  - `tool_call` adds a `tool` entry.
  - `tool_call_update` merges into the entry with the same `:toolCallId`.
  - `plan` replaces the newest `plan` entry, or adds one.
  - `available_commands_update` and `current_mode_update` are stored in the session's `state` as `:commands` and `:mode`.
  - Anything else is ignored.
- **`session/request_permission`** is a request. Hold its reply and call `arc-session-request-permission`. `arc-backend-answer` replies `(:outcome (:outcome "selected" :optionId OPT))`, where OPT is the first option whose `:kind` matches the choice: `allow` maps to `allow_once`, `always` to `allow_always`, `deny` to `reject_once`. With no kind match, it falls back to the first, the first and the last option respectively. A cancelled turn replies `(:outcome (:outcome "cancelled"))` to every held request.
- **`fs/read_text_file` and `fs/write_text_file`** reply with a `-32601` error until Task 9 implements them. Advertising the capability and then refusing is acceptable for one task, because nothing ships between commits.

Start runs the process with `make-process` (`:connection-type 'pipe`, `:noquery t`, the stderr buffer named after the session). It sends `initialize`, then `session/new`, each with `jsonrpc-async-request` and a 60-second timeout. On success it sets `idle` and sends the queue. On failure it sets `failed` and adds a `notice` with the reason. The `:on-shutdown` handler sets `failed`, unless the session already `ended`, adds a `notice` with the exit status, and clears permissions without replying.

- [ ] **Step 1: Write the failing tests** against the fake agent:
  - `aac-start-initializes-and-opens-a-session`: the log shows `initialize` and then `session/new` with `:cwd` equal to the project. `backend-id` is `"fake-1"`.
  - `aac-passes-the-mcp-servers`: `session/new`'s `:mcpServers` holds the arc entry, with env `[(:name "ARC_SOCKET" :value "arc")]`.
  - `aac-chunks-coalesce-into-one-agent-entry`: three chunks make one `agent` entry whose text is their concatenation.
  - `aac-a-tool-call-update-merges`: a `tool_call` followed by a `tool_call_update` with `:status "completed"` leaves one entry with status `"completed"`.
  - `aac-permission-allow-replies-with-the-allow-option`: the log shows `:optionId "ok"`.
  - `aac-a-second-permission-waits-its-turn` (Review Focus 3).
  - `aac-cancel-sends-cancel-and-answers-permissions-cancelled`.
  - `aac-a-prompt-before-the-session-exists-is-queued` (Review Focus 4): send immediately after start; the log shows `session/prompt` after `session/new`.
  - `aac-a-dead-agent-fails-the-session` (Review Focus 1): the scenario has the step `(:exit 3)`. Status is `failed`, a `notice` names exit status 3, and the queue survives.
  - `aac-end-kills-the-process`.

  Wait on asynchronous results with a helper, `(arc-test-wait-until PRED &optional SECONDS)`. It is added to `test/arc-test-helpers.el` and calls `accept-process-output` in a loop with a 5-second default.

- [ ] **Step 2: Run** `test/test-arc-acp.el`. Expected: FAIL.

- [ ] **Step 3: Implement `arc-acp.el`** to the above.

- [ ] **Step 4: Run** the suite. Expected: PASS. Then run `bash test/run.sh`.

- [ ] **Step 5: Commit** `feat(acp): pi and Claude speak to a session through ACP`.

---

### Task 4: The session buffer

**Files:**
- Create: `arc-chat.el`
- Create: `test/test-arc-chat.el`

**Interfaces:**
- Consumes: `arc-session.el`.
- Produces: `(arc-chat-open S)`, which returns the buffer `"*arc: TITLE*"`, creating it in `arc-chat-mode`. Produces `(arc-chat-buffer S)`, which returns the live buffer or nil.
- Produces the keymap `arc-chat-mode-map`:

  | Key | Action |
  |---|---|
  | `C-c C-c` | Send the prompt text |
  | `C-c C-k` | Cancel the turn |
  | `C-c C-s` | Steer |
  | `TAB` | Toggle the entry at point |
  | `y`, `a`, `n` | Answer the head permission request; active only on a `permission` entry, through that entry's `keymap` text property |

The layout:

- The transcript is an `ewoc`, with one node per entry. The header line shows `backend · status · mode`.
- The prompt is a region after the ewoc, behind a marker. All text before it is `read-only`.
- `user` and `agent` text is inserted as is. Fenced code blocks (a line of three backquotes, with an optional language) are fontified with that language's major mode when one exists, using the usual `font-lock-ensure` in a temporary buffer.
- A `tool` entry is one line, `▸ KIND TITLE STATUS`. Toggled open, it shows its content. A `diff` content item `(:type "diff" :path :oldText :newText)` is rendered through `diff-no-select` on the two texts, with `diff-mode`'s faces.
- A `permission` entry shows `? TITLE  [y]es [n]o [a]lways`.
- A `notice` is shown in `shadow` face.
- The buffer subscribes to `arc-session-events-functions` and updates only the node for the changed entry. It never redraws the whole transcript.

- [ ] **Step 1: Write the failing tests.** Use the stub backend from Task 2.
  - `ach-an-added-entry-appears`.
  - `ach-an-updated-entry-redraws-only-its-node`: assert this by checking that a marker placed in an earlier node keeps its position.
  - `ach-text-before-the-prompt-is-read-only`.
  - `ach-send-takes-the-prompt-text-and-clears-it`.
  - `ach-y-on-a-permission-answers-allow`.
  - `ach-a-tool-entry-toggles`.
  - `ach-a-code-block-is-fontified`: an `elisp` fence gets `font-lock-keyword-face` on `defun`.

- [ ] **Step 2: Run** `test/test-arc-chat.el`. Expected: FAIL.

- [ ] **Step 3: Implement `arc-chat.el`.**

- [ ] **Step 4: Run** the suite. Expected: PASS. Then run `bash test/run.sh`.

- [ ] **Step 5: Commit** `feat(chat): one buffer per session, drawn with ewoc`.

---

### Task 5: Starting a session: backends from config, and the first usable command

**Files:**
- Modify: `arc-config.el` (`arc-config--keys`, `arc-config--check`)
- Modify: `arc-session.el` (the defcustoms below)
- Create: `arc-sessions.el`, starting with the command only; Task 6 adds the pane
- Modify: `test/test-arc-config.el`
- Create: `test/test-arc-sessions.el`

**Interfaces:**
- Produces: `defcustom arc-session-backends`, an alist from backend name to command list. The default is `(("pi" "pi-bolt" "--acp") ("claude" "claude-agent-acp"))`.
- Produces: `defcustom arc-session-default-backend`, default `"pi"`.
- Produces: `defcustom arc-session-project-backends`, an alist from a project root to a backend name. The default is nil.
- Produces: the config keys `:session-backends`, `:session-default-backend`, `:session-project-backends` and `:session-mcp-servers`, which map to those variables and to Task 3's `arc-session-mcp-servers`, with shape checks: an alist of string to non-empty string list; a string; an alist of string to string; a list of plists each with `:name` and `:command` strings.
- Produces: `(arc-session-new &optional ASK-BACKEND)`, an interactive command bound to nothing; Task 6 adds keys.
  - The project is `(project-root (project-current))`, or `read-directory-name`.
  - The backend is taken from `arc-session-project-backends` for that root, else `arc-session-default-backend`. With `C-u`, `completing-read` over `arc-session-backends` decides.
  - The title is `read-string "Title: "`, defaulting to the project's directory name.
  - It creates the session, starts the backend and opens its buffer.
- Produces: `(arc-session-backend-for PROJECT)`, which returns a backend name.

- [ ] **Step 1: Write the failing tests.**
  - `acf-session-keys-set-their-variables`.
  - `acf-a-bad-backend-command-is-named`: `:session-backends (("pi"))` errors and names `:session-backends`.
  - `asn-the-project-picks-the-backend`.
  - `asn-a-prefix-argument-asks`.
  - `asn-new-starts-the-session-and-opens-its-buffer`: run against the fake agent by binding `arc-session-backends` to `(("fake" . FAKE-COMMAND))`.

- [ ] **Step 2: Run** the suites. Expected: FAIL.

- [ ] **Step 3: Implement** the defcustoms and config keys, and `arc-session-new`.

- [ ] **Step 4: Run** the suites, then `bash test/run.sh`. Expected: PASS.

- [ ] **Step 5: Try it.** Run `M-x arc-session-new` in `~/projects/arc` with pi, then send `say hello in one word`. A streamed reply appears and the status returns to `idle`. Record the result in the task report. This is step 1 of the spec's order of work.

- [ ] **Step 6: Commit** `feat(session): start a pi or Claude session from Emacs`.

---

### Task 6: The sessions pane

**Files:**
- Modify: `arc-sessions.el`
- Modify: `test/test-arc-sessions.el`

**Interfaces:**
- Consumes: `arc-session-all`, `arc-session-events-functions`, `arc-chat-open`, `arc-session-new` and `arc-session-end`.
- Produces: `(arc-sessions)`, an interactive command. It shows the buffer `"*ARC sessions*"` in a left side window with `(display-buffer-in-side-window BUF '((side . left) (window-width . 30) (preserve-size . (t . nil)) (window-parameters . ((no-delete-other-windows . t)))))`. Run again while the pane is shown, it hides the pane.
- Produces: `arc-sessions-mode`, derived from `tabulated-list-mode`.
  - The columns are mark, title and backend; a project row is a heading.
  - The marks are `●` working, `◐` needs-you, `○` idle, `✓` done, `✗` failed, and `…` starting.
  - The keys are `c` (`arc-session-new`), `RET` (open the session at point in the main window), `k` (end it, after `y-or-n-p`) and `g` (refresh).
- Produces: `(arc-sessions--rows)`, which returns the ordered row data that tests assert on. Sessions with a `needs-you` session come first, as whole project groups; within a group, `needs-you` comes first, then newest first.
- The pane refreshes from the hook, coalescing refreshes through a 0.1-second idle timer so a stream of chunks does not redraw it once per chunk.

- [ ] **Step 1: Write the failing tests.**
  - `asp-rows-put-needs-you-first`.
  - `asp-rows-group-by-project`.
  - `asp-a-status-change-refreshes-the-pane`.
  - `asp-ret-opens-the-session-buffer`.

- [ ] **Step 2: Run.** Expected: FAIL.

- [ ] **Step 3: Implement.**

- [ ] **Step 4: Run** the suite, then `bash test/run.sh`. Expected: PASS.

- [ ] **Step 5: Commit** `feat(sessions): a side pane of every session`.

---

### Task 7: Lifetimes: buffers, ending, and Emacs exiting

**Files:**
- Modify: `arc-chat.el`, `arc-session.el`, `arc-acp.el`
- Modify: `test/test-arc-sessions.el`

**Interfaces:**
- Produces: killing a chat buffer only unsubscribes it; the session lives on. `arc-session-end` stops the backend, sets `done` and runs `ended`. `arc-acp` adds `arc-acp--stop-all` to `kill-emacs-hook`; it kills every live agent process.

- [ ] **Step 1: Write the failing tests** (Review Focus 5).
  - `asp-killing-the-buffer-keeps-the-session`: after `kill-buffer`, the session is still in `arc-session-all` and its process is live. `RET` in the pane reopens a buffer showing the same entries.
  - `asp-kill-emacs-leaves-no-agent-process`: call `arc-acp--stop-all`, the function `kill-emacs-hook` runs. Every fake process is dead within 2 seconds.

- [ ] **Step 2: Run.** Expected: FAIL.

- [ ] **Step 3: Implement.**

- [ ] **Step 4: Run** the suite, then `bash test/run.sh`. Expected: PASS.

- [ ] **Step 5: Commit** `fix(session): a buffer is a view, and no agent outlives Emacs`.

---

### Task 8: Persistence, transcripts as a collection, and resume

**Files:**
- Modify: `arc-db.el`: schema version 6 adds a `sessions` table, migrating in the existing `arc--migrate-db` style.
- Modify: `arc-session.el`
- Modify: `arc-acp.el` (`arc-backend-resume`)
- Modify: `arc-index.el`: add the collection `"sessions"` to the defaults of `arc-collection-directory-alist` and `arc-index-plan` (chunked as `file`). Do NOT add it to `arc-enabled-collections`.
- Create: `test/test-arc-session-store.el`
- Modify: `test/test-arc-migration.el`

**Interfaces:**
- Produces the table `sessions(id TEXT PRIMARY KEY, backend TEXT, backend_id TEXT, project TEXT, title TEXT, status TEXT, created REAL, updated REAL)`.
- Produces: `defcustom arc-session-directory`, default `(expand-file-name "arc/sessions" (xdg-data-home))`.
- Produces: `(arc-session-save S)`, which upserts the row and writes `ID.md`. The file starts with a heading holding the title, then one line holding project, backend and created time, then every `user` and `agent` entry as `## You` or `## Agent` sections. Tool calls are listed by title. Thoughts are left out. The model calls it on `status-changed` to `idle`, `done` or `failed`.
- Produces: `(arc-session-load-stored)`, which registers every stored row as a session with status `done` and no process. `arc-sessions` calls it once, the first time it is shown.
- Produces: `arc-backend-resume` for ACP.
  - **When the agent advertises `:loadSession`:** it starts the process, initializes, clears the session's entries, and sends `session/load` with `(:sessionId BACKEND-ID :cwd PROJECT :mcpServers …)`. The agent's replayed updates rebuild the transcript, and then the status is `idle`.
  - **Otherwise:** it opens `ID.md` in `view-mode` and adds a `notice` saying the agent cannot resume.
- `RET` in the pane on a `done` session that has no process calls `arc-backend-resume`.

- [ ] **Step 1: Write the failing tests.**
  - `am-a-v5-database-gains-the-sessions-table`.
  - `ass-save-writes-the-row-and-the-transcript`: the file contains `## You` and the user's text, and no thought text.
  - `ass-stored-sessions-load-as-done`.
  - `ass-resume-loads-when-the-agent-can`: the fake is run with `(:loadSession t)`. The log shows `session/load` with `:sessionId "fake-1"`, and the status ends `idle`.
  - `ass-resume-opens-the-transcript-when-it-cannot`: the fake is run with `(:loadSession :json-false)`.
  - `aidx-the-sessions-collection-is-planned-but-not-enabled`.

- [ ] **Step 2: Run.** Expected: FAIL.

- [ ] **Step 3: Implement.**

- [ ] **Step 4: Run** the suites, then `bash test/run.sh`. Expected: PASS. The corpus fingerprint changes once when the plan's default changes; that is expected.

- [ ] **Step 5: Commit** `feat(session): sessions outlive Emacs, and their transcripts are searchable`.

---

### Task 9: File coherence through ACP's `fs/` methods

**Files:**
- Create: `arc-acp-fs.el`
- Modify: `arc-acp.el`, which dispatches the two methods here
- Modify: `arc-chat.el`, which renders `conflict` entries
- Create: `test/test-arc-acp-fs.el`

**Interfaces:**
- Produces: `(arc-acp-fs-read PARAMS)`, which returns `(:content STRING)`.
  - The text comes from the buffer visiting `:path` if there is one, otherwise from disk.
  - `:line` (1-based) and `:limit` select lines.
  - A missing file is a `jsonrpc-error`, code `-32002`, whose message names the path.
- Produces: `(arc-acp-fs-write S PARAMS REPLY)`. It is asynchronous: it calls REPLY with nil on success or with an error plist. Its three cases, which are the spec's rule:
  - **No visiting buffer:** write the file, creating parent directories, then reply.
  - **A visiting buffer, unmodified:** replace the buffer's contents, save it, then reply.
  - **A visiting buffer with unsaved edits:** add a `conflict` entry `(:path P :incoming CONTENT :answer nil)` and set `needs-you`. Wait for the answer:
    - keep mine (`k`): reply with error `-32001` "the user kept their unsaved edits to PATH; nothing was written";
    - take the agent's (`t`): replace and save, then reply;
    - show the diff (`d`): open `diff-buffers` of the buffer and the incoming text, and keep waiting.
- Produces: the conflict entry's keymap in `arc-chat.el`, with `k`, `t` and `d`.

- [ ] **Step 1: Write the failing tests.**
  - `aaf-read-prefers-the-live-buffer`: an unsaved edit is what gets read.
  - `aaf-read-honours-line-and-limit`.
  - `aaf-write-without-a-buffer-writes-disk`.
  - `aaf-write-into-an-unmodified-buffer-saves-it`.
  - `aaf-write-into-unsaved-edits-asks`: the status is `needs-you`, the disk and the buffer are unchanged, and the reply is held.
  - `aaf-keep-mine-replies-with-an-error-and-writes-nothing`.
  - `aaf-take-theirs-replaces-and-saves`.
  - `aaf-end-to-end-through-the-fake`: the scenario's `fs/write_text_file` step with `FAKE_ACP_FILE` set. The fake's log shows the reply.

- [ ] **Step 2: Run.** Expected: FAIL.

- [ ] **Step 3: Implement.**

- [ ] **Step 4: Run** the suites, then `bash test/run.sh`. Expected: PASS.

- [ ] **Step 5: Commit** `feat(acp): agents read and write through Emacs buffers, never over unsaved edits`.

---

### Task 10: Agents that write files themselves

This covers `claude-agent-acp`, which writes files directly and does not use ACP's `fs/` methods.

**Files:**
- Modify: `arc-acp-fs.el`, `arc-acp.el`
- Modify: `test/test-arc-acp-fs.el`

**Interfaces:**
- Produces: `(arc-acp-fs-after-tool S ENTRY)`, called when a `tool` entry's status becomes `"completed"`. For each path in `:paths` (taken from the ACP `locations` field) and in its `diff` content items, the visiting buffer is handled in one of two ways:
  - **Unmodified:** `revert-buffer` with no confirmation, preserving modes.
  - **Unsaved edits:** add a `conflict` entry. Here keep mine saves the buffer over the agent's file; take the agent's reverts the buffer; show the diff compares the buffer with the file on disk.

  The session status goes to `needs-you` while a conflict is pending.

- [ ] **Step 1: Write the failing tests.**
  - `aaf-a-completed-tool-reverts-an-unmodified-buffer`.
  - `aaf-a-completed-tool-never-reverts-unsaved-edits`: a `conflict` exists and the buffer text is unchanged.
  - `aaf-keep-mine-after-the-fact-saves-over-the-agents-file`.
  - `aaf-a-diff-item-path-counts-too`.

- [ ] **Step 2: Run.** Expected: FAIL.

- [ ] **Step 3: Implement.**

- [ ] **Step 4: Run** the suites, then `bash test/run.sh`. Expected: PASS.

- [ ] **Step 5: Commit** `feat(acp): a file an agent wrote behind Emacs's back is reconciled, never clobbered`.

---

### Task 11: Real agents, and the README

**Files:**
- Create: `test/test-arc-agents-live.el`
- Modify: `README.org`, adding a "Sessions" section after "Search as a tool"
- Modify: `docs/2026-11-29-next-steps.md`, updating the status table

**Interfaces:** none new.

- [ ] **Step 1: Write the opt-in tests.**
  - `alive-pi-answers-a-prompt`.
  - `alive-claude-answers-a-prompt`.

  Each runs only when `ARC_LIVE_AGENTS=1` is set and the agent's executable is on `PATH`, and otherwise calls `ert-skip`. Each starts a session in a temporary directory, sends `reply with the single word ready`, and waits up to 120 seconds for an `idle` status and an `agent` entry containing `ready`, matched case-insensitively. CI does not set the variable.

- [ ] **Step 2: Run** `ARC_LIVE_AGENTS=1 emacs -Q -batch … -l test/test-arc-agents-live.el -f ert-run-tests-batch-and-exit` on rafik. Expected: both PASS. Record the output in the task report.

- [ ] **Step 3: Write the README section.** It covers what a session is, `M-x arc-sessions` and `M-x arc-session-new`, the keys, the four config keys with an example `config.eld` fragment, what happens on a write over unsaved edits, and where transcripts are kept. Then update the next-steps status table: steps 1 to 3 of the sessions spec are done, and steps 4 to 6 are not started.

- [ ] **Step 4: Run** `bash test/run.sh`. Expected: exit 0, apart from the known `att-stats-reports-*` failures.

- [ ] **Step 5: Commit** `docs(session): how to run an agent from ARC`.

---

## What this plan does not do

- **Self-improvement** (spec step 4): worktrees, the widened gate, apply, reload and commit, and the dotfiles change that loads ARC from the checkout. It gets its own plan.
- **The crew** (spec step 5) and the **removals** (spec step 6). Each gets its own plan.
- **The `att-stats-reports-*` failures**, which need a stub embedder. They are recorded in the next-steps document as test debt.
