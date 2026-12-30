# Architecture

[Open the interactive architecture atlas](architecture/map.html) in a browser for a
zoomable tour of client connections, session execution, and the four lifetimes. The HTML
file works offline.

This guide describes implemented runtime boundaries. Detailed contracts live in
[Extensions](extensions.md), [Subagents](architecture/subagents.md), and the single
[Code Mode architecture](architecture/code-mode.md) guide. Daemon-native [MCP
integration](architecture/mcp.md) remains a proposal; the separate [`hi-mcp`
CLI](hi/mcp.md) does not implement it. See [status and remaining work](roadmap.md) for
scope, and the [documentation index](README.md) for operator guides.

The engine is the root Mix application (`:harness`, `H.*`). It owns session state and
runs work even when no client is attached. Phoenix is a separate Mix application; the
terminal client is a separate Rust binary. Neither is required to run the engine.

## Four structures with different lifetimes

| Structure | What it answers |
|---|---|
| `H.Session`, `H.Conversation`, `H.Entry` | Which immutable entries are visible here? A fork inherits its parent's visible prefix through a selected entry; a spawned subsession starts a fresh root conversation anchored immutably to its parent session's launch entry (`Catalog.parent`). |
| `H.Task` ownership | Which run owns this work? A generation can own tool calls; forking history does not copy or cancel them. |
| OTP supervision | Which live processes stop or restart together? A temporary `H.Session.Supervisor` wraps a per-session `:one_for_all` supervisor for the coordinator and its task supervisor. Repeated failures can quarantine one session. |
| Client cursor | Which session, branch and page is this client displaying? Navigation is not a mutation of shared history. |

## From command to effect

1. `H.Daemon` validates the command and routes it to the session's single writer,
   `H.Session.Server`. The coordinator stages transitions in order and can commit
   multiple batches in one storage call. A command's `request_id` and fingerprint
   distinguish a retry from a conflicting submission.
2. A batch can change entries, tasks, submissions and conversation documents together.
   On a fork, `agent` configuration is inherited as of the fork entry; `live`, `inbox`
   and `usage` start at their initial values.
3. Provider and direct worker-tool calls run **after intent is committed**, not
   inside storage commits. Worker messages are fenced by incarnation, task and
   attempt; the coordinator commits outcomes. Direct approval/signal/subagent    waits
   park without retaining a worker. Code Mode commits one outer unsafe    invocation,
   not an intent/result log for every inner callback. Streaming    progress may be
   published before it is flushed; only committed frames advance    the client's durable
   cursor.
4. `H.Context` projects visible history and selected tools into a model request. For
   example, if a fork cuts off a tool result, the projection supplies an interrupted
   result without changing the transcript. `H.Provider.ReqLLM` handles real streams and
   resolves credentials at runtime; tests use fakes.

## Storage and recovery

`H.StoreLock` takes a Unix-socket lock for the data directory. This is distinct from
`api.sock`, the client listener. `H.Catalog` persists session summaries under `catalog/`
and serves ETS-backed workspace queries without loading every session. Each coordinator
owns its store under `sessions/<session_id>/` with the file backend.

`H.Storage.File` uses a CRC32-framed commit log and rename-based snapshots. It recovers
a torn final frame. `H.Storage.Memory` implements the same interface without disk
persistence. Domain records must be plain data: runtime handles and provider credentials
do not belong in records or client views.

### Catalog and branch state

