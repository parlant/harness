---
layout: doc
title: 'Sessions and workspaces'
description: 'Branch a conversation, switch between paths, move work to another directory, and manage workspace writer leases.'
lang: en
permalink: /docs/sessions/
---
Each H session binds to a workspace (an execution environment and starting directory) and holds a tree of conversations. Multiple clients can browse earlier turns or switch branches while the daemon runs active tasks.

* Contents
{:toc}

## Try an alternative without losing the original

In `hi`, run `/branch` and pick the entry **after which** you want history to diverge. For example, branch after a code review so you can ask for a minimal patch on one branch and a deeper refactor on the other. The new branch inherits the visible conversation prefix and agent settings from that entry, and starts with a clean task queue. Run `/tree` at any time to switch between branches. To edit and resubmit an earlier user prompt from its **predecessor** entry, run `/fork` instead (editing the first prompt in a session offers to create a new session).

Conversation branches live in the H session store while both branches continue to work against the same directory on disk. When you want a branch or subagent to edit an isolated copy of the files, create a separate Git worktree first. To explore a conversation fork in your browser, open the [illustrated terminal demo](/demo/hi/).

## Move a conversation to another directory

Run `/cwd` in `hi` to check the session's bound workspace path. If a checkout has moved or you want to continue the conversation in a new worktree, create the target directory on disk and run:

```text
/cwd /absolute/path/to/project
```

`/cwd <path>` forks the current visible conversation history into a **new session** bound to `/absolute/path/to/project`, leaving the original session and directory untouched.

## Keep the inbox useful

Run `hi inbox` or open the web inbox to see workspace summaries without waking dormant sessions.

Each branch has its own title, archive flag, status, and read flag in the catalog. A session can need attention for one branch while another runs or retries. `retrying` means active provider backoff with a scheduled next attempt; inspect `error` for a stopped run and `sleeping` for parked work. Marking a branch read clears its attention flag while preserving its failure reason and history.

Open a branch row in web **Inbox** to go directly there. Use its pencil control to name it and **Branch actions** to choose **Done**, **Attention**, **Archive**, or **Unarchive**. Session-level **Done** clears all branch attention flags. **Next** prefers an actionable error branch. Counts remain per session.

In `hi inbox`, press `Tab` to jump between attention sessions, `Space` to toggle whole-session attention, and `a` to switch between **Inbox** and **All**. Press `b` to cycle the selected session's branches, then `Enter` to open that branch. Use uppercase `N` to name it, `R` to mark it read, `M` to toggle attention, or `Z` to archive or restore it.

Opening a session without an explicit branch resumes the unarchived branch with the newest committed entry or fork, falling back to the newest branch when all are archived. Client visits do not change this choice or retarget an already-open branch. Archiving a branch removes it from default resume selection while preserving its history, archived-branch navigation in `hiweb`, and explicit links. Stop its active work before archiving; a new run on it restores it.

Inside a session, run `/abort` to stop the active generation on the current branch, or `/stop` to stop work across **all** branches in the session. Run `/archive` to unload an idle session from the active inbox while keeping its history in **All** (`/archive force` stops active work first). You can resume any native archived session by sending a new prompt, whereas [imported pi archives](/docs/guides/import/) remain read-only for reference.

## Manage context and compaction

Automatic compaction estimates request size across text, images, and tool arguments and requires a useful cut before summarizing older turns. When an oversized request cannot be compacted usefully, H stops with guidance before dispatching to the provider so you can trim context or start a fresh branch instead of looping. Run `/compact` to trigger manual compaction cleanly at a turn boundary.

## Manage workspace writer leases

Mutating coding tools (`write`, `edit`, and `bash`) acquire a workspace writer lease for their target directory while read-only tools proceed concurrently. When another session holds the lease for your directory, H queues your mutating tool call and shows the active holder. Run `/workspace` to inspect the lease and choose how to proceed:

- Dismiss the dialog to leave your turn queued until the current holder finishes.
- Choose **Cancel wait** to abort your waiting turn while letting the current holder continue.
- Choose **Stop holder and acquire** to request cancellation of the holding turn and take the lease once it exits.

When two sessions need to edit files in parallel, give each session its own [Git worktree](/docs/guides/subagents/#run-parallel-edits-in-separate-worktrees).

[Session, branch triage, and workspace protocol specification](https://github.com/parlant/harness/blob/main/docs/protocol.md)
