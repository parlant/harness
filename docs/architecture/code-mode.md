# Code Mode

Code Mode is an opt-in harness, not a change to the default `coding`/`pi`
profile. It runs **live async JavaScript tool calls** in the optional WASM runner.
JavaScript can await results, branch, loop, and call another tool with derived
arguments. This is not a durable JavaScript continuation or a workflow engine.

## Use

Choose **Code Mode** in the web workspace's harness picker, or create a session
with `"harness_id": "code_mode"`. Existing sessions retain their harness.
`discover` searches/describes the authorized catalogue without starting WASM.
`code` evaluates a strict JavaScript async function body with `input`, `tools`,
and `api`. Single actions can still use directly offered tools.

Source checkouts require the source-built runner described in
[`native/code_mode/README.md`](../../native/code_mode/README.md):

```sh
export H_CODE_MODE_RUNNER=/absolute/path/to/hi-code-mode
```

The daemon owns bounded runner admission. Embedded users who start session
coordinators without the daemon must also start `H.CodeMode.Admission` and may
pass `code_mode_runtime: [executable: path, admission: server]`. No executable
found means a structured error, **never a Node or Elixir fallback**. The native
live bridge uses request protocol version 2. A runner from the previous protocol
is not a compatible replacement.

## Live contract

```javascript
const contract = await api({op: "describe", ids: ["fs.read", "history.search"]});
try {
  const file = await tools.fs.read({path: input.path, limit: 20});
  if (file.truncated || file.is_error) {
    return {incomplete: true, diagnostic: file.diagnostic, content: file.content};
  }
  const history = await tools.history.search({query: input.query, limit: 5});
  return {formatted_text: file.value?.content, matches: history.value?.matches,
          history_incomplete: history.truncated};
} catch (error) {
  return {code: error.code, message: error.message};
}
```

`tools.call(id, arguments)` and the documented built-in helpers return
`Promise<Result>` and perform live host I/O. Await the promise to inspect its
result before deciding the next action. Return a JSON value as the outer answer.
Tool failures reject with an error carrying `{code, message}`. Bash retains its
existing `is_error`/exit-code semantics; a nonzero exit code must not be assumed
to imply rejection. Inspect `is_error`, `diagnostic`, and `truncated` as well as
`value`.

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
SQLite, or new dependency.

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

### Cancellation and deadlines

The Port owner remains responsive with up to **32 concurrent ephemeral callbacks**
and **256 calls total**. Replies may arrive out of order. The coordinator authorizes
each callback against the outer invocation's incarnation, task and attempt. Only
the outer worker can register callbacks; no delegate PID, reference, or call
counter is persisted. Separate callback lease identities prevent concurrent writes
from accidentally sharing a reentrant conversation lease.

A runtime deadline, runner exit or uncaught root JavaScript error closes admission
and terminates outstanding callbacks. Cooperative teardown waits for callback exit;
outer worker death also propagates through links. A caught host error does not
cancel sibling calls. Successful root return still drains outstanding calls and
continuations before final completion—returning early is not a detach operation.
Already-entered uncancellable OS operations cannot be rolled back.

The native deadline remains **120 seconds**, its hard watchdog **121 seconds**,
and the coordinator's outer deadline **125 seconds**. Signal timeout is separately
bounded by the remaining invocation deadline. Guest fuel and promise-job budgets
are independent and never replenished by a wait or reply. There is no unlimited
resident-wait mode.

Approval-required inner calls return `approval_required` before an effect and
must use the direct tool's approval UI. Contended mutations return
`workspace_busy` without persisting an inner waiter. Current authorization,
approval policy and execution contract are checked again after cwd/lease binding.
During daemon drain, no further inner effect is admitted.

### Signal waits and child ownership

