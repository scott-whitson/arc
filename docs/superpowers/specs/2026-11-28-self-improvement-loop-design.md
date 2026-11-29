# The self-improvement loop: contract, journal, gates

Status: contract settled, class A skeleton built. `arc-loop.el` implements the
candidate, the guardrails, the three gates, the verdict and the journal;
`mutations` is schema version 4; `test/test-arc-loop.el` covers the decision
logic. The gates themselves are exercised by hand with `M-x arc-loop-null-trial`,
because the test gate runs the whole 557-test suite and an arm cache build
measured 156 s. No proposer, no installer.

The loop proposes a change to arc, gates it, keeps it if and only if it improves
a held-out measurement, and records what happened in arc's own database. It is
not a general agent. It is a harness around a fitness function that already
exists.

## The fusion lever, and the held-out split that closed it

After the scope fix, `arc-loop-absent-groups` put all 8 remaining misses in one
class: their sources' chunks are **in the pool**, at fused positions 11 to 127.
Two of the eight rank 1 and 2 in the keyword arm while sitting at fused rank 71
and 127, which looks like a fusion that buries keyword winners under the semantic
arm's mass -- and the sweep agreed, on `dev`:

| config, `dev` | doc nDCG@10 | recall@10 |
|---|---|---|
| shipped `rrf :k 60 :w 2` | 0.5406 | 0.8261 |
| `rrf :k 10 :w 0.5` | 0.5886 | 0.8043 |
| `cc-zscore :w 0.5` | **0.6176** | **0.8696** |

The held-out split refuses all of it:

| config | `dev` nDCG@10 | **`test` nDCG@10** |
|---|---|---|
| shipped `rrf :k 60 :w 2` | 0.5406 | **0.6574** |
| `cc-zscore :w 0.5` | 0.6176 | 0.6526 |
| `rrf :k 60 :w 0.5` | 0.5783 | 0.6292 |
| `rrf :k 10 :w 0.75` | 0.6019 | 0.6181 |
| `rrf :k 10 :w 0.5` | 0.5886 | 0.5919 |
| `cc-minmax :w 0.3` | 0.6028 | 0.5809 |

Every configuration that beats the shipped one on `dev` is worse on `test`. That
is what selecting among ~100 configurations on 45 questions looks like, and it is
the whole reason `test` exists and is read once. **Do not re-try the fusion grid
on this corpus and this eval set**: the answer is that the shipped setting
generalises best.

Two consequences worth keeping:

- **A near-miss rank is not a diagnosis.** "Fused rank 11-127 with a rank-2
  keyword hit" reads as a fusion bug and is not one; only the held-out split can
  tell those apart.
- **The offline sweep explores configs the live query cannot express.**
  `cc-zscore` is a real family in `arc-eval-fuse`, and the live SQL implements RRF
  only -- so the widest part of the sweep's space is not shippable without new SQL
  in `arc--find-similar`. Worth knowing before treating a sweep winner as a
  change.

## Read this first: the gate measured the wrong corpus

Every measurement in this document taken before 2026-11-28 20:40 was taken with
`arc-enabled-collections` at its **default** -- one collection, `builtin manuals`
-- because a gate runs in a batch Emacs that loads no operator config, and
`arc-scope-normalize` reads an unscoped question as exactly that list. The eval
set's unscoped twins are precisely the questions whose answers live elsewhere, so:

- the `dev` document nDCG@10 baseline was **0.3257** and is **0.5406** on the same
  corpus and the same questions. A 66% relative error, in the direction of looking
  far worse than it is.
- "`recall@5` equals `recall@10`" is a property of a one-collection corpus, not of
  the retriever.
- the rank distribution (39% of groups absent) and the arms-absence result are
  **void**: those sources were outside the scope, not outside the arms.
- the pool sweep's six rejections are **void**: within one collection, depth is
  not where the answer could be.

The pool-depth generation did not find this, and neither did the
offline-reproduces-live check, because both applied the same wrong scope to both
sides and therefore agreed with each other. What found it was a diagnostic that
printed the effective scope next to the answer. Three fixes, and the third is the
one that generalises:

1. the generated driver sets `arc-enabled-collections` from `arc-index-plan`;
2. the cache key includes the enabled collections, so a cache built under one
   scope is never scored under another;
3. `arc-loop--preconditions` **refuses to run** when the two disagree, because a
   wrong measurement that looks like a number is worse than an error.

The lesson is not "check the scope". It is that **a measurement must not depend on
ambient configuration**: the gate inherited a default, reported percentages about
the whole index, and nothing in the output said otherwise.

