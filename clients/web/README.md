# Working on the web UI

## Attach to a running H.app (recommended)

Leave H.app running. From `clients/web`, start a **separate web-only development
process** against its existing connection directory:

```sh
mix hiweb.dev --attach --data-dir ~/.local/share/h --port 4001
```

Open <http://127.0.0.1:4001/inbox> and sign in with that daemon's owner token.
Use the actual H.app data directory if you configured a different one; omitting
`--data-dir` uses `H_DATA_DIR`, then `~/.local/share/h`. The task requires
`MIX_ENV=dev`, checks the existing `auth.token` and `api.sock`, and fails if it
cannot authenticate to the daemon. It never starts a daemon, acquires its store
lock, or repairs/creates a data directory. An ambient `H_DAEMON_URL` cannot
redirect this command to another daemon.

The task loads runtime configuration **without starting applications**, disables
embedded-daemon startup, then starts the HTTP-backed web client. Ctrl-C stops
only this development process; H.app, its bundled UI, and running work remain
independent. Changes made through this UI act on **real sessions** in the attached
daemon, not a sandbox. Engine edits in the checkout do not update that daemon;
restart the dev process for config/dependency changes, and use the normal release
workflow for engine updates.

Development uses a separate encrypted session cookie from the bundled UI (ports
do not isolate cookies), with a new signing secret per attached server start.
You may need to sign in again after restarting it. The daemon's browser token is
held inside that web session, not forwarded as a separate browser cookie.
Multiple development servers on the same host still need separate browser
profiles to avoid colliding with each other.

### Configured extensions

The attach task automatically loads enabled, **trusted prebuilt packages** from
`<data-dir>/extensions.json`, using the same validation and settings as daemon
startup. It registers their pages, navigation, sidebar components, and static
assets in the development UI. Missing configuration means the stock UI;
disabled packages are skipped. Invalid/incompatible packages stop startup with
a bypass hint:

```sh
mix hiweb.dev --attach --no-extensions
```

`H_NO_EXTENSIONS=1` also disables loading (`--extensions` explicitly overrides
it). Loading runs each trusted package's declarative `configure/2` callback,
but **never starts its children, observers, account policies, or a second daemon**.
Extension callbacks must obey the existing no-effects startup contract.

Turn Metrics uses the current transcript directly. Analytics uses its read-only
local scan fallback against the selected data directory, without a second index
worker (its index status can show offline). Other pages that require in-VM
daemon workers need an HTTP-capable or read-only fallback to work in attach mode.

This loads the configured artifacts, not every extension checkout. Build/install
packages using their own instructions, then restart `mix hiweb.dev` after
changing extension code, settings, or enabled packages. There is no automatic
package compilation or BEAM hot-reloading, and H.app's loaded packages are not
changed by restarting the dev UI.

### Test from an iPhone on a trusted private network

Bind explicitly to the Mac's private IP address, for example:

```sh
mix hiweb.dev --attach --data-dir ~/.local/share/h --port 4001 --bind 192.168.1.25
```

Open `http://192.168.1.25:4001/inbox` on the phone. Use your actual IP. Only that
advertised host/port and socket origin are accepted; wildcard binds are rejected.
Authentication remains required, but **development debug and reload facilities
are exposed on that address** and HTTP is unencrypted: login tokens and session
cookies can be intercepted and reused by someone on the network. Use only a trusted private
network, never a public proxy or port-forward. This does not change H.app's
listener configuration.

### One-command build and reload loop

`mix hiweb.dev` (also available as `mix hweb.dev`) builds all assets before
starting the server and owns the asset watchers for its lifetime. No second
terminal or manual CSS rebuild is needed:

- Tailwind watches CSS source and utility classes in web Elixir/HEEx templates.
- esbuild watches bundled Monaco sources; application JS under `priv/static`
  is served directly and triggers browser reloads when edited.
- Phoenix recompiles web Elixir/HEEx and reloads changed static assets, including
  images, fonts, and CSS. CSS normally swaps without a full refresh.
- Stopping the development server stops its asset watchers too.

Node.js and installed asset dependencies are required. If dependencies are
missing, the task points to the setup command. From `clients/web`, run once
(and after package-lock changes):

