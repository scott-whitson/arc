# ARC native loop, part 1: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A Gonk or OpenRouter session runs in ARC through a model loop written in Elisp. The loop has six core tools, permissions by mode, cancel, steering, resume from a message log, context compaction and crew membership. The chat buffer, the sessions pane and the crew do not learn which backend a session uses.

**Architecture:** A provider in `config.eld`'s `:providers` is a backend, and the model is a session setting stored in a new `model` column. `arc-native-api.el` is a small OpenAI chat-completions client on `plz`, and it parses the server-sent events itself. `arc-native-tools.el` holds the tools and the rule for paths outside the project. `arc-native-context.el` holds the size estimate and the compaction split. `arc-native.el` implements the `arc-backend-*` generics and runs the turn. It writes the entry shapes, modes, `thought_level` option and permission kinds that `arc-acp.el` writes, so `arc-chat.el` does not change. Every test talks to an in-process fake OpenAI server, never to a live model, except one opt-in live test.

**Tech Stack:** Emacs Lisp, Emacs 30.1 floor; `plz` 0.9 (curl), `make-process`, `make-network-process` (the test server), `sqlite`, `cl-generic`; ERT.

**Spec:** `docs/superpowers/specs/2026-12-05-arc-native-loop-design.md`, part 1 only. Parts 2 to 6 (MCP client, web access, todo and ask-user-question, subagents, lens and intercom) get their own plans.

## Rulings

Each settles a point the spec left to the builder, or a conflict between the spec and the code. Each can be reopened.

- **Ruling: four files.** `arc-native-api.el` (HTTP), `arc-native-tools.el` (tools), `arc-native-context.el` (window arithmetic) and `arc-native.el` (the backend). None requires `arc-sessions`, `arc-chat` or any `arc-crew*` feature.
- **Ruling: server-sent events are parsed directly, in a `plz` `:filter`.** `plz-event-source` is installed only as a dependency of `llm`, and ARC's `Package-Requires` does not list it. Using it would add a package, which the spec forbids. The filter inserts every chunk into the process buffer, as `plz` requires, and reads complete `data:` lines after the header block.
- **Ruling: the provider list lives in `arc-session.el` as `arc-session-providers`** (config key `:providers`), next to `arc-session-backends`. `arc-session-make-backend` must see it without loading `arc-native`. It then calls `(require 'arc-native)` only for a provider name.
- **Ruling: the key source is `(:file FILE :path (KEY ...))`**, a JSON file and the keys down to the secret. This is the spec's own example, and it reads `~/.pi/agent/auth.json` (shape `{"openrouter": {"type": ..., "key": ...}}`) unchanged. A string `:key` is refused at config read time, so a secret cannot be pasted into `config.eld`. The key is read at each request, never cached in a variable and never logged.
- **Ruling: a native session's `backend-id` is its own session id.** `arc-chat--check-session` (`arc-chat.el:2150`) refuses `C-c C-m` and `C-c C-t` on a session with no `backend-id`. The message log is named after it.
- **Ruling: the message log is JSON lines at `ARC-SESSION-DIRECTORY/.native/ID.jsonl`.** Each line is `{"message": MSG}` (an API message as sent) or `{"compact": N, "summary": TEXT}`, which means that the first N messages after the system prompt were replaced by TEXT. The dotted directory keeps the indexer out (`arc-source-file.el`, `arc--directory-descendable-p`).
- **Ruling: a llama.cpp model id that is an absolute file path is cached as its file base name.** Gonk's `GET /v1/models` returns the id `/home/…/Qwen_Qwen3-30B-A3B-IQ4_XS.gguf`, which the spec's picker example shows as `qwen3-30b-a3b`. A single-model llama-server ignores the `model` field, so the base name is sent as it is. Other ids, OpenRouter's `vendor/name` among them, are kept verbatim.
- **Ruling: both thinking dialects go in every request.** The spec maps the level to OpenRouter's `reasoning` and llama.cpp's `chat_template_kwargs`, and gives a provider no dialect key. Each server ignores the other's field. `off` sends `reasoning: {enabled: false}` and `enable_thinking: false`. `low`, `medium` and `high` send `reasoning: {effort: LEVEL}` and `enable_thinking: true`. The default level is `medium`. The live test in Task 12 proves that llama.cpp accepts the request, and it also sends one request with both fields to OpenRouter when a key is configured. OpenRouter forwards unknown fields to the upstream provider, and some reject them. If OpenRouter refuses, a provider entry gains `:thinking` (`openrouter` or `llama`) and only that dialect is sent.
- **Ruling: usage is asked for with `stream_options: {include_usage: true}` and `usage: {include: true}`.** The second is OpenRouter's usage accounting, which adds `cost`. `:used` is the last reply's `prompt_tokens + completion_tokens`. `:size` is the window. `:cost` is `(:amount SUM :currency "USD")`, summed over the session's replies, because the crew subtracts a baseline from a running total.
- **Ruling: a permission for a path outside the project offers only `allow_once` and `reject_once`.** `!` (`allow_always`) allows a tool for the rest of the session inside the project. It must never turn the outside-the-project prompt off, which the spec requires in every mode.
- **Ruling: the tool entry's running status is ACP's `"in_progress"`.** The spec says "pending to running". The chat buffer draws ACP's strings: `"pending"`, `"in_progress"`, `"completed"` and `"failed"`.
- **Ruling: the tools' argument names are `path` and `command`.** `arc-chat--raw-input-file-path` and `arc-chat--raw-input-command` (`arc-chat.el:183-192`) read exactly those from `:rawInput`. Tool kinds are `read`, `edit`, `execute` and `search`.
- **Ruling: crew tools never ask.** They are the crew's own validated verbs, and `arc-crew--mcp-call` checks the identity and the arguments.
- **Ruling: the crew identity slot is `crew` on `arc-session`, holding `(MEMBER . ROOT)`.** `arc-crew--start-member` sets it. The native backend offers the crew tools only when the slot is set and `arc-crew-rpc` is loaded.
- **Ruling: thresholds.** The size estimate is `ceiling (length (json-serialize X)) 3` tokens. Compaction starts when an estimate passes 80 % of the window. One summary piece is at most 50 % of the window. A tool output is cut to 25 % of the window, at 3 characters a token. When the fixed part (system prompt with instructions plus tool definitions) passes 80 % of the window, the turn stops with an error entry.
- **Ruling: no "· default" picker entry for a provider.** A native session needs a model. A native session started with no model takes the provider's first `:models` entry, else the first cached model. With neither, it fails with a notice that the model list has not loaded.
- **Ruling: "at Emacs start" means when `arc-sessions.el` loads.** ARC has no start hook, and `arc-sessions.el` is what `arc-session-new` and the pane autoload. It arms a 2-second idle timer that refreshes every provider's list.
- **Ruling: the live test needs `ARC_LIVE_AGENTS=1` as well as a running Gonk**, as the other live tests in `test/test-arc-agents-live.el` do. A Gonk-only check would run a live model inside `bash test/run.sh` on rafik.

## Global Constraints

