# Code Mode

Implemented in core. Code Mode is an opt-in harness, not a change
to the default `coding`/`pi` profile. The implementation uses **prepare → execute
→ reduce**, not transparent durable JavaScript continuations.

## Use

Choose **Code Mode** in the web workspace's harness picker, or create a session
with `"harness_id": "code_mode"`. Existing sessions retain their harness.
`discover` searches/describes the authorized catalogue; `code` evaluates a strict
JavaScript async function body with explicit `input`, `results`, and `h` values.
Single actions can still use direct read/write/edit/bash tools.

Source checkouts require the source-built runner described in
[`native/code_mode/README.md`](../../native/code_mode/README.md):

```sh
export H_CODE_MODE_RUNNER=/absolute/path/to/hi-code-mode
```

The daemon owns a bounded runner-admission process. Embedded users who start
session coordinators without the daemon must also start `H.CodeMode.Admission`
and may pass `code_mode_runtime: [executable: path, admission: server]`.
No executable found means a structured error, **never a Node or Elixir fallback**.
The standalone bundle source-builds and includes the helper, and `h-daemon`
selects its adjacent executable. H.app uses that bundle and its existing
inside-out signing pipeline, with a post-signing runner smoke check.

## Contract

```javascript
return h.plan([
  h.fs.read({path: input.path}, "file"),
  h.history.search({query: input.query, limit: 5}, "history")
], {on_error: "continue", reduce:
  "return results.map(r => ({label:r.label, value:r.value, error:r.is_error, truncated:r.truncated, entry:r.entry_id}));"
});
```

`h.call(id, arguments, label?)` and namespace helpers create **descriptors**.
Even `await h.fs.read(...)` only returns a descriptor; it performs no host call.
Return `h.plan` explicitly. A non-plan JSON value is returned directly.

The exact plan is `{type:"h.code.plan",version:1,operations,on_error,reduce?}`.
Operations are `{function,arguments,label?}`. There are at most 64 operations,
256 KiB of plan JSON, 32 KiB of source/reducer, 32 levels of plan nesting, and
160 bytes per label. Validation rejects unknown fields, ungranted functions,
invalid tool arguments, non-JSON values and unsupported versions before effects.
The catalogue includes seven built-in IDs:

| ID | Delegated tool |
| --- | --- |
| `fs.read`, `fs.write`, `fs.edit` | read, write, edit |
| `exec.bash` | bash |
| `history.search` | search_history |
| `agents.wait` | new read-only child, synchronous settlement |
| `signals.wait` | coordinator-parked external signal wait |

## Progressive discovery

`discover` is pure host-side metadata lookup; it does not start WASM or execute
any tool. Its operations are:

- `namespaces`: authorized namespace names and counts.
- `overview`: short authorized cards.
- `namespace` with `namespace`: cards within one namespace.
- `search` with `query`, optional `namespace`, and optional `include: 0..2`:
  lexical BM25 ranking with exact ID/alias priority; optionally attach compact
  declarations/result hints to the highest-ranked matches.
- `describe` with `ids`: complete argument schemas, descriptor declarations,
  result contracts, warnings and validated prepare/reduce examples.
- `batch` with `requests`: up to eight non-nested operations above.

Pages default to five cards/twenty descriptions, cap at twenty items, and carry
`revision`, `truncated`, and `next_cursor`. Pass the cursor back with the same
operation/query/IDs/namespace/include; changed authority or metadata invalidates
it. Whole definitions are paged, never silently cut. Compact search hints mark
`compact_truncated`; obtain `describe` before relying on a shortened signature.
Batch `next_index` identifies the first omitted request: resubmit that suffix
(indices then restart at zero). Each included response has its **own** cursor;
a complete batch does not mean every inner page is complete.

