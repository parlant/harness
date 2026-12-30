# hi: the terminal client for H

`hi` attaches to the same authenticated daemon as the Phoenix web client. It owns the editor and terminal display, not a second agent loop, local session log, or provider credentials. A running turn survives client detach. The installed client does not require Node; building the full daemon/web bundle from source does require web build tools.

**Implementation baseline:** published **0.11.0**, audited against source `4cebf8a`. This page separates shipped behavior from remaining pi-parity goals. The [implementation ledger](hi/build.md) links to source and tests; the [trial log](hi/trial.md) and [performance trace](hi/performance.md) retain historical measurements, not a fresh 0.11.0 acceptance run.

## Start here

- [Install, manage the daemon, and use the inbox](hi/management.md)
- [Configure status lines](hi/status.md) and [local themes and prompt templates](hi/management.md#local-themes-and-prompt-templates)
- [Import pi archives](hi/import.md) and [use the HTTPS MCP CLI](hi/mcp.md)
- [Terminal behavior and manual checks](hi/terminal.md)
- [Protocol v1](protocol.md), [provider setup](providers.md), and [extensions](extensions.md)

With a daemon already running, `hi` opens a new session in the current workspace; `hi -c` continues the latest eligible session, `hi -r` offers a workspace picker, and `hi -s ID --conversation CID` attaches explicitly in interactive mode. `hi inbox` browses across workspaces. `--tui-mode regular` uses terminal scrollback instead of the default fullscreen layout. `hi -p "prompt"` is headless; it requires a prompt argument, not piped stdin. A positional prompt opens the TUI on a TTY, or prints headlessly when piped or under `TERM=dumb`. Attach never silently starts a daemon.

## The durable differences are part of the interface

| Concern | H behavior |
|---|---|
| Detach vs interrupt | `/quit`, EOF, lost SSH, Ctrl-Z, and dismissing a picker do not abort work. Esc dismisses the focused interaction first; otherwise it interrupts the active conversation. `/abort [task_id] [reason]` can explicitly target one task; `/stop` stops work across the session. Other attached clients see the committed outcome. |
| Draft vs accepted input | Drafts, selection, tool expansion, and scroll position belong to this display. Enter submits `steer/start`; Alt-Enter submits `follow_up/start`. The daemon decides busy vs idle atomically. A receipt is not completion. `/dequeue` (Alt-Up) restores only input the daemon actually withdrew, not a local copy of the queue. |
| Branch vs filesystem undo | `/tree` browses the turn-step tree across branches; `/branches` lists conversations. `/branch` forks after an entry; `/fork` edits a user prompt at its visible predecessor using `fork_and_submit`. A root prompt offers a new session. Config is inherited as of the cut, not live work, inbox, or usage. No branch operation rewinds files. |
| Committed vs streaming view | A snapshot replaces entries and documents. A commit with matching `prev_seq` advances the committed view; session-wide sequence numbers need not be consecutive within a conversation. `base_seq`-matched ephemerals are overlays only. Reconnect uses the committed cursor; a gap needs a snapshot. The TUI never replays a model or tool call. |
| Shared vs local settings | Session/branch/model switches must not leak drafts or accept stale responses. Model, thinking, approval policy, and budget are shared daemon commands; appearance and keybindings are local. Show retrying, workspace waits, quarantine, and interrupted unsafe work distinctly. Retrying alone is active work, not an operator-attention error. |
| Execution and trust | The daemon owns environment binding, policy, provider credentials, context projection, and effect recovery. `/file` and `@` completion read the session environment; `/attach` reads a client-local file. H has persisted tool approval and signal/wait operations, but these are not a general plugin/workflow framework. The owner token is not a third-party package credential. |

Create retries use the same client-chosen `session_id` and verify the returned target; `request_id` alone does not make creation idempotent. An ambiguous submission can be retried only with its original envelope. `hi` retains that envelope in the current UI for `/retry`; it does not persist drafts or replay them on startup. User-shell ambiguity is different: check the transcript before acting again; there is no blind shell retry. See [protocol v1](protocol.md).

## Parity ledger at 0.11.0

The product test remains “can I use this in place of pi for my coding sessions?”, not “can it display a chat?”. Implemented features are not proof of a completed real-terminal working-week trial.

| Workflow | Implemented | Remaining boundary |
|---|---|---|
| Launch, resume, named sessions | Workspace selection, shared `/name`, inbox with branch/session triage, archive/unarchive, `/cwd` fork into an existing directory, explicit daemon/service management | No Windows port or auto-start on attach; archiving is not deletion. |
| Editor | Grapheme editing, multiline input, undo/redo, kill/yank, searchable in-memory history, paste markers, external editor, configurable application actions and `/hotkeys` | No persisted cross-launch prompt history or general editor-keymap parity. Real IME preedit and terminal-specific modifier behavior require human checks. |
| Completion and attachments | Slash/Tab completion, session path completion, `@prefix` at the start of a draft + Tab and `/file` for workspace content, `/attach` for client-local content, bounded image attachments | No automatic pi `/skill:name` discovery or clipboard-image-paste parity. Attachment JSON must fit the daemon's 4 MB request cap after encoding. |
| Transcript presentation | Styled Markdown/diffs, thinking and tool cards, partial vs final output, expansion, local status templates, reported usage and catalog context meter | Not pi's full renderer. Unknown/unreported cost is not evidence of a free request; the context meter is not a next-request estimate. |
| Layout and navigation | Fullscreen and regular modes, keyboard scrolling, fullscreen wheel, loaded-message search, OSC 52 copy, themes, regular-mode Kitty/iTerm2 image output | No fullscreen in-app mouse drag selection or inline images; regular-mode images depend on protocol/type support. Search is scoped to the loaded view. |
| Queues and control | Durable steering/follow-up, conditional withdrawal, conversation/task abort, session stop, tool approvals, run budgets, workspace-wait actions | Approval of `bash` is not per-command/MCP authorization inside that shell. Unsafe interrupted effects are not automatically replayed. |
| History and long sessions | Turn-step tree, branch metadata, predecessor edit, manual `/compact`, daemon automatic compaction/continuation | No pi `/clone` command. Compaction changes provider context, not raw history; continuation/retry policy depends on the provider. |
| Models and credentials | `/model`, `/thinking`, `--model`, `--thinking`, daemon-owned Codex login/logout/account selection and masked API-key entry | No `/scoped-models` cycle list or pi-specific router commands. The thinking picker offers a fixed list; provider capabilities still matter. |
| Tools and user shell | Coding profile: read/write/edit/bash, history search, wait signals, depth-limited subagents. `!`/`!!` use daemon-owned shell intent and workspace leases. `/harness` creates a session with a registered profile; `code_mode` is opt-in | `!!` output stays out of model context. Code Mode needs its runner for execution; bundled releases include it, core-only embedding need not. See [Code Mode](architecture/code-mode.md). |
| Export, migration, automation | Explicit local HTML/H JSONL export, `hi import --harness pi` read-only archives, archive-to-native continuation, HTTP/SSE API, headless print | H export is not a pi round-trip format; import does not replay tools, copy credentials, or restore opaque extension state. No hosted `/share` or pi RPC compatibility. |
| Customization and integrations | Data-only themes, keymaps, prompt templates; trusted daemon extensions; opt-in extension status; `hi mcp`/`hi-mcp` HTTPS JSON bridge | No TS/binary pi extension ABI, npm install on attach, general executable client config, or native MCP host. Port required workflows explicitly. |

## Reference pin

The historical comparison uses `~/Projects/JavaScript/pi` at [d15b2cf43](https://github.com/Overbryd/pi/tree/d15b2cf43367f757832e8257ee5ebac76fce5d69) (coding-agent/tui 1.3.0 plus a local-fork fix). This is a comparison pin, not a runtime dependency or a claim about today's pi. Recheck these sources when moving it:

- [Interactive dispatch](https://github.com/Overbryd/pi/blob/d15b2cf43367f757832e8257ee5ebac76fce5d69/packages/coding-agent/src/modes/interactive/interactive-mode.ts) and the [usage guide](https://github.com/Overbryd/pi/blob/d15b2cf43367f757832e8257ee5ebac76fce5d69/packages/coding-agent/docs/usage.md).
- [Keybindings](https://github.com/Overbryd/pi/blob/d15b2cf43367f757832e8257ee5ebac76fce5d69/packages/coding-agent/docs/keybindings.md) and [slash commands](https://github.com/Overbryd/pi/blob/d15b2cf43367f757832e8257ee5ebac76fce5d69/packages/coding-agent/docs/slash-commands.md). Compare named actions, not terminal bytes as an API.
- [pi-tui source](https://github.com/Overbryd/pi/tree/d15b2cf43367f757832e8257ee5ebac76fce5d69/packages/tui/src) and [tests](https://github.com/Overbryd/pi/tree/d15b2cf43367f757832e8257ee5ebac76fce5d69/packages/tui/test), especially editor history, CJK overlays, wheel scrolling, shrink, and large transcripts.

The local reference checkout was not needed or modified for the 0.11.0 documentation audit; historical comparison observations are retained in the [trial](hi/trial.md) and [terminal](hi/terminal.md) pages.

## Terminal implementation and design constraints

The renderer/editor choice is implemented: the client uses **Ratatui 0.30.2, Crossterm 0.29**, and its own `Editor` with `unicode-segmentation` and `unicode-width` ([manifest](../clients/tui/Cargo.toml)). It does not embed rustyline, reedline, or tui-textarea. Unix sockets make macOS/Linux the supported client platforms; cross-platform terminal crates alone do not make a Windows port.

The internal library separates [transport](../clients/tui/src/client.rs), [wire types](../clients/tui/src/protocol.rs), [transcript reduction](../clients/tui/src/transcript.rs), and [sanitization](../clients/tui/src/render.rs) from the [interactive loop](../clients/tui/src/hi/app.rs). Effects run outside display updates; subscriptions reconnect with bounded queues. [Screen guards](../clients/tui/src/hi/screen.rs) own terminal-mode cleanup. There is no separate published Rust SDK or general retained-widget framework.

Keep these constraints when extending it:

1. Fence asynchronous results by target and generation; completion also depends on the edit revision. Workers must not write terminal output or mutate UI state directly.
2. Bound queues and page history. Coalesce draws, not arbitrary text deltas. Entry counts are not byte limits; retain the [performance caveats](hi/performance.md).
3. Keep UTF-8 byte offsets, grapheme boundaries, and terminal columns distinct. Paste is text, not key dispatch. External editing must restore the TTY and never interpolate draft text into a shell command.
4. Dismiss overlays before interrupting work. Provide discoverable alternatives when legacy terminals cannot distinguish key chords. Only renderer-generated control sequences may reach the terminal; clipboard copy requires an explicit gesture.
5. Keep presentation resources local and policy in the daemon. [Executable local configuration](hi/dynamic-config.md) remains a proposal, not a shipped hook.

Rust helps express state and cleanup ownership; it does not prove correctness, bounded memory, or external-effect safety. `Drop` cannot repair SIGKILL or ambiguous network writes. Keep recovery tests, terminal checks, and measured latency rather than a “failsafe language” claim.
