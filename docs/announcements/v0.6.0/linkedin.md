---
kind: social-draft
channel: linkedin
release: 0.6.0
review_status: awaiting-human-review
publication_requires: verified-release-and-live-article
derived_from: docs/announcements/v0.6.0/article-package.md
---

# LinkedIn draft

> **Historical social draft.** Preserved from the 0.6.0 preparation, not approved
> publication copy or evidence of a live post. See [package status](README.md).

A coding-agent run often starts in a terminal, then becomes easier to follow or review in a browser. In H, closing the terminal does not end the run because neither client owns the session. The local daemon does.

For H 0.6.0, I wrote up the design trade-off behind that workflow: continuity comes less from keeping every process alive than from giving durable work, navigation, and views separate lifetimes.

- Session transitions and transient provider retries persist their intent and deadline before a timer arms. Interrupted unsafe tools (`write`, `edit`, `bash`) stay interrupted instead of replaying automatically after a restart.
- The stock model catalog stays separate from configured accounts and vaults. OpenRouter Auto can keep validated reasoning details across tool turns and record provider-reported model and charge fields without conflating them with independent verification.
- The Workspace picker streams local folders in bounded batches via Scandir so known folders can appear before sibling probes finish, while keeping filtering and deadlines in Elixir. Disconnecting a browser stops demand, not an already-blocked OS syscall, so worker admission stays bounded.
- Optional web extensions (`turn_metrics` and local `analytics`) load into explicit startup slots as rebuildable projections rather than core session state.

After H 0.6.0 and the final article ("A coding-agent session should outlive its window") are live, replace this line with the verified article URL and 0.6.0 release link.

#Elixir #Erlang #Rust #OpenSource

## Publication checks

- [ ] Replace the final placeholder sentence with the verified live article URL and GitLab/GitHub 0.6.0 release link.
- [ ] Confirm the article's social preview and every link while logged out.
- [ ] Confirm the published article and release notes still match every claim at the final tag SHA.
- [ ] Obtain separate human approval for this exact rendered post.
