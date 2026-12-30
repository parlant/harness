# H v0.8.0 — release candidate

> **Historical candidate notes.** “Not published” below describes preparation.
> The [shared release ledger](../../../websites/shared/data/releases.yml) records
> publication on December 23, 2026. See the [historical handoff](README.md).

Base: v0.7.2. This candidate adds a shell-accessible HTTPS MCP API client. It is **not tagged, published, or available as a verified download**. Public website version and download links remain at their previously published values until release verification and approval.

- Run `hi-mcp` or `hi mcp` to inspect configured remote MCP servers, discover advertised tools, and call a tool with JSON arguments. The bundled CLI is available to an agent through H's existing `bash` tool, **not** through a new registered H model tool.
- Manage server URLs with `servers`, `inspect`, `add`, `modify`, and `remove`. An exact-folder `.hi/mcp-servers.json` overrides matching IDs in `$HOME/.config/hi/mcp-servers.json`; there is no ancestor search. Changes default to the folder, with `--scope global` for dotfiles. Configuration holds HTTPS URLs and optional credential environment-variable names, never tokens or executable commands.
- The bridge initializes MCP version 2025-03-26, sends the initialized notification, pages tool listings, checks response IDs and session headers, and bounds response sizes. HTTP requests have timeouts, disabled retries and redirects. A dispatched call may still have taken effect when the CLI reports a transport error.
- The first bridge supports **only JSON-returning HTTPS MCP endpoints**. It does not support SSE responses, OAuth, resources/prompts, session teardown, or local server launch. A CLI call remains an unsafe shell effect without native MCP approvals, session policy, or durability guarantees. Review checkout-provided endpoints and their credential names before contacting them; this CLI has no network sandbox or DNS/loopback allowlist.
- The native daemon-owned MCP integration described in `docs/architecture/mcp.md` is **a proposal**, not part of this candidate. See `docs/hi/mcp.md` for implemented setup and limitations.

The core, web, installer, bundled extension, and Rust client source versions are aligned to 0.8.0. Do not promote public sites or publish packages until the clean-candidate gates, signed native artifacts, both mirrors, and the macOS update path have passed. Follow `docs/releasing.md`; do not infer publication from this version bump.
