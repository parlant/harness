# Style Guides & Code Quality Research for H (`:harness`)

This directory documents idiomatic coding, readability, and architectural guides for **Elixir 1.20**, **BEAM / Erlang/OTP 29**, **Phoenix LiveView**, and **Rust** as applied to `H` (`:harness`, `clients/web`, `clients/tui`, `clients/import`, and NIFs).

Each file covers one thematic area with a clear rationale, concrete **Bad** vs **Good** examples drawn from our domain, and authoritative references. Adjacent concerns live in separate files so agents and human reviewers can load only the guide relevant to their task.

## Elixir, BEAM/OTP & LiveView

- [`elixir-control-flow-and-readability.md`](elixir-control-flow-and-readability.md) — Assertive pattern matching, tagged `with` pipelines without complex `else` blocks, pipe hygiene, strict boolean operators, and naming conventions.
- [`elixir-data-modeling-and-boundaries.md`](elixir-data-modeling-and-boundaries.md) — Normalizing external data once at boundaries, avoiding dual atom/string key probing, structs vs maps (< 32 fields), and replacing boolean flags with explicit domain atoms/tuples.
- [`beam-otp-processes-and-persistence.md`](beam-otp-processes-and-persistence.md) — Functional core vs thin OTP runtime shell, non-blocking `GenServer` callbacks, MFA worker spawns to avoid closure-copy bloat, supervision guarantees vs runtime retries, and committing intent before side effects.
- [`elixir-module-decomposition.md`](elixir-module-decomposition.md) — Splitting large modules (> 1,000 LOC) behind cohesive facades, avoiding semantic-light wrappers or speculative behaviours, capping positional parameter lists (< 6 args), 1:1 file-to-module paths (`lib/` & `test/support/`) + `mix.exs` `groups_for_modules`, and strict top-to-bottom module layout.
- [`phoenix-liveview-readability.md`](phoenix-liveview-readability.md) — Preserving HEEx change tracking (no top-level `<% var = ... %>` bindings or `helper(assigns)` calls), grouping flat assigns into domain structs/reset helpers, and separating server state from UI state.

## Rust, Ratatui & FFI

- [`rust-types-and-boundaries.md`](rust-types-and-boundaries.md) — Parse-don't-validate, domain enums over sibling `Option<T>`/`bool` flags or stringly-typed menus/errors, and typed error boundaries.
- [`rust-control-flow-and-ownership.md`](rust-control-flow-and-ownership.md) — Pushing `if`s up and `for`s down, `Option::take`/`mem::take` over defensive `.clone()` calls, concrete types over premature traits, and pragmatic Clippy lints.
- [`rust-tui-architecture.md`](rust-tui-architecture.md) — Decomposing Ratatui screen modes (`Inbox` vs `Session`) and modal `Overlay`s, keeping `draw` side-effect-free, and separating slash-command parsing, effect execution, and terminal rendering.
- [`rust-ffi-and-nif-safety.md`](rust-ffi-and-nif-safety.md) — Using `libc` types instead of handwritten `extern "C"` declarations, documenting `// SAFETY:` invariants, dirty I/O schedulers, lock-free/non-blocking `Drop` destructors, and unwind safety across NIF boundaries.