- **Emacs 30.1 minimum.** `plz` 0.9 is the HTTP client. No new package: not `plz-event-source`, `plz-media-type` or `llm`'s chat API.
- **The byte-compile gate treats any `Warning:` as a failure** (`test/run.sh`).
- **No test needs a live model**, except `alive-gonk-reads-and-edits` (Task 12), which skips unless `ARC_LIVE_AGENTS=1` is set and Gonk answers.
- **The chat buffer, the pane and the crew do not change to learn the backend.** No edit to `arc-chat*.el`. `arc-sessions.el` and `arc-crew.el` change only where a task names the change.
- **ARC's core loads without the crew.** `arc-native*.el` never `require`s an `arc-crew*` feature. It uses `declare-function` and checks `(featurep 'arc-crew-rpc)`.
- **No secret in `config.eld`, in a log, in a notice or in an error message.**
- **Paths outside the session's project always ask, in every mode, Auto included.**
- **Mode ids are `ask`, `edit` and `auto`.** Thought levels are `off`, `low`, `medium` and `high`.
- **No hardcoded home paths or private content in code, tests or docs.** The repo is public. `~/dotfiles/home/scott/agent-rules.md` appears only in Scott's `config.eld` (Task 12, not committed).
- **`arc-session-default-backend` stays `"pi"`.**
- **Commit messages follow the repo: `type(scope): summary`, with no `Co-Authored-By` or AI-attribution trailer.** Commit after every task.
- **Branch `feat/native`, in a worktree whose directory is named `arc`** (`package-get-version` reads the directory name): `git worktree add -b feat/native ~/.cache/arc-wt/native/arc main`.
- Run one suite: `ARC_CONFIG=/nonexistent emacs -Q -batch -L . --eval "(progn (require 'package) (package-initialize))" -l test/<file>.el -f ert-run-tests-batch-and-exit`. Run all: `bash test/run.sh`. Each new test file starts with `(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))` so it can require `fake-openai-server`.
- Before Task 1, run `bash test/run.sh` on `main` and record its failures in the Task 1 report. "Expected: exit 0" below means no failure beyond those.

## Review Focus

These conditions are likely in real use, and no feature test covers them. Each gets its own test in the task that owns the code.

1. **Emacs crashes or is killed mid-turn, after the model asked for tools and before their results were logged.** The log ends in an assistant message whose tool calls have no results, and the API rejects that history. Expected: resume adds a result "interrupted: Emacs stopped before this tool finished" for each one, and the next prompt works. Owned by Task 7: `anr-a-log-ending-in-tool-calls-resumes`.
2. **A symlink inside the project points outside it** (`project/secrets -> ~/.ssh`), or a path such as `project/../other` is used. Expected: both count as outside, so `read` asks even in Auto mode. Owned by Task 5: `ant-a-symlink-out-of-the-project-is-outside`, `ant-dotdot-out-of-the-project-is-outside`.
3. **A small local model sends malformed tool-call arguments or names a tool that does not exist.** Expected: the call's tool entry is `failed`, the model gets an error result that says what was wrong, the turn continues, and no Lisp error escapes. Owned by Task 6: `anl-malformed-tool-arguments-become-an-error-result`, `anl-an-unknown-tool-becomes-an-error-result`.
4. **Gonk is down, or the stream drops halfway.** Expected: an error notice with the cause, any partial text kept as a reply, the session `idle` (it does not fail), and the next prompt is sent normally. Owned by Task 3: `anl-a-refused-connection-ends-the-turn-idle`, `anl-a-dropped-stream-keeps-the-partial-reply`.
5. **The person ends the session while `shell` runs a long command.** Expected: the shell process and the request are killed, the session stays `done`, the queue is not sent, and no late callback brings it back to `idle`. Owned by Task 6: `anl-ending-mid-shell-kills-it-and-stays-done`.

---

### Task 1: Providers in the configuration, and the key source

**Files:**
- Modify: `arc-config.el:57-66` (`arc-config--keys`), `arc-config.el:76-117` (`arc-config--check`), and the commentary's example
- Modify: `arc-session.el`, the "Choosing a backend" section after `arc-session-default-modes` (line 141)
- Create: `arc-native-api.el` (provider and key functions only in this task)
- Test: `test/test-arc-config.el`, `test/test-arc-native-api.el` (create)

**Interfaces:**
- Produces: `defcustom arc-session-providers` (nil default), with config key `:providers`. Each element is `(NAME :url URL [:key (:file FILE :path (KEY ...))] [:models (ID ...)] [:context N])`.
- Produces: `(arc-native-api-provider NAME)`, which returns the plist `(:name NAME :url URL :key … :models … :context …)` or nil.
- Produces: `(arc-native-api-key PROVIDER)`, which returns the secret string, or nil when the provider has no `:key`. When the file is missing, is not JSON, or lacks the path, it signals `user-error` naming the file and the path, never the value.
- Produces: `(arc-native-api--root-url PROVIDER)`, which returns the URL with a trailing `/v1` removed, for `/props`.

- [ ] **Step 1: Write the failing tests.**
  - `acf-providers-set-their-variable`: `(:providers (("gonk" :url "http://127.0.0.1:8080/v1") ("or" :url "https://x/api/v1" :key (:file "/k.json" :path ("or" "key")) :models ("a/b") :context 32000)))` reads to `arc-session-providers` `equal` to the same list.
  - `acf-a-literal-provider-key-is-refused`: `:key "sk-123"` signals an error whose message contains `:providers` and `:file`, and does not contain `sk-123`.
  - `acf-a-provider-without-url-is-refused`; `acf-an-unknown-provider-key-is-refused` (`:urll`).
  - `ana-a-key-is-read-from-its-json-file`: a temp file `{"or":{"type":"api","key":"SECRET"}}` returns `"SECRET"`.
  - `ana-a-missing-key-names-the-file-not-the-secret`: the path `("or" "nokey")` signals `user-error` whose message contains the file name and `nokey`, and does not contain `SECRET`.
  - `ana-the-root-url-drops-v1`: `"http://h:8080/v1"` becomes `"http://h:8080"`, and `"http://h:8080/v1/"` does too.

- [ ] **Step 2: Run** both suites. Expected: FAIL, unknown key `:providers` and `arc-native-api-key` undefined.

- [ ] **Step 3: Implement.** Add `(:providers . arc-session-providers)` to `arc-config--keys`, and a `:providers` branch to `arc-config--check`. Each entry must be a cons with a non-empty string car and a plist cdr whose keys are only `:url :key :models :context`. `:url` must be a string starting with `http`. `:key` must be a plist with a string `:file` and a non-empty string-list `:path`. `:models` must satisfy `arc-config--string-list-p`. `:context` must be a positive integer. A string `:key` gets its own message: "keep the secret out of config.eld; use :key (:file FILE :path (KEY ...))". Define `arc-session-providers` with a docstring that shows the shape. In `arc-native-api.el`, read the key with `json-parse-buffer :object-type 'plist` and walk `:path` with `intern`ed keywords.

- [ ] **Step 4: Run** both suites, then `bash test/run.sh`. Expected: PASS, then exit 0.

- [ ] **Step 5: Commit** `feat(native): providers in config.eld, and a key source that keeps the secret out`.

---

### Task 2: A fake OpenAI server, and the streaming client

**Files:**
- Create: `test/fake-openai-server.el`
- Modify: `arc-native-api.el`
- Test: `test/test-arc-native-api.el`

**Interfaces:**
- Consumes: `arc-native-api-provider`, `arc-native-api-key`, `arc-native-api--root-url` (Task 1).
- Produces, in `test/fake-openai-server.el` (`(provide 'fake-openai-server)`):
  - `(fake-openai-start SCENARIO)` returns a server handle. It is an in-process `make-network-process :server t :service t` on 127.0.0.1. SCENARIO is a plist:
    ```elisp
    (:replies                      ; one list of steps per POST /v1/chat/completions, in order
     (((:reasoning "hmm") (:text "Hel") (:text "lo")
       (:tool-call 0 "call-1" "read" "{\"pa") (:tool-call 0 nil nil "th\":\"a.el\"}")
       (:usage (:prompt_tokens 10 :completion_tokens 5 :cost 0.001))
       (:split "{\"choices\":[{\"delta\":{\"content\":\"a—b\"}}]}") ; one data line written in two halves, cut inside "—"
       (:pause 0.2)                ; a timer, never a blocking sleep
       (:http 500 "{\"error\":{\"message\":\"boom\"}}") ; answer with this status and body instead
       (:drop)                     ; close the connection without [DONE]
       (:finish "tool_calls")))    ; finish_reason, then data: [DONE]
     :models ("m1" "/x/Qwen.gguf") ; GET /v1/models
     :props (:n_ctx 4096))         ; GET /props, as default_generation_settings.n_ctx
    ```
  - `(fake-openai-url SERVER)` returns `"http://127.0.0.1:PORT/v1"`.
  - `(fake-openai-requests SERVER)` returns each chat request body, parsed to a plist, oldest first.
  - `(fake-openai-stop SERVER)`.
  - `(fake-openai-with (SERVER SCENARIO) &rest BODY)`: a macro that starts the server and binds `arc-session-providers` to `(("fake" :url URL))`. It also binds a temp `arc-session-directory`, a temp project directory `fake-openai-project` and `arc-session-events-functions` to nil, inside `arc-test-with-temp-db`. It stops the server and deletes the temp directories after BODY.
