# H 0.11.0 — Code Mode and branch-aware workspaces

Release candidate; not published. Public downloads remain on 0.10.0.

## Code Mode

Choose the opt-in **Code Mode** harness to discover authorized tools, prepare
bounded JavaScript plans in QuickJS/WASM, and reduce committed tool results.
Plans run sequentially through H's approvals, workspace leases, cancellation and
recovery. The provider receives one outer result; the web inspector shows each
operation and its evidence. Terminal rendering and exports recognize inner results.

The native bundle now source-builds and ships `hi-code-mode` with Wasmtime. There
is no Node or Elixir evaluation fallback. Source/Hex users need the optional runner
and its admission process. Existing `coding`/`pi` sessions keep their tools.

This is explicit prepare → execute → reduce, not durable JavaScript `await`.
Plans are limited to 64 operations. Per-file audit children are sequential and
read-only, with narrowed grants and conservative cost reservations. Interrupted
unsafe effects are not replayed. Host reads retain delegated host authority;
WASM does not make those reads filesystem-confined. See the Code Mode architecture
document for limits and remaining platform/security review gates.

## Branch-aware navigation and triage

- Persist branch names, archive state, read state and attention metadata.
- Select and triage branches in web and terminal clients, with consistent labels
  and current detail projections.
- Rename sessions inline and use shared session/branch action menus.
- Collapse subagent activity and consolidate parent waits.

## File review and browser continuity

- Keep file review navigation in reloadable, pinned URLs.
- Restore file-pane editor position and paged-file byte cursors.
- Return to the current page after owner re-authentication.
- Put session names first in informative browser titles.

## Dependency maintenance

Mint is updated to 1.12.2 to address CVE-2026-155482 (excessive processing of
unbounded content-length values). No new Hex dependency is added.

## Internal changes and compatibility

The release includes OTP-boundary hardening, MFA worker spawning, mailbox hygiene,
and module decomposition across core, web, installer and extensions. Internal
helper modules/signatures changed; extensions depending on undocumented internals
must be retested. The public command protocol remains version 1. No persistence
or transport dependency is added. Code Mode adds internal task checkpoints and
`code_result` evidence entries; old clients may not present this evidence fully.
Do not downgrade with active Code Mode plans. Back up the data directory before
upgrading, and test the previous signed app's upgrade path before publication.

The release candidate is not a sandbox certification, exactly-once effect system,
hard aggregate billing cap or guarantee of audit completeness.