Host APIs default to 64 KiB JSON per response, configurable between 512 bytes and
128 KiB; the model tool uses the default. Namespace names cap at 64 bytes, function
IDs at 128 bytes, query at 1 KiB/32 terms. Raw metadata caps at 49,152 bytes per
record and **8 MiB total**, with at most 10,000 registered tools. Request-local
immutable snapshots validate schemas, retain lexical indexes, and enrich only
requested definitions. They contain runtime module bindings and are **never
persisted or sent to clients**. They are rebuilt at authorization boundaries.
See [reproducible retrieval measurements](../../scripts/benchmarks/catalogue_ranker.md).
These are synthetic retrieval tests, not measured LLM token/cost savings.

Every model turn receives a regenerated authorized namespace directory/cards and
revision, capped at 16 KiB. Trusted daemon options `code_mode_inline_budget: n`
(default zero) permit whole inline contracts, charging one UTF-8 byte per estimated
token; this is a budgeting approximation, not a provider-tokenizer guarantee.
`code_mode_exposure: :on` retains direct tools except discoverable history when
both Code Mode entry points are granted. `:only` defers fully adapted tools but
retains direct `subagent` controls because `agents.wait` covers only a subset.
Exposure never grants authority. Compaction receives read-only inventory.

### Installed extension adapters

An already registered trusted `H.Tool` can opt in via optional `code_mode/0`:

```elixir
def code_mode do
  %{id: "editor.buffer_summary", version: 1,
    summary: "Read a revision-checked editor buffer summary.",
    aliases: ["open buffer"], tags: ["editor"]}
end
```

Aliases/tags default to empty lists. Metadata callbacks must be pure/bounded;
they are installed code, not sandboxed. Argument schemas and replay/mutation facts
come from the normal tool callbacks. IDs must be unique; builtin tool-name/ID
impersonation, recursive code/discover adapters, malformed metadata and external
schema references fail closed. Only currently granted registered bindings enter
discovery. Unknown and denied IDs have the same unavailable result.

Extension calls use `h.call("editor.buffer_summary", arguments, label)`; arbitrary
namespace JS helpers are not generated. Unknown extension result details are not
forwarded to reducers: public text/evidence pointers remain available and `value`
is null. The concrete editor-host extension registers an **Editor Code Mode**
profile alongside its unchanged coding profile. Discovery describes the installed
adapter, not a promise that an editor is connected. Disconnects/revision mismatch
remain normal tool errors. There is no MCP transport, pending-connection polling,
hot plugin loader, embedding/vector service, SQLite, or new dependency.

Prepared child operations pin an execution-contract fingerprint (binding identity,
version, fixed arguments, validation schema and replay/mutation policy). Presentation
prose has a separate revision and does not invalidate execution. Change the adapter
version when semantics change. At dispatch, removal/replacement/revocation or contract
change fails with `catalogue_version_unavailable`; no alternative adapter is chosen.
Legacy unpinned operations can resolve only the original seven builtin bindings.
Safe restart attempts still check the pin; ambiguous unsafe effects never replay.
Audit children persist a plain stock-binding policy marker, enforced even when
generic daemon startup/client lookup reopens them before the parent.
Already admitted child submissions are watched without resubmission; a missing
submission requires fresh admission and cannot relax its persisted child policy.


## Durable execution and authority

1. A one-shot external runner prepares JSON. It cannot access host tools.
2. The coordinator validates the whole plan and atomically commits the parent
   wait plus owned operation tasks before scheduling effects.
3. Operations run sequentially through ordinary tool validation, current grants,
   approvals, workspace leases, budgets and worker attempt fencing. The parent
   holds no lease. Long signal/subagent waits hold no evaluator worker.
4. Each result is committed as `code_result`; the provider gets only the outer
   `tool_result`, not synthetic tool calls or orphan results.
5. A fresh runner can reduce bounded projections of committed evidence. Source
   and reducers are not restarted automatically after an interrupted attempt.

`on_error: "stop"` skips undispatched operations after a failure and does not
run the reducer. `continue` executes subsequent operations and permits the
reducer to summarize both successes and errors. A successful reducer's result
can therefore be successful despite failed operations; inspect `is_error` and
the execution evidence. Without a reducer, any failed operation makes the outer
result unsuccessful. Aggregate-result exhaustion always stops the plan.