## What this reuses, and what it must not reinvent

| Need | Already in arc |
|---|---|
| Fitness | `arc-eval--objective` — document nDCG@kmax, then document recall@kmax, then chunk nDCG@kmax, lexicographic |
| Comparison | `arc-eval--better-p` |
| Score a config on a split | `arc-eval-score-config` |
| Search the knob space, offline and free | `arc-eval-sweep` over `dev`, `arc-eval-shipped-config`, `arc-eval-fuse`, `arc-eval--normalize` |
| Arm cache and latency | `arc-eval-cache-arms` |
| Split assignment | `arc-eval-question-split` — stable hash of the question text |
| Grader sanity | `arc-eval-check` |
| Test gate | `test/test-*.el`, ert, run from a batch Emacs |
| Static gate | byte-compile warnings-as-errors, the same standard `.github/workflows/melpa.yml` already holds CI to |
| Storage | `arc-db`, `arc--init-db`, `arc--migrate-db`, `arc-db-schema-version` |
| Trigger | `arc-watch-mode`'s idle-sweep pattern |

No new metric, no new split, no second index, no second database unless a trial
class requires one (see Cost classes).

## Two rules that outrank everything else

**1. The loop never calls `arc-eval-report-string`.** That function tunes on
`dev` *and prints `test`*. A tuning loop that reads `test` once has spent it;
there is no path back to an honest number. The gate is built on
`arc-eval-sweep` plus `arc-eval-score-config ... 'dev`. `arc-eval-final-report`
is opened by a human at a milestone, or by a separate audit action that is not
part of the loop and does not feed one.

**2. The mutation channel is not the MCP channel.** `bin/arc mcp` is read-only
by design, and `docs/mcp.md` already frames the retrieved-data trust boundary.
arc indexes files, org notes and Info manuals — text arc did not author. If the
same surface that serves that text could also propose a change to arc's own
source, then any indexed document is a prompt-injection path to
self-modification. Proposal and mutation are a separate, local, human-owned
command. The agent that retrieves is not the process that mutates.

The second rule is the one that will be tempting to break for convenience, and
it is the one that makes the first rule's honesty affordable.

## Preconditions, checked before any proposal is accepted

Each is cheap, each is a real failure already recorded in this repository:

- `arc-eval-check` returns nil. A stale expectation is indistinguishable from a
  retrieval failure, and no amount of tuning can fix it — arc-eval.eld's own
  header says so, and a round of analysis was already spent on it once.
- The eval set body's sha256 is recorded in the journal row. If it differs at
  the end of the trial, the trial is void.
- The corpus write generation is recorded. A reindex mid-trial invalidates the
  trial for the same reason: the two scores are not comparable.
- The GONK profile the proposer needs is already the running one. A profile
  switch stops a 15 GiB model and holds port 8080, which an interactive session
  may be using. The loop parks; it does not switch.

## Trial lifecycle

### 0. Candidate shape

Two kinds, one downstream path:

```elisp
;; a setting
(:kind "setting" :target arc-rrf-k :value 60)
;; a code change
(:kind "code" :target "arc-search.el" :diff "<unified diff>")
```

Settings are a special case of code, not a parallel mechanism: a setting is
applied, gated, journaled and reverted by the same code with a shorter diff.

### 1. Static gate

Byte-compile the single changed file in a batch Emacs with warnings-as-errors
and the candidate's directory ahead of the installed one on `load-path`. About a
second. It catches unbalanced parens, arity mismatches and free variables before
anything expensive runs; when the proposer is a 30B MoE at 23 tok/s, the cheapest
gate earns its place first.

### 2. Test gate

ert over the suite in the same batch Emacs. Tens of seconds. This is safe beside
the live daemon by an existing convention, not by hope: the suite is required
not to open the live database (commit `9ed28e9`), which is enforced by the test
that failed intermittently when it did.

### 3. Score gate

Cost class decides the shape. One question decides the class: **does this
mutation invalidate the cached arms?**

| Class | What changes | Cost (measured) | Shape |
|---|---|---|---|
| **A** | fusion, normalisation, ranking, tie-breaking, `arc-search--effective-pool` | **0.09 s** per candidate | reuse the arm cache; `arc-eval-score-config` on `dev` |
| **B** | query-time SQL, scope normalisation, candidate pool, `arc-retrieval-max-distance`, reranker on/off | **156 s** to rebuild the cache, then 0.09 s per candidate | rebuild arms with `arc-eval-cache-arms`; the rebuild is what costs |
| **C** | chunking, `arc-semantic-split-function`, `arc-breakpoint-threshold-amount`, source parsers, titles | tens of minutes to hours | requires `arc-reindex-all` and re-embedding; runs in a **separate database**, never the live one |

