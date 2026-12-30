# December 2026 session cost audit

**Status: measured local research, not an implemented optimization or a billing statement.**

Audit date: 2026-12-30. Scope: this repository's workspace, its subdirectories, and
all catalog-linked descendant sessions, including children in other worktrees.
Window: **2026-12-01 00:00 through 2026-12-30 09:57 CET** (exclusive of this
investigation). No inference was submitted to the audited sessions, no provider
benchmark was run, and no daemon/session/account configuration was changed.
Source review used `f25d531034f47b1297b2d934edf4b9b52a1d8a94`; offline projection
used modules from the installed **H 0.11.0** application. Existing unrelated
working-tree edits were left untouched.

## Executive conclusions

1. **The standard tool-output limits are still enforced.** They bound individual
   results, not cumulative request size or token spending. The restricted text truncation detector flagged **143 of 14,411
   results (0.99%)**; this is not a count of every tool-specific truncation.
2. **Repeated history is the dominant input amplifier.** Core request
   reconstruction attributes **85.1% of replayed text bytes to tool results** and
   **12.5% to tool-call arguments**. These are byte proportions, not billed token
   proportions, and exclude images, reasoning, schemas and dynamic harness additions.
3. **Large input totals are not all full-price input.** The measured **1.519B
   input tokens include 1.344B cache-read tokens (88.4%)**. Do not add cached
   tokens again. Cached input can still cost money or consume quota.
4. **The monetary picture is incomplete.** Only 1,006 of 12,063 committed response
   records have priced usage. Their stored model-priced total is **$93.03**;
   11,054 records have unknown pricing and three have no usage. This is neither
   the month's bill nor evidence that unknown-priced work was free.
5. **There is a concrete image/compaction sizing mismatch.** The trigger counts
   base64 image bytes as JSON text; retained-tail selection counts mainly text
   characters. **26 of 71 compactions removed less than 10% of reconstructed
   request bytes and retained images.** Fix this before making compaction more
   aggressive globally.
6. **Code Mode is not automatically cheaper.** Neither of the two Code Mode
   sessions in this window called `code` or `discover`. The current optional
   exposure adds schema/prompt overhead without the intended batching/filtering
   benefit. Its final output can also approach 1 MiB: the 32 KiB inner projection
   limit is not a final-answer limit.
7. **Accounting, concise initial results, effective compaction, and fewer model
   round trips should precede generic prompt shortening.** Cache identity and
   child model/effort policies are promising, but need quality-controlled tests.

## 1. Population, methodology and uncertainty

### Cohort

The catalog contained **393 related sessions created by the cutoff**. Seven were
imported archives last updated in November; none had December activity. Native
stores were opened with `H.Storage.File.open_read_only/1`, without starting
coordinators or running recovery. There were no read errors.

**194 sessions** contained qualifying December entries:

| Location | Sessions | Response records | Input tokens | Cache-read share |
| --- | ---: | ---: | ---: | ---: |
| Exact workspace | 92 | 8,341 | 1,223,178,846 | 90.0% |
| Workspace subdirectories | 14 | 336 | 12,082,441 | 78.0% |
| Descendants elsewhere, including worktrees | 88 | 3,386 | 284,166,593 | 82.1% |
| **Total** | **194** | **12,063** | **1,519,427,880** | **88.4%** |

There are **18 root sessions and 176 child sessions**. Entry timestamps, not
session creation dates alone, select the month: one session started earlier.
All conversations are included. Native entries are counted once by session-local
ID, not once per branch's inherited view. **778 copied December entries predating
the receiving session's creation were excluded** from new-usage accounting;
cross-session seeding preserves original timestamps and does not increment the
receiving usage document. This timestamp-based provenance check can miss unusual
clock-skew/import cases; it is not a general replacement for dispatch identities.

### What was measured

- Committed assistant and compaction entry `usage`, preserving pricing status,
  cache-read/write counters and `input_includes_cached` semantics.
- Public tool-result text sizes, result flags, image counts, and tool-call argument
  sizes. No prompts, commands, output bodies, images or credentials are included
  in the report or aggregate JSON.
- Core context reconstruction immediately before each qualifying non-aborted
  assistant entry using `H.Context.build_request/4`, conversation ancestry, agent
  configuration as of the entry sequence, and stored compaction markers.
