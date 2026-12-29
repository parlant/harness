# H 0.11.0

- **Code Mode:** opt into bounded JavaScript/WASM plans with tool discovery,
  sequential execution through H's approvals and leases, and result reduction.
- Inspect operation-level evidence in the web UI; terminal clients recognize
  nested tool results too. Existing coding sessions remain unchanged.
- Name and triage branches across web and terminal clients, and rename sessions
  inline using the shared action menus.
- Keep file-review URLs, editor positions and large-file cursors across navigation.
- Return to the same page after re-authentication and see session-first browser titles.
- Harden task recovery and cancellation, including unsafe-effect non-replay.

Code Mode uses explicit plans, not durable JavaScript continuations. Host tools
retain their delegated authority. Back up your data directory before upgrading;
do not downgrade while Code Mode plans are active.
