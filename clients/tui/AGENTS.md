# H Terminal Client (`clients/tui`)

- Rust terminal client (`h-tui`, binaries `hi` and `hi-exec`). Inherits root `AGENTS.md`. Read [`research/style-guides/rust-types-and-boundaries.md`](../../research/style-guides/rust-types-and-boundaries.md), [`rust-control-flow-and-ownership.md`](../../research/style-guides/rust-control-flow-and-ownership.md), [`rust-tui-architecture.md`](../../research/style-guides/rust-tui-architecture.md), and [`rust-ffi-and-nif-safety.md`](../../research/style-guides/rust-ffi-and-nif-safety.md) before editing `.rs` files.
- Model mutually exclusive screens and modal overlays with `enum`s rather than sibling `Option<T>`/`bool` fields. Keep typed errors and menu variants through `hi/` — never match human display titles or `err.contains(...)` strings for control flow.
- Push `if`s up and use `Option::take` / `mem::take` on modal transitions rather than cloning payloads on every keypress. Keep `draw`/render paths free of state mutation and direct TTY syscalls; preserve RAII terminal cleanup.
- Use `libc` types/constants (never handwritten `extern "C"` prototypes) and document every `unsafe` block with `// SAFETY:`.
- Verify changes with `CARGO_TARGET_DIR=/private/tmp/<unique-tui-target>` using `cargo fmt --check`, `cargo clippy --all-targets -- -D warnings`, and `cargo test --locked`.
