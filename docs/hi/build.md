# hi implementation ledger

**Current baseline: published 0.11.0, source `4cebf8a`.** This is a documentation audit against implementation and test cases, not a new runtime-suite result. The original parallel build sequence and module sketches are superseded by the code. See the [parity ledger](../hi.md) for remaining differences from pinned pi and [management](management.md) for installation.

## Implemented surface and evidence

Paths link to the implementation and relevant test sources. Inline Rust tests live beside their modules; PTY and engine tests exercise different boundaries.

| Area | Implemented | Evidence |
|---|---|---|
| CLI and launch | TTY/fullscreen or regular mode, headless `-p`, workspace resume, explicit session/conversation, model/thinking/title/harness options, inbox and management subcommands, `hi-<name>` dispatch | [CLI](../../clients/tui/src/cli.rs), [management](../../clients/tui/src/manage.rs), [PTY tests](../../clients/tui/tests/test_hi_pty.py) |
| Editor and terminal | Unicode editing, history search, paste markers, external editor, focused pickers, bounded stream delivery, terminal guard cleanup | [editor](../../clients/tui/src/hi/editor.rs), [screen](../../clients/tui/src/hi/screen.rs), [stream](../../clients/tui/src/hi/stream.rs), [terminal PTY tests](../../clients/tui/tests/test_hi_terminal_pty.py) |
| Local resources | MiniJinja status rows, keybindings, built-in/custom JSON themes, Markdown prompt templates, regular-mode Kitty/iTerm2 images | [preferences](../../clients/tui/src/hi/preferences.rs), [status](../../clients/tui/src/hi/status.rs), [themes](../../clients/tui/src/hi/theme.rs), [prompts](../../clients/tui/src/hi/prompts.rs), [images](../../clients/tui/src/hi/images.rs), [cutover PTY cases](../../clients/tui/tests/test_r6_cutover.py) |
| Workspace and history | Environment-scoped `@` + Tab and `/file`, distinct local `/attach`, `/name`, predecessor fork-and-edit, after-entry branch, turn-step `/tree`, `/branches`, `/cwd` session fork | [app and command tests](../../clients/tui/src/hi/app.rs), [effects and wire tests](../../clients/tui/src/hi/actions.rs), [tree](../../clients/tui/src/hi/tree.rs), [workspace tests](../../test/h/workspace_files_test.exs), [tree tests](../../test/h/session/tree_test.exs) |
| Queue and control | Steer/follow-up, conditional withdrawal, conversation/task abort, session stop, approval policy/approve/deny, budget, workspace waits | [app](../../clients/tui/src/hi/app.rs), [withdraw tests](../../test/h/withdraw_test.exs), [budget/task-abort tests](../../test/h/run_budget_and_task_abort_test.exs), [approval/signal VM restart tests](../../test/h/approval_and_signals_vm_restart_test.exs) |
| Long-running work | Daemon-owned `!`/`!!`, manual and automatic compaction, persisted provider retry deadlines; unsafe interrupted effects are not replayed | [shell integration/restart tests](../../test/h/user_shell_integration_test.exs), [compaction integration/restart tests](../../test/h/compaction_integration_test.exs), [generation](../../lib/h/session/server/generation.ex) |
| Catalog and lifecycle | Live inbox, branch/session read and archive controls, parent/subsession navigation, idle unload for eligible local file sessions | [inbox](../../clients/tui/src/hi/inbox.rs), [inbox PTY tests](../../clients/tui/tests/test_hi_inbox_pty.py), [branch triage tests](../../test/h/branch_triage_test.exs), [idle-unload tests](../../test/h/session_idle_unload_test.exs) |
| Accounts | Daemon-owned Codex login/logout, named account selection, masked API-key entry/removal | [management](../../clients/tui/src/manage.rs), [app](../../clients/tui/src/hi/app.rs), [account tests](../../test/h/accounts_test.exs), [removal tests](../../test/h/accounts_remove_test.exs) |
| Migration and export | Local H JSONL/HTML export, pi read-only archive import, fork archive history into a native session without replay | [export](../../clients/tui/src/hi/export.rs), [importer](../../clients/import/src/main.rs), [pi parser tests](../../clients/import/src/pi.rs), [archive tests](../../test/h/archive_test.exs), [context tests](../../test/h/context_test.exs) |
| Optional integrations | Registered harness selection including opt-in Code Mode; HTTPS JSON MCP CLI; trusted daemon packages and opt-in extension status | [Code Mode profile](../../lib/h/harness/code_mode.ex), [MCP tests](../../test/h/mcp_test.exs), [status tests](../../clients/tui/src/hi/status.rs), [bundle builder](../../scripts/build-bundle.sh) |

