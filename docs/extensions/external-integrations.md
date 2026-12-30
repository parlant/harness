# External runtimes and live tool hosts

[Extensions index](../extensions.md) · [Harness profiles](harness.md) · [Client projections](clients.md)

H 0.11.0 has an optional live editor-host extension. Alternate agent backends remain a **proposal**. If code can run without a UI, use an installed [`H.Tool`](harness.md) or an operator-installed daemon-owned companion first. A live bridge is useful for data with an external lifetime, such as an editor's unsaved buffer; it is not a replacement session runtime.

## Alternate backends

**Proposed:** use H's UI with a different agent runtime. That runtime would own its history, task and restart guarantees; it would not gain H durability by returning similarly shaped JSON. Phoenix's existing InVM and HTTP backends both connect to H, not to an arbitrary agent engine.

Prefer a separate adapter executable on explicitly selected local HTTP/UDS over loading foreign code in either client or H. A minimum client contract would need workspace-qualified create/attach, a session view, idempotent commands, paged history and cursor/reconnect semantics. Select endpoint, credentials and saved session references by backend profile; never reuse H's bearer token or remembered IDs across backends. Do not execute a checkout adapter or one chosen by a server frame automatically. Require explicit compatibility and hide unsupported actions. A process-bound adapter that cannot survive detach must say so.

**Implementation gate:** test duplicate receipts, conflicts, cursor gaps, replay-to-snapshot, branch ownership, stale progress, detach, restart and offline behavior against H and a deterministic alternate-backend fixture before claiming compatibility. Do not extract an SDK before a second backend needs it.

## Implemented: live tool hosts (`extensions/editor_host`)

The [EditorHost package](../../extensions/editor_host/README.md) registers:

- `editor_coding`, Coding plus the read-only `editor_buffer_summary` tool;
- `editor_code_mode`, an opt-in [Code Mode](../architecture/code-mode.md) profile with the same editor capability;
- `Extensions.EditorHost.Broker`, a supervised runtime broker;
- the cached `editor_host` status projection.

The tool requires `path` and a nonempty `expected_revision`; optional `max_lines` is bounded. It is declared non-mutating and replay-safe. The broker rejects an explicitly different reply revision, but currently treats an omitted revision as the expected one. The host must actually honor that precondition: this is a contract with trusted code, not proof of a stable read or of an arbitrary editor implementation being side-effect-free.

### Pairing and dispatch

1. Trusted in-VM code calls `Extensions.EditorHost.issue_grant/2` for an existing, canonicalized **host-local CWD**. The returned short-lived grant is single-claim and scoped to that directory and the installed `editor_buffer_summary` capability. There is no core `/api/v1` pairing route or built-in client pairing UI. The broker keys hosts by CWD, not `{env_id, cwd}`; do not treat it as an environment-qualified remote-host authorization system.
2. A host claims the grant through the Elixir API or the optional loopback HTTP/Unix-socket broker endpoint. The broker verifies CWD and capability, monitors the host process/connection, and replaces any previous host generation for that directory. The grant's expiry bounds **claiming**, not the lifetime of an already connected host. Grant material is not the daemon owner token and must remain private.
3. Core validates the installed tool and arguments and commits ordinary tool intent. The proxy then asks the broker for one invocation, tied to the calling worker, current host generation and a deadline. The broker caps per-host concurrency. No eligible host produces `tool_unavailable`; host loss or timeout produces a normal tool error.
4. The broker accepts one bounded terminal reply, rejects a supplied revision mismatch, checks the invocation's host generation, sanitizes the summary, and ignores stale results. Invocation IDs are one-use runtime capabilities, not durable external deduplication IDs; protect them like the pairing grant. The current bridge does not implement general progress streaming or remote cancellation acknowledgements.

Pairings, grants, generations and invocations are in-memory state. A broker or VM restart loses them and requires pairing again. Caller loss, disconnect, supersession and timeout remove or settle broker work; fencing a reply does not prove that an external process stopped. A transcript viewer is not a tool host: attaching two clients does not create two dispatches. This package is not a general MCP gateway, arbitrary tool-registration API, or durable human-interaction mechanism.

### Verification and limits

[EditorHost tests](../../extensions/editor_host/test/editor_host_test.exs) cover settings, grants, workspace matching, duplicate claims, generation fencing, revision checks, oversized replies, timeout/disconnect behavior, optional HTTP/UDS endpoints, caller cleanup and two SSE viewers receiving one committed result from one host invocation. They do not establish a general mutating-host replay/cancellation contract or end-to-end editor interoperability. Before adding mutating hosts, specify and test cancellation, lease expiry, ambiguous effects and VM restart; never infer safe replay from silence or a reconnect.