The gap between 156 s and 0.09 s is the single most important operational fact
here, and it decides the loop's shape: **the arm cache is built once per
generation and shared by every candidate in it.** A candidate is cheap; a cache
is not. A loop that rebuilds the cache per candidate turns a 30-candidate
generation from seconds into 78 minutes and will be switched off within a week.
The cache is keyed by eval set hash plus corpus generation, which are the same
two facts the journal records per trial — the key and the comparability check are
one mechanism, not two.

Class C's cost is a fact of the corpus, not a guess: the derived option
collections alone are some 30,000 chunks and about 40 minutes of embedding, and
that is the collections arc deliberately never reindexes automatically. A class C
trial against the live database would also be a mutation of the artifact under
measurement, mid-measurement.

Class A is where the loop is weakest as a *proposer* and strongest as a *gate*,
because `arc-eval-sweep` already searches four fusion families across the RRF
grid and eleven convex-combination weights for free. **The sweep runs first, and
the agent is called only when the sweep has converged.** Spending tokens to
rediscover a grid is the loop's most likely way to be useless. The agent's
candidate space is what a grid cannot express: a new fusion family, a different
normalisation, `arc-eval--group-rank`, the SQL that builds the two arms.

### 4. Verdict

Accept iff all of: static gate passed, test gate passed, eval set hash unchanged,
corpus generation unchanged, and `arc-eval--better-p` holds on the dev split.
Ties reject. `arc-eval-sweep` already documents the same principle for its own
grid ("a tie keeps the configuration tried first"); a loop that accepts ties is a
loop that random-walks.

### 5. Install or discard

Accepted: write the change to a worktree, `load` the changed file into the
daemon, journal `accepted`.
Rejected or crashed: delete the candidate directory. Journal `crashed` with the
backtrace.

The asymmetry is deliberate: **the loop never touches the daemon before it has
decided to accept.** Every gate runs in a process whose image is disposable. The
daemon's image is not — `dump-emacs-portable` cannot snapshot a live session with
a sqlite handle and a running server, so an in-daemon revert would be a reload at
best and a daemon restart at worst. Keeping the candidate out of the daemon is
what makes "revert" a word that means something.

Corollary: no mutation may be applied with `advice-add`. Advice accumulates, is
invisible in the source, and `unload-feature` will not unwind it — a daemon
rewritten by advice is a daemon nobody can read, which is the opposite of the
stated goal. A mutation is a source change or a defcustom value, so that the live
image and the readable source stay identical.

## The journal

One table, in arc's own database, schema version 4. It is created by
`arc-mutations-create-table-sql` from `arc--init-db`, which is how every new
table in this database arrives; `arc--migrate-db` only adds columns to tables
that already exist, and is where lineage columns will arrive once there is a
proposer to fill them.

```sql
CREATE TABLE IF NOT EXISTS mutations (
  id INTEGER PRIMARY KEY,
  created_at INTEGER NOT NULL,
  class TEXT NOT NULL,          -- 'a' | 'b' | 'c'
  kind TEXT NOT NULL,           -- 'setting' | 'code'
  target TEXT NOT NULL,         -- file path, or the setting's symbol name
  diff TEXT NOT NULL,           -- unified diff, stored verbatim
  eval_set_hash TEXT NOT NULL,
  corpus_generation TEXT,
  static_gate TEXT,             -- 'pass' | 'fail' | 'n/a'
  test_gate TEXT,               -- 'pass' | 'fail' | 'n/a'
  objective_before TEXT,
  objective_after TEXT,
  dev_before REAL,
  dev_after REAL,
  status TEXT NOT NULL,         -- gated-out|rejected|accepted|crashed
  note TEXT
);
```

Decisions in that schema worth defending:

- **The diff is stored verbatim, not referenced.** A rejected candidate is never
  committed and its directory is deleted; the journal is the only survivor, and
  it is the only place that can answer "what exactly was tried".
- **Both the objective tuple and the primary scalar are stored.** The tuple
  (`arc-eval--objective`) is what the decision used. The scalar (`dev_after`) is
  what a human sorts and scans. A journal nobody can read is a table nobody
  queries, and then the loop re-tries the same failed mutation forever.
- **`eval_set_hash` and `corpus_generation` are per row, not per run.** They are
  what make two rows comparable, which is the whole property the table exists to
  provide.