- Produces, in `arc-native-api.el`:
  - `(cl-defun arc-native-api-chat (provider body &key on-text on-reasoning on-done on-error))` returns the curl process. BODY is a plist for `json-serialize`, sent with `stream: true`. ON-TEXT and ON-REASONING get each delta string. Reasoning comes from `delta.reasoning` (OpenRouter) or `delta.reasoning_content` (llama.cpp). ON-DONE gets one reply plist: `(:content TEXT :reasoning TEXT :tool-calls ((:id ID :name NAME :arguments STRING) ...) :finish REASON :usage PLIST-OR-NIL)`. Tool calls are assembled by `index` across deltas. A missing id becomes `call_N`. ON-ERROR gets `(:code CODE :message MESSAGE :partial REPLY)`. CODE is the HTTP status or `curl`. MESSAGE is the body's `error.message` when present. PARTIAL is what arrived before the failure. Exactly one of ON-DONE and ON-ERROR is called, and neither is called after `delete-process`.
  - `(arc-native-api-models PROVIDER CALLBACK)` calls CALLBACK with a list of id strings, or nil on failure. A provider with `:models` answers with them, without a request. Absolute-path ids become their `file-name-base`, as the Rulings say.
  - `(arc-native-api-context PROVIDER CALLBACK)` calls CALLBACK with the window in tokens or nil. It uses `:context` if set, else `GET ROOT/props` (`default_generation_settings.n_ctx`, else the top-level `n_ctx`).

- [ ] **Step 1: Write the failing tests** in `test/test-arc-native-api.el`. Each uses `fake-openai-with` and `arc-test-wait-until`.
  - `ana-text-and-reasoning-stream-in-order`: replies `(:reasoning "r1") (:text "He") (:text "llo") (:finish "stop")`. ON-TEXT gets `"He"` then `"llo"`, ON-REASONING `"r1"`, and ON-DONE's `:content` is `"Hello"` with `:finish` `"stop"`.
  - `ana-a-tool-call-is-assembled-across-deltas`: the two `:tool-call` steps above give `:tool-calls` `((:id "call-1" :name "read" :arguments "{\"path\":\"a.el\"}"))`.
  - `ana-a-character-split-across-chunks-decodes`: the `:split` step gives `:content` `"a—b"`.
  - `ana-usage-is-returned`: `:usage` comes back with `:cost` `0.001`.
  - `ana-the-request-carries-auth-and-stream`: with a provider `:key` file, the fake records `Authorization: Bearer SECRET`. The body has `:stream t` and `:stream_options (:include_usage t)`.
  - `ana-an-http-error-calls-on-error-with-the-message`: `(:http 500 …)` gives `:code 500 :message "boom"`, and ON-DONE is not called.
  - `ana-a-dropped-stream-is-an-error-with-the-partial`: `(:text "par") (:drop)` gives ON-ERROR with `:partial` whose `:content` is `"par"`.
  - `ana-a-refused-connection-is-an-error`: a provider URL on a closed port gives ON-ERROR with `:code` `curl`.
  - `ana-deleting-the-process-calls-nothing`: `(:pause 1) (:text "x") (:finish "stop")`; `delete-process` on the returned process; after 1.5 s neither callback has run.
  - `ana-models-come-from-the-server-and-paths-shorten`: `:models ("m1" "/x/Qwen.gguf")` gives `("m1" "Qwen")`. `ana-configured-models-need-no-request`: the fake records no `/models` request.
  - `ana-the-context-comes-from-props`: `:props (:n_ctx 4096)` gives 4096. `ana-a-configured-context-wins`: `:context 32000` gives 32000.

- [ ] **Step 2: Run** the suite. Expected: FAIL, `fake-openai-start` and `arc-native-api-chat` undefined.

- [ ] **Step 3: Write `test/fake-openai-server.el`.** It parses each HTTP request from the accumulated bytes, using `Content-Length`. It answers chat requests with `HTTP/1.1 200`, `Content-Type: text/event-stream` and `Connection: close`, and writes each step as `data: {"choices":[{"index":0,"delta":…,"finish_reason":…}]}\n\n`. Steps run on a chain of `run-at-time` timers, so the test's Emacs never blocks. A scenario without `:props` or `:models` answers those paths with 404, as does any other path. Replies beyond the scripted ones answer `(:text "ok") (:finish "stop")`.

- [ ] **Step 4: Implement the client.** Use `plz 'post` with `:as 'string`, `:then`, `:else`, `:noquery t`, no `:timeout` (a turn runs as long as it runs), and a `:filter`. The filter inserts the chunk at the process mark in the process buffer, as plz's default does. Once the header block ends, it decodes and handles each complete `data:` line after a marker kept in a buffer-local variable. Bytes are decoded as UTF-8 only per complete line. `data: [DONE]` ends nothing by itself: `:then` calls ON-DONE. `:else` turns the `plz-error` into ON-ERROR. The file commentary explains why ARC parses the events itself.

- [ ] **Step 5: Run** the suite, then `bash test/run.sh`. Expected: PASS, then exit 0.

- [ ] **Step 6: Commit** `feat(native): a streaming chat-completions client on plz, and a fake server`.

---

### Task 3: The backend, and a turn without tools

**Files:**
- Create: `arc-native.el`
- Test: `test/test-arc-native.el` (create)

**Interfaces:**
- Consumes: `arc-native-api-chat`, `arc-native-api-context`, `arc-native-api-provider` (Tasks 1 and 2).
- Produces: `(cl-defstruct arc-native-backend name)` and its constructor `make-arc-native-backend`.
- Produces: methods for `arc-backend-name`, `start`, `prompt`, `cancel`, `answer`, `stop`, `mode`, `set-mode`, `set-model` and `set-config-option`. `steer` and `resume` come in Tasks 6 and 7; until then the defaults apply.
- Produces, set at start in the public slots:
  - `modes` is `(:currentModeId ID :availableModes [(:id "ask" :name "Ask" :description …) (:id "edit" :name "Edit" …) (:id "auto" :name "Auto" …)])`. ID is the provider's entry in `arc-session-default-modes`, else `"ask"`.
  - `config-options` holds two `select` options. The first is `(:id "model" :name "Model" :category "model" :type "select" :currentValue MODEL :options [(:value ID :name ID) ...])`, from the provider's `:models` or the agent cache. The second is `(:id "thinking" :name "Thinking" :category "thought_level" :type "select" :currentValue "medium" :options [off low medium high])`, each value with `:name` `Off`, `Low`, `Medium` or `High`.
  - `model` and `backend-id`, which is the session id.
- Produces: `(arc-native--state S KEY)` and `(arc-native--put S KEY VALUE)`, which read and write the backend's own keys in `state`: `:messages` (the API messages, oldest first, the system message first), `:request` (the curl process), `:window`, `:turn` (non-nil while a turn runs) and `:steer`, `:always` and `:tool-process`, which later tasks add.
- Produces: `(arc-native--request-body S MESSAGES TOOLS)`, which returns the plist sent. It holds `:model`, `:messages`, `:tools` (left out when empty), `:stream t`, `:stream_options (:include_usage t)`, `:usage (:include t)`, and the thinking fields from the Rulings.
- Produces: `(arc-native--send S)`, which runs one model request for the current turn. Tasks 6, 8 and 9 extend what happens around it.