Signals are **competing consumers, not broadcast**. A live waiter consumes one
queued or future signal and records consumption against the outer invocation,
without an inner task/result. Consumption commits before promise delivery.
Timeout rejects with `signal_timeout`; cancellation removes the waiter.
**Durable consumption does not guarantee observation by JavaScript**: a crash
after commit does not requeue the signal. No live waiter resumes after restart. Queued signal dedup identities remain
pinned until consumption; consumed dedup history retains 512 records. The pending
queue admits at most 1024 signals per session (individual external payloads cap
at 16 KiB); a full queue rejects new deliveries with `signal_queue_full`.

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

Minimal durable ownership on the outer task records only child submission IDs
and cleanup state. It is not an inner call/task/result/checkpoint. Cleanup targets
the exact request, not whatever happens to be running in a reused child session.
Recovery may cancel but never recreate a child, resubmit a prompt or resume source.
Partial effects remain. New children are created empty before ownership commits;
a crash in that gap may leave an empty session but cannot admit work. Parent
handoff and child admission are not globally atomic. New children inherit per-run
budget limits; there is no aggregate parent-plus-children spend reservation.
At most 32 ownership records per invocation and 128 pending obligations per session
are admitted. Cleanup uses four workers and bounded retry backoff; unavailable
targets retain their obligations and can prevent idle unload. See the
[ownership implementation](code-mode-subagent-ownership.md) and
[accepted design](code-mode-waits.md).

Exact live-request cancellation stays scoped through direct `subagent` tools in
the cancelled run: `await` only detaches its watch, while `wait` cancels its
memoized request off coordinator. A settled target is a no-op; a queued target is
withdrawn; an active target must be the sole submission in its run. Ambiguous
ownership fails closed, never falling back to a conversation-wide abort. Direct
wait cleanup reuses its existing task memo and a completion marker, not an inner
workflow. Ordinary direct-tool abort propagation is unchanged.

```javascript
// Owned parallel review; failure of the invocation closes unfinished owned work.
const reviews = await Promise.all(input.prompts.map(prompt =>
  tools.agents.wait({prompt, read_only: true})
));
return reviews.map(r => ({answer: r.value?.answer, truncated: r.truncated}));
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

## Validation and release limitations

Surface tests cover authorized inventory, exact signatures, schema-valid live
examples, envelope fields, ranking, pagination, byte budgets, and extension
metadata. The editor extension tests use a paired fake host and disposable
workspace to check the direct adapter contract; they do not prove live-runner
execution or VM-restart durability. Native/runtime integration and interruption
coverage are separate from these surface tests. Optional real-runtime tests
require `H_CODE_MODE_RUNNER`.

The live-waits integration was validated with 992 core tests passing (one excluded),
253 web tests passing (one excluded), and 12 editor-extension tests passing.
Formatting, warnings-as-errors compilation, and usage-rule documentation validation
passed. The updated native runner passed six Cargo tests, Clippy, smoke, and all
31 protocol cases, including the 120-second deadline and 121-second watchdog cases.
The native root-failure semantics require a freshly built runner; an earlier v2
runner can still drain pending waits instead of promptly terminating on failure.

Recovery evidence includes SIGKILL/fresh-BEAM signal consumption with a blocked
live evaluator (no requeue or waiter/source restart), terminal ownership cleanup
from file storage (cancel only, no submit/provider replay), coordinator crash
cleanup, target admission tombstones, and ambiguous cleanup-commit failures.
The ownership VM fixture seeds the terminal cleanup boundary; it is not a native
WASM invocation running across a VM restart.

These tests are not a sandbox certification. No OS sandbox, hard native RSS
ceiling, independent escape audit, cross-platform distribution verification, or
signed/notarized H.app verification is claimed here. Before distribution,
review native advisories, assemble full transitive license notices, measure
aggregate native memory, and run signed/relocated artifact tests on each
supported target. No new Hex, storage, or transport dependency is introduced.

Historical research and rationale: [`research/code-mode/`](../../research/code-mode/README.md).
Those documents may describe earlier designs rather than the live API above.
