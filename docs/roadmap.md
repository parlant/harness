# Roadmap and implementation status

H is already a self-hosted coding-agent daemon with terminal, web and macOS app
surfaces. This page tracks implemented capabilities and remaining boundaries;
it is not the original numbered build plan or a promise of a release schedule.

**Baseline:** the repository's [0.11.0 publication record](announcements/v0.11.0/README.md)
records published native bundles, Hex and websites. Source on `main` may advance
beyond that release. Use tagged release notes for installed-binary behavior,
[architecture](architecture.md) for runtime guarantees, and the
[documentation index](README.md) for operating guides.

## Implemented scope

| Area | Current behavior | Contract and evidence |
| --- | --- | --- |
| History and storage | Immutable entries, forked conversations, per-session single writer, atomic batches, idempotent submission receipts, file WAL/snapshots and memory backend. Recovery distinguishes safe retries from interrupted unsafe effects. | [Architecture](architecture.md#storage-and-recovery), [file storage tests](../test/h/storage_file_test.exs), [VM restart tests](../test/h/vm_restart_test.exs) |
| Daemon and lifecycle | Owner-authenticated JSON/SSE over Unix socket or loopback HTTP; cooperative drain; idle session unloading after five quiet minutes; catalog queries without waking coordinators. | [Protocol](protocol.md), [management](hi/management.md), [idle unload tests](../test/h/session_idle_unload_test.exs) |
| Models and accounts | ReqLLM providers, managed Codex accounts, named OpenAI-compatible routes, cached stock model metadata and owner overrides. Coordinator-owned persisted retry deadlines; no mid-attempt credential switching. | [Providers](providers.md), [account boundary](architecture.md#account-boundary), [generation recovery](../test/h/generation_recovery_test.exs) |
| Coding and workspace execution | Read/write/edit/shell/history tools, exact-directory writer leases, per-call `cwd`, AGENTS.md discovery and attempt-fenced remote execution over connected Erlang nodes or authenticated HTTP/UDS. | [Execution environments](extensions/execution-env.md), [remote transport tests](../test/h/remote_agent_http_test.exs), [remote VM restart](../test/h/remote_agent_vm_restart_test.exs) |
| Budgets, approvals and waits | Turn-boundary run budgets, task-scoped abort, durable owner tool approvals, external signal queue and direct zero-worker parked waits. Unfinished work prevents idle unload. | [Protocol](protocol.md), [budget/abort tests](../test/h/run_budget_and_task_abort_test.exs), [approval/signal VM tests](../test/h/approval_and_signals_vm_restart_test.exs) |
| Subagents | Step-anchored child sessions, `wait`/`start`/`await`/`steer`/`abort`, durable submission outcomes, ephemeral settlement notifications and direct parked waits. Clients separate root attention from child navigation. | [Subagent architecture](architecture/subagents.md), [tool tests](../test/h/subagent_tool_test.exs), [recovery tests](../test/h/subagent_recovery_test.exs) |
| Live Code Mode | Opt-in authorized discovery and bounded async JavaScript in QuickJS/WASM. Concurrent tool calls, live signal waits and explicit child ownership. Minimal durable cancellation records, **no** interpreter/inner-call replay or rollback. Native bundles include the runner; Hex users build it separately. | [Code Mode architecture](architecture/code-mode.md), [integration tests](../test/h/code_mode/execution_test.exs), [native release review](announcements/v0.11.0/native-review.md) |
| Branch-aware triage | Persistent branch titles/archive/read state; catalog branch activity summaries and default resume selection. Work ownership, unread state, retries and client cursors remain separate. | [Architecture](architecture.md#storage-and-recovery), [branch tests](../test/h/branch_triage_test.exs), [release-store upgrade tests](../test/h/branch_upgrade_test.exs) |
| Web workbench | In-VM and HTTP backends; workspace/inbox/session views; branch and child navigation; approvals/budgets; uploads; shared file pane with working-tree edits, pinned Git review and paged large-file reads; browser continuity and feedback inspector. | [Web README](../clients/web/README.md), [HTTP backend tests](../clients/web/test/h_web/backend_http_test.exs) |
| Terminal and import | Fullscreen/regular modes, headless print, inbox/branch navigation, provider/account controls, prompts/themes, approvals/budgets and read-only Pi archive import. | [Terminal status](hi/build.md), [configuration](hi/dynamic-config.md), [import](hi/import.md) |
| Startup extensions | API-1 trusted artifacts, harness/tool/provider/environment seams, post-commit advisory observers, cached status projections, and the optional live editor-host broker with Code Mode adapters. | [Extensions](extensions.md), [extension seam tests](../test/h/extension_seams_test.exs), [editor-host package](../extensions/editor_host/) |
| Native packaging and macOS | Signed bundles for macOS arm64 and Linux arm64/x86_64; H.app, updater and permission/setup guide. Progressive local Workspace scanning uses the Scandir NIF with bounded dirty-I/O admission. | [Release process](releasing.md), [macOS boundary](architecture/macos-permissions.md), [Workspace scan tests](../test/h/workspace_scan_test.exs) |

## Remaining work and proposals

These are open boundaries or optional directions, **not scheduled milestones**.
A new implementation must name a concrete use case, authority/persistence model
and failure tests before it is described as shipped.

- **Daemon-native MCP:** still a [proposal](architecture/mcp.md). The implemented
  [`hi-mcp` CLI](hi/mcp.md) is an explicit HTTPS JSON-response client callable
  through shell tools, not a daemon tool registry, scope manager or general MCP
  transport. Owner policy, credentials, protocol interoperability, cancellation
  and approval behavior must be settled before native integration.
- **Untrusted-network remote execution:** current authenticated HTTP/UDS and
  Erlang-node adapters do not establish an internet-facing transport policy.
  mTLS or SSH framing and deployment guidance remain optional future work.
- **macOS computer control:** Accessibility, Screen Recording and Apple Events
  operations are not implemented. Each needs its own least-privilege design and
  signed-app permission tests. Folder grants do not imply these capabilities.
- **Manual platform validation:** headless signing, notarization and upgrade
  checks do not establish TCC grant persistence or interactive Sparkle relaunch.
  Retain those [manual checks](architecture/macos-permissions.md#evidence-and-remaining-verification)
  and [terminal trials](hi/trial.md) as usability/platform work, not missing core
  runtime features.
- **Native runtime maintenance:** monitor Code Mode's upstream advisories and
  accepted residual risks, refresh notices with dependency changes, and repeat
  resource/artifact gates. Default-four runner admission is not a hard RSS cap
  or permission sandbox. No durable JavaScript workflow is planned by the live
  implementation.
- **Optional relational storage:** consider a separate `H.Storage` adapter only
  if a concrete relational-query requirement justifies it. SQLite/PostgreSQL
  are not runtime dependencies or implemented storage backends today.

## Intentional boundaries and non-goals

- **Persistence is not supervision.** Unsafe interrupted effects remain
  interrupted. Neither worker restart nor a client reconnect authorizes replay.
  Code Mode recovery cancels owned child requests only; completed effects remain.
- **File storage is dependency-free, the whole application is not native-free.**
  `H.Storage.File` uses Elixir/OTP without SQLite. Core compilation builds the
  Scandir NIF with Rust/Cargo; the optional Code Mode runner has a separate
  QuickJS/Wasmtime toolchain. See [dependency audit](dependency-audit.md).
- **No daemon hot-code plugin loader.** Trusted extensions are explicitly loaded
  at startup; changing executable extension code requires a draining restart.
  Project checkouts and model output do not implicitly install extensions.
  Explicit host shell execution and the folder-based `hi-mcp` configuration
  remain separate trust decisions, not checkout confinement.
- **No aggregate spend or exactly-once guarantee.** Budgets are checked at run
  boundaries, not prepaid reservations across a parent and every child. A
  timeout can leave an ambiguous external effect.
- **Clients do not own execution.** Navigation, drafts and file-pane selection
  are client state. Disconnecting or closing a view does not cancel a run.
- **Leases coordinate writers, not paths or permissions.** An exact canonical
  `cwd` lease does not confine host tools or detect overlapping ancestor/child
  directories. Prepare separate worktrees for independent mutations.
