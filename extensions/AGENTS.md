# H Extensions (`extensions/*`)

- Path-loaded OTP extensions (`multicodex`, `analytics`, `turn_metrics`, `editor_host`). Inherits root `AGENTS.md` and [`usage-rules/extensions.md`](../usage-rules/extensions.md).
- Extensions depend on `{:harness, path: System.get_env("H_SOURCE", "../.."), runtime: false}` (and `:harness_web` where applicable). Keep observer and status-projection callbacks fast, total, and free of direct session-store writes or credential leaks.
- Run checks from the individual extension directory (`extensions/<name>`) with `MIX_BUILD_PATH=/private/tmp/<unique-ext-build>`: `mix check` and `mix test`.
