# Documentation

These repository guides describe H's implementation and development contracts.
For installation and the user manual, start at [hiness.dev](https://hiness.dev)
or the [project README](../README.md). The [HexDocs overview](hexdocs.md) covers
embedding the `:harness` application.

## Architecture and current scope

- [Architecture](architecture.md): ownership, single-writer commits, recovery,
  accounts, workspaces and client boundaries.
- [Status and roadmap](roadmap.md): implemented capabilities, remaining work and
  intentional non-goals. Proposals are not release commitments.
- [Code Mode](architecture/code-mode.md): the canonical live JavaScript bridge
  contract, discovery, authority, limits, signal waits and child cancellation.
- [Subagents](architecture/subagents.md): child lineage, direct delegation,
  parked waits and settlement.
- [macOS permissions](architecture/macos-permissions.md): helper ownership,
  filesystem behavior and the limits of automated permission verification.
- [Architecture atlas](architecture/map.html): an offline visual tour, secondary
  to the written contracts and source.
- [MCP proposal](architecture/mcp.md): **not implemented daemon integration**;
  distinguish it from the existing [CLI client](hi/mcp.md).

## Operating and integrating H

- [Protocol](protocol.md): owner-authenticated JSON/SSE commands and streams.
- [Providers and model configuration](providers.md).
- [Daemon management](hi/management.md), [terminal behavior](hi/terminal.md),
  [dynamic configuration](hi/dynamic-config.md), and [Pi archive import](hi/import.md).
- [Terminal implementation](hi/build.md) and [status renderer](hi/status.md).
- [Extensions](extensions.md): supported startup contracts and focused guides
  for [harnesses](extensions/harness.md), [providers](extensions/providers.md),
  [execution environments](extensions/execution-env.md),
  [daemon services](extensions/daemon.md), [clients](extensions/clients.md),
  [external integrations](extensions/external-integrations.md), and
  [examples](extensions/examples/README.md).

## Development, evidence and history

- [Release procedure](releasing.md) and [release records](announcements/README.md).
  Release preparation notes describe their named revision and date, not the
  current publication state.
- [Dependency audit](dependency-audit.md): dependency ownership and review scope,
  not a permanent security clearance.
- [Design references](references.md) and [terminal design rationale](hi.md).
  Reference repositories inform design; they are not runtime dependencies.
- [Terminal trial](hi/trial.md): manual usability checks.
- [Terminal streaming measurements](hi/performance.md) and
  [session residency measurements](hi/session-performance.md), with raw
  [idle-unload fixtures](hi/benchmarks/idle-unload/). Measurements are scoped to
  their recorded workload and revision, not current performance guarantees.

When updating documentation, verify claims against source and the relevant tests.
Keep current contracts separate from proposals and historical evidence. Link to
the canonical guide instead of copying an architecture into a second plan, and
never infer durability, exactly-once effects or confinement from supervision,
release signing, a timeout, or a workspace lease.