- Before/after reconstruction at all **71** compaction boundaries.
- A separate lifetime reconciliation: current per-conversation usage documents
  match the sum of non-seeded assistant/compaction input usage in every measured
  session. **No aggregate input-accounting drift was found.**

### Limits of the evidence

- This is a view of currently retained local stores, not deleted history, every
  workspace, a provider invoice, or all activity in other unrelated worktrees.
- Stores were read independently while some work continued. The fixed timestamp
  cutoff removes subsequent work, but this is not a globally atomic backup.
- Exact wire requests and dispatch-time settings are not durably recorded.
  Model/effort attribution uses the agent revision at completion; a configuration
  change during a request could misattribute a turn.
- Historical requests are reconstructed with **current installed projection
  code**, not every historical release. Byte analysis omits provider wrappers,
  tool schemas, dynamic harness prompts, opaque provider state and actual image
  tokenization. It is a diagnostic approximation, not a tokenizer or invoice.
- Failed, interrupted or rejected responses can lose usage before a committed
  entry exists. Successful compaction usage is counted; attempted-but-uncommitted
  compactions and provider retries are not fully reconstructible.
- Three aborted assistant entries have no usage. Do not infer those attempts were
  unbilled. Stored final retry counts are not a complete retry ledger.
- The audit cutoff precedes this investigation; the audit's own delegation and
  tool work are excluded. Preliminary live totals were replaced by this fixed
  cohort and cutoff.

[Aggregate measurements](2026-12-session-audit-summary.json) contain only counts,
usage, sizes and selected session identifiers. Local audit scripts and detailed
scalar measurements remain in `/private/tmp/h-cost-audit-20261230/` (not a durable
repository artifact). Raw private transcripts and account stores are not copied
into this repository. The scripts/private stores are not committed, so the
extraction and reconstruction cannot be independently rerun from this repository
alone. Aggregates can be reconciled, but the audit is not a public benchmark.
Session identifiers and example timestamps are minimized operational metadata,
**not anonymized**; replace them with audit aliases before external publication.

## 2. The limits are present—but they are not a context budget

These are standard **Host** execution defaults. Custom execution environments can
have different bounds. Bytes, lines, JSON frame sizes and provider tokens are
not interchangeable.

| Tool / boundary | Current limit | Important distinction |
| --- | --- | --- |
| `bash` | Tail window: **2,000 lines / 51,200 bytes** before final formatting; sanitization on by default | Notices add bytes. Full overflow goes to a file. `sanitize:false` does not remove the window. |
| Text `read` | Default **2,000 lines**, Host byte budget **51,200** | Line numbers and footer are added afterward; an observed 59,967-byte formatted result is not proof the byte budget failed. Explicit line limit has no schema maximum, but the byte budget still applies. |
| Image `read` | **4.5 MiB raw** | Up to **6 MiB base64** in public content. This is not governed by the text budget. |
| `edit` / `write` | Normally short acknowledgments | Large input arguments remain in assistant history. Edit's 10 MiB old-file read cap is not a cap on argument/history size. |
| `search_history` | Default 20, maximum 100 matches; 240-grapheme snippets plus ellipses/prefixes | Match/snippet bounds, not a general token budget. |
| Direct `subagent` answer | **32 KiB prefix**, plus truncation notice | The child's inference cost is separate from the size of its answer. |
| Code Mode host result into JS | **32 KiB encoded envelope**, 256 content blocks, 100 history matches | Not the final `code` result. Text may appear in both public content and structured value. Oversize becomes an explicit truncation notice. |
| `discover` | **64 KiB** model-facing JSON budget | Paged whole definitions. Discovery inside `api()` uses catalogue bounds, not the 32 KiB host-result projection. |
| Final `code` result | Entire native response plus newline **≤1 MiB** | Returning a large collection can still create a large outer tool result. |

Sources: [Host exec](../../lib/h/execution_env/host/exec.ex),
[Host filesystem](../../lib/h/execution_env/host/fs.ex),
[`read`](../../lib/h/tools/read.ex), [`bash`](../../lib/h/tools/bash.ex),
[subagent settlement](../../lib/h/session/subagents/settlement.ex),
[Code Mode result](../../lib/h/code_mode/result.ex),
[catalogue page](../../lib/h/code_mode/catalogue/page.ex),
[native final framing](../../native/code_mode/src/main.rs).