- **Lineage columns are absent.** Which trial produced which, and what an
  `accepted` row was later reverted by, has no writer until there is a proposer
  and an installer. Adding two columns later costs one `arc--ensure-column` call
  and the migration path is already tested; carrying them now would mean a schema
  documenting a feature the loop does not have.

Same database, because WAL, migrations and `arc-db` already exist and one file is
the point of the exercise. The cost is that the retrieval schema now carries the
agent's history; that was weighed against a second sqlite file and a second
connection lifecycle, and accepted.

## The forbidden set, mechanised

A list of symbols and files a diff may not touch, checked statically against
every candidate diff:

```
arc-eval-set-file      arc-eval-question-split   arc-eval-split
arc-eval-metrics       arc-eval--objective       arc-eval--better-p
arc-eval--group-rank   arc-eval--expect-sql      arc-eval-k
arc-eval-read-set      ~/docs/org/arc-eval.eld   test/fixtures/eval-set-sample.eld
```

`arc-eval-question-split` is on the list because changing the hash reshuffles
which questions are held out — grader tampering that leaves the eval set and every
metric untouched. It is the one entry that would otherwise look harmless.

The guard is mechanical rather than aspirational: a constant in the loop module,
the eval set hash recorded per trial, and `arc-eval-check` before each. A rule
that lives only in prose is a rule that decays at the first inconvenient
candidate.

## Measured, not estimated (2026-11-28)

The noise floor is **exactly zero**, which is stronger than this document
assumed and removes a mechanism it recommended.

| | |
|---|---|
| Eval set | 70 questions, 49 `dev` / 21 `test`, 0 unresolvable expectations (`arc-eval-validate`) |
| Shipped config | `(:method rrf :k 60 :w 2)` |
| Embeddings | bit-identical across repeated calls on the same text |
| Within one cache | 5 rescoring passes: objective identical |
| Across 6 independently rebuilt caches | objective identical, every time |
| Cost | `arc-eval-cache-arms` 155–158 s; `arc-eval-score-config` on `dev` 0.09–0.11 s |
| `dev` baseline | document recall@5 = recall@10 = **0.4783**, nDCG@10 = **0.3257**, MRR **0.2715** |
| `dev` chunk | nDCG@10 = **0.3238**; it read 0.3343 while the chunk level fused a truncated arm |

The consequences:

- **No noise allowance is needed.** Any strict improvement on a fixed corpus is a
  real improvement, so `arc-eval--better-p` can be used exactly as it is, with no
  epsilon and no repeats. The precondition that does the work instead is the
  corpus generation: a reindex is the only thing that can move the number without
  a candidate, and it must void the trial.
- **`recall@5` equals `recall@10`, exactly, and `nDCG@5` equals `nDCG@10`.** Every
  source the retriever finds, it already finds inside the top five. So the misses
  are total misses, not ranking misses, and the constraint is *candidate
  generation* — the semantic arm's pool (`arc-search--effective-pool`), the
  keyword arm's query construction, and scope normalisation — not fusion.

The second consequence is uncomfortable, because it says the class the loop
starts with is the class with the least headroom. `arc-eval-sweep` already
searched the fusion grid and the fusion is not what is failing. The plan is
unchanged — class A first, to exercise the gate at 0.09 s a candidate — but the
expectation is now explicit: **class A is a plumbing proof, not a source of
gains.** Class B is where the misses are, and the cache-sharing rule above is
what makes class B cheap enough to be the real target.

### The offline-reproduces-live precondition, and the three bugs it found

On its first real run the loop refused its own null trial, and the reason was not
the candidate: the offline fusion reproduced the live top-k for **40 of 64** dev
questions. `arc-eval-report-string` printed this figure on every run, and it was
never read as a problem.

Three readings were tested. The first two were eliminated:

| Hypothesis | Measurement | Verdict |
|---|---|---|
| The live path rolls chunks up by source and the chunk-level fusion does not | of 91 ids the offline top-10 ranked and the live top-10 omitted, only 11 shared a source with a live id | eliminated |
| Cached arms cut to a scope-clamped pool, shallower than the live query's | all 64 questions ran at the full pool | eliminated — and read wrong, see below |

The second elimination was itself a misreading, and the third reading is the one
that held. "The full pool" is `arc-search-pool` (200), not `arc-knn-candidates`
(40); the arm lengths settled it, 167 rows where the live arm had 36. So the
offline model was not shallower than the query — the query was shallower than the
model, and the fusion truncated the model's own arms on the way past.

