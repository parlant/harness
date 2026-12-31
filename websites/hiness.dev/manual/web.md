---
layout: doc
title: 'Web client'
description: 'Triage workspaces in the Phoenix inbox, stream live turns, review diffs, and attach files in the browser.'
lang: en
permalink: /docs/web/
---
The `hiweb` Phoenix workbench connects to H in-VM (`HWeb.Backend.InVM` in the native bundle) or out-of-VM (`H_WEB_BACKEND=http` via `HWeb.Backend.HTTP` over `api.sock` or loopback HTTP) and shares the session store with `hi`. Open any session in your browser to follow live replies, approve or deny parked tools, configure run budgets, inspect diffs, or attach files without exporting or migrating your chat.

* Contents
{:toc}

## From inbox to conversation

To preview the interface before installing H, open the [illustrated browser walkthrough](/demo/hiweb/). With `H.app`, choose **Open H Web UI** to open the browser and sign in through a short-lived, single-use link. If the link expires, choose the menu action again. For a standalone daemon or manual fallback, open `http://127.0.0.1:4200/inbox` and enter the owner token from `<data_dir>/auth.token`; keep the token and sign-in link private.

- Open **Workspaces**, browse to a project directory, and choose **New session** to start a session there. For an empty new session, you can also switch the harness directly from the composer or **Agent settings** before sending the first message without losing your draft.
- Open **Inbox** and filter by working directory, exact tag, or search text to return to an active session. `hiweb` keeps your active filters in the URL as you move between the inbox and a session.
- Toggle **Subsessions** to expand delegated subagent runs beneath their parent session. Subagent cards show each child's model and thinking level.

## Triage individual branches

**Inbox** lists unarchived sessions; **Archived** lists archived sessions. Idle unloading leaves a session in Inbox. **Attention** includes sessions with an unread branch even while another branch runs or retries, and counts sessions once.

Multi-branch sessions show each branch beneath the session, including the original. Open a branch row directly, use the pencil to name it, or open **Branch actions** to mark it **Done**, mark it for **Attention**, archive it, or restore it. Stop active work on a branch before archiving it. Session-level **Done** clears all its branch flags; **Next** prefers an actionable error branch. Retry backoff alone requires no operator action.

Opening the session row resumes its unarchived branch with the newest committed entry or fork. Explicit branch links, archived branch navigation, and already-open views keep their selected branch. Read [sessions and workspaces](/docs/sessions/#keep-the-inbox-useful) for the shared triage rules.

## Choose Code Mode for a new session

Select **Code Mode** in the **New session** harness picker, or switch to it in the composer or **Agent settings** before sending the first message. Existing sessions retain their harness once work starts. `discover` describes authorized tools without WASM; `code` can await host results and use them in later calls. [Explore Code Mode](/features/code-mode/), [set up Code Mode](/docs/setup/#try-code-mode), and [review authority and interruption limits](/docs/security/#run-code-mode-with-delegated-tool-authority) before starting work.

## Follow a live turn and inspect usage

The session view pins the composer at the bottom while assistant replies and tool calls stream in above it. Unsent composer drafts are stored per session and branch in your browser so they survive reloads and daemon restarts until submitted or cleared. Scroll up or click **Load earlier** to read older turns at your own pace, then click **Latest** to jump back to the live stream. Consecutive tool and system entries collapse into compact activity groups that you can expand on demand. Pane widths, selected files, and your active conversation branch stay local to your browser tab, so another client attached to the same session keeps its own reading position.

Open **Session details** to inspect conversation-cumulative token counts, model-priced cost estimates, provider-reported USD costs, cache usage, and any turns with missing usage coverage. These figures track the conversation cumulatively and differ from a current-run invoice or a hard spending cap.

## Send a screenshot or text attachment

Choose **Attach files** in the composer or drop files onto it. Select PNG, JPEG, or WebP images up to 2 MiB each, or UTF-8 text files up to 64 KiB each. Check the preview for sensitive data, add your prompt in the composer, or click **Remove** to clear the selection. Make sure your selected model supports image inputs when attaching screenshots. Clicking **Send** commits the attachment and prompt to the conversation transcript and starts the turn.

## Review files and pin comments to diffs

Choose **Review files** from a workspace menu or the conversation's **Session actions** to open the file browser and diff viewer. Inspect the current working tree or select a local Git commit to pin a comment to an exact file path, revision, and line range. The review URL retains the resolved commit selection across reloads. Follow [review a change in the browser](/docs/guides/file-review/) to comment on a deleted line, edit a working-tree file with a revision check, or save a review note before starting a model turn. For contributor details on the Phoenix app, read the [web client README](https://github.com/parlant/harness/blob/main/clients/web/README.md).

To build an external client process against the HTTP and SSE API, follow [build a client](/docs/guides/build-a-client/).
