# H Transcript Importer (`clients/import`)

- Rust CLI importer (`hi-import`). Inherits root `AGENTS.md`. Read [`research/style-guides/rust-types-and-boundaries.md`](../../research/style-guides/rust-types-and-boundaries.md) and [`rust-control-flow-and-ownership.md`](../../research/style-guides/rust-control-flow-and-ownership.md) before editing `.rs` files.
- Parse external JSONL headers and records into typed `serde` structs/enums at the boundary ("parse, don't validate") rather than indexing raw `serde_json::Value` with `.unwrap()` or returning magic integer status indices.
- Enforce bounded line/payload reads and explicit HTTP timeouts. Verify with `CARGO_TARGET_DIR=/private/tmp/<unique-import-target>` using `cargo fmt --check`, `cargo clippy --all-targets -- -D warnings`, and `cargo test --locked`.
