# Code Mode architecture

Code Mode is an opt-in harness, not a change to the default `coding`/`pi`
profile. It runs **live async JavaScript tool calls** in the optional WASM runner.
JavaScript can await results, branch, loop, and call another tool with derived
arguments. This is not a durable JavaScript continuation or a workflow engine.

This is the canonical architecture and contract for the implemented live bridge.
The [runner guide](../../native/code_mode/README.md) covers building and its wire
ABI; [release records](../announcements/v0.11.0/README.md) record artifact-specific
verification. Earlier prepare/execute/reduce designs in `research/` are historical.

## Use

Choose **Code Mode** in the web workspace's harness picker, or create a session
with `"harness_id": "code_mode"`. Existing sessions retain their harness.
`discover` searches/describes the authorized catalogue without starting WASM.
`code` evaluates a strict JavaScript async function body with `input`, `tools`,
and `api`. Single actions can still use directly offered tools.

Native releases include `hi-code-mode`; the Hex package does not. Source and
Hex users must build the optional runner described in
[`native/code_mode/README.md`](../../native/code_mode/README.md):

```sh
export H_CODE_MODE_RUNNER=/absolute/path/to/hi-code-mode
```

The daemon owns bounded runner admission. Embedded users who start session
coordinators without the daemon must also start `H.CodeMode.Admission` and may
pass `code_mode_runtime: [executable: path, admission: server]`. No executable
found means a structured error, **never a Node or Elixir fallback**. The native
live bridge uses request protocol version 2. A runner from the previous protocol
is not a compatible replacement. Earlier development v2 binaries also predate
prompt uncaught-root-failure cleanup; use the runner built with this source or
included in the matching release.

## Components and persistence

| Component | Responsibility | Durable state |
| --- | --- | --- |
| `H.Harness.CodeMode`, `H.CodeMode.Catalogue` | Offer authorized discovery and regenerate inventory for each model turn | Ordinary harness/agent configuration; no catalogue module bindings |
| `H.Session.Server` and `H.Session.CodeMode.Live` | Commit the outer unsafe tool intent, authorize callbacks and fence results | Outer `code` task and its normal transcript result |
| `H.CodeMode.Admission`, `H.CodeMode.Runtime` | Bound native runners, own the Port and linked callback processes | None |
| `hi-code-mode` | Execute a source-built QuickJS WASM guest under Wasmtime; exchange live NDJSON calls | None; one interpreter per invocation |
| `H.Session.CodeMode.Signals` | Register live signal consumers and commit consumption before delivery | Existing session signal document, not a live waiter |
| `H.Session.CodeMode.LiveSubagents`, `SubagentTarget` | Submit/watch children and cancel exact owned requests | Child sessions/submissions plus minimal outer-task cancellation records |

There is one durable unsafe outer tool invocation, not a task per JavaScript call.
Callbacks run outside coordinator commits. The coordinator rechecks their current
authority and invocation identity before dispatch. The native guest has no direct
access to the BEAM, tools, credentials or store. Only public projected results
cross back into JavaScript. History ancestry, child launch lineage, cancellation
ownership, OTP supervision and client navigation remain separate structures.

On restart, an interrupted outer invocation produces an interrupted result; no
source or promise resumes. Old durable plans are readable as history but are
interrupted rather than executed or reduced. Ordinary child histories and signal
consumption survive independently; cancellation recovery is described below.

## Live contract

```javascript
const contract = await api({op: "describe", ids: ["fs.read", "history.search"]});
try {
  const file = await tools.fs.read({path: input.path, limit: 20});
  if (file.truncated || file.is_error) {
    return {incomplete: true, diagnostic: file.diagnostic, content: file.content};
  }
  const history = await tools.history.search({query: input.query, limit: 5});
  return {formatted_text: file.value?.content ?? null,
          matches: history.value?.matches ?? [],
          history_incomplete: history.truncated};
} catch (error) {
  return {code: error.code, message: error.message};
}
```

`tools.call(id, arguments)` and the documented built-in helpers return
`Promise<Result>` and perform live host I/O. Await the promise to inspect its
result before deciding the next action. Return a JSON value as the outer answer.
Dispatch/validation failures reject with an error carrying `{code, message}`.
A completed tool result can instead resolve with `is_error: true`: this includes
Bash nonzero exits and `agents.wait`/`agents.await` outcomes marked `unanswered`
or `withdrawn`. Those do not automatically enter `catch` or reject `Promise.all`.
Inspect `is_error`, `diagnostic`, and `truncated` as well as `value`. The outer
return must be strict JSON; use explicit null/default values rather than leaving
`undefined` properties after optional chaining.

