# H 0.11.0

- **Live Code Mode:** opt into JavaScript/WASM tool calls that can await results,
  branch, loop and run independent calls concurrently. Discover authorized tool
  contracts progressively. Existing coding sessions retain their harness.
- Coordinate bounded live signal waits and subagents with explicit owned-wait,
  background-start and exact-request observation semantics.
- Name and triage branches across web and terminal clients, with independent
  branch attention in Inbox. Rename sessions inline using shared action menus.
- Keep file-review URLs, editor positions and large-file cursors across navigation.
- Return to the same page after re-authentication and see session-first browser titles.
- Improve cancellation/recovery fencing and transient managed Codex retry backoff.

Code Mode is not a resumable script or a sandbox for delegated host tools.
Interrupted JavaScript is never automatically restarted, completed effects are
not rolled back, and approval-required calls use the direct tool's approval UI.
Back up your data directory and finish active work before upgrading; do not
downgrade with active Code Mode invocations or pending child cleanup.