For native multi-branch sessions, the coordinator projects per-conversation-tip status
to the catalog after commits; an ancestor conversation remains a tip of its own branch
and may receive new work. Once branch summaries are indexed, catalog session attention
is a deterministic activity summary (running, retrying, sleeping, error, idle), while
session `needs_attention` is the union of unarchived branch read flags. Work ownership
(`active`) and retry wake deadlines remain runtime facts, independent of the displayed
aggregate. An unread error on one branch can therefore coexist with work on another;
clients prioritize its attention without treating retrying alone as an operator error.
Root-only and legacy rows retain their existing session-level fallback, and session
archive/quarantine override the aggregate. Branch titles, archive flags, and read flags
live in the catalog and survive coordinator unloads; they do not mutate history. The
default resume target is ranked by committed entry and fork IDs among unarchived
branches, not client visits, ancestry depth, or task ownership (falling back to the
newest branch if all are archived). During upgrade, a background startup pass reads
legacy inactive file-backed stores to populate missing summaries without starting
coordinators. It preserves dismissed attention and leaves session snapshots and logs
untouched. The [release-store upgrade tests](../test/h/branch_upgrade_test.exs) cover
v0.5.3 and v0.6.0. Opening a session can select the default; an already-open cursor or
explicit conversation link is not retargeted.

### Idle session residency

A supervised file-backed session in the standard local `host` environment unloads after
five minutes without requests or unfinished work. The coordinator owns the timer and
rechecks eligibility after all commits and effects for the current message. Nonterminal
tasks (including sleeping retries and waits), pending Code Mode child-cancellation
obligations, queued inputs, worker and lease ownership, and unflushed output prevent
unloading. Catalog lookups, maintenance probes, and an open conversation event stream do
not keep it loaded. Memory-backed stores and custom or remote execution environments are
excluded.

Idle unload checkpoints the conversation cursors before closing the session store. It
changes only the runtime `loaded` state in the catalog, not archive or attention flags.
A request that needs the coordinator wakes the same session; a request racing its idle
exit can retry the coordinator call once the old supervisor has released ownership.
Timeouts and crashes are not retried by that path. Conversation subscriptions belong to
the client-side process in PubSub and keep receiving updates with the same cursor after
a wake; reconnects can request a snapshot if older replay frames have been freed.
Embedded callers can set `idle_session_timeout_ms` to a positive timeout or `:infinity`
to disable it.

### Effect recovery and retries

Supervision alone cannot recover an effect. On startup the daemon consults the catalog
for active sessions; each coordinator reconciles stored checkpoints and committed
attempt policy. Interrupted direct safe tools (`read`, `search_history`) can run again;
unsafe tools (`write`, `edit`, `bash`, `code`) return an interrupted result with any
persisted partial output. Code Mode has no inner-call replay or interpreter recovery;
its durable child ownership permits cancellation only. See [Code
Mode](architecture/code-mode.md) for that separate boundary.

Provider retry policy belongs to `H.Session.Server.Generation`, not ReqLLM's transport:
`max_retries: 0` disables transport retries. The coordinator commits sleeping task state
and a wake deadline before arming a timer. Catalog `retrying` is active work, not an
operator-attention error; the task remains `sleeping` during backoff. Recovery obeys
each attempt's dispatch/no-resume policy rather than assuming every interrupted model
call is safe to resend.

This is **not** exactly-once external execution. Evidence includes the [file
storage](../test/h/storage_file_test.exs), [tool
recovery](../test/h/tool_crash_recovery_test.exs), [generation
recovery](../test/h/generation_recovery_test.exs) and [VM
restart](../test/h/vm_restart_test.exs) tests.

## Account boundary

`H.Accounts` starts under the daemon's store lock. An owner can create the first alias
through login or settings; H writes `accounts.json` before making provider calls. A
worker's managed/manual mode is selected before committing its attempt policy and does
not change mid-attempt. Login and refresh are bounded external operations owned by this
context, not by a session coordinator, HTTP request, or client SSE subscription. The
private vault is separate from catalog and session stores. ReqLLM resolves an access
credential just before dispatch. The owner API reads only login instructions and
sanitized state, and performs typed account configuration operations. Managed inference
commits a bounded dispatch/no-resume policy before the worker starts. Stock resolves
just one active alias; the optional path-loaded [MultiCodex](extensions/providers.md)
package owns quota polling and account preferences. The adapter alone authorizes a
second dispatch.