The live envelope is exactly:

```typescript
type Result = {
  function: string | null;
  content: Array<{type: "text"; text: string}>;
  value: Value | null;
  truncated: boolean;
  is_error: boolean;
  diagnostic: string | null;
};
```

There is no label, task ID, or entry ID in this envelope. `Value` is a bounded,
function-specific projection, not arbitrary tool details. Read `value.content`
is **formatted public text**, including line numbers and truncation notices,
not raw file bytes; do not treat it as raw JSON file content. Extension calls
have `value: null`; their bounded public text is in `content`. Images and private
detail fields are not copied into JavaScript. Individual projections are capped
at 32 KiB JSON, 256 content blocks, and 100 history matches. Oversized projections
set `truncated: true` and `value: null` and replace content with a notice.
Truncation means incomplete evidence, not a coherent source snapshot.

The live catalogue includes these built-in IDs when their underlying tools are granted:

| ID | Delegated tool |
| --- | --- |
| `fs.read`, `fs.write`, `fs.edit` | read, write, edit |
| `exec.bash` | bash |
| `history.search` | search_history |
| `signals.wait` | wait_signal, with an ephemeral live waiter |
| `agents.wait`, `agents.start`, `agents.await` | submission-scoped subagent adapters |

Direct `subagent` and `wait_signal` controls remain available when granted,
including in `:only` exposure mode. Use them for longer zero-worker parked waits;
live waits retain the interpreter and its admission slot.

## Progressive discovery

`discover` is pure host-side metadata lookup; it does not start WASM or execute
any tool. Its operations are:

- `namespaces`: authorized namespace names and counts.
- `overview`: short authorized cards.
- `namespace` with `namespace`: cards within one namespace.
- `search` with `query`, optional `namespace`, and optional `include: 0..2`:
  lexical BM25 ranking with exact ID/alias priority; optionally attach compact
  declarations/result hints to the highest-ranked matches.
- `describe` with `ids`: complete argument schemas, async function declarations,
  result contracts, warnings and live-call examples.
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
retains direct `subagent` and `wait_signal` controls for longer parking and the
broader direct control API. Exposure never grants authority. Compaction receives
read-only inventory.

