# H 0.11.0 — Live Code Mode and branch-aware workspaces

Published December 29, 2026: [GitLab](https://gitlab.com/parlant-co/harness/-/releases/v0.11.0),
[GitHub](https://github.com/parlant/harness/releases/tag/v0.11.0),
[hiness on Hex](https://hex.pm/packages/hiness/0.11.0) and
[HexDocs](https://hiness.hexdocs.pm/0.11.0/overview.html).
Both websites were deployed and verified December 30. See the
[publication summary](README.md) for the exact tag, evidence and CI publication exception.

## Live async Code Mode

Choose the opt-in **Code Mode** harness to run bounded JavaScript in a
source-built QuickJS/WASM interpreter hosted by Wasmtime. Await authorized tool
results, branch and loop over them, or combine independent calls with
`Promise.all`. Progressive discovery exposes authorized namespaces, search,
argument schemas and result contracts without running tools.

Native bundles build and ship `hi-code-mode`. Source/Hex users need the optional
runner and daemon-owned admission process; there is no Node or Elixir evaluation
fallback. Existing `coding`/`pi` sessions retain their harness and tools. The
optional editor-host extension adds an **Editor Code Mode** profile for its
installed adapters; discovery does not imply an editor is connected.

One invocation permits 32 outstanding callbacks and 256 calls total. Its native
deadline is 120 seconds, with a 121-second watchdog and a 125-second outer cleanup
budget. Live signal waits can run alongside other calls. Subagent adapters make
ownership explicit: `agents.wait` owns its submitted request, `agents.start`
hands admitted work off, and `agents.await` observes an exact existing request.
Direct tools remain available for longer parked waits that do not retain a runner.

This is **not a resumable interpreter or a durable inner workflow**. Interrupted
JavaScript is never automatically restarted. Signal consumption is committed
before delivery, but a crash can prevent JavaScript from observing it. Owned
unfinished child requests are cancelled, not resubmitted, during cleanup and
recovery. Previously completed effects are not rolled back; inspect external
state before explicitly retrying unsafe work.

Inner calls are checked against current grants, argument schemas, approvals and
workspace leases. Calls requiring approval return `approval_required` and must
use the direct tool's approval UI. Contended mutations return `workspace_busy`
instead of parking an inner waiter. Host tools retain delegated authority:
WASM does not confine host filesystem access, and a lease is coordination, not a
sandbox. See [Code Mode](../../architecture/code-mode.md) for the full contracts
and limits. No measured token savings, hard aggregate memory/billing cap or
sandbox certification is claimed.

## Branch-aware navigation and triage

- Persist branch names, archive state, read state and attention metadata.
- Select and triage branches in web and terminal clients, with consistent labels
  and independent branch attention. Inbox aggregates branch activity without
  changing work ownership or retry wake deadlines.
- Rename sessions inline and use shared session/branch action menus.
- Collapse subagent activity and consolidate parent waits.

## File review and browser continuity

- Keep file review navigation in reloadable, pinned URLs.
- Restore file-pane editor position and paged-file byte cursors.
- Return to the current page after owner re-authentication.
- Put session names first in informative browser titles.

## Provider and dependency maintenance

Transient managed Codex failures retain bounded diagnostics and use persisted
retry backoff. Retrying remains active work rather than an operator-attention
error.

Mint is updated to 1.12.2 to address CVE-2026-155482 (excessive processing of
unbounded content-length values). No new Hex dependency is added.

## Compatibility and upgrade precautions

The public command protocol remains version 1. The optional native Code Mode
bridge uses **protocol v2**, not the earlier plan protocol. Use the freshly built
runner bundled with this release: an earlier development v2 runner also differs
in root-failure cleanup semantics. Old prepare/execute/reduce plans and reducer
helpers are not the current API. No JavaScript continuation or per-call durable
result log is stored.

OTP-boundary hardening, MFA worker spawning, mailbox hygiene and module
decomposition change undocumented helper modules/signatures across core, web,
installer and extensions. Retest extensions that depend on those internals.
No persistence or transport dependency is added.

Back up the data directory and let active work finish before upgrading. Do not
downgrade a store while Code Mode invocations or child-cleanup obligations are
active. The three native target builds and published artifacts passed the checks
recorded in the [publication evidence](../../../websites/shared/docs/v0.11.0-promotion-preparation.md).
On macOS arm64, an isolated signed shell-installer upgrade from 0.10.0 preserved
exact display-only history, and the Sparkle enclosure verified against the
previous app's key. **Interactive Sparkle installation/relaunch and protected-folder
permission persistence were not exercised.** No active/ambiguous-effect upgrade,
all-supported-macOS coverage or downgrade guarantee is claimed.