### Observed results

| Tool | Results | Public text bytes | Median | p95 | Maximum | Truncation flags/notices |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `bash` | 6,487 | 40,272,425 | 2,425 | 26,109 | 51,406 | 89 |
| `read` | 5,605 | 38,899,368 | 4,055 | 22,980 | 59,967 | 54 |
| `subagent` | 542 | 1,212,463 | 103 | 10,575 | 32,864 | — |
| `edit` | 1,303 | 70,687 | 52 | 74 | 600 | — |
| Other tools | 474 | 45,911 | — | — | — | — |

Total public text is **80.50 MB** (decimal), excluding images. Bash and read
account for **98.35%**. Bash results report sanitization enabled in 6,486 cases;
one lacks the field. No measured bash result reports it disabled. The truncation
count is based on known flags and the bash notice, not a universal detector for
all tool-specific truncation messages.

Of the bash commands, lexical classification identifies **4,688** containing
read/search utilities (`cat`, `sed`, `rg`, `grep`, `head`, `tail`), producing
**33.53 MB**; **836** contain test commands, producing **4.15 MB**. These categories
can overlap and are not semantic classifiers. Optimizing test log noise alone
will miss most bytes. **1,837 read calls** omit an explicit line limit.

An exploratory within-session same-tool/size/output fingerprint check found only
100 repeated outputs ≥1 KiB beyond their first occurrences (0.60 MB). Fingerprint
collisions are possible. This is not a definitive reread audit, but suggests that
**replaying history** is a much larger measured amplifier than exact duplicate
large results being newly fetched.

## 3. Why the input counters are so high

The usage document **adds each request's input usage**. It does not show just the
latest context length. Each subsequent tool round projects the retained history
again. The median recorded response has **91,999 input tokens**, p95 **347,755**,
maximum **763,467**; the average is about **126k**. A long session can therefore
accumulate millions without any single result exceeding its cap.

The five largest sessions contribute **42.7%** of input:

| Session | Response records | Input | Cache reads | Compactions |
| --- | ---: | ---: | ---: | ---: |
| `diy-harness-72a0d6` | 920 | 286.70M | 97.0% | 5 |
| `diy-harness-96dc31` | 757 | 135.08M | 75.7% | 2 |
| `diy-harness-faf431` | 576 | 81.39M | 95.9% | 1 |
| `diy-harness-e1108c` | 563 | 77.14M | 95.7% | 2 |
| `diy-harness-fe2309` | 640 | 68.62M | 94.1% | 5 |

Long contexts can still be justified by work performed; these totals are not a
quality-normalized efficiency ranking.

### Your first Code Mode session

`diy-harness-e39c27` recorded:

- **65 assistant responses**, **35 bash + 28 edit results**, no `code`/`discover`.
- **4,194,353 input**, of which **3,805,824 cached (90.74%)**; 388,529 outside the
  cache-read counter. Output: 17,930.
- Latest recorded request input: **96,798**, not 4.19M.
- **301,549 bytes** of new public tool text; **zero measured truncations**.
- Core reconstruction reuses approximately **13.43 MB of tool text** across its
  turns, plus **1.22 MB of tool-call arguments**.
- Pricing is unknown, not zero-cost inference.

### What stays in replay

Across 11,989 reconstructed generation requests:

| Component | Repeated bytes | Share of measured text/arguments |
| --- | ---: | ---: |
| Tool-result text | 4.189 GB | **85.07%** |
| Assistant tool-call arguments | 617.47 MB | **12.54%** |
| User text | 56.47 MB | 1.15% |
| Assistant text | 30.92 MB | 0.63% |
| Base system/instructions | 30.02 MB | 0.61% |

Of tool text, bash contributes 2.492 GB, read 1.526 GB, and subagent answers
162.17 MB. Edit/write **arguments**, despite tiny result acknowledgments,
contribute **337.69 MB** of replay. Tool `details` and execution inspector metadata
are not automatically copied into public tool text.

Separately: 250 new image results contain **103.56 MB base64**; reconstructed
requests contain **3,843 image occurrences / 1.358 GB base64**, including images
in other content blocks. Image bytes are **not** image token or cost estimates.
Thinking blocks were excluded from the text-share denominator; provider replay
rules differ, and managed Codex removes them.

