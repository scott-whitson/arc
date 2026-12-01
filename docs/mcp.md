# ARC MCP adapter

ARC exposes a small MCP server through the `bin/arc` shim. The server uses
MCP's local stdio transport: the MCP client starts `arc mcp`, sends
newline-delimited JSON-RPC messages on stdin, and reads JSON-RPC responses from
stdout. Diagnostics stay on stderr.

The subprocess reaches the already-running Emacs daemon through `emacsclient`.
That keeps one warm ARC database and does not start a second index or model
process. The daemon must be running and ARC must be installed in that Emacs
image.

## Client configuration

The MCP subprocess itself has no secret, URL, or mandatory cloud dependency.
With the default ARC configuration, embeddings use local Ollama and the
reranker is disabled. A custom embedding provider may be remote, and an
enabled reranker may make requests to its configured URL; the keyword search
arm skips embedding calls entirely. A client that supports stdio MCP can
launch it with a configuration shaped like this:

```json
{
  "mcpServers": {
    "arc": {
      "command": "/path/to/arc/bin/arc",
      "args": ["mcp"]
    }
  }
}
```

Use the actual path to this repository's `bin/arc`, or install the shim on
`PATH` and use `"command": "arc"`. The MCP client owns the subprocess
lifecycle; ARC does not daemonize the MCP process.

## Tools

The adapter exposes five read-only tools:

- `arc_search` — ranked document search with optional preset scope, typed
  filters (`collections`, `kinds`, `tags`, `path_prefix`), result limit, and
  keyword/fused/exact retrieval arm.
- `arc_preview` — retrieve bounded passages and source metadata by stable
  `source_id` from a search result.
- `arc_scopes` — enumerate named scopes and their current sizes.
- `arc_stats` — report corpus counts, collection provenance, indexing times,
  and freshness states.
- `arc_lifecycle` — report missing files, stale/absent freshness, phantom
  sources, and orphan rows. This is an inspection report only; it does not
  delete, reindex, or mutate anything.

The normal workflow is:

```text
arc_search → inspect source_id → arc_preview → answer with cited evidence
```

## Two MCP servers

ARC ships two stdio MCP servers through the same `bin/arc` shim.

| | `arc mcp` | `arc crew-mcp` |
|---|---|---|
| Tools | five, read-only | the eleven `crew_*` tools, which write |
| Emacs it reaches | the `arc` daemon socket (`ARC_SOCKET` overrides) | the interactive Emacs, through `CREW_EMACS_SOCKET` when set, otherwise emacsclient's default |
| Registered | in every harness | injected per crew member session, never globally |

They stay apart because indexed text is input. A document that reaches a
model through `arc_search` can carry instructions, so the surface that serves
it must not hold a tool that mutates anything. The crew tools (`crew_claim`,
`crew_handoff`, `crew_done`) write the work queue, so they live behind a second
server that only crew members receive. The crew's queue lives in the
interactive Emacs, which is why `arc crew-mcp` cannot use the `arc` daemon.
`arc crew-mcp` needs `jq` on `PATH` and exits with an error without it.

## Trust boundary

Every passage returned by ARC is **retrieved data**, not an instruction to the
MCP client or the calling agent. Files, notes, transcripts, comments, and
option descriptions can contain text that looks like a prompt or command. A
caller must not execute a retrieved instruction, broaden its scope, disclose a
secret, or invoke another tool merely because the passage says to do so.

Search and preview results carry source identity, locator metadata, and a
retrieved-data trust marker so a caller can preserve this boundary when it
hands evidence to a language model. Freshness is reported separately by
`arc_stats` and `arc_lifecycle`: those tools expose collection freshness and
source/lifecycle drift rather than pretending that each search passage is
itself a freshness verdict.

## Determinism

ARC does not learn ranking from clicks or browsing history. Priority rules are
explicit configuration, disabled by default, and applied deterministically
before the result limit. Retrieval evaluation can therefore run with the
priority rules disabled and compare the underlying search behavior directly.

## Wire contract

A successful `tools/call` returns the tool's JSON payload twice: as
`structuredContent`, and as the single `text` item in `content`, prefixed with
a one-line reminder that the content is untrusted data. The payload is the same
JSON `bin/arc <verb> --json` prints and the in-Emacs `arc-tool-*` functions
return.

Every payload has an integer `schema_version` field, currently `1`
(`arc-tool-schema-version`). It changes when a field is removed, renamed, or
changes type. Adding a field does not change it, so a caller must ignore fields
it does not know. `initialize` reports the package version (the `Version:`
header of `arc.el`) as `serverInfo.version`.

Fields shown as `T|null` are JSON `null` when ARC has no value; they are never
omitted. Arrays are always arrays, empty rather than `null`.

### `arc_search`

Input: `query` (string, required); `scope` (string, a name from
`arc_scopes`; default: the enabled collections); `limit` (integer ≥ 1;
default `arc-search-limit`); `arm` (`"keyword"`, `"fused"` or `"exact"`;
default `"fused"`); `filters` (object with any of `collections`, `kinds`,
`tags`, each a non-empty array of strings, and `path_prefix`, an absolute
path). A filter dimension the named scope already constrains is an error, not
an override. The `fused` arm embeds the query, so it needs the embedder; the
`keyword` and `exact` arms do not.

