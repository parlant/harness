# H (`:harness` / `hiness`) Usage Rules

`:harness` (published on Hex as `hiness`) is a local Elixir/OTP coding-agent daemon with durable branched sessions, WAL/snapshot persistence (`H.Storage`), and pluggable contracts for tools (`H.Tool`), harness profiles (`H.Harness`), execution environments (`H.ExecutionEnv`), providers (`H.Provider`), and startup extensions (`H.Extension`).

## Core Entry Points

- Use `H.serve/1` to start a standalone local HTTP/SSE or Unix-domain-socket daemon, or configure `config :harness, data_dir: "/private/path"` to run an embedded in-VM daemon under `H.Application` without network listeners. Give every daemon instance an exclusive `:data_dir` (`H.StoreLock`).
- Call `H.Daemon` for all transport-agnostic operations (`H.Daemon.create_session/2`, `H.Daemon.execute_command/3`, `H.Daemon.get_session_detail/2`, `H.Daemon.scan_entries/4`, `H.Daemon.list_sessions/2`). Pass explicit `opts` in `--no-start` unit tests so tests never start global singleton services unnecessarily.
- Treat `H.Daemon.execute_command/3` responses as **idempotent receipts** (`request_id` + payload fingerprint). Read durable transcript entries and live conversation state from `H.Daemon` queries or ordered conversation event streams (`seq`), not from mutation return values.

## Domain & OTP Boundaries

- Keep the four lifetimes distinct:
  1. **History ancestry**: `H.Session`, `H.Conversation`, and immutable `H.Entry` nodes.
  2. **Work ownership**: `H.Task` and `H.Submission` records owned by a run, not copied when forking history.
  3. **OTP supervision**: `H.Session.Supervisor` and `H.Session.Server` (single writer per session).
  4. **Client navigation**: view cursors/pages owned by clients, never persisted as shared history mutations.
- **Supervision is not persistence**: commit task intent and replay policy (`:safe` vs `:unsafe`) via `H.Storage` *before* spawning external provider or tool effects. Never replay an `:unsafe` interrupted effect (`write`, `edit`, `bash`) automatically after a crash or VM restart.
- Keep durable records (`H.Entry`, `H.Task`, `H.Submission`, `H.Document`) and wire payloads pure data: never embed PIDs, monitor refs, ports, anonymous functions, or resolved provider credentials.
- Validate external maps at outer boundaries (`H.Schema`, `H.Daemon.Validation`) without creating atoms dynamically (`String.to_atom/1`).

## Extending `:harness`

- Implement `H.Tool` for custom tools (declaring `effect_safety/0` accurately as `:safe` or `:unsafe`), `H.Harness` for toolset and instruction profiles, `H.ExecutionEnv` for sandboxed or remote workspaces, and `H.Extension` for startup-loaded plugins, observers (`H.Extension.Observer`), or status projections (`H.Extension.StatusProjection`).
- Access filesystem and command execution inside tools and harnesses exclusively through `H.ExecutionEnv` rather than direct `File` or `System.cmd/3` calls so sessions work uniformly across `H.ExecutionEnv.Host` and `H.ExecutionEnv.Remote`.
- Disable transport-level retries when integrating custom LLM HTTP adapters (`max_retries: 0`); coordinator-owned retry backoff belongs in durable `sleeping` task checkpoints.