This makes ordinary instruction shortening a secondary priority. The measured
base system text is small compared with tool history, though schemas/dynamic
harness prompts add unmeasured request overhead.

## 4. Cache and cost: do not equate input totals with the bill

All 12,060 usage-bearing records report `input_includes_cached: true`.

| Counter | Recorded total |
| --- | ---: |
| Input, including cached input | 1,519,427,880 |
| Cache reads, already included above | 1,343,836,889 |
| Stored cache-write counter | 1,975,930 |
| Remaining input after stored reads/writes | 173,615,061 |
| Output | 7,311,304 |
| Reasoning counter | 3,284,468 |

The reasoning counter is not automatically additional to output. The usage maps
report `add_reasoning_to_cost: false`; adding it again would misstate cost.
Cache-write provenance was not independently checked against provider wire
responses; these are normalized stored counters. Unreported writes may still
exist, and the residual is not a universal billing classification.

| Model identifier in agent revision | Records | Input | Cache-read share | Stored priced amount |
| --- | ---: | ---: | ---: | ---: |
| `google:gemini-4-carbon` | 2,279 | 544.08M | 95.3% | **Unknown** |
| `openai_codex:gpt-6-sol` | 3,576 | 362.86M | 92.7% | **Unknown** |
| `openai_codex:gpt-6.2-sol` | 1,873 | 242.24M | 69.6% | **Unknown** |
| `openai_codex:gpt-6-astra` | 2,239 | 146.32M | 88.2% | **Unknown** |
| `openai_codex:gpt-6.1-sol` | 1,090 | 82.96M | 67.3% | **Unknown** |
| `google:gemini-4-neon` | 428 | 63.56M | 94.3% | $24.73 |
| `openai:gpt-6.1-sol` | 248 | 44.61M | 98.8% | $10.01 |
| `openai:gpt-6-astra` | 330 | 32.78M | 95.6% | $58.29 |

Model strings are recorded identifiers, not proof of a particular public price
sheet or provider invoice. Priced records are marked `priced`, not `reported`:
they are computed using model pricing metadata. Their **$93.033218** comprises
**$77.981063 input** and **$15.052155 output**. It covers only **9.28% of measured
input**. No extrapolation to the unknown remainder is defensible here. Managed
subscription usage must not be presented as a measured marginal cash charge.

### Cache investigation priority

The two lower-hit Codex identifiers above account for about **57.3% of all input
outside the cache-read counter**, despite being a minority of total input.
Adjacent same-conversation scans found **1,339** responses with >20k input and
<50% cache reads, totaling **93.90M** input outside cache reads. Only two coincide
with an agent-model change; 48 have a >5-minute completion gap. These observations
do **not** establish account changes, provider routing or cache expiration.

Source confirms an integration gap:

- ReqLLM supports `session_id` and `prompt_cache_key`; Codex can default the cache
  key from session identity when supplied.
- H has session/conversation identity in the worker but does not automatically
  propagate it into provider cache options.
- Managed Codex rebuilds options from a narrow configuration subset, dropping
  general `provider_options`. Merely configuring a global cache key elsewhere
  would not fix that path.

See [generation worker](../../lib/h/session/server/generation/turn.ex),
[request options](../../lib/h/provider/req_llm/request_opts.ex), and
[managed dispatch](../../lib/h/provider/req_llm/codex_pool.ex).

**Proposal:** explicitly pass stable, non-secret provider session/conversation
and cache identity; retain prefix/schema stability; measure hits by model and
opaque account-selection group. Do not rotate keys per turn, invent new
credentials, or add inference retries to chase cache hits. Automatic caching
already works in much of this corpus, so this is not a proven savings percentage.

### Accounting and budget gaps

[Usage accumulation](../../lib/h/document.ex) retains aggregate input/output/total
and cost, but loses aggregate cache and price-completeness distinctions. The web
summary shows cumulative input/output, not current context/cache breakdown.
Unknown costs contribute zero to the numeric total.

[The monetary budget](../../lib/h/session/server/generation/budget.ex) compares
recorded cost growth; unknown-priced work does not advance it. It is therefore
**not a reliable monetary ceiling for these sessions**. Turn/time limits still
apply independently. Budgets are boundary checks, not pre-authorized spend caps,
and there is no aggregate parent-plus-children monetary reservation.