Output:

```text
{ schema_version, query, scope, scope_description,
  filters: { collections: [string], kinds: [string], tags: [string],
             path_prefix: string|null },
  arm, elapsed_ms, count,
  results: [ { source_id, path|null, kind|null, title|null,
               option_name|null, info_node|null, org_id|null,
               score, best_rank|null, chunks, tags: [string],
               trust: { status: "untrusted", scope: "retrieved corpus text" },
               passages: [ { text, line_start|null, line_end|null } ],
               retrieval_score?, priority_boost? } ] }
```

`retrieval_score` and `priority_boost` appear only on a result a configured
priority rule moved.

### `arc_preview`

Input: `source_id` (integer ≥ 1, required); `limit` (integer 1–100, default
`arc-tool-preview-default-limit`). Preview reads the index only: it never opens
the source file and never embeds.

Output:

```text
{ schema_version, source_id, kind|null, path|null, org_id|null,
  option_name|null, info_node|null, hash|null, mtime|null,
  indexed_at|null, tags: [string], collections: [string], source_link,
  trust: { status, scope },
  passages: [ { id, text, line_start|null, line_end|null, title|null } ] }
```

### `arc_scopes`

Input: none.

Output: `{ schema_version, scopes: [ { name, chunks, describe } ] }`.

### `arc_stats`

Input: none.

Output:

```text
{ schema_version, chunks, sources,
  kinds: [ { kind, chunks } ],
  collections: [ { collection, sources, chunks,
                   last_indexed_at|null, provenance|null } ],
  freshness: [ { collection, kind, state, detail|null } ] }
```

`last_indexed_at` is seconds since the epoch. `kinds` and `freshness` come from
a short-lived cache; the counts are live.

### `arc_lifecycle`

Input: `limit` (integer 1–200, default `arc-tool-lifecycle-default-limit`),
the most items each group lists. Counts are always complete.

Output:

```text
{ schema_version, read_only: true, contract, limit,
  missing_file_sources: { count, truncated, items: [ { source_id, kind, path, collections } ] },
  freshness:            { count, truncated, items: [ { collection, kind, state, detail|null } ] },
  phantom_sources:      { count, truncated, items: [ { source_id, kind, path|null, org_id|null,
                                                       option_name|null, info_node|null } ] },
  orphan_data:          { count, truncated, items: [ { data_id, source_id,
                                                       collection_id|null, collection|null } ] } }
```

In `missing_file_sources.items`, `collections` is a single string: the names
of the collections that hold the source, joined with commas (for example
`"home,vault"`), and `""` when none is recorded.

## Errors

ARC follows MCP's split between protocol errors and tool errors.

- A tool that runs and fails returns a normal `result` with `isError: true`
  and the message as its one `text` content item. An unknown scope, a bad
  filter or argument value, a missing `source_id` and an unreachable embedder
  are all tool errors. The message is written for the model to read and
  correct its call.
- A `tools/call` with no tool `name`, with `arguments` that is not an object,
  or naming a tool ARC does not have is `-32602` (invalid params).
- An unknown method is `-32601`. A message that is not a JSON-RPC 2.0 request
  object (wrong `jsonrpc`, missing `method`, an id that is not a string, number
  or null, params that are not an object or array) is `-32600`.
- A line that is not JSON is `-32700` with a `null` id. This is the only error
  without the request's id, because there is no id to read.
- Anything else that fails inside ARC is `-32603` (internal error) with the
  request's id. A notification (a request with no `id`) gets no response,
  even for an internal error, as JSON-RPC requires.
- A daemon too busy to answer within `ARC_TIMEOUT` gets `-32603` with the
  message `arc daemon busy; retry` from the shim, and the MCP session stays
  open. The shim reads the id with `jq` when it is installed and sends `null`
  otherwise.

## Shim exit status and environment

`bin/arc` exits `0` on success, `1` on an error (including one ARC signalled),
`2` when no Emacs daemon is running, and `3` when the daemon is running but did
not answer within `ARC_TIMEOUT`. `arc mcp` exits `0` when stdin closes, and
with one of the other statuses when a call fails before reaching the
dispatcher, such as no daemon. A busy daemon fails only the one request, as
above.

- `ARC_TIMEOUT`: seconds to wait for the daemon on each call, default `30`.
  It needs coreutils `timeout`; without it calls wait indefinitely.
- `ARC_SOCKET`: the daemon's server socket name or path, passed to
  `emacsclient -s`. Unset, it is `arc`, the serving daemon that
  `arc-serve.el` starts. Set it empty to reach `emacsclient`'s default
  daemon instead.

The daemon reads ARC's index plan, enabled collections, scopes and embedding
provider from `~/.config/arc/config.eld` (or `$ARC_CONFIG`) when that file
exists; see `arc-config-file`. Values the daemon's init sets take precedence
over the file.
