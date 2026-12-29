# Code Mode implementation work log

Status: implementation in progress on `feature/code-mode`, isolated from the active checkout. This document will be updated to distinguish tested behavior from remaining work.

## Refined first implementation contract

- Opt-in `code_mode` harness; the existing `coding` harness remains compatible.
- Portable `code` and `discover` tools. No new provider transport or persistence dependency.
- Optional external `hi-code-mode` runner: trusted QuickJS guest inside Wasmtime; no native JavaScript/Node fallback. Runtime dependency is confined to the optional runner, not Hex/core storage.
- **Prepare → execute → reduce**, not transparent durable JavaScript. Source receives explicit input, builds a bounded immutable operation plan using `h.call`/`h.plan`, and exits before effects start. H validates and commits the plan, executes its operations sequentially through normal tool admission, and optionally runs a pure reducer over committed results.
- Plans have at most 64 operations. Mutations use existing approvals, leases and unsafe interruption policy; signals and subagent waits park without evaluator workers. No parent workspace lease. Arbitrary snippets/reducers interrupted during execution are not restarted automatically.
- Existing tool selection is the authority ceiling. The Code Mode profile hides history's direct descriptor in its provider projection, not in durable registry/authorization. Explicit read-only children retain existing restricted tools; Code Mode cannot widen them.
- Host read capabilities have the existing delegated host-user authority. They are **not filesystem-confined**. No stronger snapshot or secret-isolation claim is made. Pure guest execution has no ambient filesystem/network/BEAM access.
- Per-file map/reduce is initially a bounded explicit plan of one `agents.wait` submission per input item and a pure report reducer. Sequential execution is deliberate; no unbounded fan-out, automatic worktree repair or semantic audit-quality guarantee.
- Inner effects have separate trace records, not forged provider tool calls. The outer provider sees one result. Owner clients retain inspectable execution evidence and graph/group metadata.

## Delivery sequence

1. Catalogue, schemas, allowlists, plan validation and tests (confined worktree).
2. Real bounded WASM runner and adversarial tests (confined worktree).
3. Coordinator plan lifecycle, nested effect admission/settlement, recovery/abort/approval/wait integration.
4. Opt-in harness and discovery, runtime owner, tests with fakes and actual runner.
5. Execution views and documentation, complete relevant regression suite, review/reconcile.

## Validation rules

Fake providers, disposable stores and controlled effects only. Dedicated `MIX_BUILD_PATH` under `/private/tmp`; no shared app startup or account access. No copied upstream executable code is run outside the isolated runtime build/test workflow. Final durability claims require file-storage, VM-restart and ambiguous-effect tests.

The referenced Elixir skill was not found in the installed skill locations inspected (`~/.agents/skills`, `~/.claude/skills`, `~/.config`, local repository). The checked-in Elixir/OTP rules and relevant Elixir/OTP/Rust style guides were read and apply throughout.