Recommendations:

- Display **current context**, **cumulative input**, **cached/new/write counters**,
  and **priced/unknown coverage** separately.
- Label estimates versus provider-reported amounts and subscription quota.
  Never display missing pricing as confirmed free work.
- Preserve usage for cancelled/error/rejected attempts separately from accepted
  transcript content. Reconcile dispatches, entries, and invoices as different
  ledgers.
- If a monetary budget is configured, visibly flag incomplete pricing and offer
  an explicit pause-on-unknown policy, rather than silently implying enforcement.
- Pin model/pricing provenance at dispatch, not only a completion-time agent
  revision. Store safe scalar accounting metadata, never credentials or wire dumps.

## 5. Compaction: fix the sizing mismatch, then optimize the threshold

Current automatic compaction is primarily a context-window safeguard:

- Known model: threshold is context window minus `min(16,384, window / 2)`.
- Unknown model fallback: 96,000 estimated tokens.
- Estimator: JSON message/schema bytes divided by approximately four.
- Retention: default 20,000 **text characters**, not the same JSON/argument/image
  measure as the trigger.
- Compaction summarizer truncates tool-result text to 2,000 characters and omits
  image data; it does not inspect the omitted images.

See [compaction policy](../../lib/h/session/compaction.ex) and
[context boundary projection](../../lib/h/context.ex).

### Evidence of inefficient image compaction

Two sessions contain **52 of the 71 compactions** and all 250 newly read images:

| Session | Images | Compactions | Automatic | Compactions reducing reconstructed bytes by <10% |
| --- | ---: | ---: | ---: | ---: |
| `diy-harness-07e56f` | 237 | 24 | 23 | 13 |
| `diy-harness-58865f` | 13 | 28 | 24 | 13 |

All 26 low-reduction cases are automatic and retain images. Examples:

- `58865f`, marker **33**: approximately **1.090 MB → 1.047 MB**; the image remains,
  accounting for **98.3%** of post-cut JSON bytes. Next actual reported input is
  **6,507 tokens**. Marker **41** then removes the image, taking the request to
  approximately **41 KB**.
- `07e56f`, marker **1238**: approximately **22.651 MB → 22.642 MB**, retaining all
  28 images. Marker **1246** follows after one assistant/tool round and drops most
  images. Shared IDs also number tasks/attempts: eight ID increments are **not**
  eight transcript entries.

These reconstructed bytes use installed schemas/current projection, not a stored
historical wire request. Historical startup threshold overrides are not recorded.
Nevertheless the source mismatch and retained-image behavior are concrete.

The 71 successful compactions consume 3.09M input and 290,809 output tokens:
**0.20% of recorded input and 3.98% of output**. Their priced subset totals $1.34
(**1.45% of the priced subtotal**). Unknown pricing prevents a complete monetary
ranking. Low JSON-byte reduction does not imply equally low token reduction:
marker 33 reduces tool text from 45,908 to 845 bytes while retaining its image.
The established problem is inconsistent sizing; monetary savings from fixing it
are not measured. Repeated summary work, prefix/cache invalidation, and loss of
visual evidence are additional risks.

### Proposed correction

1. Separate **transport bytes**, **estimated model-context tokens**, and **priced
   usage**. Base64 length is not a vision token estimate. Do not count images as
   zero either.
2. Use compatible sizing in the trigger and retained-tail selector, preserving
   complete tool-call/result groups.
3. Require useful progress toward a lower post-compaction target; detect a fixed
   baseline/retained payload that compaction cannot reduce. A cooldown alone is
   insufficient if it merely sends an oversized request.
4. Preserve bounded image provenance/textual findings and make omission explicit.
   A path is not a visual summary; rereading a mutable file may not recover the
   original evidence.
5. After correcting sizing, evaluate an economic threshold below the maximum
   context window. Account for summary generation, cold-prefix/cache-write cost,
   expected remaining turns and rereads—not just raw token count.

The existing marker-only guard prevents immediate repeated compaction of an
unchanged trailing marker; one new tool round can re-enable the problem. Add a
regression with large images, **production's 20,000-character retention default**,
and repeated tool rounds. Existing automatic integration tests use a much smaller
retained-tail fixture, so their success does not prove this behavior efficient.

