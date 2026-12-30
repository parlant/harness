# Subagents and subsessions

A subagent is a separate daemon-owned session with a fresh conversation, not a
fork of the parent's transcript or an OTP child of its coordinator. This page
describes the implemented direct `subagent` tool. The live JavaScript adapters
have different lifetime and cancellation rules; see [Code Mode](code-mode.md).

## Lineage, workspaces, and visibility

A conversation fork inherits a visible history prefix. A spawned session instead
records an immutable `parent` in the catalog and its `session_meta`:
`session_id`, `conversation_id`, `at_entry_id`, optional `task_id`, server-computed
`depth`, and the parent's launch `env_id`/`cwd`. Direct tool spawns anchor to the
assistant tool-call entry; ordinary session creation can resolve an omitted
entry to the parent's latest visible entry (or no entry for empty history).
The child's own workspace is separate from that provenance. Attach rejects a
conflicting supplied parent. Older catalog records may lack lineage fields.

The coding harness offers `subagent` below `max_subagent_depth` (default 1), and
dispatch checks the limit again for new children. Session creation has a separate
hard lineage-depth limit (default 8). Existing tool targets must be direct
children of the calling session; missing, unrelated, or quarantined targets are
rejected. Lineage is not shared history, supervision, or blanket cancellation
ownership. See the [four structures](../architecture.md#four-structures-with-different-lifetimes).

New children use the parent's environment and session workspace unless given an
existing absolute `cwd`. The tool neither creates nor removes Git worktrees.
Prepare separate worktrees for independent writers and use a shared lease root
for overlapping work. Leases coordinate the exact canonical directory, not all
paths a tool can touch. `read_only: true` sets a new child's tools to `read` and
`search_history`; it is a tool restriction, not filesystem confinement or a
promise of zero risk. Model and thinking defaults come from the parent agent;
these spawn options do not reconfigure an existing child.

Catalog lineage supports root-first inboxes, workspace counts, and `hi -c`.
Terminal and web inboxes hide subsessions by default and can reveal them beneath
their ancestor root, including children in another worktree. Parent breadcrumbs
and delegation cards navigate without changing history. These display choices
do not change child execution or guarantee that a root will surface every child
failure.

## Direct tool contract

[`H.Tools.Subagent`](../../lib/h/tools/subagent.ex) declares an unsafe-replay,
non-mutating, coordinator-managed tool. Its standalone `execute/2` returns
`unsupported_context`; the coordinator, not a tool worker, implements it.

| Mode | Behavior |
| --- | --- |
| `wait` (default) | Spawn or submit a follow-up to a direct child, then park until that submission settles. Requires `prompt`. |
| `start` | Spawn or submit a follow-up and return its receipt without waiting for the answer. Requires `prompt`. |
| `await` | Park on an existing child's `request_id`, or the latest eligible request tracked in the parent's tool memos. Requires `session_id`; it does not select the child's globally latest submission. |
| `steer` | Submit steering input to a busy direct child and return its receipt; an idle child is an error. Requires `session_id` and `prompt`. |
| `abort` | Send a conversation-wide abort to the direct child's root conversation, optionally with `reason`. Requires `session_id`. |
| `models` | List up to 20 currently cataloged, tool-capable `provider:model` IDs, optionally filtered by `query`; reports USD per million input/output tokens when known, reasoning support, and context size. No child is created. |

`title`, `cwd`, `model`, `thinking`, and `read_only` configure new spawns.
An omitted model or thinking level inherits the parent's current conversation settings;
no automatic cheaper-model selection occurs. The direct tool describes the exact
`provider:model` format and, when catalog prices permit a comparison, offers a
bounded list of available, tool-capable alternatives whose published input **and**
output rates are lower than the parent's. Unknown parent pricing is explicitly
labeled unverified. Code Mode includes this hint in its authorized execution
prompt. This is guidance, not a cost guarantee or a credential check: known
unavailable/non-tool catalog entries are rejected before creating a child. An
unlisted explicit ID is accepted only when ReqLLM resolves it (including a
configured compatible model); unknown IDs fail with up to three similar
available candidates. A provider with no catalog rejects unknown explicit IDs
rather than silently inheriting. Proficiency has no defensible universal rating
in the current catalog: reasoning support and context size are shown as
capability indicators, not a ranking. Supplying `model` or `thinking` for an
existing child is rejected rather than silently ignored.
`wait`/`start` use normal `submit` with `when_busy: follow_up`, `when_idle: start`;
`steer` uses `when_busy: steer`, `when_idle: reject`. There is no separate
`subagent_signal` tool or command. External callers use ordinary commands and
`GET /api/v1/sessions/:sid/submissions/:request_id`; see the [protocol](../protocol.md).

## Commit, dispatch, and settlement

[`H.Session.Subagents`](../../lib/h/session/subagents.ex) delegates to
[`Dispatch`](../../lib/h/session/subagents/dispatch.ex),
[`Watches`](../../lib/h/session/subagents/watches.ex), and
[`Settlement`](../../lib/h/session/subagents/settlement.ex):

1. Direct `wait` commits a waiting tool task, wake identity, and memos before
   child creation/submission. The memos include deterministic child session and
   request IDs, prompt, launch entry, and spawn configuration. `await` commits
   the identity to observe without submitting new work. `start`, `steer`, and
   `abort` instead commit a running unsafe dispatch attempt before the command.
2. Dispatch occurs outside the storage commit. Parked `wait`/`await` tasks hold
   no `Task.Supervisor` worker or workspace lease; child sessions have their own
   coordinators and normal tool leases. `Tools.next_tool_spawn_effects/3` can
   dispatch all pending subagents and advance a local tool in the same round.
   Regular worker tools still advance one at a time.
3. A terminal child submission (`done`, `unanswered`, or `withdrawn`) produces a
   normal parent `tool_result`. Successful answer text is limited to a 32 KiB
   prefix plus a truncation notice pointing to the child transcript. Details
   carry child/request/submission IDs and status. Non-answer outcomes or
   dispatch/watch failures produce error results. The generation advances when
   its whole tool round is terminal, not when the first child finishes.

### Durable outcome, ephemeral notification

Submission records and answer entries are stored by the child. After a successful
commit, `Server.Stream` sends `{:submission_settled, outcome}` through PubSub to
submission/request, submission-ID, and session-signal topics. These messages are
**not a durable queue**, delivery acknowledgement, or replay log.

`H.Daemon.watch_submission/4` returns `{:ok, {:settled, outcome}}` or
`{:ok, {:pending, outcome}}` (or an error). For a caller watching as `self()` with
a running PubSub registry, it registers **before** querying the stored outcome.
This closes the normal subscribe/inspect race; it does not guarantee delivery
across process/registry failure or a crash between commit and broadcast. The
helper does not register an arbitrary other PID. A racing notification and the
inspection can both observe settlement; terminal parent tasks ignore repeats.
Recovery re-inspects durable state rather than replaying notifications.

Runtime watch maps and `{:submission_runtime, child_sid}` notifications are also
ephemeral. They project the **watched submission's** wait/retry state into
`live.subagent_waits` and catalog activity. Dependencies, not spawn ancestry,
carry that state: a queued request can reflect a blocker ahead in its own
conversation, but not an unrelated conversation. `retrying` is active work, not
an operator-attention error.

## Recovery and cancellation boundaries

[`Server.Recovery`](../../lib/h/session/server/recovery.ex) resumes parked direct
tasks from their stored memos. For `wait`, dispatch first looks up the exact
child request: an existing submission is reattached without resubmitting; if
missing, the ordinary direct path can create/attach and submit using the saved
IDs. `await` only re-watches. An already-terminal outcome settles the parent on
attach. Lookup/attach errors become tool errors; this is not a promise of
bounded completion if a notification is lost or a child never settles.

A waiting task keeps the session active and ineligible for idle unload. This
special parked recovery path is not general unsafe replay: interrupted running
`start`/`steer`/`abort` attempts are settled as interrupted, and old durable Code
Mode plan tasks are not resumed. Child tools retain their own safe/unsafe replay
policies. There is no exactly-once guarantee for external effects.

Ordinary direct-tool parent abort retains the legacy behavior in
[`Server.Tools`](../../lib/h/session/server/tools.ex): unfinished `wait` **and
`await`** tasks detach their watches and emit a post-commit, conversation-wide
child abort. This best-effort effect has no durable cleanup obligation and is
not fenced to the watched request: it could affect a later run in a reused child.
A completed `start` is a background handoff, not an ongoing cancellation owner.

In contrast, live Code Mode owns or observes **exact submissions**. When its
`code_scope_closed` cancellation reaches a direct descendant, `await` only
detaches; `wait` cleans up its memoized request off coordinator. Ambiguous active
ownership fails closed rather than falling back to a conversation-wide abort.
For the ownership records, cleanup/recovery limits, and live wait lifetime, use
[Code Mode's canonical contract](code-mode.md#subagent-ownership-and-cleanup).

## Evidence and scope

The tests use fake providers and disposable stores; they do not establish
reliable delivery under every failure or exactly-once child effects.

- [Lineage](../../test/h/catalog_lineage_test.exs): persistence, step visibility,
  depth/attach validation, and root-first workspace filtering.
- [Direct tools](../../test/h/subagent_tool_test.exs): zero-worker parking,
  fan-out, mixed local tools, all modes, depth/ownership guards, bounded answers,
  watched retry visibility, and ordinary abort propagation.
- [Submission signals](../../test/h/submission_signal_test.exs): pending and
  already-settled watches, terminal outcomes, HTTP lookup, and cache/store reopen.
- [Recovery](../../test/h/subagent_recovery_test.exs): coordinator death, child
  settlement while the parent is down, and SIGKILL/VM restart without a duplicate
  child in the tested parked-wait scenarios.
- [Descendant cancellation](../../test/h/code_mode/descendant_cancellation_test.exs):
  legacy abort versus exact cleanup, unrelated later work, ambiguous ownership,
  and cleanup after coordinator death. Additional live tests are linked from
  [Code Mode](code-mode.md).
- [Web catalog](../../clients/web/test/h_web/catalog_state_test.exs),
  [web inbox](../../clients/web/test/h_web/live/inbox_live_test.exs), and
  [terminal inbox](../../clients/tui/src/hi/inbox.rs): root-first attention and
  hierarchical subsession display, including cross-workspace children.