Unsafe interrupted write/edit/bash effects are **not replayed**, including when
an external write happened before its result could commit. Safe nested reads
may retry under the normal restart limit. Recovery reconstructs missing bounded
result projections from committed entries. Abort traverses owned plan children,
clears approvals and waits, cancels workers/child sessions, and releases queued
and held leases. Drain lets admitted work settle but parks later operations;
reopening resumes persisted intent, not an interpreter stack.

The guest has no ambient filesystem, network, BEAM, provider credentials or
session history. Host tools retain delegated authority: **host read is not
filesystem confinement**, and a workspace lease is only writer coordination.
Discovery is not an authorization token; current grants are checked at dispatch.

## Per-file audit and budgets

A bounded manifest can map to `h.agents.wait({prompt: ...}, file)` operations,
then reduce their answers. This first implementation is deliberately sequential,
with new read-only children only: no arbitrary await/steer of existing children,
parallel repair jobs or general workflow engine. Prompts must state the rubric,
expected evidence and missing-evidence behavior. A report is not proof of audit
completeness or a coherent filesystem snapshot.

Child tools are the intersection of prepared and current **stock implementation**
read/history grants; same-named replacement implementations cannot inherit these
read-only guarantees.
Explicit approval gates remain sticky and new stricter gates apply at dispatch.
Child limits are at most eight turns/five minutes, narrowed by parent policy.
When a parent cost ceiling exists, each child receives a bounded share of the
remaining allowance. That share is durably reserved at child-dispatch intent,
**not refunded**, and counted against subsequent parent admission and allocation.
A stable run-budget ID preserves reservations across automatic compaction and
restart; an explicit new run resets accounting. This conservative reservation
scheme is not aggregate actual-spend billing: provider calls are checked only at
turn boundaries and may overshoot, and unknown provider costs remain unknown.

## Evidence and presentation

Reducers receive allowlisted structured values, public text, string task/entry
IDs, error metadata and explicit truncation flags. Per-result JSON is capped at
32 KiB, aggregate at 256 KiB. Images/private detail fields are not copied.
Read text is the existing formatted output, not reconstructed raw file contents.
Oversized evidence becomes an explicit incomplete-evidence notice with an entry
pointer. `code_result` is excluded from provider history/search projection.

The outer result includes a bounded `details.execution` projection: parent,
operation nodes, sequential dependency edges, status/outcome and artifact IDs.
Web activity exposes inner results and live operation labels; the outer inspector
renders an accessible, escaped, scroll-bounded evidence table with artifact links.
This is a table-first sequential DAG view, not a parallel graphical scheduler.
Terminal rendering, tree filtering and export recognize inner tool evidence.

## Validation and release limitations

Tests use disposable stores, fake providers, and only required supervised children.
Coverage includes real WASM Port calls and end-to-end execution, owner-death native
cleanup, admission, validation/discovery, result bounds, approvals/revocation,
subagent policy, conservative budgets and compaction, cancellation/leases, drain,
file-store reopen, worker interruption, and **OS BEAM SIGKILL** during a nested
unsafe effect plus an independent parked signal plan. The native suite exercises
fuel, memory, jobs, framing, strict serialization and EOF/watchdog behavior.
Run optional real-runtime Elixir tests with `H_CODE_MODE_RUNNER` set.

These are regression tests, not a sandbox certification. Only macOS arm64 native
execution has been exercised. No OS sandbox, hard native RSS ceiling, independent
escape audit, cross-platform distribution verification, or signed/notarized
H.app verification is claimed. The build/sign/smoke wiring is implemented but a
complete packaged-app build was not run for this change. Before distribution,
review current native advisories, assemble full transitive license notices,
measure aggregate native memory, and run signed/relocated artifact tests on each
supported target. The optional native dependency does not alter Hex, storage or
transport dependencies.

Research and rationale: [`research/code-mode/`](../../research/code-mode/README.md).
The referenced Elixir skill was unavailable in the searched installed locations;
checked-in OTP/style rules were used.