```sh
mix assets.setup
```

This runs `npm ci` in the assets directory using the committed lockfile; it needs
Node.js/npm and may access the package registry. It does not start Phoenix or a
daemon. `mix hiweb.dev` itself does not install dependencies or access the package
registry automatically.

Restart for config, dependencies, supervision, Mix-task, or build-script changes.
This reload loop covers the web client, not the running H.app engine or separate
extension projects. Unsent attachments may be lost on a full page refresh.
No new H.app build is needed.

## Independent embedded development server

From `clients/web`, run `mix deps.get && mix phx.server` in **dev**. Sign in at
<http://127.0.0.1:4000> with the owner token for your `H_DATA_DIR`. Upgrading
from the non-reloading endpoint requires **one server restart**; finish or stop
active runs first. Use the same `H_DATA_DIR` to keep the existing sessions.
Don't start a second daemon against that store. For an independent preview,
use a fresh `H_DATA_DIR`, a different `PORT`, and a separate browser profile
(loopback cookies are not scoped by port).

Phoenix watches this client's `lib/` and `priv/static/`. CSS swaps in place;
JS, HEEx and web Elixir changes refresh the page and recompile web code as
needed. To enable Monaco for file review, run
`mix assets.setup` followed by `node assets/build.mjs` in `clients/web` (and when the
asset lockfile changes). Without the assets, plain-text review still works.
Native bundle builds package Monaco; there is no CDN or runtime Node dependency.
Restart for configuration, dependency, supervision
or engine changes. The reloader and inspector are development tools: keep the
server on loopback, not behind a public proxy. Neither is enabled in prod.

## Attach screenshots or files in chat

Drop files onto the message composer, or choose **Attach files** (the paperclip
beside the model button). If the composer is tucked away, choose **Reply** first.
Attach up to 6 files per message (up to 8 MiB total): PNG, JPEG or WebP images
(up to 2 MiB each), or UTF-8 text files (up to 64 KiB each). You can pick
multiple files at once or add more before sending. Review the filenames and
screenshot previews, then add a note and press **Send**. **Remove** discards
an individual file before sending. If your phone saves HEIC photos, use a
screenshot or export to JPEG first.

For UI feedback, include your device/browser, what you did and what you expected.
Sending adds the attachment to conversation history and submits it to the agent;
use a vision-capable model for screenshots. Remove private information before
sending. The file is not copied into the workspace. Switching conversations or
reloading discards the unsent attachment. This works in the bundled Web UI
without enabling the development inspector below.

## Inspect → review → save or ask (development only)

1. Choose **Main menu → Inspect UI**, then **Pick element**. Hover to outline it, click to
   select it without activating it, or press Escape to cancel. The picker
   records a pathname and element locator, not page HTML or form contents.
2. **Capture element** uses Region Capture in supported desktop Chromium
   browsers. Share **this tab** when prompted. Only the visible element crop
   becomes an attachment; the capture tracks are stopped afterward. Or use
   your OS region screenshot shortcut and paste into the feedback form, or
   attach a PNG, JPEG or WebP. Review the preview for private information;
   **Remove image** discards it. A note works without any screenshot.
3. **Save note** appends to the `web-ui-feedback` session without starting a
   run. **Ask agent** submits normal coding input to that session (queues if
   busy). This can incur model costs and execute host tools. Saved notes and
   images are history, and may be sent on a later ask. Use a vision-capable
   model for image feedback; use the full session view to configure it.
4. Keep browsing or minimize the panel. It shows the last three committed
   note/reply excerpts; **Open feedback session** has the full transcript,
   images and run controls. The dedicated session's working directory is
   the server's `clients/web` checkout, **not** the inspected directory.
   A screenshot and unsubmitted draft stay in memory across live navigation,
   but are discarded on a full page refresh. Submit before editing JS/HEEx.

## Pane composition

Authenticated pages share `HWeb.Layouts.app_bar/1`: one row for navigation,
page title and immediate actions. The main menu opens over the page. The central
content takes the remaining viewport height and scrolls independently of the bar.