## 6. Concrete cost-reduction opportunities

### A. Smaller, useful initial output—not silent evidence deletion

Evaluate a **4–8 KiB default presentation budget** for text tool results, with
explicit pagination/artifact retrieval and a higher opt-in bound for necessary
context. Retain exit status, errors, paths, ranges, completeness and truncation.
For file reads, encourage targeted ranges/symbols; for search, offer bounded
structured matches/context rather than shell pipelines. For tests, return summary
and failures with a full-log reference, without claiming that omitted tests passed.

A fixed-workload counterfactual caps each existing tool-text message before its
later replay, leaving the original turn sequence and compaction boundaries fixed:

| Hypothetical text cap | Repeated bytes removed | Share of reconstructed text/arguments |
| --- | ---: | ---: |
| 16 KiB | 731 MB | **14.9%** |
| 8 KiB | 1.552 GB | **31.5%** |
| 4 KiB | 2.396 GB | **48.7%** |

**These are byte-removal potentials, not measured token, dollar or quality
savings.** They omit replacement notices, rereads, new decisions, cache changes,
schemas and images. A policy that hides relevant evidence can cost more overall.
Initial concise results preserve a stable prefix more naturally than rewriting
old messages every turn. Keep immutable storage separate from any model-facing
projection, and never falsify historical tool arguments or signed reasoning.

### B. Fewer model round trips: use Code Mode deliberately

**91.4% of responses that call tools call exactly one tool.** Some are necessarily
dependent steps; others can be composed without asking the model to inspect
large intermediate output. Code Mode can execute bounded loops, parallel reads,
filters and reductions, returning only findings needed for the next decision.

But the current installed inventory has this overhead (JSON bytes, not tokens):

| Profile/exposure | Tool schemas | Added Code Mode prompt |
| --- | ---: | ---: |
| Coding | 8,029 | none |
| Code Mode `:on` | 15,353 | about 5,084 |
| Code Mode `:only` | 10,575 | about 5 KB |

`code_mode` currently defaults to optional `:on`. Both measured Code Mode sessions
used only regular tools. Switching the explicitly selected Code Mode profile to
`:only` avoids some duplication and makes composition the intended path, while
retaining direct long-wait/control tools. It does **not** by itself establish cost
savings: even `:only` carries more metadata than the small Coding inventory.

The prompt/examples should favor **filter inside JS, return bounded evidence**,
not `return everyResult`. Consider a separately explicit modest final-output
budget; the native ~1 MiB protocol ceiling is far too generous as a cost policy.
Do not create durable inner calls, replay or new cancellation semantics merely to
measure efficiency. Maintain the existing deadline, no-replay and partial-effects
contracts. There is **no production Code Mode savings comparison** in this sample.

### C. Evaluate child work and reasoning effort as a whole task

Children account for **38.1% of input, 63.5% of output, and 51.2% of the priced
subtotal**. Their cache-read ratio is **83.0%**, versus **91.8%** for roots.
Completion-time **agent settings** show `thinking: high` for
**12,026 / 12,063 records (99.7%)**. This is not dispatched-effort coverage:
compaction explicitly requests low/off effort, and adapters may map or ignore
settings. Reasoning counters are 44.9% of output, but are not necessarily
separately billed.

Proposals to test:

- Explicit narrow goals, bounded return contracts and fewer redundant child
  explorations; avoid repeatedly sending entire source files in delegation prompts.
- Lower-cost model or lower effort for bounded retrieval/classification/test
  interpretation, escalating on uncertainty. Keep deep reasoning for difficult
  design/debugging/security-sensitive judgment.
- Family-level usage visibility and admission budgets, not just the parent's
  conversation total. Do not use current incomplete dollar accounting as a hard
  aggregate guarantee.

The current observational corpus cannot prove a cheaper model or lower effort
would complete the same tasks correctly. Evaluate total parent+children+repair
cost and elapsed time, not the apparent cheapness of one child response.

### D. Calibrate caching rather than guessing

Propagate stable cache identity through managed dispatch; observe provider/model,
request purpose, safe prefix/schema fingerprints, cache counters, timing and
opaque account-selection grouping. Do not persist raw prompts just for analytics.