Named Chat Completions providers are startup data, not extensions. The validated catalog
supplies the route and limits, while the account service alone stores and resolves the
active API-key profile. Both generation and compaction commit a one-dispatch,
no-auto-resume policy for these routes. The owner web editor stages catalog writes
through the account service under that same lock. An edit does not mutate the booted
registry or change which endpoint can receive an existing provider's key. The separate
read-only stock model catalog combines curated entries with model metadata from
supported provider listings and the owner's `models.json` overrides. A daemon-owned
worker refreshes independently of session work; the model picker and inference adapter
read an in-memory projection with a last-good disk cache. Refreshes do not resolve a
session, call inference, or switch a default. Only validated metadata can enter the
cache; endpoints, credentials and supported transports remain adapter-owned. The named
provider registry is still separate.

For OpenRouter streams, recognized `reasoning_details` wire objects are retained in
order in the assistant entry and replayed to OpenRouter with subsequent tool results.
They are transcript data, visible to authorized clients and exports, not credentials or
a private vault. H rejects unknown fields, credential-looking or active-key-containing
values, and details over the bounded count/size limits; rejected details cannot be
replayed. Other providers do not receive these OpenRouter details. Managed Codex
continues to use its separate portable context and does not persist account-bound
reasoning details.

## Planned shutdown

The standalone launcher supports both cooperative draining shutdown (the default for `hi
daemon stop`, `restart`, `restart-service`, `mix h.install`, and OS `SIGTERM`) and
idle-only shutdown (`--idle-only` or `{"mode":"idle"}`). `H.Daemon.Boot` tracks command
admission; closing the gate fences new writes at both the daemon and session
coordinator. In cooperative drain mode (`{"mode":"drain"}` or `SIGTERM` via
`H.Daemon.SignalHandler`), in-flight tool workers, open model/compaction streams,
admitted `user_shell` commands, and active account token refreshes run to completion and
commit their results, while new tool spawns, subsequent generation turns, retry wake
timers, and workspace-wait handoffs remain parked as durable `pending`, `sleeping`, or
`waiting` checkpoints. The drain deadline is set once, using the 5-minute default or the
longest remaining worker timeout plus commit grace, whichever is greater. Whether drain
starts via HTTP or `SIGTERM`, the launcher stops the instance in supervision order and
exits `0` when drain finishes or the deadline expires. On normal drain completion, the
daemon closes open SSE streams before stopping; on timeout, unfinished work can be
interrupted. The caller never signals an OS PID from a manifest. On next startup,
`H.Daemon.recover_active_sessions/1` opens active sessions and reconciles their
persisted boundaries and replay policies. Parked work can resume; an interrupted unsafe
invocation cannot. Client reexec restores terminal modes and attaches with the same
session and conversation IDs. Crash recovery for unexpected termination continues to
treat unsafe interrupted effects without replay.

## Workspace boundary

`H.EnvRegistry` resolves an environment for browsing or binds it to a session's working
directory. The catalog keeps a session’s original `{env_id, cwd}` for grouping and
provenance. Mutating tool leases use the effective `{env_id, canonical_cwd}` instead.
`H.Harness.Coding` supplies `read`, `write`, `edit`, `bash`, `search_history`,
`wait_signal` (parking with zero worker processes until an external `POST
/api/v1/sessions/:sid/signals` wake arrives or times out), and depth-gated `subagent`
delegation (holding zero worker processes while parked on `H.PubSub`
submission-settlement signals) and discovers ancestor `AGENTS.md` files through
`H.ExecutionEnv` unless instructions are overridden. Conversations also support optional
turn-boundary run budgets (`agent.budget`: `max_turns`, `max_cost_usd`,
`max_elapsed_ms`, pausing cleanly with `budget_exceeded` and resumable via `/continue`)
and coordinator-parked owner tool approvals (`agent.approval_policy` + idempotent
`approve_tool` `allow`/`deny`, holding zero worker processes or workspace leases until
approved). `H.ExecutionEnv.Host` operates with the host user's access; a lease
coordinates writers, **not** filesystem confinement. `Local` is a compatibility wrapper.