In **Workspaces**, the path toolbar acts on the current directory. Select a folder
row to see its sessions without navigating. Select it again or use
**Clear selection** to return to the current directory’s sessions. On narrow screens,
**Folders** and **Folder sessions** switch between the same two panes. A folder’s
three-dot menu offers **Open folder**, **Review files**, and **New session**. The
menu trigger appears on hover or keyboard focus and stays visible on touch
screens. **New session** opens a dialog for that directory; nothing is created
until you submit it.

In a session the scrollable content is the transcript. The composer opens by
default on a new session. **Hide reply** tucks it away without clearing text
or attachments; **Reply** reveals it again. Command and path suggestions open
next to the input and resize to fit the visible area above the mobile keyboard.
The model button in the composer opens **Agent settings**. Browsing providers
doesn't change the conversation; choosing a model or reasoning level applies it
directly.
The transcript follows output while you're at the end. Reading earlier messages
turns following off; **Latest** returns to the end. During a run, the open
composer groups **Queue**, **Steer**, and the square **Stop** icon. With reply
closed, **Stop** is a small round button on the right, below the transcript.

In a session, the centered title is flanked by previous/next carets when browsing
from Inbox. The **Session actions** menu groups **New**, **Tree**, **Review files**,
**Mark as read**, and **Archive** (as applicable). The right-sidebar button toggles
**Session details** below the app bar. Use `/name <title>` in any branch to
rename the whole session without changing its history. `/name` alone shows the
current title. The sidebar's open/closed preference is saved in the
browser across sessions and reloads. On narrow screens the sidebar takes the place
of the transcript until closed. Workspace sessions and Inbox filters still use
native dialog panels. File review uses `HWeb.Workbench.split/1`
with `:sidebar` and `:main` slots; the separator is draggable or keyboard adjustable
(arrows, Home, End). Width is per view and browser tab. On narrow screens **Browse**
switches between the tree and the editor rather than stacking two scroll areas.

**Inbox** lists unarchived sessions, including dismissed sessions that have been
unloaded while idle. Unloading doesn't move a session to **Archived**, which
only lists archived sessions. **Attention** includes sessions with a branch that
needs you to act, even when another branch is running. Counts are by session.
Multi-branch sessions list each branch beneath the session row, including the
original. Opening the session itself resumes the branch with the most recently
committed entry or fork; opening a branch row goes directly there. **Next** opens
an actionable branch when there is one, preferring errors. **Done** clears
attention for the whole session. Each branch row reflects its own status:
cleared branches are muted, and a dismissed failure keeps its reason without
an attention highlight.

Working-directory, tag, and text filters are available from the Inbox filter panel.
They travel in the URL: opening a row, using the session carets, switching branches,
and returning through **Main menu → Inbox** preserve them. A directory filter
matches the exact environment and directory. The directory picker offers only
working directories with an unarchived top-level session; subagent sessions
never add choices. A tag filter matches the full tag.
Use **Clear filters** to reset the view. The session sidebar lists other unarchived
sessions in the same directory regardless of those filters. Add a session tag with
Enter, comma, or **+**; remove it with **×**. Changes save automatically. In the
Inbox browser, `j`/`k` move between rows, `n`/`p` cycle through attention rows,
and Enter opens the selected row. Tab moves between controls.

- Put presentation in function components (`ConversationComponents`), and
  page markup in colocated `*.html.heex`. Keep URL params, subscriptions,
  command dispatch and the entry stream in the routed LiveView.
- A slot can contain `<.live_component module={MyComponent} id="filters" />`
  for local state/events in that same process. Target its events with
  `@myself`. Don't create a LiveComponent just to wrap markup.
- For independent subscriptions/lifecycle, render a child in the slot with
  `{live_render(@socket, MyLive, id: "activity")}`. Use a stable, unique ID.
  Pass only plain minimal session data and authenticate the child on mount.
  `InspectorLive` uses the sticky variant in the app layout so it survives
  navigation between routes; it doesn't borrow the routed chat's subscription.

The slotted navigation, bounded transcript and jump-to-latest interaction
were informed by `diy-chat`; there is no dependency on that project. This
workbench supports two resizable regions, not arbitrary drag-to-dock tabs.