Every number in this document's baseline table comes from
`arc-eval-score-config`, which ranks with `arc-eval-fuse` over cached arms. If
that ranking is not the ranking the live query produces, then every score the
loop can compute is of a retriever nobody runs, and an accepted candidate would
be an accident. Two explanations were tested and eliminated:

| Hypothesis | Measurement | Verdict |
|---|---|---|
| The live path rolls chunks up by source and the chunk-level fusion does not | of 91 ids the offline top-10 ranks and the live top-10 omits, only 11 share a source with a live id | eliminated |
| The cached arms are cut to a scope-clamped pool, shallower than the live query's | all 64 questions run at the full `arc-knn-candidates` (zero clamped); the 24 disagreements are not the shallow ones | eliminated |

So the fused ranking itself differs. The two paths agree exactly on 40 questions
and produce different candidate sets on 24 — not the same set reordered, but
different ids, which is what a small score difference does at the cut: one near-tie
inverts and the displaced id takes a whole tail with it.

**The three fixes, all in arc's own code rather than the loop's.**

1. `arc-eval-cache-arms` took its `:live-ids` reference with only `arc-limit`
   bound, so the reference ran at `arc-knn-candidates` (40) against arms cut at
   the scope's effective pool (200). It now binds the pool, the same binding
   `arc-search-documents` uses, so the reference is the retriever the arms model.
2. The chunk level of `arc-eval--entry-ranks`, and the agreement check in
   `arc-eval-report-string`, fused at depth `arc-knn-candidates`, truncating the
   already-pool-deep arms. Both now fuse the whole arm, as the document level
   always did. This is why the chunk baseline above moved.
3. The live fused query ordered by `score DESC` alone. RRF ties exactly when both
   arms agree on a rank, so SQLite was choosing between tied rows, and the choice
   was invisible until a fully determined comparator disagreed with it. The
   `ORDER BY` now carries `srank`, `krank` and `id` as well.

**Verified, in the order the numbers moved.** Within one cache build — the only
comparison that holds the corpus fixed — agreement went from 40/64 to 63/64 with
fix 2 in place. An apparent regression to 61/64 while chasing the last question
was corpus drift: `arc-watch` re-indexed 11 chunks mid-session
(`45151-1795904091-241542` → `45151-1795906574-241553`), so the arms and the fresh
live queries were taken against different corpora. With one cache built at the
current generation the loop's own run reports **64/64**, and reaches the verdict a
null mutation requires: `rejected`, baseline and candidate objectives identical.

An independent test of the whole change is the package's own suite, which is
green with all three: 573 tests across 48 suites, including the byte-compile gate
and `test-arc-rank-order.el`, which exists for exactly the class of bug fix 3 is.

Until the fixes landed the loop gated everything out, and that was the intended
behaviour rather than a failure of it. The gate refusing to be lied to is what
produced all three findings, and the corpus generation being part of the cache key
is what explained the last confusing number: a comparison that spans a reindex is
not a comparison.

## Sanity checks on the loop itself

- **The noise floor is zero** (measured above), so a strict improvement is the
  only acceptance condition and no epsilon is needed.
- **One null mutation per generation.** Propose a diff that changes nothing. If
  it ever scores as an improvement, the decision path is wrong somewhere — a
  shared cache leaking between candidates, a stale corpus generation, a diff that
  did not apply — and that generation's result is void. At a zero noise floor
  this check is no longer about the metric; it is the cheapest way to catch a
  broken gate, which is why it stays.
- **Stop rules.** Trials per generation; consecutive static-gate failures (the
  proposer cannot write elisp); trials since the last accept.

## The proposer

GONK's `moe` profile, which is Qwen3-30B-A3B on `ik_llama` and the only profile
that is fast enough to be always on. Operational constraints that belong in the
loop, from `scott-gonk.el` and BENCH:

- Decode is shallow: about 9.6 tok/s at 17.7k context, so contexts stay short.
- The profile holds port 8080; starting it stops whatever holds it. Park, do not
  switch.
- The power profile is worth 25–60%. A loop whose numbers move when the power
  profile changes is measuring the governor.

The proposer is not the judge. It does not need to be right; it needs to be cheap
enough to be called on every generation. The gate is what decides.

## What the loop does not do

- It does not generate prose. arc has no chat layer, deliberately, and this
  loop does not add one back.