The coding tools (`bash`, `read`, `write`, `edit`) accept an existing absolute `cwd` in
the same environment. Their tool specs ask agents to pass the same root on each call
when working entirely in an independent subproject or Git worktree. Use a shared root
for changes to shared files or commands that span projects. When omitted, `cwd` defaults
to the session workspace. The override does not persist across calls or change the
session’s catalog binding. A new subagent defaults to the parent’s session workspace or
can be given a separate prepared worktree; its lineage records the parent’s workspace
and its own session records its starting directory.

The lease matches the exact canonical directory, not its parent, descendants, or the
paths a tool actually touches. For example, `bash` with `cwd: "/repo/apps/api"` and
`command: "mix test"` can proceed while `/repo` is leased; `cd apps/api && mix test`
without `cwd` still requests `/repo`. Use the same lease root for overlapping work;
passing a narrower `cwd` does not make overlapping writes safe.

Direct mutating tools and user-shell commands queue at `H.WorkspaceLease` when another
conversation owns the workspace. The manager monitors waiters and reserves the next
lease before signalling its session coordinator; the coordinator stays responsive while
waiting. A persisted `workspace_wait` checkpoint pins the resolved directory but has no
execution attempt, so it can safely requeue after restart. Runtime lease ownership and
handoff use the captured key, not a recomputation from the session’s original directory.
Client actions can cancel the waiting run or request cancellation of the specific
current holder, with a lease-generation token fencing stale stop requests. Stop-holder
prioritizes that waiter but does not revoke the lease: the owning coordinator commits
cancellation, stops its workers, and releases normally. Running unsafe effects retain
the interruption policy above. Live Code Mode mutations instead return `workspace_busy`
on contention; they do not create an inner durable waiter. Their callback-specific lease
holder routes a fenced stop request to cancellation of the outer Code Mode tool.

`H.ExecutionEnv.Remote` delegates to `H.RemoteAgent` in-VM, across connected Erlang
nodes (`connect_node/3`, `env_spec_for_node/3`), or over authenticated HTTP/Unix-socket
RPC (`H.RemoteAgent.HTTP`, `H.RemoteAgent.Client`, `connect_http/3`,
`env_spec_for_http/3`, and standalone `h-daemon remote-agent`), allowing a local daemon
("brains": model + session) to coordinate tool execution on separate hosts or containers
("hands") with constant-time bearer authentication, `{session_id, incarnation, task_id,
attempt_id}` stale-attempt fencing, streaming output, lease heartbeats,
expiry/disconnect OS process-group reaping, and zero `:unsafe` replay across restarts.
Isolation depends on the remote host/container configuration; the adapter itself is not
a sandbox or an internet-facing mTLS/SSH transport across untrusted public networks.

### Progressive Workspace picker

The local Workspace picker consumes ephemeral, demand-driven directory batches from
`H.Daemon.WorkspaceScan`. Scandir is a source-built Rust NIF with just a bounded libc
directory cursor (`opendir`, `readdir`, `closedir`) on dirty I/O schedulers; Elixir owns
filtering, catalog counts, fallback metadata and deadlines. Known folders appear before
project-marker and symlink probes. No directory cursor or request identity is durable.
Navigation retains the previous picker until the new directory opens and drops late
results. The in-VM and authenticated NDJSON adapters use the same scan. Non-host
environments retain snapshot behavior.

