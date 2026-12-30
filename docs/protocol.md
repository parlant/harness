# Local daemon API v1

`H.serve()` serves the daemon API on TCP (loopback by default; see [bind settings](hi/management.md#bind-api-and-web-to-additional-addresses)) and `<data_dir>/api.sock` by default. This describes the implemented 0.11.0 API. These are daemon routes, not the Phoenix site's login or LiveView routes. The [MCP CLI](hi/mcp.md) is separate: there are no native daemon MCP catalog, permission or invocation routes.

## Authentication

- On TCP, send `Host: <bound IPv4 address>:<port>` (normally `127.0.0.1:4100`). Other hosts are rejected with `421`. Unix-socket requests need a nonempty `Host` and still require API authentication.
- CLI: send `Authorization: Bearer <owner token>` from `<data_dir>/auth.token`. Send JSON bodies as `Content-Type: application/json`.
- Browser: `POST /api/v1/auth/session` with `{"token":"..."}` as JSON. A supplied `Origin` must be allowed. Success sets `h_owner` (`HttpOnly; SameSite=Strict; Path=/api`). Cookie-authenticated mutations require both the listener's exact HTTP `Origin` and JSON content type. The JSON parser's length limit is 4,000,000 bytes.
- Sign-in link: bearer-authenticated `POST /api/v1/auth/sign-in-link` returns `{"code":"..."}`, a single-use code with a 60-second default lifetime. `POST /api/v1/auth/sign-in-link/redeem` with JSON `{"code":"..."}` exchanges it for the same `h_owner` cookie, with the optional-Origin check used by `/auth/session`. Invalid, expired or reused codes return `401`; unavailable auth returns `503`. Codes and cookies are runtime-only and lost on daemon restart. Treat the code as a credential; do not log it.

## Routes (under `/api/v1`)

| Method and path | Request / response |
|---|---|
| `GET /daemon/status` | Owner read-only lifecycle status. Returns `200` `{"state":"running"\|"draining"\|"stopping","active_workers":N,"shutdown_timeout_ms":MS}`. While running, `shutdown_timeout_ms` estimates the drain budget: the greater of the configured floor (default `300000` ms) and the longest worker's remaining time plus commit grace. While draining, it reports the time remaining on the existing deadline. |
| `POST /daemon/shutdown` | Owner stop for launcher-managed standalone instances. Body `{}` or `{"mode":"idle"}` refuses (`409` `{"error":"daemon_busy"}`) if any session or account operation is active, else returns `202` `{"state":"stopping"}`. Body `{"mode":"drain"}` closes admission immediately, lets in-flight workers finish without starting new tools or turns, and returns `202` `{"state":"draining"\|"stopping","shutdown_timeout_ms":MS}`. Repeating the request does not extend the drain. When the deadline expires, the daemon proceeds with OTP shutdown; unsafe interrupted effects are not replayed on restart. Unknown modes return `422` `{"error":"invalid_shutdown_mode"}`. Embedded instances without a shutdown owner return `409` `{"error":"shutdown_not_supported"}`. |
| `GET /models` | `models` from the configured adapter. Named Chat Completions entries use the exact `provider:model-id` and also include `provider_name`, `supports_images`, and `price_per_million_tokens`. Missing stored keys are indicated by `unavailable_reason`. |
| `GET /stock-models` | Owner read-only bounded stock catalog as `{"models":[...]}`, independent of picker provider filtering, the explicit `provider_config.models` selection, and named compatible providers. ReqLLM combines the curated lists for OpenAI, Codex, Anthropic, Google Vertex, Google, DeepSeek, OpenRouter and Ollama with the current discovery/local-metadata overlay. Codex may carry a sanitized `unavailable_reason`. No inference or provider HTTP call is made. Other adapters return an empty list unless they implement the optional callback. Returns `503` with a generic error on catalog failure; an empty `200` is not a failure. This does not change `/models` or default selection. |
| `GET /provider-keys` | Lists supported API-key providers, alias names and active alias. Never returns a key. |
| `POST /provider-keys/set` | Owner write-only body `{provider,source,api_key}`. Saves or replaces an alias; the first one is active. No provider call. |
| `POST /provider-keys/use` | Body `{provider,source}` persists the active alias for the next request. |
| `POST /provider-keys/remove` | Body `{provider,source}` removes a saved API-key alias (reassigning `active` when other aliases remain or dropping the provider entry when empty). |
| `POST /provider-accounts/add` | Add a local Codex alias (idempotent, no provider I/O). |
| `POST /provider-accounts/activate` | Persist selection of the stock Codex alias for new requests; independent of a session, no effect on a loaded pool. |
| `POST /provider-accounts/remove` | Body `{source}` removes a Codex account alias and its vault credential file (`409` `login_busy` if login or refresh is active for that alias). Local removal does not revoke provider access. |
| `POST /provider-accounts/credits` | Body `{"allow_credits": true\|false}` persists whether Codex workspace credits are allowed in `accounts.json` and notifies an active policy implementing `set_allow_credits/1` (such as MultiCodex). Callback failure does not undo the saved setting. |
| `GET /provider-catalog` | Owner read of the saved named-provider catalog: `providers`, `revision`, `pending?`, and `running` provider IDs. No provider I/O. |
| `POST /provider-catalog` | Stage a named provider for restart. Body `{id,name,base_url,models,revision}`; `models` is a **JSON-encoded string** containing the model object, and `revision` is from the catalog read. Success: `{"ok":true}`. |
| `POST /provider-catalog/remove` | Body `{id,revision}` stages removal from `openai-compatible.json` for restart. Success: `{"ok":true}`. Does not delete API-key profiles or immediately change the running registry. Stale catalog edits/removals return `422` `stale_provider_config`. |
| `GET /provider-logins`; `POST /provider-logins/{start,status,cancel}` | [Owner device login](extensions/clients.md#implemented-device-login), independent of session state. Providers and individual source entries may include an optional sanitized `status_note` string when an active policy supplies one. |
| `GET /extensions` | Owner read-only summary of startup-loaded extensions: `no_extensions` bypass flag and per-extension `id`, `path`, `module`, `module_count`, harness/environment ID lists, child/observer counts, status-projection namespaces and `codex_account_policy` presence. Does not install or transfer extension code. |
| `GET /harnesses` | Registered `H.Harness.descriptor/0` profiles (`coding` first, then `code_mode` and custom profiles sorted by canonical ID, with aliases collapsed). |
| `GET /environments` | Configured `environments` and their default directories. |
| `GET /fs` | Browse `env_id` and `path`; returns the resolved path, parent, annotated directories and sessions rooted there. Excludes subsessions (`parent != null`) by default unless `include_subsessions=true`. |
| `GET /fs/stream` | Progressive Workspace directory scan (`application/x-ndjson`) for `env_id`, `path` and optional `include_hidden`. No session list, replay or resume token; use the catalog separately. |
| `GET /fs/files` | Bounded read-only workspace file discovery. Required `env_id` and absolute `cwd` (never falls back to daemon cwd); optional `query`, `include_hidden` (default `false`), `include_dirs` (default `true`), `exclude`, `limit` 1–500 (default 200), `max_depth` 1–32 (default 32). Skips `.git` and does not traverse symlinks. |
| `GET /fs/file` | Bounded read-only UTF-8 file reader. Required `env_id`, absolute `cwd`, and `path`; optional `offset` (default 1), `limit` 1–2000 (default 200), `max_bytes` 1–65536 (default 51200). Confined within workspace (`403` on traversal, `~`, or symlinks; `422` on dirs, non-regular files, or binary/non-UTF-8). |
| `GET /archives` | Source identity, revision (file modification time in nanoseconds), size, generation, and H session ID of each imported archive. |
| `POST /archives` | Owner bearer only. Stream `application/x-ndjson`: one header `{source,source_id,cwd,created_at,revision,size}`, then ordered entries `{parent,kind,data,created_at,title?}`, then `{end: <entry count>}`. Parent is `null` or the earlier entry's even ID (`2 × ordinal`, 1-based). Returns `{session_id,status}` with `created`, `updated`, `unchanged`, or `stale`. Archives are read-only and do not create a session worker. |
| `GET /sessions` | Catalog `sessions` (`SessionSummary` entries); optional filters `env_id`, `cwd`, `subtree`, `archived`, `include_subsessions` (default `true`; pass `false` for root sessions only). Reads `H.Catalog` without waking unloaded sessions. |
| `GET /sessions/events` | Catalog-level SSE stream (`text/event-stream`) across all sessions without waking unloaded sessions. Emits an initial `snapshot` event (`{"version":1,"seq":N,"sessions":[...]}`) followed by live `catalog` events (`{"version":1,"seq":N,"type":"upsert","session":...}` or `{"version":1,"seq":N,"type":"removed","session_id":"..."}`). |
| `POST /sessions` | Required absolute `cwd`; optional `env_id` and `harness_id` (default `host` and `coding` for new sessions only), `title`, `tags`, `agent`, `session_id`, `parent` (`{session_id, conversation_id?, at_entry_id?, task_id?}`), and `role` (defaults to `"subagent"` when `parent` is present). Returns `session` and `seq`. Supply a stable `session_id` for create-or-attach; an explicit different profile, workspace, or parent conflicts (`409`), and an omitted profile, environment, or parent uses the recorded one when attaching. An unavailable recorded profile or environment returns `503`. Omitting the ID can create a second session on retry. |
| `GET /sessions/:sid` | `session`, `conversations` with ancestry, and `tasks`. No open-waits API. |
| `GET /sessions/:sid/tree` | Bounded read-only session-wide entry tree: `session`, `conversations` (with `leaf_entry_id`), sanitized single-line `nodes` (up to latest 5,000 entries in ascending ID order with `parent_id`, `preview`, `has_text`, `tool_name`, `aborted`, `is_error`, `created_at`), and `truncated`. Reads archived native and imported sessions without waking OTP processes. |
| `POST /sessions/:sid/triage` | Body `{needs_attention?, tags?}` with at least one field. Updates catalog triage state (boolean `needs_attention`) or replaces tags without waking unloaded sessions → `200` `{"session":...}`. |
| `POST /sessions/:sid/stop` | Optional `{reason}`. Aborts active generation, tool, compaction, and user-shell work across all conversations in the session → `200` `{"session":...}`. |
| `POST /sessions/:sid/branches/:cid/triage` | Body `{title?, archived?, needs_attention?}` with at least one field. Updates only the selected branch's catalog metadata without waking the coordinator → `200` `{"session":...}`. `title: null` clears its name; `needs_attention: false` marks it read, `true` marks it unread and restores it if archived. Archiving an active branch returns `409` (stop its work first). Imported archives are read-only. |
| `POST /sessions/:sid/archive` | Optional `{archived, stop}` (defaults `archived: true`, `stop: false`). When archiving, returns `409` `{"error":"session_busy"}` if busy unless `stop: true` (or `force: true`), cleanly unloads the session supervisor from RAM, and sets `archived: true`, `attention: "archived"`, `needs_attention: false`, `loaded: false`. Read endpoints (`GET /sessions/:sid`, `/entries`, `/events`) and `POST /sessions/:sid/fork` inspect archived sessions directly from storage without waking OTP or unarchiving; `POST /sessions/:sid/commands` or `POST /sessions` (attach) automatically unarchives and starts native archived sessions. |
| `POST /sessions/:sid/fork` | Required existing target `cwd`; optional `env_id`, `conversation_id`, `at_entry_id`, `title`, `session_id`. Copies visible branch entries and session tags into a new session bound to `cwd` → `200` `{"session":...,"seq":N}`. |
| `GET /sessions/:sid/files` | Same bounded file discovery as `GET /fs/files`, strictly scoped to the session's catalog `{env_id, cwd}` (returns `503` if environment unavailable). |
| `GET /sessions/:sid/file` | Same bounded UTF-8 file read as `GET /fs/file`, strictly scoped to the session's catalog `{env_id, cwd}` (returns `503` if environment unavailable). |
| `GET /sessions/:sid/submissions/:request_id` | Durable submission outcome (`session_id`, `conversation_id`, `submission_id`, `request_id`, `kind`, `status`, `entry_id`, `answer_entry_id`, `answer_text`, `reason`, `seq`), or `404` when unknown. |
| `GET /sessions/:sid/conversations/:cid/entries` | `items` and `next_cursor` through the visible lineage. `order=desc` (default) or `asc`; `cursor` optional, `limit` 1–200 (default 50). |
| `GET /sessions/:sid/conversations/:cid/events` | Conversation view as `text/event-stream` (below). |
| `GET /sessions/:sid/conversations/:cid/extension-status` | Cached read-only scalar extension status projections (`version`, `session_id`, `conversation_id`, `model`, `max_age_ms`, `extensions`). Trusted projections must not perform provider I/O; see [callback limits](extensions/clients.md#implemented-opt-in-extension-status-projection-get-sessionssidconversationscidextension-status). |
| `POST /sessions/:sid/signals` | Owner-authenticated external wake signal delivery (`request_id`, `topic`, bounded `payload <= 16 KiB`) to **one session**, loading its coordinator if needed. Persists a receipt in `{:session, "signals"}` and delivers to the oldest eligible waiter for that topic, or queues it if none exists. This is not a cross-session broadcast. |
| `GET /workspaces/agents`; `POST /workspaces/agents` | Read or revision-check and save the existing root `AGENTS.md` for `env_id` and `cwd` without creating a session. Save takes `revision` and `text` and uses the workspace writer lease. |
| `POST /workspaces/review`; `GET /sessions/:sid/review`; `GET /sessions/:sid/review/file`; `POST /sessions/:sid/review/file` | Session-backed workspace Git/file review and revision-checked working-tree save endpoints consumed by `HWeb.Backend.HTTP`. An optional nonnegative byte `offset` on the file GET returns a working-tree UTF-8 `text_page` of at most 64 KiB and a UTF-8-safe `next_offset`; media and historical partial reads are explicitly unsupported. Omitting `offset` preserves the bounded full-read contract. |
| `POST /sessions/:sid/commands` | Command envelope → receipt. |

## Progressive Workspace listing

`GET /api/v1/fs/stream` uses the normal owner authentication. The body is one
JSON object per line. An authenticated request can return these frames:

- `{"type":"waiting"}`: no reply from the scan yet; keep the existing picker
  usable. This does not mean that a permission prompt is present.
- `{"type":"opened","env_id":"host","path":"/absolute/path","parent_path":"/absolute"}`:
  the directory opened successfully. The parent is `null` at the root. Do not
  replace the current view before this frame.
- `{"type":"directories","directories":[...]}`: upsert rows by `path`. Rows
  include `name`, `type`, project `markers`, and root-session counts. Filesystem
  order is unspecified; later rows for the same path may add metadata.
- `{"type":"done","partial":false}` or `{"type":"error","code":"eacces"}` ends the
  scan. A partial result reached a work limit or skipped an unrepresentable
  name. Fixed error codes include `busy`, `timeout`, `eacces`, `eperm`,
  `not_found`, `not_directory`, `invalid_path`, `unknown_environment` and
  `workspace_unavailable`. A terminal error can follow partial rows.

Closing the response detaches the consumer. It cannot interrupt a syscall;
late work is discarded when the syscall returns. Listing order and membership
are not a filesystem snapshot. Remote/custom environments currently emit one
snapshot batch. Existing `GET /api/v1/fs` behavior is unchanged.

## Read a large working file in review

`GET /api/v1/sessions/:sid/review/file?path=<workspace-relative>&offset=0`
requests at most 64 KiB of UTF-8 text. The response has `kind: "text_page"`,
`text`, the starting byte `offset`, `next_offset` (or `null` at EOF), and
`archived`. Use the returned `next_offset` instead of adding a fixed page size;
a page can end early to avoid splitting a UTF-8 character. Each page opens the
current working file, so bytes may change between requests. There is no edit
revision or snapshot cursor. Omitting `offset` keeps the bounded whole-file
response. Paging is for working-tree text, not Git revisions or media.

## Commands

```json
{"version":1,"request_id":"demo-1","conversation_id":"1","command":"submit","args":{"type":"input","content":"Explain this project"}}
```

A `200` receipt acknowledges the command, not a completed model reply. It includes `version`, `request_id`, integer `seq`, and command-specific fields such as `submission_id`, `status`, or the new `conversation_id`. Retry an ambiguous request with the **same request ID and normalized command**: it returns a receipt without repeating the command. Reusing the ID for another payload returns `409`.

| Command | `args` |
|---|---|
| `submit` | `type: "input"` with nonempty `content` (string or block list). `when_busy`: `follow_up` (default), `steer`, `reject`; `when_idle`: `start` (default), `reject`. Also accepts `type: "continue"` or display-only `type: "write"`. |
| `fork` | `at_entry_id`: visible entry at which to branch. |
| `fork_and_submit` | `at_entry_id` and input `content` in one commit; accepts input busy/idle policies. |
| `configure` | `model`, `thinking`, `system_prompt`, `instructions`, `tools`, `budget` (`{max_turns?, max_cost_usd?, max_elapsed_ms?}` or `null`), `approval_policy` (`"never"`, `"mutating"`, or `[tool_names...]`); optional `expected_seq` conflict guard. |
| `approve_tool` | `task_id`, `decision` (`"allow"` or `"deny"`), optional `reason`. Resolves a coordinator-parked owner tool-approval gate (`live.approvals[task_id]`); idempotent by `request_id`. |
| `compact` | Required `expected_seq`, optional `instructions`, `when_busy: "queue"` (default) or `"reject"` (not submit's `"steer"`/`"follow_up"`). Queues behind active work or an existing inbox, then promotes at a turn boundary before follow-ups; only one nonterminal compaction per conversation. Idle compactable conversations start immediately. The receipt is not a completed summary. Success appends a compaction marker with the summary and retained boundary. Failure does not discard previous context. |
| `rename` | `title` sets the session display name shared across all branches. Without `expected_seq`, the last committed rename wins. An optional **session-wide** `expected_seq` rejects stale writes; a conversation's SSE cursor is not a session-wide precondition. |
| `user_shell` | `command`, boolean `include_in_context`, and required `expected_seq`. Requires an idle conversation. Runs in the bound environment after intent is committed, under the workspace lease. Interrupted unsafe commands are not replayed. Excluded commands and results stay out of model history and `search_history`. |
| `workspace_wait` | `action: "cancel"` or `"stop_holder"`, plus `task_id` and opaque `lease_id` from `live.workspace_wait`. Cancel aborts the waiting conversation's active run; stop-holder requests cancellation of the holding conversation and prioritizes this waiter for handoff after cleanup. Stale stop targets return `409` `"stale_workspace_wait"`. Idempotent by request ID. |
| `abort` | Abort active work in the conversation, optionally with `reason` and optional `task_id`. When `task_id` targets an active child `tool_call` task (including a single parked `subagent`), cancels only that tool call and advances the round once sibling tools finish; omitting `task_id` aborts the entire conversation run. |
| `withdraw` | `submission_ids`: non-empty array of queued submission IDs to withdraw atomically from the conversation's `inbox`. All-or-conflict (`409` `"submission_not_queued"` if any ID is missing, already consumed, already withdrawn, or belongs to another conversation). Receipt returns `status: "done"` and `withdrawn`: array of withdrawn inbox items (`submission_id`, `request_id`, `when_busy`, `content`) in original `inbox` order; idempotent retries return the stored `withdrawn` array. |

If a session's bound working directory no longer exists (`cwd_exists: false`), read endpoints (`GET /sessions/:sid`, `GET /sessions/:sid/conversations/:cid/entries`, `GET /sessions/:sid/conversations/:cid/events`) and management commands (`abort`, `withdraw`, `rename`, `configure`, `fork`, `submit/write`) remain available, while work-starting commands (`submit/input`, `submit/continue`, `fork_and_submit`, `user_shell`, `compact`) return `409` `{"error":"cwd_missing"}`. Use `POST /sessions/:sid/fork` to continue the conversation in an existing working directory.

## Tool approvals and external signals

`approval_policy` defaults to `"never"`; `"mutating"` checks the installed tool's mutation flag, and an explicit name list gates those tools. An approval parks the tool before dispatch with no execution worker or workspace lease. `live.approvals[task_id]` includes `task_id`, `call_id`, `tool_name`, validated `arguments`, `cwd` and `requested_at`; the tool's live status is `"awaiting_approval"`. Use `approve_tool` with `"allow"` or `"deny"`. This is a tool-name policy, not a filesystem sandbox or per-MCP-server permission system.

Signals are session-scoped and single-consumer. Direct `wait_signal` tasks and live [Code Mode](architecture/code-mode.md) signal waits share arrival order. Pending signals are retained until consumed (at most 1024 per session; a full queue returns `409` `signal_queue_full`). Completed receipt history is bounded to 512 records, so deduplication is not an unlimited lifetime guarantee: while a receipt is retained, identical `request_id`, `topic` and `payload` return it; a changed topic or payload conflicts. Signal payloads may enter tool history; do not send secrets. These durable deliveries are separate from the runtime PubSub wake notifications used for provider waits.

## Workspace mutation waits

Coding tools `bash`, `read`, `write`, and `edit` take an optional `cwd`: an existing absolute directory in the session's environment. Relative file paths and shell commands use that directory for the call. Mutating tools (including every `bash` call) automatically queue when another conversation holds the effective `{env_id, canonical_cwd}` lease. User-shell commands still use the session workspace. Admission is FIFO, with a reserved handoff signalled by the daemon on release or owner exit. Non-mutating tools do not wait. Shell `cd`, `git -C`, and absolute file arguments do not change the lease key. For an independent subproject or Git worktree, pass its root as `cwd` on each call. Use a shared root for operations that touch shared files or span projects. Leases match exact canonical directories; choosing a child directory does not make overlapping writes safe.

Overrides apply to one call only. Every call that omits `cwd` uses the session workspace. Catalog `cwd`, `AGENTS.md` instructions, session file browsing, and `!`/`!!` are unchanged. Results for workspace-bound coding calls record the resolved directory in `details.cwd`.

For parallel subagent edits, prepare separate Git worktrees first, then pass each root as `subagent.cwd`. Omit it to use the parent's session workspace; `read_only: true` is suitable for shared-directory exploration. `cwd` is for new children only, not follow-ups. H does not create, merge, or remove worktrees automatically.

While queued, `live.workspace_wait` contains `env_id`, `cwd` (the effective lease target), `task_id`, `holder_session_id`, `holder_conversation_id`, and an opaque `lease_id`. Tool or user-shell live status is `"waiting"`; no execution attempt has started. Holder changes update the wait document. It disappears when execution starts or the wait is cancelled. Pending persisted workspace waits can rejoin the queue for the recorded directory after restart; interrupted **running** unsafe commands are still never replayed.

A short web file save reports `holder_conversation_id: "file_review"` instead of a conversation ID; it releases its lease normally and is not interrupted by `stop_holder`.


Both clients offer **Cancel wait** and **Stop holder and acquire**. hi opens an action picker on entering a wait; `/workspace` reopens it. Dismissing the picker keeps waiting. Cancelling does not stop the holder. Stop-holder targets that specific lease, not an arbitrary session or a later command; it never clears a live lock underneath a worker. The owner commits cancellation and stops its work before releasing. The receipt acknowledges the request, not completion of cleanup or acquisition.

## Automatic compaction and continuation

Before each generation (including after a completed tool batch), the daemon estimates the size of the **projected** messages and tool schemas: roughly one token per four serialized bytes. This is not cumulative session usage or an exact provider token count. For a known ReqLLM model the default trigger is its context window minus 16,384 tokens (reserve at most half of a small window). Unknown models and other adapters default to 96,000 estimated tokens.

Override thresholds at daemon startup, e.g.:

```elixir
H.serve(auto_compaction: %{
  {:provider, "openai"} => 100_000,
  {:model, "openai:gpt-5.4"} => 150_000,
  {:cwd, "/work/project"} => 80_000,
  {:cwd, "/work/project", "openai:gpt-5.4"} => 60_000
})
```

Exact cwd + qualified model wins, then cwd, model, provider, `:default`, and finally the built-in threshold. Use positive integer token counts, or `:off` at any scope. Changing the threshold does not change the provider's actual context window. A successful automatic summary commits a boundary and resumes the original input; queued follow-ups still wait. No `/continue` or second prompt needed. If there is no safe prefix to summarize, the daemon attempts the original request instead of looping. Failed or aborted summarization does not discard history or start another turn. Automatic failures carry `automatic: true` in `live.compaction_failure`, so clients can distinguish a paused prompt from a failed `/compact`. Manual `/compact` remains available. A failed manual compaction leaves the transcript intact; retry `/compact` with a fresh request, optionally with instructions for a shorter summary. `/continue` resumes an unanswered turn, not a partial summary.

Conversations can configure optional per-run budgets (`agent.budget`: `max_turns`, `max_cost_usd`, `max_elapsed_ms`, or daemon `default_budget`). Enforced at turn boundaries, an exceeded budget pauses the run with `live.run_failure.reason = "budget_exceeded"` and `needs_attention: true` in `H.Catalog`; submitting `/continue` starts a fresh run budget window without losing history.

## Provider retries

Retryable generation and compaction failures keep the run active. The coordinator commits the sleeping task and retry deadline before arming its timer; ReqLLM transport retries are disabled (`max_retries: 0`). Defaults are three retries, waiting 2, 4, then 8 seconds; exponential backoff is capped at 60 seconds. Startup options `retry_limit` and `retry_backoff_ms` override the budget and base delay. A provider's `Retry-After` header (seconds or HTTP date) can lengthen a wait, up to 24 hours.

During backoff and the retry request, session summaries report `attention: "retrying"`, `active: true`, and `activity_kind: "retry"`. This is processing work, not an operator-attention error. `activity_label` identifies the attempt and error code. `next_wake_at` is the Unix-millisecond deadline while waiting, otherwise `null`. Other running work in the same session can take display priority.

Conversation snapshots and commits carry `live.generation.retry` or `live.compaction.retry`: `attempt` (one-based retry number), `max_attempts`, `delay_ms`, `until` (Unix milliseconds), `status` (`"waiting"` or `"running"`), `code`, and a sanitized provider `message`. Separately, recoverable pre-dispatch waits carry `live.generation.wait` or `live.compaction.wait`: `status` (`"waiting"` or `"running"`), `code`, `title`, `message`, optional `detail`, `until` (Unix milliseconds for the fallback recheck), and optional `resumes_at` (estimated ready Unix milliseconds). During a wait, `retry_count` is not consumed, the task parks as `sleeping` with `wake.reason == "wait"` and optional internal `wake.topic`, and the coordinator subscribes to `{:wait_signal, topic}` on `H.PubSub` alongside a bounded fallback timer so the task wakes immediately when a wait signal arrives or when `configure` changes the conversation's model. Clients render the generic wait/retry fields rather than implying that output is streaming. Success clears the display. Reopening a sleeping task preserves its deadline and wait-signal subscription. Abort cancels the work; a late timer or wait signal cannot restart it.

HTTP 429 diagnostics distinguish rate limits from quota or spending-cap restrictions where the adapter retains a safe provider explanation; named compatible and managed Codex paths may return generic diagnostics instead. Waiting cannot lift a spending cap: raise the applicable limit, wait for its reset, or change provider/project. Once the retry budget is exhausted, the run becomes an error with the explanation and retry count intact. Resolve the restriction before using Continue, or retry `/compact` for a failed manual compaction. Managed-account dispatch/no-resume policies still take precedence; this does not authorize replay of tools or unsafe external effects.

An active `subagent` `wait` or `await` has a `waiting` tool slot with a `child_session_id`. The parent conversation also exposes `live.subagent_waits`, keyed by the waiting tool's call ID. Each value contains the child `session_id` and `conversation_id`, plus `attention`, a sanitized `detail`, and `next_wake_at` (Unix milliseconds); runtime fields may be `null`. The projection is refreshed in snapshots and by ephemeral updates. It is not a persisted checkpoint. Catalog summaries show `waiting on subagent` and, if present, a blocker from the awaited work. A retry propagates through nested awaits, but detached starts and work in unrelated conversations do not. With concurrent progress, the parent remains `running` and still shows the blocker.

## SessionSummary lineage, attention, and lifecycle fields

Each `SessionSummary` returned by `GET /sessions`, `GET /sessions/events`, `POST /sessions`, `GET /sessions/:sid`, `POST /sessions/:sid/{triage,stop,archive,fork}`, and `GET /fs` (`sessions` and `directories[*].latest_session`) includes immutable spawn lineage, attention, and lifecycle metadata:

- `root_conversation_id`: the original conversation, independent of the current resume target.
- `resume_conversation_id`: a conversation ID string, or `null` when the caller should fall back to `root_conversation_id`. For a branched session, the default is the unarchived branch with the newest committed entry or fork creation, by session-local ID; if all branches are archived, it falls back to the newest branch. This can be the original branch. Explicit branch links and command IDs are unchanged. Imported archives provide the default on session detail reads.
- `branches`: native session summaries include a list ordered by the same resume rule when multiple branches are known (or after the root branch has been named/triaged). Each row has `id`, `title` (nullable), `archived`, `attention`, `activity_label`, and `needs_attention`. Branch status is independent of other branches: one may need attention while another runs or retries. Session triage with `needs_attention: false` clears all branch flags; it does not resolve a pending approval or failure. Archiving a branch clears its attention flag and hides it from the default resume target, but does not delete history, stop other branches, or make the branch read-only. An explicit branch link still opens it; a new run on it restores it. Session archive remains session-wide and distinct. Imported archive rows are read-only and have no attention flag. Directory `latest_session` annotations do not include this list.
- `parent`: `null` for root sessions, or `{"session_id": "...", "conversation_id": "1", "at_entry_id": "42" | null, "task_id": "43" | null, "depth": 1}` anchoring a subsession to its parent step. New subsessions also record the launch workspace as `parent.env_id` and `parent.cwd`: the parent's bound directory and environment. Older records may omit the launch workspace.
- `role`: `null` or a short role string (max 64 chars, no control characters), defaulting to `"subagent"` when spawned with `parent`.
- `attention`: `"idle"` | `"running"` | `"sleeping"` | `"retrying"` | `"error"` | `"quarantined"` | `"archived"` (always `"quarantined"` when `status == "quarantined"`, and `"archived"` when `archived == true` and not quarantined).
- Imported sessions have `status: "archived"`, `archived: true`, `attention: "archived"`, and `active: false`.
- `activity_kind`: `null` | `"generation"` | `"tool"` | `"user_shell"` | `"compaction"` | `"retry"`.
- `activity_label`: `null` or a sanitized short string (max 120 chars, no control characters), e.g. active tool name (`"bash"`), `"shell"`, `"compact"`, `"retrying"`, or failure reason/code when `attention == "error"`.
- `queued_count`: non-negative integer count of queued inbox items across conversations in the session.
- `tags`: case-sensitive labels, default `[]`. At most 32 tags, each 1–64 characters without commas or control characters. Surrounding whitespace is trimmed and duplicates are removed. Set `tags: []` to clear all tags.
- `needs_attention`: persisted triage flag, normally `true` on creation and when work settles to `"idle"`, `"error"` or `"quarantined"`, and cleared during processing or by owner triage. Pending tool approvals and blockers in awaited subagents can keep it `true` while the session is active; another branch may also need attention while one runs. Archived sessions report `false`. Retry backoff alone is not an attention error.
- `archived`: boolean persisted in `H.Catalog` (`false` by default).
- `loaded`: live boolean indicating whether the session's coordinator is running (never persisted). After five quiet minutes, eligible local file-backed sessions transition to `loaded: false` without changing `archived`, `needs_attention`, or history. A subsequent session read or command can load them again. Conversation streams stay subscribed across these transitions.
- `cwd`: the original session working directory, not a turn-scoped tool override.
- `cwd_exists`: live boolean indicating whether the session's original working directory currently exists (`false` when a host `cwd` was deleted).

## SSE cursor rules

Each JSON frame identifies the session and conversation. Sequence numbers are session-wide; a jump in numbers alone does not indicate a lost conversation update.

| Event | SSE `id` | Client action |
|---|---|---|
| `snapshot` | `seq` | Replace the window with `entries` (up to 50, oldest first) and `docs` (`live`, `inbox`, `agent`, `usage`). Use `before_entry_id` to page further back. |
| `commit` | `seq` | Ignore stale frames. For a newer frame require `prev_seq` to equal the conversation cursor, append `appended_entries`, apply `doc_ops` and advance the cursor. On mismatch, request a fresh snapshot. |
| `ephemeral` | None | Apply progress `doc_ops` only for a matching `base_seq`. Do not advance the cursor; unflushed progress can be lost on restart. |

`doc_ops` maps document names to ordered operations such as `["replace", value]` or `["set", path, value]`. Reconnect with `Last-Event-ID` (or `last_event_id` query parameter) for replay from the recent commit ring; otherwise expect a snapshot if replay is unavailable. A slow connection can receive a replacement snapshot instead of queued deltas when its backlog exceeds the mailbox count or queued SSE payload byte limit. An idle large snapshot does not count as backlog. Disconnecting does not abort a run.

Live tool and user-shell output previews stop after the first 50 KiB per attempt and include `[Live output capped]` if more was produced. This also bounds the partial shell output saved in live checkpoints for recovery. The final result and any full-output spill file use the execution environment's normal output policy.

Sources: [router](../lib/h/http/router.ex), [security plug](../lib/h/http/security_plug.ex), [daemon boundary](../lib/h/daemon.ex), [SSE transport](../lib/h/http/sse.ex), [transcript reducer](../lib/h/transcript.ex).

Relevant fixture coverage: [HTTP authentication](../test/h/http_auth_test.exs), [SSE/reconnect](../test/h/http_sse_test.exs), [approvals and signals](../test/h/approval_and_signals_test.exs), [approval/signal VM restart](../test/h/approval_and_signals_vm_restart_test.exs), [provider retries](../test/h/generation_recovery_test.exs), [workspace review](../test/h/daemon/review_test.exs).
