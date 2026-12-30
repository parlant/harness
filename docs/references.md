# Design references

Pinned source links are design inputs, not runtime dependencies or descriptions of implemented H features. They identify the reviewed revisions; they do not assert that upstream still recommends the same design or that external links were rechecked in this audit.

For implemented behavior, start with [H's architecture](architecture.md),
[the consolidated Code Mode guide](architecture/code-mode.md), and
[release records](announcements/README.md). The research comparisons below are
point-in-time analyses: a gap or proposal there is not a current feature-status
claim. Local transcripts preserve source context; proposals need their own
implementation and verification evidence.

## Pi Durable

- [Normative specification](https://github.com/earendil-works/pi/blob/71023aec1546d6d677a65669c5665c0927ce0dd0/packages/durable/docs/spec.md)
- [Group commit design (`e5c6182ba`)](https://github.com/earendil-works/pi/blob/e5c6182ba/packages/durable/docs/group-commit.md)
- [Suspendable work: signals, parked tools and gates](https://github.com/earendil-works/pi/blob/815541a146e7123bba4942a181eb09b61cb99455/packages/durable/docs/suspendable/book.md)
- [Recovery example](https://github.com/earendil-works/pi/blob/71023aec1546d6d677a65669c5665c0927ce0dd0/packages/durable/test/examples/13-recovery.ts)
- [First-person corpus and BEAM architectural comparison](../research/mario-zechner-pi-durable-sources-and-beam-comparison.md)

## Pi channel videos (local transcripts and H audit)

- [Comprehensive Pi family–H feature comparison and gap register](../research/pi-family-feature-gap-analysis-for-h.md)
- [Pi Roam visual UI/UX audit: screencast ground truth and H design briefs](../research/pi-roam-visual-ui-ux-audit-for-h.md)
- [Five-video architectural audit against H (`:harness`)](../research/pidotdev-monday-meditations-and-pi-roam-audit.md)
- [September 28: model behavior, diff UX, sandboxing and MCP](../research/2026-09-28-pi-monday-meditations-transcript.md)
- [October 5: why Pi Durable, not Temporal or Effect-TS](../research/2026-10-05-pi-monday-meditations-transcript.md)
- [October 12: self-modifying harnesses and plugin boundaries](../research/2026-10-12-pi-monday-meditations-transcript.md)
- [Meet Pi Roam: multiplayer Things, Code mode and access control](../research/2026-12-21-meet-pi-roam-transcript.md)
- [Pi Roam Plugin Walkthrough: widgets and Kanban orchestration](../research/2026-12-21-pi-roam-plugin-walkthrough-transcript.md)

## p2

- [README and explicit unsupported-prototype warning](https://github.com/earendil-works/pi/blob/90ed3e3b14b58c48193a467e4d5af035570ce56d/apps/p2/README.md)
- [Tree/branch design](https://github.com/earendil-works/pi/blob/90ed3e3b14b58c48193a467e4d5af035570ce56d/apps/p2/docs/tree.md)

## mini-swe-agent

- [Default agent](https://github.com/SWE-agent/mini-swe-agent/blob/04d809ceab9df28f9adaed044884180159172930/src/minisweagent/agents/default.py)
