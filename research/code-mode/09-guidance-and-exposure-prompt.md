# Implementation prompt: Code Mode guidance and owner-selected exposure

**Status: proposed implementation task. No CLI flag, slash command, web selector,
or public agent field below is implemented by this document.** The existing
trusted startup option is documented in the [gap assessment](08-roam-gap-and-exposure.md).
Keep the default `on`; do not silently make existing sessions exclusive.

Copy the following task into an implementation session:

---

Implement better Code Mode model guidance and explicit owner-selectable `on` /
`only` exposure in H. Read `AGENTS.md`, `docs/architecture.md`,
`docs/architecture/code-mode.md`, and
`research/code-mode/08-roam-gap-and-exposure.md` first. Follow the required
Elixir/OTP/Rust/LiveView guidance; report if the Elixir skill is unavailable.
Inspect the working tree and preserve unrelated work. No paid calls, live-session
mutation, daemon restart, publication or push without separate approval.

## Goal and non-goals

H currently enables `code`/`discover` alongside ordinary tools. An inspected first
Code Mode session used only `bash`/`edit`. Pi terminal also defaults to mixed
exposure, but gives stronger batching/chaining guidance. Pi Roam additionally has
many useful script-only capabilities; that broader catalogue is a separate gap.

Deliver stronger guidance and a deliberate user choice, **not** forced global
Code Mode adoption. Keep the compatible `on` default and the ordinary `coding`/`pi`
profiles unchanged. Do not add MCP, a generic extension/app framework, model APIs,
new dependencies, inner-call persistence, JavaScript replay or rollback.

## 1. Strengthen model guidance

Update `H.CodeMode.Prompt` and the relevant tool/profile descriptions consistently.
Lead with a practical preference along these lines, adapting wording to the
actual offered capabilities:

> Prefer code to batch independent tool calls, chain calls whose arguments depend
> on earlier results, and filter or aggregate large outputs before returning them
> to the model, rather than making many separate tool calls. Use bounded
> concurrency, and use Promise.allSettled when useful to retain individual
> successes and failures. Await dependencies in order; do not parallelize
> conflicting writes. In on mode, a single simple action may use a directly
> offered tool. In only mode, use discover/code for adapted operations; direct
> controls and tools without complete adapters may remain available.

Include small executable examples using H's real `tools.fs.*`, `tools.exec.*`,
`tools.call`, `api({op: ...})` and `Result` contracts, not Pi's raw-value APIs.
Avoid growing the every-turn prompt with a full tutorial; use contracts/docs for
longer examples. Preserve:

- Current grants and discoverable IDs; discovery is not authorization.
- Rejected dispatch/validation versus resolved `is_error: true` tool outcomes;
  `Promise.allSettled` success alone does not mean the operation succeeded.
- `truncated`/`diagnostic` checks, formatted read text rather than raw file bytes,
  `value: null` for extension results, and strict-JSON returns (no `undefined`).
- Maximum 32 concurrent calls, 256 total and the shared 120-second deadline.
- Exact cwd/worktree writer-lease rules. Do not suggest evading leases or running
  conflicting writes in parallel.
- Direct subagent/signal controls for long zero-worker parked waits; live waits
  hold a runner slot. Ownership differs between wait/start/await.
- Partial effects remain; cancellation is not rollback; interrupted source is
  not automatically replayed. A missing runner is an error, not a silent fallback.
- Read-only compaction/inventory prompts do not offer execution.

Do not claim this wording guarantees model adoption or token/cost savings.

## 2. Persist an owner-selected exposure override

Add an optional `agent.code_mode_exposure` string enum `"on" | "only"`; absent or
`null` means use the daemon default. Accept it in session creation's `agent` and
existing conversation `configure` args. Use the existing owner-authenticated,
idempotent command and atomic agent-document path, not a new settings store.

Resolve one effective value for both `offered_specs` and prompt/context options:

1. Explicit conversation override.
2. Existing trusted daemon `code_mode_exposure` option.
3. Built-in `on`.

Use static validation/mapping, never atoms created from client input. Reject
unknown values consistently across HTTP, direct daemon calls and clients.
Validate/normalize trusted atom options at the boundary so string `"only"` cannot
produce an exclusive prompt but mixed tool exposure. Keep runtime module scope
host-owned: the new field changes presentation, never authority.

Document the scope as **current conversation/branch**, not an instance-wide
switch. Persist through restart/unload; inherit explicit settings through normal
fork-as-of-entry agent configuration. `null` removes the override. Expose the
effective mode and whether it comes from the conversation or daemon/default via
a sanitized daemon projection so clients do not independently guess precedence.
Do not persist derived mode or runtime catalogue bindings as a second source of
truth. Older documents without the field must still open unchanged.

Define the commit boundary: configure takes effect for subsequently prepared
model requests. Do not mutate an already dispatched request, cancel in-flight
calls, replay work or change `agent.tools` to switch exposure. A response to a
previous request may still contain a directly offered call; retain its normal
authorization/admission semantics rather than treating the mode change as grant
revocation. Existing explicit grant revocation must continue to work.