A small prefix change can cost more than the tokens it removes on the next turn.
Provider expiration, routing and cache-write pricing matter. Changing accounts to
seek lower cost is not a substitute for coherent request identity or a reason to
retry unsafe work.

## 7. Ranked implementation and validation plan

| Priority | Change | Evidence / acceptance criterion |
| --- | --- | --- |
| **P0** | Correct cost/cache/completeness display and monetary-budget warning | Unknown is not zero; cumulative versus current input clear; committed ledger still reconciles; cancellation/retry usage marked incomplete where unavailable. |
| **P0** | Image-aware sizing and compaction progress tests | No base64-as-text token estimate; production-retention fixture does not repeatedly summarize without meaningful reduction; tool pairing and visual omission remain explicit. |
| **P1** | Targeted reads/search and concise paged tool output | Compare 16/8/4 KiB presentations; record rereads/errors/completion quality, not bytes alone; full evidence recoverable with scoped authorization. |
| **P1** | Code-first exposure and bounded result examples | Same task, Coding versus Code Mode; include added schemas/prompts, failures, repeated work and child cost. No automatic replay or rollback claims. |
| **P1** | Provider cache-identity propagation | Fake transport asserts identity threading, including managed Codex; later approved live study separates stable-prefix/account/model cohorts. |
| **P2** | Economic compaction target | Evaluate e.g. 32/64/96k targets only after sizing fixes; include summary and cache-reset costs plus answer quality. |
| **P2** | Child model/effort policy and family budget | Quality-controlled tasks, explicit escalation, full descendant accounting; no fabricated price for unknown models. |

### Experiment design

1. **Offline first:** deterministic synthetic/golden transcripts and fake
   providers; verify exact projections, bounds, pagination, immutable history,
   tool pairing, unknown-price behavior and no external-effect replay.
2. **Shadow measurements:** record small scalar size/provenance/usage facts at
   dispatch and settlement. Measure prefix stability and compaction reduction
   without changing prompts or storing secrets.
3. **Only with approval, fixed paid evaluation:** representative file navigation,
   multi-file edits, test failures, image-heavy work and parent/child tasks in
   disposable workspaces. Compare one change at a time; control model, effort,
   account routing and warm/cold cache conditions. Existing transcript replays
   cannot simulate how an LLM responds to missing evidence.
4. Report cost **per successfully completed task**, actual/estimated/unknown
   money separately, total and cache-read/write input, output/reasoning, tool
   round trips, rereads, repairs, compactions, elapsed time and child totals.
   Set budget and stopping criteria before dispatching any evaluation.

No precise dollar-savings promise is supported by this audit. The strongest
measured opportunity is reducing unnecessary retained/replayed tool evidence;
the most concrete correctness/performance bug is image-compaction sizing; the
most urgent trust issue is incomplete pricing presented without enough context.

## 8. P0 implementation update (after the audit cutoff)

The measurements above describe the **pre-change** corpus and must not be reinterpreted
as a post-change benchmark. The core conversation `usage` document now keeps cache-read
and cache-write counters together with *known-counter coverage*, accepted-response
pricing provenance (separate USD model-priced estimate and provider-reported subtotals),
missing/incomplete response usage, and a count of failed/cancelled/retried attempts
whose usage was not reconciled. Cache reads remain included in input; they are not
added to it. Missing normalized usage counters and unknown cache-counter coverage are
flagged as incomplete rather than interpreted as reported zero. A legacy document
without these fields has **unknown** coverage.
The web session sidebar labels these as cumulative *conversation* totals and says
current-run usage is unavailable. The monetary budget remains a boundary check on
recorded cost, **not** a guaranteed spending ceiling: unknown pricing, interrupted
attempts, subscription billing and descendant sessions are not reserved against it.
The settings UI and cost-limit failure now warn accordingly.

Automatic compaction now budgets opaque image payloads separately from base64 text,
uses that same sizing allowance for retained-tail selection, and projects a proposed
post-cut request before summarizing. Oversized requests without a useful cut fail with
`compaction_no_progress` **without a provider dispatch**. Summaries explicitly state
that image contents were omitted rather than claiming visual understanding. Synthetic
image/tool-pairing tests use the production 20,000-character retention default and
no-progress tests cover repeated rounds and coordinator reopening. The allowance is
**not a provider vision tokenizer** and cannot yield exact image tokens or prices.