## Conversation display

The session transcript shows user messages as right-aligned bubbles (up to 80%
width) and assistant replies as full-width Markdown prose. Assistant replies
render Markdown while streaming and after commit; fenced `console` and shell
blocks use a scrollable terminal style and are never executed. Use **Copy code**
in a block's top-right corner to copy just that block. The button stays visible
while scrolling through the block. Inline code has its own small copy button on
hover (always visible on touch devices); it copies only that code fragment. The
separate message copy button below the card still copies the full reply as
Markdown. User text stays plain, and attached screenshots display in the
transcript. Markdown does not render raw HTML or fetch arbitrary image URLs.
Message status and **Fork** remain below the card.

### Show screenshots and recordings in an assistant reply

Save the result inside the session's workspace and reference it in the reply:

```markdown
![Workspace on desktop](workspace:artifacts/workspace.png)
![30-second walkthrough](workspace:artifacts/walkthrough.webm)
```

The web client embeds PNG, JPEG, GIF and WebP images and plays MP4 or WebM
with controls after the reply commits. Use a workspace-relative path, with
spaces encoded as `%20`; absolute paths, symlinks and remote URLs are not
embedded. The authenticated file preview limits each file to 16 MiB. Only the
reference is saved in the reply, so leave the file in place if the preview
should remain available.

### Open a file alongside the conversation

Write a workspace-relative link in an assistant reply, for example
`[Read the guide](workspace:docs/field%20guide.md)`. Clicking it opens a read-only
file pane beside the transcript. On a narrow screen it takes the transcript's
place until you close it. You can also type `/review docs/field guide.md` in the
composer; `/review` without a path opens the full browser. Use **Open full review**
for editing, Git comparison, and comments. These links refer to the current
working file, not to a snapshot captured when the reply was written. They do not
read the file until opened and do not send a prompt or start a run.

In the composer, type `/` at the start of a message for slash commands, or
`@` anywhere for workspace files. Pick a suggestion by tapping it or pressing
`Tab`; `→` also accepts a visible inline hint at the end of the draft. Picking an
`@` folder keeps browsing inside that folder; picking a file inserts its plain
path. `/cwd <dir>` and workspace path fields offer directory-only completion.
`Enter` executes single-line slash commands, and `/tree` (or **Tree** in
**Session actions**) browses the turn-step tree across conversations and branches.
Use **Edit** below a user message to load it into the composer. **Send** forks
before the original prompt and submits its replacement without changing the
original branch. Editing the first prompt starts a new session in the same
workspace because there is no earlier step to fork from.

Consecutive tool calls appear in a single row between messages, including across
**Load earlier** pages. A call and its result count once. Active work shows a
spinner (a static indicator when reduced motion is enabled); settled groups show
only the count, not an overall success or failure label. Tap or click the count
to list the calls, then select one to inspect its arguments and output. Live
output is a snapshot taken when you open the call. Subagents have one card per
subsession that updates in place with its current status. **Copy** copies the full
prompt; **Open subsession** opens the child's transcript. The daemon and `hi`
transcript are unchanged.

### Navigation loading state and running context