Apply exposure only to supported Code Mode profiles (currently `code_mode` and
`editor_code_mode`). Reject an explicit mode change for other profiles with a
clear message; do not silently switch an existing session's immutable harness.
With `only`, keep direct `subagent` and `wait_signal`, plus tools without complete
adapters; hide fully adapted tools only when both `code` and `discover` are
actually granted. Restricted/read-only agents must not gain either entry point
or any underlying grant. Explain when missing grants make the exposure setting
ineffective. Preserve current image/result limitations rather than claiming every
direct-tool behavior is available inside JS.

For new subagents, follow existing harness/agent inheritance conventions and
explicitly document/test mode propagation. Do not propagate the setting by
copying or expanding grants. Existing target sessions keep their own setting;
start/await/follow-up must not reconfigure them. No new per-call mode parameter is
needed for the live adapters in this slice.

## 3. Add deliberate user controls

The following are the intended new interfaces, not commands available today:

### Terminal CLI

```sh
hi --harness code_mode --code-mode on
hi --harness code_mode --code-mode only
hi --session <session-id> --code-mode only
```

Add a validated `--code-mode on|only` flag, using the normal create-agent payload
for new sessions and configure path for explicit existing-session attachment.
Omitting the flag must not overwrite an existing choice. Respect existing
create/resume/harness semantics; do not force a fresh session or relabel a resumed
Coding session. Report incompatible profiles clearly. Explicit startup flags
must be applied before any submitted prompt. Update `--help` and client tests.

### Shared terminal and web slash command

```text
/codemode          # show configured/effective mode and source; offer selection where supported
/codemode on       # ordinary tools plus Code Mode; prefer composition when useful
/codemode only     # adapted operations through Code Mode, with direct-control exceptions
/codemode default  # remove conversation override; use daemon default
```

Handle these locally as commands, never as model prompts. Provide completion,
help, validation and command receipts using existing client conventions. Changing
mode alone must not start generation or send a paid request. Show that changes
apply to subsequent requests, not an already running model turn.

### Web controls

- In new-session creation, show an exposure selector when a supported Code Mode
  harness is selected: **Default (effective mode)**, **On — direct tools + Code
  Mode**, **Only — adapted tools through Code Mode**.
- In an existing supported conversation's settings, show the same selector,
  configured/effective value and source. Explain next-request timing and direct
  subagent/signal/unadapted-tool exceptions in short help text.
- Route changes through the same configure command as `/codemode`, with existing
  conflict/error handling. Do not optimistically display a choice after a failed
  commit. Reconnect and another attached client must converge on daemon state.
- Unsupported profiles should explain that a new Code Mode session is required;
  do not expose a toggle that pretends to convert the current harness.

### API

Document session creation `agent: {"code_mode_exposure": "only"}` and the existing
configure envelope with `args: {"code_mode_exposure": "on" | "only" | null}`.
No new endpoint, runtime credential data, global settings service or environment
variable is needed. Clarify that daemon startup defaults are fallback preferences,
not maximum-permission policy.

## 4. Verification and delivery

Use fake providers, disposable workspaces/storage, and only required supervised
children. No production account/session stores in tests. Verify:

- Guidance and effective tool lists agree in `on` and `only`; the shipped default
  stays `on`. Restricted grants, missing entry points, non-adapted extension tools,
  direct controls, compaction and ordinary Coding behavior remain correct.
- A fake-provider request sees changed guidance/exposure on the next request;
  changing mode by itself dispatches no model call. Already-issued calls are not
  retroactively rejected merely because exposure changed.
- Invalid values, incompatible profiles, idempotent configure, conflict failure,
  absent/null legacy documents, fork inheritance and restart/unload behavior.
- CLI creation/attachment/omitted flag, both slash-command paths, web creation and
  existing-conversation selector, reconnect and two-client synchronization.
- New-child mode inheritance does not expand read-only grants or overwrite an
  existing child's setting. Discovery cannot authorize anything new.

Run targeted formatting, warnings-as-errors compilation and relevant tests for
core, web and terminal. Follow AGENTS.md's unique macOS build paths and required
usage-rule documentation validation when changing public modules/docs/specs.
Use the bundled/current runner only if a runtime test needs it; these controls do
not justify new native code. Fake-provider tests prove request shaping, not real
model preference; paid adoption benchmarks are separately approved work.

Update implemented docs (`docs/architecture/code-mode.md`, `docs/protocol.md`,
client usage/help and relevant usage rules) only once the interfaces exist. Mark
this prompt's status appropriately and keep the broader Roam catalogue/app gaps
open. Report changed files, actual tests run, exact commands/settings delivered,
compatibility caveats and any remaining work. Do not silently change `on` to
`only`, restart the user's daemon or publish the result.

---