- It does not mutate the live daemon's image before accepting.
- It does not read `test` as part of a trial.
- It does not touch model weights. Weight-level self-improvement is a different
  loop with a different substrate: the `rse_looper` method edits unquantized
  control tensors (memory gates, MoE routers, attention output projections) in
  a looped MoE whose experts ship quantized, and needs forward passes over a
  26.4B model in bf16. That is roughly 53 GB of weights before activations, in a
  machine with 30 GiB usable and no usable GPU path, and their own example takes
  six GPUs. It also cannot run on a GGUF requant without reimplementing the
  pass-alignment machinery inside llama.cpp. Recorded here so the question is
  answered once: weights are out of scope, and the loop's value does not depend
  on them.

## Out of scope, deliberately

The loop tunes what arc can measure. It cannot make the corpus complete, the
embeddings better, or the questions fair. If recall is 0.48 because the corpus
lacks the document, no mutation helps, and the first thing to check when the loop
plateaus is `arc-eval-check` and the negative profile rather than the proposer.

## The first generation: depth rejected, and where the misses are

`arc-loop-generation` ran a six-candidate class B sweep on 2026-11-28: pool
100/300/400/600 and KNN 60/100. It took 21.4 minutes and accepted **nothing** —
every candidate reproduced the baseline objective to seventeen decimal places
(`0.32569901264788176`).

The first thing to check was whether the settings had reached the arms at all,
because "identical to seventeen digits" is what a silent no-op looks like. They
had: the arm cache files the run left behind are 100, 200, 300, 400 and 600 rows
deep, exactly as asked. So the rejection is real, and it says **arm depth is not
the constraint**.

It also exposed a defect in the proposer, now fixed. There are two kinds of
no-op. One is a value already in effect. The other is structural:
`arc-search--effective-pool` is `(max arc-search-pool arc-knn-candidates)`, so an
`arc-knn-candidates` at or below the pool cannot move the pool, and for a scope on
the brute-force branch it cannot move the plan either. Those two candidates cost
310 of the generation's 1284 seconds to prove nothing.

### Where the expected sources actually are

Read out of the baseline cache — no rebuild, no embedding — over the 45 positive
`dev` questions and their 46 expectation groups:

| rank of the expected source | document level |
|---|---|
| 1-5 | 22 (47.8%) |
| 6-10 | 0 |
| 11-20 | 4 |
| 21-50 | 1 |
| 51-200 | 1 |
| **absent from the top 200** | **18 (39.1%)** |

So it is not a ranking problem. Of the 28 groups that are found, 22 are in the top
five and none are between six and ten: the retriever either finds a source early
or not at all. That is the same shape `recall@5 == recall@10` reported, now
localized.