Navigating across views displays a delayed top progress bar (`#app-loading-bar`, wired to LiveView's `phx:page-loading-start`/`stop` events) whenever a transition takes longer than 120 ms, avoiding flicker on instant hops while signaling heavier loads.

Each conversation maintains a bounded `summary` document (`H.Session.ContextSummary`) updated alongside committed entries. It always appears in the **Session details** sidebar and automatically displays at the top of the transcript (with **Hide context** / **Show running context** controls) whenever the loaded tail window contains only tool activity and no visible user/assistant message.

## Keys, accounts, and Codex credits

`/settings/accounts` uses a two-pane tabbed layout (**Model catalogue**, **API key profiles**, and **Codex device accounts**). Official local SVG marks under `priv/static/images/catalog/` identify stock providers without external requests. The **Allow Codex workspace credits** switch is available under **Codex device accounts** and inside the **Agent settings** / **New session** dialog whenever Codex is selected; it persists in `accounts.json` and updates an active `MultiCodex` pool immediately.

## Check a change

Run `mix format`, `mix compile --warnings-as-errors`, and `mix test` here.
For the browser completion logic, also run `node --test assets/test/*.test.mjs`.
For a browser smoke check, open **New session** from the workspace path toolbar
(it must not create anything until submitted), then cancel it. Preview a crop
and save a note. Open its session, verify the image, and return to workspaces.
Change a CSS rule, then a HEEx label: the first should update without navigation
and the second should refresh the page and restore the inspector mode. None of
these steps requires a provider call.

## Review working files and commits

- **Workspaces → Review files** opens a dedicated **File review** session for
  that environment and directory. Reopening the workspace reuses its latest
  empty review session; after it has a transcript entry, the next open creates
  a fresh one. It does not reuse or alter unrelated sessions. Opening files
  does not start an agent run.
- **Session → Session actions → Review files** opens review in the displayed conversation,
  including a fork. **Inbox → Files** uses the row's session. Return to the
  session to see comments in its transcript.
- In a git worktree, **Changes** shows staged, unstaged and untracked files
  under the session directory. **HEAD** and **Diff** compare with the last
  commit, not the index. Deleted text files can be read from HEAD. **All files**
  browses the directory tree and is the default outside git. Expand or collapse
  folders in place; each open folder has its own page, and closing a branch
  doesn't close the file you're reading. Git discovery is read-only and skips
  configured filters and hooks; a touched-but-unchanged tracked file can appear
  as modified until git refreshes its index.
- **History** lists commits from local Git history. Page through them or jump
  to a full or abbreviated commit hash. **Changes** compares the selected
  commit with its first parent (an empty tree for the initial commit);
  **All files** browses the selected snapshot under the session directory.
  Use **Commit file** or **Parent file** to read and comment on either side,
  including deleted text. History never checks out or writes a commit, and
  doesn't fetch missing history in a shallow clone. **Working tree** returns
  to the editable view.
- **Diff** shows one inline view of additions and deletions, including
  whitespace-only changes. Long unchanged sections are collapsed with three
  lines of context and can be expanded in place. This applies to both working
  changes and historical commits.
- Reloading or reconnecting keeps the selected file, source, Files/Changes/History
  tab, and open folder pages in the review URL. Historical selections use the
  resolved commit hash, not a moving HEAD. Unavailable commits show an error
  rather than silently opening the working copy. Very large folder cursors or
  addresses are rejected with a message instead of creating an unusable reload URL.
- The current browser tab remembers Source/Markdown, working/base/diff/preview
  mode, wrapping, and per-view editor/Markdown positions for up to 64 recent
  presentation records. Metadata is saved during use and when the page is hidden,
  so reload, re-authentication, and tab restoration can recover the same view.
  This is best-effort sessionStorage, not shared or durable review state: clearing
  browser storage loses it, changed file contents can shift positions, and new tabs
  do not share ongoing changes. File contents, unsaved edits, and comments are never
  saved there; writes are never replayed on reconnect. Large-file byte chunks are
  restored before their viewport; detected changes fall back to the first chunk
  rather than applying a stale position to unrelated text. Chunk reads are not
  snapshots. Sandboxed HTML's internal iframe scroll is not restored.
- Select text in a file view, choose **Use selected text**, and enter a comment.
  **Save comment** writes the verified path, revision, range, and excerpt to the
  active conversation without a provider call. Historical comments include the
  full commit hash of the selected text. **Ask agent**
  sends the comment as normal input and can start or queue a run. Highlights mark
  the draft selection; they are not persistent inline threads.
- The open working file and visible working-tree listings refresh periodically. Unsaved
  text is kept when a file changes on disk; discard the draft to reload. Saving
  checks the source revision and uses the workspace's writer lease to avoid
  overwriting agent edits. It does not stage changes. Save before leaving the
  view. Review skips symlinks and `.git`; it is not a sandbox for agent tools.
- Review supports UTF-8 text up to 512 KiB. Compatible image, audio, and video
  formats preview up to 16 MiB (codec support depends on the browser). HTML
  previews are static and sandboxed: no scripts or external assets.
