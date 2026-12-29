# H (`:harness`)

- Namespace is `H.*` (`app: :harness`), targeting Elixir 1.20 / Erlang/OTP 29 with dependency-free local file storage (`H.Storage.File`) and the agreed Slice 2 web/LLM stack (`bandit`, `plug`, `req`, `req_llm`) on the path to web-based self-hosting (`docs/roadmap.md`).
- Provider retry policy lives in `H.Session.Server.Generation`: persist sleeping tasks/deadlines, then arm timers. ReqLLM transport retries are disabled (`max_retries: 0`). Catalog `retrying` is active work, not an operator-attention error; internal task status remains `sleeping` during backoff.
- Keep the core small: immutable domain data, explicit transitions, short atomic commits, effects outside commits. No generic plugin/workflow framework before concrete uses require it.
- Read `docs/architecture.md` before changing domain or process boundaries. Keep implemented behavior distinct from proposals in documentation.
- History ancestry, work ownership, supervision, and client navigation are separate structures. A zipper is a view cursor, not stored process state.
- Supervision is not persistence. Do not claim durability before storage, VM-restart, and ambiguous-effect tests pass.
- Never replay an external side effect merely because an OTP worker restarted. Persist intent and replay policy first; unsafe interrupted work stays interrupted.
- No PIDs, refs, functions, ports, secrets, or provider credentials in durable records or client payloads. Validate external data without creating atoms from input.
- Tests use fake providers and disposable workspaces/storage. No real account stores, paid model calls, external shells with uncontrolled effects, or full-app startup in unit tests. Start only required children with `start_supervised!`.
- Read the Elixir skill and [`usage-rules/elixir-otp.md`](usage-rules/elixir-otp.md) before editing `.ex`/`.exs` or adding Hex dependencies (and [`research/style-guides/README.md`](research/style-guides/README.md) when refactoring or designing modules across Elixir, OTP, LiveView, or Rust). Done means `mix format`, `mix compile --warnings-as-errors`, relevant `mix test`, and — when adding/changing public `:harness` modules (`groups_for_modules` in `mix.exs` vs `@moduledoc false`) or `@doc`/`@spec` — `H_VALIDATE_USAGE_RULES=1 MIX_ENV=dev mix docs --warnings-as-errors`. Tests default to `--no-start`.
- Use `MIX_BUILD_PATH=/private/tmp/<unique-own-build>` for agent-owned runs on macOS. Track and stop only processes this agent started.
- Agree on persistence/transport dependencies before adding them. Keep reference repositories read-only; pinned source links are design inputs, not runtime dependencies.