The daemon admits at most four scan workers and always leaves at least one dirty I/O
scheduler outside Workspace's capacity. A disconnected request stops demand but cannot
cancel a syscall: the worker keeps its slot until the call returns and cleanup
completes. A timeout is not a permission denial. This is an admission bound, not a hard
guarantee against a stuck filesystem, saturation from other I/O, or a native crash. On
one dirty I/O scheduler we return busy rather than schedule potentially blocking
Workspace scans. The snapshot, recursive discovery, review and coding tools do not use
this scan protocol.

## macOS permission boundary

The app ships our native Rust `hi-exec` at a stable app-relative path, with an explicit
signing identifier. It parents the bundled daemon; its filesystem subcommand remains
available for compatibility snapshot/recursive listings. The progressive Workspace
picker calls the filesystem in the VM via Scandir, independent of the branded launcher.
Raw host filesystem operations keep blocked folder access from monopolizing OTP's shared
`file_server_2`. The app's setup guide explains user-managed folder grants and
external-daemon migration; it does not claim that renaming a launcher controls macOS TCC
attribution. Accessibility and Screen Recording remain separate, future capabilities,
not implicit folder permissions. See [macOS permission ownership, limits, and release
verification](architecture/macos-permissions.md).

## Client boundary

- **Phoenix** (`clients/web/`): `:harness_web` supports both `HWeb.Backend.InVM`
  (calling the daemon in the same VM in bundled mode) and `HWeb.Backend.HTTP`
  (`H_WEB_BACKEND=http`, connecting out-of-VM over `api.sock` or loopback HTTP with
  supervised `:catalog` and `:conversation` SSE bridges). `WorkspaceLive` browses
  folders and selects harness profiles, `InboxLive` (`/inbox`) provides a live
  workspace-grouped attention overview across sessions via `:catalog` PubSub without
  waking unloaded sessions, and `SessionLive` streams entry rows, renders owner
  tool-approval gates, run-budget and extension-status controls, and retains document
  and cursor state rather than every rendered entry body. The session file review view
  browses expandable directory pages and reads the working tree or pinned Git snapshots
  through the session's `H.ExecutionEnv`; only working-tree edits use a revision check
  and workspace writer lease. Review comments use normal session submissions. The
  session composer uses bounded LiveView uploads to turn local screenshots or UTF-8
  files into existing image or text blocks; it sends them through the normal submit
  command and does not copy files into the workspace. File selections, expanded folders,
  selected commits, and edit drafts are client state, not new engine records.
- **Terminal (`clients/tui/`, `hi`)**: `hi` discovers an existing daemon via `api.sock`
  or literal loopback HTTP, sends the owner bearer token, and consumes the [JSON/SSE
  API](protocol.md). It supports fullscreen and regular scrollback modes, `hi inbox` /
  `/inbox` multi-session browsing over `GET /api/v1/sessions/events`, and headless `-p`
  print mode, sharing the same sessions as Phoenix. A single terminal loop renders the
  editor, styled transcript and focused picker; cancellable SSE subscriptions and
  background command workers do not own stdout. Explicit queue withdrawal is a shared
  daemon mutation returning a durable receipt, not a local inbox edit. See [build
  status](hi/build.md) for implemented scope versus the [pi parity target](hi.md), and
  [client extension surfaces](extensions/clients.md) for device login and daemon
  management.

The file pane is a web presentation boundary. The full review route and the read-only
conversation preview reuse the same file pane rather than owning two editors.
Conversation file links change the client URL without appending to the transcript or
establishing a new subscription. Oversized working-tree UTF-8 files can be read in byte
pages; a page is not a snapshot and has no full-file revision for editing, diffs or
comments. Git revision reads retain their separate size bound.

The web workbench is a slotted function component, not a process tree. A separate,
owner-authenticated sticky `InspectorLive` follows recent entries in the dedicated web
feedback conversation while its panel is open. It records notes using the normal
`submit/write` path; `Ask agent` uses `submit/input`. Browser-only selection and pane
widths are not daemon state. See [web development and pane
composition](../clients/web/README.md).