The 18 absent groups were then checked against the arms themselves: **all 18 have
their expected source absent from both arms entirely** — zero are ranked-but-low.
And all 18 are unscoped questions (the eval set's deliberate unscoped twins) whose
expected sources are NixOS and Home-Manager options.

That is the finding the whole loop was built to produce. A question like "which
nixos option controls whether root can log in over ssh" expects
`services.openssh.settings.PermitRootLogin`, and it shares no terms with its
target: the keyword arm cannot match it, and a 768-dimension `nomic-embed-text`
vector does not put it in the global top 200 either. Deeper pooling does not help,
which the sweep measured rather than assumed, because the answer is not at rank
600 either.

**The remaining levers, in the order the evidence puts them.**

1. **A better local embedder** — the semantic arm is the only thing that can
   bridge a question to a document that shares none of its words, and the current
   model is the oldest component in the pipeline. Class C: re-embedding 241,553
   chunks is hours, so it is an operator's decision rather than a loop trial.
2. **Query expansion before retrieval** — rewrite the question into terms the
   corpus actually uses, then retrieve with both. Class B, cheap, and the first
   job here that a model genuinely does better than a grid: it is a
   transformation of the query, not a knob. This is where GONK belongs, and it is
   the reason the proposal interface is a candidate plist rather than a
   parameter list.

Neither is fusion, and neither is depth. The fusion grid was already swept by
`arc-eval-sweep`, and the pool depth has now been swept by the loop.

## A daemon has no cancel, which the batch gates do

Recorded because it happened here, and because it is the clearest argument for
this design's central rule.

A correlated subquery was run against the live database for a throwaway count
("how many chunks per collection have an embedding"), of the shape
`SELECT ..., (SELECT count(*) FROM data_embeddings e WHERE e.rowid IN (SELECT id
FROM data WHERE collection_id = c.id))`. It is quadratic, and SQLite evaluates
all of it inside one `sqlite3_step`, which produced three facts worth keeping:

1. **`emacsclient`'s timeout abandons the client, not the work.** The call
   returned nothing and the daemon kept computing. A client-side timeout reads as
   a failed query when it is a still-running one.
2. **Emacs cannot be quit out of it.** SIGINT sets the quit flag, and Emacs only
   notices between steps; inside one step the flag waits. The daemon stayed at
   100% of one core for hours with `emacsclient` unanswered.
3. **Everything in this loop is immune to that**, because every gate runs in a
   disposable batch process: a pathological query there is a process to kill, not
   a desktop to lose. The daemon is the one place in this system where a bad
   query is unrecoverable, and arc already knows it — `arc-recalculate-embeddings`
async variant exists to push long work into a child process. Ad-hoc queries have
no such path.

The fix is a timeout or an abort on the `bin/arc` side, or running exploratory SQL
through `sqlite3` directly instead of through the daemon. The rule to carry
forward is narrower and cheaper: **do not experiment on the live connection.**

## Settled decisions (2026-11-28)

Four choices this document left open, now closed. Recorded here so the reasoning
survives the code that implements them.

1. **The journal lives in `arc.sqlite`**, at schema version 4 with a migration in
   `arc--migrate-db` following version 3's shape. WAL, migrations and `arc-db`
   already exist; one file is the point of the exercise.
2. **The first candidate class is A**, at 0.09 s per candidate. It is a plumbing
   proof, not a source of gains — see "Measured, not estimated" — and its job is
   to exercise the static gate, the test gate, the verdict and the revert on a
   class where a mistake costs nothing.
3. **The forbidden set is a static diff check against a symbol list, plus the
   eval set hash recorded per row.** Hashing alone cannot catch a change to
   `arc-eval-question-split`, which reshuffles the held-out split while leaving
   the eval set and every metric byte-identical.
4. **The loop runs from an explicit `M-x` only.** No timer until the gate has
   been exercised by hand enough times that running it unattended is a decision
   rather than an experiment.
5. **The explicit tie-break in the live fused query stays.** RRF ties exactly
   when both arms agree on a rank, so an `ORDER BY score DESC` on its own left
   SQLite choosing between tied rows. That is the class of dependency
   `test-arc-rank-order.el` exists to refuse, and the offline comparator being
   fully determined is what exposed it.
6. **The chunk level keeps scoring the whole arm.** No preference was expressed,
   so it does what the retriever does: the arms are the arm sets the shipped
   query fuses, and truncating them made the chunk level a proxy for a shallower
   retriever than either the shipped one or its own reference. Its `dev` nDCG@10
   moved 0.3343 → 0.3238 as a result, and its numbers are now comparable with the
   document level's.

## Bringing over the rest of the machine (configured; the indexing is yours to run)

The loop is one consumer of arc. The stated goal is larger: every agent in every
harness should get its memory, its tools and its measurement from arc. What that
means for the pieces already running is three different moves, and treating them
as one is the mistake that would cost the most.

**1. Text becomes a collection — configuration, not code.** Skills, `AGENTS.md`,
prompts, mission briefs and session transcripts are files on disk, which is the
source kind arc already has. The work is a collection plan: `~/.pi/agent`
(with `~/.pi/agent/npm` excluded, or every vendored package's `node_modules`
joins the corpus), the skills that ship inside `~/.pi/agent/npm/node_modules/*/skills`,
`~/dotfiles/home/scott/emacs/personal-lisp`, and `~/projects/*/docs`. This is the
highest value per line in the whole plan, because it adds no mechanism at all.

Two hazards belong in the plan rather than in a bug report. Session transcripts
are large and churn constantly, so they belong behind a scope the loop does not
search, rather than in the default collection. And whatever directory a new
collection names must be asserted to exist by a test: `test-arc-emanix.el` exists
because a collection pointed at the distribution's former directory name, which
is on no host here, and the walker reports a missing directory as an ordinary
skip — so that collection indexed nothing and said nothing for as long as nobody
looked.

**What the collection work turned out to be.** Measured before anything was
written:

| | |
|---|---|
| `~/dotfiles/home/scott/emacs/personal-lisp` | already indexed, 19 sources, via `home` |
| `~/projects/*/docs` | already indexed; `~/projects/arc` alone is 90 sources, via `home` |
| `~/.pi` | **0 sources** — dotted, so `arc-ignore-invisible-files` excludes it from `home` |
| Added | collections `pi`, `pi-lens`, `pi-intercom`, `pi-subagents` |
| Census of the four | 329 sources, 965 chunks, 1.18 M chars, about a minute of embedding |
| `arc-index--collection-overlaps` | nil, which is the check that the ignore file works |

So this is one new collection plus three skill trees, not four new corpus trees.
`~/dotfiles` and `~/projects` were never missing: `home` is `$HOME` and both are
visible under it.

**The ignore file is the load-bearing part.** `~/.arcignore` is read at `$HOME`,
and a collection reads its ignore file at *its own* root, so none of that file
applies to a collection rooted at `~/.pi/agent`. `~/.pi/agent/.arcignore`
therefore repeats what matters, `node_modules/` above all: the three skill trees
are inside it, and excluding the tree is what lets them be collections in their
own right instead of one collection indexing 271 MB of dependencies. Sessions are
excluded there too — 670 MB across `sessions/` and `sessions-archive/`, almost all
of it near-duplicate conversation, hours of embedding for no retrieval gain.

**One open item the config cannot see.** `agent-shell` is in the plan, its
directory exists, and its collection holds **0 chunks** while
`~/.agent-shell/transcripts` holds 152 markdown files. Either it was built when
the directory was empty, or the walk skips it; `arc-watch` re-indexes only paths
it already knows, so nothing has revisited it. This is the silent failure
`test-arc-emanix.el` exists for, and a directory-existence test cannot catch it,
because the directory exists. Fixing it is a reindex; noticing it is what the
census is for.

**2. Beliefs stay in unidex; the integration is a bridge.** unidex already names
arc as one of its four hosts, is one SQLite store per machine reached through the
`unidex` CLI and the `unidex-mcp` server, and carries the mechanisms arc does not
have and should not grow: a governed write gateway, value-keyed tombstones,
bi-temporal validity, trust, decay, procedural memory, and its own eval set. The
overlap with arc is real — both do hybrid recall over SQLite with a measurement
harness — and what keeps it from being duplication is the unit of retrieval.
unidex stores claims an agent made, with their evidence and their validity over
time. arc stores chunks of documents arc did not author. Porting unidex into
elisp would produce a second, worse copy of a tested system and a second belief
store, which is the one outcome worse than having two stores.

**What the integration actually needed, measured.** `unidex-mcp` already existed
and was already configured — as a server in pi's `mcp.json` and in Claude's
`~/.claude.json` — so a `recall` verb in `bin/arc mcp` delegating to the unidex
CLI would have been a wrapper around a working server, with arc taking on the job
of tracking unidex's tool schemas for no gain. What was missing was the other
direction: **neither harness had arc.** Both do now, pointed at
`~/.local/bin/arc mcp`, a symlink to `bin/arc`, so `arc` is also on `PATH` as a
CLI.

Getting there found a real bug. `bin/arc`'s `mcp` branch built an unbalanced elisp
form — one `)` short, reached by counting the command substitution's own closing
paren as one of the form's — so `emacsclient -e` answered `End of file during parsing`
to every message. The branch had never worked, and nothing caught it
because every existing mcp test stands in a fake `emacsclient` that prints canned
output and never reads the form it is handed. The fix is one paren; the guard is
`ash-shim-mcp-hands-emacsclient-a-readable-elisp-form`, whose stub records the form
so the test can read it and check that reading consumed all of it. Verified both
ways: reintroducing the missing paren fails exactly that test and nothing else.

Two consequences worth knowing. `arc mcp` reaches the daemon through
`emacsclient`, so an arc MCP server is only as available as the Emacs daemon is: a
dead daemon appears to an agent as a failed server. That is the design rather than
a defect — the alternative is a second index process and a cold start per call —
but it means `arc` is not the tool to reach for when Emacs itself is wedged. And
unidex's dense arm currently runs on `HashedEmbedder`, its non-semantic fallback,
because the `fastembed` extra is not installed: `unidex health` reports
`retrieval lexical, dense via HashedEmbedder`, so its recall is effectively
lexical until that extra is added. That is a quality ceiling on a store holding
573 claims, not a configuration mistake.

**3. Policy is indexed, never applied.** Skills encode how an agent behaves.
arc should make them retrievable, and must not make a retrieved skill part of the
current agent's instructions. This is the same rule as the mutation channel being
off the MCP surface, for the same reason: indexed text is input, and a skill is
instructions. Retrieval of a skill is a citation; adoption of one is a decision
each harness makes for itself.

**What does not move at all.** Provider and credential configuration, codemode
and its sandboxing, the subagent machinery, and sessions as live state are
harness internals. Only their *records* are corpus. A harness holds the working
memory of a conversation; arc holds what outlives it.