The default exposure is `:on`: selecting the Code Mode harness makes composition
available, not mandatory. These are trusted startup options, not public agent
fields. There is currently no `--code-mode` flag, `/codemode` command or web
exposure selector. User-selectable modes and stronger model guidance are
[proposed follow-up work](../../research/code-mode/09-guidance-and-exposure-prompt.md),
separate from [Pi Roam's broader script-only capability gap](../../research/code-mode/08-roam-gap-and-exposure.md).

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

Extension calls use `await tools.call("editor.buffer_summary", arguments)`; arbitrary
namespace helpers are also available for installed IDs; `tools.call` avoids any
property-name conflicts. Unknown extension result details are not
forwarded to JavaScript: bounded public text remains in `content` and `value`
is null. The concrete editor-host extension registers an **Editor Code Mode**
profile alongside its unchanged coding profile. Discovery describes the installed
adapter, not a promise that an editor is connected. Disconnects/revision mismatch
reject the call with an error carrying `{code, message}`. There is no MCP
transport, pending-connection polling, hot plugin loader, embedding/vector service,
SQLite integration, or additional Hex dependency in this bridge.

## Execution, authority, and interruption

Discovery definitions identify execution as `async_host_call`. Calls cross the
live host bridge; JavaScript receives each completion and can make further calls.
`api(query)` is asynchronous metadata discovery using **the same argument schema
as `discover`**, including `op`, `namespace`, and bounded non-nested batches. Its
result is the discovery response, not a tool-result envelope. For example:

```javascript
const page = await api({op: "search", query: "editor buffer", include: 1});
return page;
```

Current host grants and argument schemas govern dispatch. Discovery, cursors,
and public revisions never authorize an effect. The guest has no ambient
filesystem, network, BEAM, provider credentials, package imports, or session
history. Host tools retain delegated authority: **host read is not filesystem
confinement**, and workspace leases coordinate writers rather than confining
paths. A trusted extension remains daemon code, not sandboxed model content.

Live host calls do not create a durable call log or a resumable interpreter
stack. Do not infer per-call durable intent, execution-contract replay pins,
exactly-once effects, or automatic call recovery from a catalogue revision or
supervised worker. Interrupted JavaScript is never automatically restarted.
An effect may have happened even if no result reached JavaScript. Inspect the
external state before explicitly retrying unsafe work. A caught failure does
not roll back earlier effects.

Approval-required inner calls return `approval_required` before an effect and
must use the direct tool's approval UI. Contended mutations return
`workspace_busy` without persisting an inner waiter. Current authorization,
approval policy and execution contract are checked again after cwd/lease binding.
During daemon drain, no further inner effect is admitted.

### Cancellation and deadlines

The Port owner remains responsive with up to **32 concurrent ephemeral callbacks**
and **256 calls total**. Replies may arrive out of order. The coordinator authorizes
each callback against the outer invocation's incarnation, task and attempt. Only
the outer worker can register callbacks; no delegate PID, reference, or call
counter is persisted. Separate callback lease identities prevent concurrent writes
from accidentally sharing a reentrant conversation lease. The lease monitors the
callback; stop-holder requests route to the coordinator and revalidate the lease
generation and invocation fence. They cancel the outer Code Mode tool, not the
whole conversation. Persisted/client holder projections contain only plain session
and conversation coordinates.

A runtime deadline, runner exit or uncaught root JavaScript error closes admission
and terminates outstanding callbacks. Cooperative teardown waits for callback exit;
outer worker death also propagates through links. A caught host error does not
cancel sibling calls. Successful root return still drains outstanding calls and
continuations before final completion—returning early is not a detach operation.
Already-entered uncancellable OS operations cannot be rolled back.

### Resource limits

| Resource | Implemented bound |
| --- | --- |
| Native runner admission | Four slots per daemon by default; excess calls return `runtime_busy` |
| Host callbacks | 32 concurrent, 256 total per invocation, including `api` discovery |
| Native deadline / hard watchdog / coordinator deadline | 120 / 121 / 125 seconds |
| Source / each wire frame including newline | 32 KiB / 1 MiB |
| QuickJS accounted heap / WASM linear memory | 32 MiB / 64 MiB |
| Guest fuel / promise jobs | 400,000,000 / 10,000 across the entire invocation |
| Projected tool result | 32 KiB JSON |

Signal timeout is separately bounded by the remaining invocation deadline. Fuel
and job budgets are never replenished by waits or replies. Live waits retain a
runner slot; there is no unlimited resident-wait mode. Confirmed runner exit
releases admission immediately. Owner loss or unconfirmed cleanup retains the
slot for a 125-second watchdog grace period; worker death alone is not proof of
native process exit.

The admission module accepts explicit limits from 1 to 16 for embedded setups;
production starts it with the default four. This is not machine-wide admission,
a hard RSS ceiling, or an aggregate billing limit. WASM memory bounds do not
cover native compilation, the BEAM, or host callbacks. See the
[native resource review](../announcements/v0.11.0/native-review.md#resources-and-accepted-operational-limit)
for measurements and operating caveats.

## Signal waits

Signals are **competing consumers, not broadcast**. Authorization, queue inspection
and live-waiter registration occur in one coordinator operation, preventing a
lost wakeup between checking and subscribing. Direct and live waiters share
runtime registration order; recovered direct waits precede fresh registrations,
with task ID ordering among recovered waits. Registration order is not durable.

A live waiter consumes one queued or future signal and records consumption against
the outer task, without an inner task/result. Consumption commits before promise
delivery. A per-wait timeout rejects with `signal_timeout`; the coordinator's
outer deadline rejects with `invocation_expired` (native/runtime termination can
occur earlier). Cancellation removes the monitored waiter and timer. No writer
lease is held while waiting.

**Durable consumption does not guarantee observation by JavaScript.** A crash
after commit does not requeue the signal, and no live waiter resumes after
restart. Pending dedup identities remain pinned until consumption; consumed
history retains 512 records. The queue admits at most 1024 pending signals per
session, with 16 KiB per external payload. A full queue rejects new deliveries
with `signal_queue_full`; duplicate receipts remain readable and legacy oversized
queues can drain. Signal `value` contains identifiers/topic, not an arbitrary
payload object; bounded public payload text is in `content`.

## Subagent ownership and cleanup

Subagent lineage, cancellation ownership, and observation are separate:

| Operation | Ownership | Invocation ends |
| --- | --- | --- |
| `agents.wait({prompt, ...})` | Owns its newly submitted request, not the child session | Cancel unfinished owned work |
| `agents.start({prompt, ...})` | Explicit background handoff | Admitted work continues |
| `agents.await({session_id, request_id})` | Watches an exact existing request only | Remove watch, do not cancel work |

`wait` and `start` may target an existing direct child using `session_id`, or create
a new child. `await` requires both identifiers; it never guesses the latest
submission. New-child options retain depth/grant, read-only, cwd, model and
thinking restrictions. Passing a separate prepared worktree remains the way to
isolate parallel writers; a lease is coordination, not filesystem confinement.

### Durable boundary and admission

A live `wait` owns its new **submission**, never the entire child session. The
outer task stores at most 32 records in `memos["code_subagent_ownership"]`, each
containing `session_id`, `conversation_id`, `request_id`, and `cleanup`
(`pending` or `done`). No inner prompt, result, callback, interpreter checkpoint
or workflow is stored there. Child sessions retain their ordinary independent
history. `start` adds no cancellation obligation; `await` only watches.

For a new child, the callback creates an **empty**, lineage-anchored session,
commits ownership on the outer task, then submits work. A crash between creation
and ownership may leave an empty child, but cannot admit a request. Recovery never
recreates a missing session or resubmits a prompt.

The parent's successful `:own` acknowledgment is the dispatch handoff: identity,
current grants, deadline, schema/contract, approvals, parent cost/elapsed budget
and capacity have been checked, and a wait's ownership has committed. Child
admission is a subsequent commit, **not a globally atomic cross-session grant
check**. `start` hands off background work at that acknowledgment. New children
inherit configured per-run budget limits; there is no aggregate
parent-plus-children spend reservation or hard monetary cap.

### Exact target cancellation

The target's single writer orders cancellation against admission:

- A missing request becomes a durable terminal tombstone, fencing late submit
  through normal request-ID deduplication.
- A queued request is withdrawn individually.
- An active request must be the sole submission in its generation or automatic
  compaction. Ambiguous ownership fails closed, never broad-aborting a later or
  merged run.
- A terminal request is a no-op even if unrelated work is now active.

Invocation-owned requests enter isolated runs. Inbox promotion, tool rounds,
automatic compaction and recovery do not merge unrelated follow-ups or steering
into them. Cancellation leaves unrelated inbox work queued. Explicit continue
promotes the oldest segment; when isolated, continue completes its own receipt
without joining that run. An already-queued manual compaction is promoted after
targeted cancellation. A queued submit whose callback has died is rejected by
the target coordinator before dispatch.

Exact cancellation is an **internal cleanup operation**, not another JavaScript
or public command API. Direct `subagent` controls still offer broader `abort`
semantics; observing a request is not authority to cancel its conversation.

### Cleanup lifecycle and recovery

Ended/dead/expired outer invocations and revoked code/subagent grants close the
owned scope. Cleanup runs outside the parent single writer and storage commits,
in at most **four concurrent supervised workers per session**. Each target
acknowledgment commits independently, so one suspended child does not block the
others. Failures use runtime-only exponential retry backoff from one to sixty
seconds. Live scopes and in-flight workers are checked once per second;
all-failed closed scopes wait until the next retry.

Admission of another live `wait` stops at **128 pending obligations per session**,
in addition to the 32-record per-invocation limit. Only successful target
acknowledgments set `cleanup` to `done`. An ambiguous cleanup write failure stops
further writes; recovery reconciles durable records instead of continuing with
uncertain storage state.

Pending obligations survive terminal outer status, keep the catalog `active`,
block idle unload, and retry after coordinator/VM restart. Missing, quarantined,
unavailable or ambiguous targets remain pending, potentially indefinitely.
Recovery **cancels only**: it never recreates children, resubmits work or resumes
JavaScript. Cancellation is eventual; child work may progress before cleanup
arrives, and completed effects cannot be undone.

Exact live-request cancellation stays scoped through direct `subagent` tools in
the cancelled run: `await` only detaches its watch, while `wait` cancels its
memoized request off coordinator. A settled target is a no-op; a queued target is
withdrawn; an active target must be the sole submission in its run. Ambiguous
ownership fails closed, never falling back to a conversation-wide abort. Direct
wait cleanup reuses its existing task memo and a completion marker, not an inner
workflow. Ordinary direct-tool abort propagation is unchanged.

## Live examples

```javascript
// Owned parallel review; failure of the invocation closes unfinished owned work.
const reviews = await Promise.all(input.prompts.map(prompt =>
  tools.agents.wait({prompt, read_only: true})
));
return reviews.map(r => ({answer: r.value?.answer ?? null,
                         is_error: r.is_error, diagnostic: r.diagnostic,
                         truncated: r.truncated}));
```

```javascript
// Background handoff followed by observation does not acquire ownership.
const launched = await tools.agents.start({prompt: input.prompt, read_only: true});
if (launched.truncated || !launched.value) return {inspect_child: true};
const id = launched.value;
return await tools.agents.await({
  session_id: id.child_session_id, request_id: id.request_id
});
```

```javascript
// A pending wait does not block another host call. An external actor delivers
// the signal after seeing the trigger file; neither operation is rolled back.
const ready = tools.signals.wait({topic: "build.ready", timeout_ms: 10000});
await tools.fs.write({path: "trigger-build", content: "ready"});
return (await ready).value;
```

## Verification and distribution boundaries

Use these tests as evidence for specific boundaries, not a blanket durability
or security claim. Optional real-runtime cases require `H_CODE_MODE_RUNNER`.

| Boundary | Evidence |
| --- | --- |
| Authorized inventory, contracts, paging, ranking and result bounds | [Code Mode tests](../../test/h/code_mode/) (`catalogue_*`, `contracts`, `result`, `prompt`, `discover`) |
| Live native calls, concurrency, root failure and callback teardown | [Execution integration](../../test/h/code_mode/execution_test.exs), [runtime](../../test/h/code_mode/runtime_test.exs), [native protocol suite](../../native/code_mode/tests/protocol.py) |
| Reauthorization, stale attempts, leases and stop-holder fencing | [Live authorization](../../test/h/code_mode/live_authorization_test.exs) |
| Signal ordering, queue capacity and no replay after SIGKILL | [Signals](../../test/h/code_mode/signals_test.exs), [fresh-BEAM signal recovery](../../test/h/code_mode/signals_vm_test.exs) |
| Exact cancellation, late admission, isolation and descendants | [Target](../../test/h/code_mode/subagent_target_test.exs), [descendant cancellation](../../test/h/code_mode/descendant_cancellation_test.exs) |
| Bounded ownership, retries and ambiguous commits | [Live subagents](../../test/h/code_mode/live_subagents_test.exs) |
| File-backed cancellation-only recovery | [Ownership VM restart](../../test/h/code_mode/subagent_ownership_vm_test.exs) |
| Unsafe outer interruption and historical-plan compatibility | [VM restart](../../test/h/code_mode/vm_restart_test.exs), [legacy recovery](../../test/h/code_mode/legacy_recovery_test.exs) |

The ownership VM fixture seeds a terminal cleanup boundary directly; it does not
run native WASM across a VM crash. The signal VM fixture uses a blocked live
fake evaluator. Neither implies interpreter resumption. Editor-extension tests
use a paired fake host; they validate the adapter, not an independent native
sandbox or recovery mechanism.

The [0.11.0 publication record](../announcements/v0.11.0/README.md) records native
platform builds, signed/notarized H.app verification and upgrade evidence. The
[native review](../announcements/v0.11.0/native-review.md) records advisory and
resource dispositions, including unresolved QuickJS guest-interpreter risk;
[notice packaging](../../native/code_mode/notices/README.md) covers the native
license inventory. These are revision-specific records, not permanent clearance
for future dependency changes.

No OS sandbox, hard native RSS ceiling, independent escape audit, measured LLM
token/cost savings, interactive Sparkle GUI relaunch, or macOS permission
continuity is established by these architecture tests. Host tools retain host
user authority. Re-run the relevant artifact/security/resource gates for each
release rather than treating source tests as distribution approval.

Historical research: [`research/code-mode/`](../../research/code-mode/README.md).