`hi` and Phoenix share daemon state, not a navigation cursor. Unit/PTY coverage does not establish real-terminal IME behavior, a working-week cutover, or exactly-once external execution. Root-prompt editing still offers a new session; branching does not rewind files. Export is not pi JSONL round-trip compatibility. The MCP CLI is not native model-tool registration.

## Historical checkpoints

These results are retained for traceability, **not** current test counts or 0.11.0 performance claims:

- **`e9da729` trial baseline:** 127 Rust tests; 301 engine tests with one live-provider exclusion; 16 PTY tests; 12 Phoenix/native-sync tests in regular mode. Install/print/resume/detach/rollback and sentinel pi-store isolation are recorded in the [trial log](trial.md).
- **`7a4d71c` daily-driver candidate:** `/name`, workspace completion, local attachments, predecessor `/fork`, after-entry `/branch`, daemon user shell, and manual compaction integrated. Recorded checks: 146 Rust tests, strict Clippy, 24 PTY tests, 375 engine tests with one live-provider exclusion, 12 Phoenix tests per terminal mode, and isolated install/print/resume/rollback smoke.
- **`363fdd9` paged-streaming measurement:** both modes met the 50 ms key-to-decoded-cell target on the recorded 10k-entry fake-daemon trace. See [scope, values, and reproduction](performance.md); it is not a 0.11.0 rerun.

Later releases added the features listed above. Old statements that login/logout, themes, imports, approvals, or harness selection were missing must not be treated as current release blockers. No completed user workweek is recorded in [the fallback log](trial.md#5-historical-workweek-fallback-log); absence of a log is not evidence that nobody has used H.

## Repeat implementation checks

Use disposable providers, workspaces, and stores. Never point these checks at an account store or paid model. From the repository root on macOS, choose private outputs:

```sh
export MIX_BUILD_PATH="$(mktemp -d /private/tmp/h-hi-check-mix.XXXXXX)"
export CARGO_TARGET_DIR="$(mktemp -d /private/tmp/h-hi-check-cargo.XXXXXX)"

mix test
cargo test --locked --manifest-path clients/tui/Cargo.toml
cargo clippy --locked --manifest-path clients/tui/Cargo.toml --all-targets -- -D warnings
cargo build --locked --manifest-path clients/tui/Cargo.toml --bin hi
HI_PTY_REQUIRE_BIN=1 HI_BIN="$CARGO_TARGET_DIR/debug/hi" \
  python3 -B -m unittest discover -s clients/tui/tests -p 'test_*.py' -v
```

For UI-to-daemon-to-Phoenix synchronization, run `mix test --include native_client` **in `clients/web`**, with an absolute `HI_BIN` and a separate private `MIX_BUILD_PATH`. Repeat with `HI_TEST_MODE=regular`. Root tests default to `--no-start`; use the fake-provider smoke harness for integration, not full-app startup in a unit test. Source dependencies/build tools must already be available.

For a documentation-only change, check links, examples, and diff scope instead of claiming a full runtime revalidation. Terminal acceptance still needs the [human matrix](terminal.md); migration and cutover need an explicit [resource/fallback review](trial.md).