- [ ] **Step 1: Write the failing tests.** Each starts a session with `(arc-session-create (make-arc-native-backend :name "fake") fake-openai-project "t")`, then calls `arc-backend-start` and `arc-session-send`.
  - `anl-start-is-idle-with-modes-model-and-thinking`: after start, the status is `idle`. `arc-backend-mode` is `"ask"`. `arc-session-set-thought-level` has a `thought_level` option to find. `backend-id` equals the session id. No request was made.
  - `anl-a-default-mode-applies`: with `arc-session-default-modes` `(("fake" . "edit"))`, the mode is `"edit"`.
  - `anl-a-reply-streams-into-agent-and-thought-entries`: replies `(:reasoning "think") (:text "Hi") (:text " there") (:finish "stop")`. The entries are `user`, `thought` `"think"` and `agent` `"Hi there"`, and the status ends `idle` with `stop-reason` `"end_turn"`.
  - `anl-the-request-holds-system-user-and-thinking`: the recorded body's first message has role `"system"`, the last is `(:role "user" :content "hello")`, and there is `:chat_template_kwargs (:enable_thinking t)` and `:reasoning (:effort "medium")`.
  - `anl-thinking-off-maps-to-both-dialects`: `arc-session-set-thought-level` `"off"` gives `:enable_thinking :false` and `:reasoning (:enabled :false)` in the next body. THEN is called, and `info-changed` runs.
  - `anl-set-mode-applies-at-once-and-says-mode`: `arc-session-set-mode` `"auto"` sets `:currentModeId`, runs `info-changed` with ENTRY `mode`, and calls THEN.
  - `anl-set-model-changes-the-next-request`: `arc-session-set-config-option` `"model"` `"m2"` updates `model` and the option's `:currentValue`, and the next body has `:model "m2"`.
  - `anl-usage-fills-used-size-and-cost`: two turns with usage `(:prompt_tokens 100 :completion_tokens 20 :cost 0.001)` then `(:prompt_tokens 200 :completion_tokens 30 :cost 0.002)`. `arc-session-usage-summary` gives `:used 230`, `:size 8192` and `:cost 0.003`.
  - `anl-a-refused-connection-ends-the-turn-idle` (Review Focus 4): with a closed port, a `notice` entry has `:error` and text naming the failure, the status is `idle`, `stop-reason` is `"error"`, and the session is not `failed`. A second prompt then reaches a working server: rebind the provider URL and check the server records the request.
  - `anl-a-dropped-stream-keeps-the-partial-reply` (Review Focus 4): `(:text "par") (:drop)`. The `agent` entry reads `"par"`, the next request's messages hold `(:role "assistant" :content "par")`, and the status is `idle`.
  - `anl-cancel-mid-stream-keeps-partial-text`: `(:text "par") (:pause 2) (:text "t") (:finish "stop")`. `arc-session-cancel` after `"par"` arrives leaves the status `idle`, `stop-reason` `"cancelled"`, and the messages end with an assistant `"par"`. The curl process is dead.
  - `anl-no-model-fails-with-a-notice`: a provider with no `:models`, an empty agent cache and a nil `model` makes start set `failed` with a notice naming the provider.

- [ ] **Step 2: Run** the suite. Expected: FAIL, `make-arc-native-backend` undefined.

- [ ] **Step 3: Implement.**
  - Start calls `arc-session-startup-step` `(:ready t)` and then `(arc-session-turn-ended s nil)`, as `arc-acp--ready` does, so prompts queued while it was starting are sent. It also asks `arc-native-api-context` for the window (default 8192) and stores it under `:window`. The system message is a placeholder string until Task 8.
  - A prompt appends the user message, sets `:turn`, and calls `arc-native--send`.
  - The first text or reasoning delta of a reply adds an entry, and later deltas `arc-session-update-entry` it. A reply that ends with no tool calls appends the assistant message, clears `:turn`, and calls `arc-session-turn-ended` `"end_turn"`.
  - An error appends the partial text, if any, as an assistant message. It adds a `notice` with `:text` "The model request failed: MESSAGE" and `:error (:code :message)`, then calls `arc-session-turn-ended` `"error"`.
  - Cancel calls `arc-native--abort` and then `arc-session-turn-ended` `"cancelled"`, and only when `:turn` is set. Stop calls `arc-native--abort` only, because `arc-session-end` sets `done`. `arc-native--abort` deletes the request process, keeps the partial reply as an assistant message, and clears `:turn`.
  - Usage merges into the `usage` slot and runs `arc-session-info-changed`.

- [ ] **Step 4: Run** the suite, then `bash test/run.sh`. Expected: PASS, then exit 0.

- [ ] **Step 5: Commit** `feat(native): a session backend that streams a model's reply`.

---

### Task 4: Choosing a native agent, model lists, and the model column

**Files:**
- Modify: `arc-session.el:146-151` (`arc-session-make-backend`), `arc-session.el:534-563` (`arc-session-save`), `arc-session.el:730-750` (`arc-session-load-stored`)
- Modify: `arc-db.el:126` (schema version 7 and its docstring), `arc-db.el:258-287` (`arc--migrate-db`)
- Modify: `arc-sessions.el:49-55` (`arc-session--choose-backend`), `arc-sessions.el:88-110` (`arc-session--installed-p`, `arc-session--pick-agent`), `arc-sessions.el:139-142` (the not-on-PATH error), and a new idle timer at the end of its "Agents and their models" section
- Modify: `arc-native.el` (`arc-native-refresh-models`; the start of every session calls it)
- Test: `test/test-arc-migration.el`, `test/test-arc-session-store.el`, `test/test-arc-sessions.el`, `test/test-arc-native.el`

**Interfaces:**
- Consumes: `arc-native-api-models` (Task 2), `make-arc-native-backend` (Task 3).
- Produces: `arc-session-make-backend` returns an `arc-native-backend` for a name in `arc-session-providers`, which is checked before `arc-session-backends`.
- Produces: `arc-session--installed-p` is non-nil for a configured provider.
- Produces: `(arc-native-refresh-models &optional NAME)` fetches every provider's list, or NAME's, and writes each with `arc-session--agents-put :models` under the provider name. It returns at once, and a failed fetch leaves that provider's cached list alone.
- Produces: the `sessions` table gains `model TEXT`. `arc-session-save` writes `(arc-session-model s)`, and `arc-session-load-stored` restores it.

- [ ] **Step 1: Write the failing tests.**
  - `am-a-v6-database-gains-the-model-column`: drop nothing and set `user_version` to 6. After `arc--migrate-db`, `arc--column-exists-p db "sessions" "model"` is true and the version is 7. Update `am-a-v5-database-gains-the-sessions-table`'s expected column list to end in `"model"`.
  - `ass-the-model-survives-the-store`: a session with model `"m1"` is saved, cleared and loaded, and `arc-session-model` is `"m1"`.
  - `asn-a-provider-makes-a-native-backend`: with `arc-session-providers` `(("gonk" :url "http://x/v1"))`, `(arc-session-make-backend "gonk")` is an `arc-native-backend` named `"gonk"`, and `arc-session--installed-p "gonk"` is non-nil with no `gonk` program on `PATH`.
  - `asn-the-picker-offers-provider-models-without-default`: with the cache holding `("gonk" "qwen")`, the picker's choices include `"gonk · qwen"` and not `"gonk · default"`. Stub `completing-read` to capture the collection.
  - `asn-choose-backend-offers-providers`: the `completing-read` collection of `arc-session--choose-backend` with ASK contains `"gonk"`.
  - `anl-refresh-writes-the-cache-in-the-background`: with a fake whose `:models` is `("m1")`, `arc-native-refresh-models` returns before the cache changes. `arc-test-wait-until` then sees `(plist-get (arc-session--agents) :models)` contain `("fake" "m1")`.
  - `anl-a-failed-refresh-keeps-the-cache`: a closed port leaves a cached `("fake" "old")` unchanged.
  - `anl-starting-a-session-refreshes-the-models`: after `arc-backend-start`, the fake records a `/v1/models` request.

- [ ] **Step 2: Run** the four suites. Expected: FAIL.