**Not implemented by this P0:** provider-invoice reconciliation or exact per-attempt
usage when a provider omits it; an authoritative current-context token count; a
priced or quota-equivalent charge for subscription inference; centrally aggregated
family/worktree/instance/provider ledgers or monetary reservations; and dispatch-time
model/pricing provenance. The attempt counter signals incomplete accounting without
inventing tokens, and counts only observed settled failures (recovery of an interrupted
VM is not an invoice). The optional analytics extension remains an investigative
projection, not the source of truth. These gaps must be closed before calling a
per-provider or per-directory total an exact bill.

**Provider cache-identity propagation (P1, after the P0 update):** generation and
compaction workers now supply trusted session/conversation identity to ReqLLM dispatch.
For stock OpenAI, OpenRouter and Codex routes, a bounded opaque key derived from that
pair is stable across turns, compaction and retries, and distinct across conversations.
Codex also receives an opaque `session-id`; managed Codex retains only explicit
`session_id` / `prompt_cache_key` overrides from configured provider options, not
arbitrary provider settings. Existing explicit keys take precedence. Fake transport
and coordinator tests verify the threading, including managed retries. The key is
not persisted in conversation documents or response payloads. Other providers,
including Anthropic and Google, are not assigned synthetic cache options.
**No cache-hit improvement or monetary savings is established by these tests.**
The proposed account/model/prefix cohort study still needs separate approval and
observations; provider cache retention/routing and billing remain provider-dependent.

**Google check (after the P1 propagation):** the installed ReqLLM Google Developer
API and Vertex Gemini stream encoders have no equivalent per-conversation cache
routing key. Google implicit prefix caching requires no `session_id` or
`prompt_cache_key` option in these request bodies. `cached_content` instead names a
previously created, provider-managed cache resource; it must not be populated with
H's derived identity. The Developer API's `google_cache_control` controls whether
the provider writes cache entries, not which conversation owns them. H leaves both
unset unless explicitly configured. Fake-transport wire tests check the default
and explicit `cached_content` behavior on both Google routes and explicit
`google_cache_control` on the Developer API. ReqLLM exposes a reported-cache-read
fact when Google supplies `cachedContentTokenCount`; its absence is not a proven
zero or a provider invoice. This check does **not** establish a cache hit,
guarantee prefix retention, or justify creating an explicit cache and replaying
its contents on behalf of a session.

## 9. External research and provenance

Primary provider documentation was fetched read-only on **2026-12-30**:

- [OpenAI prompt caching](https://developers.openai.com/api/docs/guides/prompt-caching):
  shared-prefix reuse, cache identity/routing options, model-dependent retention
  and distinct cached/write pricing. A maintained session does not guarantee a hit.
- [Google context caching](https://aistudio.google.com/docs/caching): implicit
  prefix caching, usage metadata, and model-dependent support for explicit caching.
  The current page announces future January 2027 pricing changes; those were
  **not applied retroactively** to December usage.
- [Anthropic prompt caching](https://platform.claude.com/docs/en/build-with-claude/prompt-caching):
  opt-in cache controls/breakpoints, stable prefix ordering and TTL tradeoffs.
  No Anthropic-model usage appears in this cohort; this is future integration
  context, not an explanation for measured December costs.

These are changing documentation pages, not archived December invoices or proof
that every option applies to managed subscription transports. No public rates
were substituted for missing model prices.

Offline measurement VM: Elixir 1.20.5 / OTP 29. Selected installed BEAM SHA-256
values pin the projection/policy implementation used (not the original version
of every historical request):

```text
H.Context
1d2772031353242a07d6db0132c712f820bc6f3e682ac0c02c7139dd533cecd3
H.Session.Compaction
7bb3a51815a738bbd2f139ec990489b37ff36bcddff8ed74f3efb9fd8abcf068
H.CodeMode.Prompt
b2af178864c3d291012f5b2ac6adce841b9a5c5b7266e0a1623da1c686fdcb6c
H.Storage.File
a185bd1a7a2b3ff14b6bb099141a074b6c2f8f609bdd764de5fbcaa0e64d2c3b
```