- [ ] **Step 3: Implement.** Use `arc--ensure-column db "sessions" "model" "TEXT"` after the `CREATE TABLE`. `arc-session-make-backend` calls `(require 'arc-native)` and `(make-arc-native-backend :name name)` for a provider, with a `declare-function`. The picker loops over `arc-session-backends` for ACP agents (default plus cached models), then over `arc-session-providers` (cached models only, else the provider's `:models`). The not-on-PATH error is kept for ACP names. In `arc-sessions.el`, add `(require 'arc-native)` and `(run-with-idle-timer 2 nil #'arc-native-refresh-models)` at load.

- [ ] **Step 4: Run** the four suites, then `bash test/run.sh`. Expected: PASS, then exit 0.

- [ ] **Step 5: Commit** `feat(sessions): pick a provider and model, with model lists fetched in the background`.

---

### Task 5: The six tools

**Files:**
- Create: `arc-native-tools.el`
- Test: `test/test-arc-native-tools.el` (create)

**Interfaces:**
- Consumes: `arc-acp-fs-read` and `arc-acp-fs-write` (`arc-acp-fs.el:93`, `:179`), and `arc-session-project`.
- Produces: `arc-native-tools-definitions`, a function of no arguments that returns the vector of six OpenAI tool plists, `(:type "function" :function (:name :description :parameters JSON-SCHEMA))`. The arguments are:
  - `read`: `path`, optional `offset` (1-based line) and `limit`.
  - `write`: `path` and `content`.
  - `edit`: `path`, `old_string` and `new_string`.
  - `shell`: `command` and optional `timeout` in seconds.
  - `grep`: `pattern`, optional `path` and `glob`.
  - `find`: `glob` and optional `path`.
- Produces: `(arc-native-tools-resolve SESSION PATH)` returns an absolute file name; a relative PATH is taken from the project.
- Produces: `(arc-native-tools-outside-p SESSION FILE)` is non-nil when `file-truename` of FILE is not under `file-truename` of the project. For a file that does not exist yet, the check uses its nearest existing parent.
- Produces: `(arc-native-tools-paths TOOL ARGS)` returns the paths the call touches. `grep` and `find` without `path` give the project, and `shell` gives none.
- Produces: `(arc-native-tools-asks-p TOOL MODE OUTSIDE)` returns non-nil when the call must ask.
- Produces: `(arc-native-tools-entry TOOL ARGS SESSION)` returns the tool entry's fields `(:title :kind :rawInput :locations)`. `:rawInput` is ARGS.
- Produces: `(arc-native-tools-run SESSION TOOL ARGS LIMIT DONE)` returns a process for `shell`, `grep` and `find`, else nil. It calls DONE once with `(:text STRING :failed BOOL :content ITEMS)`. ITEMS are ACP content items: `edit` and `write` give a `diff` item `(:type "diff" :path :oldText :newText)`, and the others give `(:type "content" :content (:type "text" :text TEXT))`. LIMIT is the most characters TEXT may hold.
- Produces: `(arc-native-tools-cut TEXT LIMIT)` returns TEXT when it fits. Otherwise it keeps the first and last LIMIT/2 characters around the line `[... N characters cut ...]`.
- Produces: `defcustom arc-native-tools-shell-timeout`, 120 seconds, and `defvar arc-native-tools-rg-program` `"rg"`.

The permission table is exactly the spec's. `arc-native-tools-asks-p` returns:

| TOOL | `ask` | `edit` | `auto` | OUTSIDE non-nil |
|---|---|---|---|---|
| `read` `grep` `find` | nil | nil | nil | t |
| `write` `edit` | t | nil | nil | t |
| `shell` | t | t | nil | t |
| any `crew_*` | nil | nil | nil | nil |

- [ ] **Step 1: Write the failing tests.** Use a temp project and an `arc-session` on an `arc-test-backend`.
  - `ant-the-permission-table`: every cell of the table above, as a `dolist` over `(TOOL MODE OUTSIDE EXPECTED)` rows.
  - `ant-a-symlink-out-of-the-project-is-outside` (Review Focus 2): `project/link` pointing to a temp dir outside is outside, and so is `link/x`.
  - `ant-dotdot-out-of-the-project-is-outside` (Review Focus 2): `"../other/x"` and an absolute path under the project's parent are outside. `"src/../a.el"` is inside.
  - `ant-a-new-file-inside-is-inside`: `"new/dir/f.el"`, which does not exist yet, is inside.
  - `ant-read-numbers-lines-and-honours-a-range`: a file `"a\nb\nc\n"` with `offset` 2 and `limit` 1 gives text containing `"2\tb"` and not `"a"`.
  - `ant-read-sees-an-unsaved-buffer`: a visiting buffer edited and not saved is what `read` returns.
  - `ant-read-of-a-missing-file-fails`: `:failed t`, and the text names the path.
  - `ant-read-of-a-binary-file-says-so`: a file holding a NUL byte gives `:failed t` with text containing `binary`.
  - `ant-edit-replaces-one-exact-string`: the file changes, and `:content` is a `diff` item with the old and new text.
  - `ant-edit-fails-when-absent` and `ant-edit-fails-when-not-unique`: `:failed t`. The second's text says the string occurs 2 times. The file is unchanged.
  - `ant-edit-goes-through-a-visiting-buffer`: with the file visited and unmodified, the buffer shows the new text and is unmodified afterwards.
  - `ant-a-write-over-unsaved-edits-raises-a-conflict`: the buffer is modified. `write` adds a `conflict` entry, the session goes `needs-you`, and DONE has not been called. `arc-session-resolve-conflict` with `keep` calls DONE with `:failed t`.
  - `ant-shell-returns-output-and-exit-code`: `"echo hi; exit 3"` gives text containing `hi` and `exit code 3`, with `:failed t`.
  - `ant-shell-times-out`: `"sleep 5"` with `timeout` 1 gives `:failed t` and text containing `timed out after 1`, and the process is dead.
  - `ant-shell-runs-in-the-project`: `"pwd"` prints the project.
  - `ant-grep-finds-with-and-without-ripgrep`: run once as is (skip when `rg` is absent) and once with `arc-native-tools-rg-program` bound to nil. Both find `"needle"` in `a.el` and report `a.el:1:`.
  - `ant-find-matches-a-glob`: `"*.el"` lists `a.el` and not `b.txt`, with and without `rg`.
  - `ant-output-is-cut-keeping-start-and-end`: a text of 1000 `x`s, then `END`, cut to 100, starts with `x`, ends with `END`, contains `characters cut`, and is at most 100 plus the note's length.
  - `ant-tool-output-is-cut-to-the-limit`: `shell` `"seq 1 100000"` with LIMIT 200 gives text that contains `"1\n"`, `"100000"` and `characters cut`.

- [ ] **Step 2: Run** the suite. Expected: FAIL.

- [ ] **Step 3: Implement.**
  - `read`, `write` and `edit` call `arc-acp-fs-read` and `arc-acp-fs-write` with a resolved `:path`. The test for a missing path is the tool's own, so `arc-acp-fs-resolve` is not used. A `jsonrpc-error` becomes `:failed t` with its message. `write` and `edit` report DONE from the `arc-acp-fs-write` REPLY callback.
  - `shell` runs `(make-process :command (list shell-file-name shell-command-switch COMMAND) :connection-type 'pipe :noquery t)` with `default-directory` at the project, stderr merged. A timer deletes the process at the timeout.
  - `grep` runs `rg --line-number --no-heading --color never -e PATTERN [-g GLOB] PATH` when `(executable-find arc-native-tools-rg-program)` finds it, else `grep -rnE -e PATTERN [--include=GLOB] PATH`.
  - `find` runs `rg --files -g GLOB PATH`, else filters `directory-files-recursively` with `wildcard-to-regexp`. A glob with no `/` matches the file name, and one with `/` matches the relative path.
  - Paths in the output are made relative to the project.

- [ ] **Step 4: Run** the suite, then `bash test/run.sh`. Expected: PASS, then exit 0.

- [ ] **Step 5: Commit** `feat(native): read, write, edit, shell, grep and find`.

---

### Task 6: Tool calls in the turn: permissions, cancel and steering

**Files:**
- Modify: `arc-native.el`
- Test: `test/test-arc-native.el`

**Interfaces:**
- Consumes: everything Task 5 produces; `arc-session-request-permission`, `arc-session-answer` and `arc-session-pending-conflicts` (`arc-session.el`).
- Produces: `arc-backend-steer` for `arc-native-backend`, which returns t.
- Produces: `arc-backend-answer` for `arc-native-backend`. REQUEST is `(:call CALL :outside BOOL)`, and CHOICE `always` adds the tool name to `:always`.
- Produces: permission options `[(:optionId "allow" :name "Allow" :kind "allow_once") (:optionId "always" :name "Always allow" :kind "allow_always") (:optionId "deny" :name "Deny" :kind "reject_once")]`. The `always` option is left out when OUTSIDE.
- Produces: `(arc-native--run-calls S CALLS)`, which runs CALLS in order and then calls `arc-native--send`. Task 10 adds crew tools to the same dispatch.

- [ ] **Step 1: Write the failing tests.** Each scripts two or more replies. The first ends with tool calls and the next with text.
  - `anl-a-read-runs-without-asking-and-continues`: the call `read {"path":"a.el"}` in `ask` mode. A `tool` entry goes `pending`, then `in_progress`, then `completed`, with `:kind "read"` and `:rawInput (:path "a.el")`. The second request's messages hold the assistant's `tool_calls` and `(:role "tool" :tool_call_id "call-1" :content …)` with the file text. The turn ends `idle`.
  - `anl-an-edit-in-ask-mode-asks`: the session goes `needs-you`, and the permission entry has the three options and `:toolCall` with `:kind "edit"`. `arc-session-answer` `allow` runs it, and the tool entry has a `diff` item.
  - `anl-a-denied-call-tells-the-model`: `deny` makes the tool result say "denied by the user". The file is unchanged and the turn continues.
  - `anl-always-allows-that-tool-for-the-session`: `always` on the first `edit`. A second `edit` in a later reply does not ask, and a `shell` call still asks.
  - `anl-edit-mode-edits-but-shell-asks` and `anl-auto-mode-asks-nothing-inside`.
  - `anl-outside-the-project-asks-in-auto-without-always`: in `auto`, `read {"path":"/tmp/…"}` asks, and the options have no `allow_always`.
  - `anl-malformed-tool-arguments-become-an-error-result` (Review Focus 3): the arguments `"{\"path\":"` give a `failed` tool entry. The tool message says the arguments are not valid JSON, the next request is sent, and the status ends `idle`.
  - `anl-an-unknown-tool-becomes-an-error-result` (Review Focus 3): the name `"browse"` gives a `failed` entry and a result naming the known tools.
  - `anl-cancel-adds-cancelled-results`: a reply asks for two `shell` calls in `auto`. The first is `"sleep 5"`. Cancel while it runs leaves both calls with tool messages `"cancelled by the user"`, the shell process dead, the status `idle` and `stop-reason` `"cancelled"`. A new prompt's request is accepted: check that every `tool_calls` id in it has a `tool` message.
  - `anl-cancel-at-a-permission-prompt-ends-the-turn`: `arc-session-cancel` while `needs-you` leaves the permission entry `:answer deny`, the call's result `"cancelled by the user"`, and the status `idle`.
  - `anl-steer-during-a-stream-arrives-before-the-next-request`: `arc-session-steer` `"use b.el"` while reply 1 streams. Request 2's messages end with the tool results and then `(:role "user" :content "use b.el")`.
  - `anl-steer-during-the-last-reply-runs-another-request`: steer while a reply with no tool calls streams. The turn does not end. A further request carries the steer text, and the turn ends after its reply.
  - `anl-steer-waits-for-a-running-tool`: steer while `shell` `"sleep 0.5"` runs. The tool completes with its real output, and the steer text follows its result.
  - `anl-steer-at-a-permission-prompt-denies-then-delivers`: the pending call's result is "denied by the user", and the steer text follows it in the next request.
  - `anl-ending-mid-shell-kills-it-and-stays-done` (Review Focus 5): `arc-session-end` while `"sleep 5"` runs. The process is dead, the status is `done`, and after 0.5 s it is still `done`, with no new request and the queue unsent.

- [ ] **Step 2: Run** the suite. Expected: FAIL.

- [ ] **Step 3: Implement.**
  - Each call adds its `tool` entry `pending` from `arc-native-tools-entry`. It is checked against `arc-native-tools-asks-p` with the current mode, `:always` and OUTSIDE (any path from `arc-native-tools-paths` outside). An allowed call is set `in_progress` and run. Its DONE appends the tool message, updates the entry to `completed` or `failed` with `:content`, and runs the next call.
  - Tool output is cut to 25 % of the window (Rulings).
  - Steering appends to `:steer`. Before every request, `:steer` is drained into user messages. A reply with no tool calls continues the loop instead of ending while `:steer` is non-empty. When a permission is open, steer pushes the text first and then calls `(arc-session-answer s 'deny)`.
  - `arc-native--abort` kills `:tool-process`, resolves pending conflicts with `cancelled` (as `arc-acp--cancel-conflicts` does), and gives every call of the last assistant message that has no result a `"cancelled by the user"` result.

- [ ] **Step 4: Run** the suite, then `bash test/run.sh`. Expected: PASS, then exit 0.

- [ ] **Step 5: Commit** `feat(native): tool calls with permissions by mode, cancel and steering`.

---

### Task 7: The message log, and resume

**Files:**
- Modify: `arc-native.el`
- Test: `test/test-arc-native.el`

**Interfaces:**
- Consumes: Tasks 3 and 6.
- Produces: `(arc-native-log-file S)` returns `ARC-SESSION-DIRECTORY/.native/BACKEND-ID.jsonl`.
- Produces: `(arc-native--log S RECORD)` appends RECORD, `(:message MSG)` or `(:compact N :summary TEXT)`, as one JSON line, with `write-region` APPEND, `utf-8-unix` and the directory made first. A failed write adds one notice per session and does not stop the turn.
- Produces: `(arc-native-log-read FILE)` returns `(MESSAGES . HISTORY)`. MESSAGES are every logged message, for the entries. HISTORY is the messages after the compactions are applied, for the model. A malformed line is skipped.
- Produces: `(arc-native--entries MESSAGES)` returns entry plists as Task 3 and 6 make them live: user, agent and thought (when the message has reasoning), and tool with status and content from its result. Each has `:replayed t`.
- Produces: `arc-backend-resume` for `arc-native-backend`.

- [ ] **Step 1: Write the failing tests.**
  - `anr-every-reply-and-result-is-logged-in-turn`: after a turn of user, an assistant tool call, a tool result and an assistant text, the log has four `message` lines in that order. The system message is not logged; it is rebuilt.
  - `anr-the-log-is-written-during-the-turn`: while the second reply is paused, the log already holds the tool result.
  - `anr-resume-rebuilds-entries-as-replayed`: save, clear the registry, `arc-session-load-stored`, and `arc-backend-resume`. The entries are `user`, `tool` (`completed`) and `agent`, each `:replayed t`. The status is `idle`, `stale` is nil, and the model is the stored one.
  - `anr-resume-continues-the-conversation`: a prompt after resume sends a request whose messages are the system message, the logged history and the new user message.
  - `anr-a-log-ending-in-tool-calls-resumes` (Review Focus 1): a log whose last line is an assistant message with `tool_calls` and no results. After resume, the next request has one `tool` message per call, reading "interrupted: Emacs stopped before this tool finished", and the fake accepts it.
  - `anr-a-malformed-line-is-skipped`: a junk line between two messages leaves both messages.
  - `anr-resume-without-a-log-says-so`: a missing log gives a notice, the status `idle`, and an empty history.

- [ ] **Step 2: Run** the suite. Expected: FAIL.

- [ ] **Step 3: Implement.** Log the user message when sent, each assistant message when its reply ends (cancel and error included), each tool message when DONE fires, and each steer message when drained. Resume sets `entries` nil and `stale` t as `arc-acp--load-session` does (`arc-acp.el:417-419`). It adds the rebuilt entries, then clears `stale` when any `user`, `agent`, `tool` or `thought` entry exists, else sets `appended`. It applies the default mode, adds the startup steps `(:resumed ID)` and `(:ready t)`, and ends with `(arc-session-turn-ended s nil)`.

- [ ] **Step 4: Run** the suite, then `bash test/run.sh`. Expected: PASS, then exit 0.

- [ ] **Step 5: Commit** `feat(native): a message log per session, and resume from it`.

---

### Task 8: Instructions, and the window

**Files:**
- Modify: `arc-native.el`, `arc-config.el` (`arc-config--keys` and `arc-config--check`)
- Create: `arc-native-context.el` (the estimate only in this task)
- Test: `test/test-arc-native.el`, `test/test-arc-config.el`, `test/test-arc-native-context.el` (create)

**Interfaces:**
- Produces: `defcustom arc-native-global-instructions` (nil, or a file name), set by the config key `:global-instructions` (a string; checked as a non-empty string).
- Produces: `(arc-native-system-prompt S)` returns the system message text. That is ARC's own prompt (`arc-native--prompt`, a constant the builder words: who the agent is, the six tools, edit rules, the project path), then the global instructions file's text, then the project's `AGENTS.md`, else `CLAUDE.md`, from the project root. Each part is under a heading naming its source. A missing file is skipped without error.
- Produces: `(arc-native-context-estimate X)` returns `(ceiling (length (json-serialize X)) 3)`.
- Produces: `(arc-native--fixed-size S)` returns the estimate of the system message plus the tool definitions.

- [ ] **Step 1: Write the failing tests.**
  - `acf-global-instructions-set-their-variable`.
  - `anl-the-system-prompt-has-arc-global-then-project`: with a global file holding `GLOBAL` and the project's `AGENTS.md` holding `PROJECT`, the system message contains ARC's prompt, `GLOBAL` and `PROJECT` in that order.
  - `anl-agents-md-wins-over-claude-md`: with both present, only the `AGENTS.md` text appears.
  - `anl-missing-instruction-files-are-skipped`.
  - `anl-instructions-that-do-not-fit-stop-the-turn`: with the fake's `:props (:n_ctx 500)` and a 4000-character global file, a prompt makes no chat request. A `notice` with `:error` says the instructions and tools alone need N tokens of a 500-token window, and the status is `idle`.
  - `anl-the-window-comes-from-the-server`: `:props (:n_ctx 4096)` gives `:size 4096` in the usage summary after a turn. With no props, it is 8192.
  - `anx-the-estimate-grows-with-the-text`: the estimate of a 300-character message is at least 100.

- [ ] **Step 2: Run** the three suites. Expected: FAIL.

- [ ] **Step 3: Implement.** Build the system message at start and at resume, never from the log, so an edited `AGENTS.md` applies on the next resume. Check the fixed part before each request.

- [ ] **Step 4: Run** the three suites, then `bash test/run.sh`. Expected: PASS, then exit 0.

- [ ] **Step 5: Commit** `feat(native): ARC's system prompt with the global and project instructions`.

---

### Task 9: Compaction

**Files:**
- Modify: `arc-native-context.el`, `arc-native.el`
- Test: `test/test-arc-native-context.el`, `test/test-arc-native.el`

**Interfaces:**
- Consumes: `arc-native-context-estimate` (Task 8), `arc-native-api-chat` (Task 2), `arc-native--log` (Task 7).
- Produces: `(arc-native-context-split HISTORY)` returns `(OLDER . NEWEST)`. HISTORY excludes the system message. NEWEST starts at the last assistant message, or at the last user message when no assistant message follows it, and runs to the end, so it holds the newest reply with its tool results and any steer messages.
- Produces: `(arc-native-context-pieces MESSAGES LIMIT)` returns MESSAGES split in order into lists whose estimates are each at most LIMIT tokens. A single message over LIMIT is cut with `arc-native-tools-cut` and gets a piece of its own.
- Produces: `(arc-native--compact S THEN)` summarizes OLDER. It makes one request per piece, with no tools, thinking `off`, and the prompt `arc-native--summary-prompt`. That prompt keeps the person's requests, the decisions, the files touched and the open work. With more than one piece, a final request combines the piece summaries. OLDER is then replaced by one user message, "Summary of the earlier conversation:\n\nTEXT". The function logs `(:compact (length OLDER) :summary TEXT)`, adds a `notice` "Compacted N earlier messages into a summary (A → B tokens)", and calls THEN. A failed summary request ends the turn as a provider error does.

The trigger runs before each request, in `arc-native--send`. When the estimate of the system message, tools and history passes 80 % of the window, compact first. When compaction cannot bring it under the window (NEWEST alone is too large), the turn stops with an error notice that names the size.

- [ ] **Step 1: Write the failing tests.**
  - `anx-split-keeps-the-newest-reply-with-its-results`: in `[u1 a1 u2 a2(tool_calls) t1 t2]`, NEWEST is `(a2 t1 t2)`.
  - `anx-split-at-turn-start-keeps-the-user-message`: in `[u1 a1 u2]`, NEWEST is `(u2)`.
  - `anx-split-keeps-a-steer-with-its-reply`: in `[u1 a1(tool_calls) t1 s1]`, NEWEST is `(a1 t1 s1)`.
  - `anx-pieces-each-fit`: 10 messages of about 100 tokens each with LIMIT 250 give pieces whose estimates are each at most 250. Concatenated, they are the input.
  - `anx-an-oversized-message-is-cut-into-its-own-piece`.
  - `anl-a-long-history-is-compacted-before-the-request`: `:props (:n_ctx 2000)` and a history built with turns that read a large file. The fake scripts the summary reply. The request after it has the system message, then the summary user message, then NEWEST. A `notice` mentions `Compacted`, and the log has a `compact` line.
  - `anl-history-bigger-than-the-window-is-summarized-in-pieces`: with 3 pieces, the fake sees 3 summary requests and 1 combining request, each smaller than the window.
  - `anl-the-instructions-are-never-in-a-summary`: no summary request's messages contain the global instructions text.
  - `anr-resume-after-compaction-sends-the-summary`: after compaction and resume, the next request's history starts with the summary, and the replayed entries still show the whole conversation.
  - `anl-a-failed-summary-ends-the-turn-idle`.

- [ ] **Step 2: Run** both suites. Expected: FAIL.

- [ ] **Step 3: Implement.** The summary requests are asynchronous. While they run, `:request` holds the current one, so cancel kills it and steer waits for the next request.

- [ ] **Step 4: Run** both suites, then `bash test/run.sh`. Expected: PASS, then exit 0.

- [ ] **Step 5: Commit** `feat(native): compact the history when it nears the window`.

---

### Task 10: Native crew members

**Files:**
- Modify: `arc-session.el:83-96` (add the slot `crew` to `arc-session`, documented in the struct comment)
- Modify: `arc-crew.el:751-753` (`arc-crew--start-member` sets `(arc-session-crew session)` to `(cons member root)`)
- Modify: `arc-native.el`
- Test: `test/test-arc-crew.el`, `test/test-arc-native-crew.el` (create)

**Interfaces:**
- Consumes: `arc-crew--mcp-call (actor root params)` (`arc-crew-rpc.el:438`), where PARAMS is the alist `((name . "crew_x") (arguments . ALIST))`; `arc-crew--mcp-tools` (`arc-crew-rpc.el`), plists `(:name :description :inputSchema)`; `arc-crew-rpc-heard-function`, which `arc-crew--mcp-call` fires itself.
- Produces: `arc-session-crew`, `(MEMBER . ROOT)` or nil.
- Produces: for a session with `crew` set and `(featurep 'arc-crew-rpc)`, the request's `:tools` also hold each crew tool as `(:type "function" :function (:name NAME :description D :parameters SCHEMA))`. A `crew_*` call parses its arguments with `json-parse-string :object-type 'alist`, calls `arc-crew--mcp-call` with the slot's MEMBER and ROOT, and turns `:isError` into a `failed` entry. The result text is the result's first content item's `:text`.

- [ ] **Step 1: Write the failing tests.**
  - `crew-start-sets-the-crew-slot`, in `test/test-arc-crew.el` with its `crew-main-test--with` macro: after `arc-crew--start-member`, `(arc-session-crew session)` is `(MEMBER . ROOT)`.
  - `anc-a-native-member-calls-crew-tools-in-process`: the test requires `arc-crew-rpc`, binds `arc-crew-directory` to a temp dir and `arc-crew-rpc-heard-function` to a recorder, and sets the session's `crew` slot. The fake scripts a call `crew_list {}` and then `(:text "done")`. The recorder got `(MEMBER ROOT nil)`. The tool entry is `completed`, request 2's tool message parses as JSON, and the first request's `:tools` names include `crew_list`.
  - `anc-a-crew-error-is-a-failed-entry`: `crew_show {"id":"nope"}` gives a `failed` entry, and the tool message carries the crew's error text.
  - `anc-no-crew-slot-means-no-crew-tools`: the request's `:tools` names are exactly the six.
  - `anc-crew-tools-never-ask`: in `ask` mode no permission entry appears.
  - `anc-usage-feeds-the-crew-cost`: after a turn with usage `:cost 0.004`, `(plist-get (arc-session-usage-summary s) :cost)` is `0.004`, which `arc-crew--item-closed` reads.

- [ ] **Step 2: Run** both suites. Expected: FAIL.

- [ ] **Step 3: Implement.** Use `declare-function` for `arc-crew--mcp-call` and `(defvar arc-crew--mcp-tools)` in `arc-native.el`. Do not `require` the crew.

- [ ] **Step 4: Run** both suites, then `bash test/run.sh`. Expected: PASS, then exit 0. The byte-compile gate must show that `arc-native.el` compiles without the crew loaded.

- [ ] **Step 5: Commit** `feat(crew): native members call the crew tools in process`.

---

### Task 11: Native scenarios in the chat goldens

**Files:**
- Modify: `test/arc-chat-parity.el`
- Create: `test/fixtures/chat/native-message.eld`, `native-tools.eld`, `native-edit-diff.eld`, `native-permission.eld`, and their goldens in `test/golden/chat/`
- Modify: `test/test-arc-chat-parity.el`

**Interfaces:**
- Consumes: `fake-openai-start` (Task 2), `make-arc-native-backend` (Task 3).
- Produces: a scenario key `:native t`. Such a scenario is a `fake-openai-server` scenario plus `:prompt` and the parity keys. `arc-chat-parity-arc` plays it against a fake server with a provider named `"fake"`, so the prompt reads `Fake>` as in the ACP goldens. For `native-permission` it answers with `arc-chat-allow`, as for `permission`.
- Produces: `(arc-chat-parity-turn VALUE)` returns the part of a normalized value's `:text` from the end-of-prompt marker to the last prompt, with its faces shifted to start at 0.

- [ ] **Step 1: Write the scenarios and the failing tests.**
  - The fixtures:
    - `native-message` streams the three text chunks of `message.eld` as one reply.
    - `native-tools` reads a file and then answers.
    - `native-edit-diff` edits `src/main.el` from `;;; main.el\n(provide 'main)\n` to `(provide 'core)` in `auto` mode, then says `Edited.`
    - `native-permission` asks for `shell` in `ask` mode.
  - Add the four names to `arc-chat-parity-scenarios`, which gives `atcp-arc-matches-golden/native-*`.
  - `atcp-native-draws-a-reply-as-acp-does`: `(arc-chat-parity-turn (arc-chat-parity-arc "native-message"))` and the same for the `message` golden have `equal` text and faces.
  - `atcp-native-draws-an-edit-diff-as-acp-does`: the diff block's lines and faces in `native-edit-diff` equal those in the `edit-diff` golden. Compare from the first `diff` face to the end of the block.

- [ ] **Step 2: Run** `test/test-arc-chat-parity.el`. Expected: FAIL, no goldens for `native-*`.

- [ ] **Step 3: Write the goldens** with `arc-chat-parity-write-goldens`. Then check with `git diff --stat test/golden/chat/` that no existing golden changed. Read each new golden: the text must show the reply, the tool block and the permission as the ACP goldens do.

- [ ] **Step 4: Run** the suite, then `bash test/run.sh`. Expected: PASS, then exit 0. If a cross-check fails, `arc-native.el`'s entry shapes are what to fix, never `arc-chat.el`.

- [ ] **Step 5: Commit** `test(chat): native scenarios in the chat goldens`.

---

### Task 12: The live test, the README, and Scott's configuration

**Files:**
- Modify: `test/test-arc-agents-live.el`
- Modify: `README.org`, the "Configuration" subsection of "Sessions" (`README.org:183-210`)
- Modify: `docs/2026-11-29-next-steps.md` (status: native loop part 1 done)
- Outside the repository, not committed: `~/.config/arc/config.eld`

**Interfaces:** none new.

- [ ] **Step 1: Write the opt-in test** `alive-gonk-reads-and-edits`. It skips unless `ARC_LIVE_AGENTS=1` is set and `GET http://127.0.0.1:8080/v1/models` answers within 2 seconds. In a temp project holding `notes.txt` with `colour: red`, it starts a session on provider `("gonk" :url "http://127.0.0.1:8080/v1")` in `auto` mode, with the first model from the server. It sends "Read notes.txt, then change red to blue in it with the edit tool. Reply done." It waits up to 300 seconds for `idle`, then expects `notes.txt` to contain `blue`, a `completed` tool entry of kind `edit`, and no `notice` with `:error`.

- [ ] **Step 2: Run** `ARC_LIVE_AGENTS=1 ARC_CONFIG=/nonexistent emacs -Q -batch -L . --eval "(progn (require 'package) (package-initialize))" -l test/test-arc-agents-live.el --eval '(ert-run-tests-batch-and-exit "alive-gonk")'` on rafik. Expected: PASS. Record the output, the request that llama.cpp accepted with both thinking fields, and the time taken in the task report. If llama.cpp refuses a field, stop and report: the Rulings' choice of sending both dialects is then wrong.

- [ ] **Step 3: Write the README.** Document the keys `:providers` and `:global-instructions` with this example and its explanation: the key source, `:models`, `:context`, the window fallback, and that a model is picked with `C-u M-x arc-session-new`.
  ```elisp
  :providers (("gonk" :url "http://127.0.0.1:8080/v1")
              ("openrouter" :url "https://openrouter.ai/api/v1"
               :key (:file "~/.pi/agent/auth.json" :path ("openrouter" "key"))
               :models ("deepseek/deepseek-v4.1-flash" "openai/gpt-5.4-mini")))
  ```
  Also document the modes Ask, Edit and Auto with the permission table, the rule for paths outside the project, the thinking levels, and where the message log lives. Update the next-steps status table.

- [ ] **Step 4: Scott's configuration.** Add the `:providers` above to `~/.config/arc/config.eld`, with `:global-instructions "~/dotfiles/home/scott/agent-rules.md"`. Check that the file still reads: `emacs -Q -batch -L . --eval "(progn (require 'package) (package-initialize) (require 'arc-config) (print (arc-config-read arc-config-file)))"` prints the providers. Do not commit this file. Say in the report that it was changed.

- [ ] **Step 5: Run** `bash test/run.sh`. Expected: exit 0.

- [ ] **Step 6: Commit** `docs(native): providers, modes and the native loop in the README`.

---

## What this plan does not do

- **Parts 2 to 6 of the spec:** the MCP client and unidex, web access, todo and ask-user-question, subagents, lens and intercom. The native backend ignores `arc-session-mcp-servers` until part 2.
- **Claude through the native loop.** Claude stays on `arc-acp.el`.
- **Choosing or serving Gonk's model**, and removing pi-bolt or `~/.pi/agent`.
- **Changing `arc-session-default-backend`** from `"pi"`.
