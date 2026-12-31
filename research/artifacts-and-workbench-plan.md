# Artifacts & Dynamic Workbench Architecture Plan for H (`:harness`)

> **Status:** Active implementation blueprint on the `feature/artifacts` worktree branch (kept separate from `docs/architecture.md` until each slice is implemented and verified, per repository documentation rules).

## 1. Goals & Architectural Principles

1. **Collaborative Artifacts beside Conversation:** Users and agents operate together on workspace files and interactive surfaces (Markdown documents, source/text files, images/SVGs/2D canvases, sandboxed or local-server web applications, executable notebooks, structured HITL input forms including microphone/camera/buttons, and interactive PTY terminals) directly alongside the chat transcript, observing updates immediately.
2. **Modular Dynamic Workbench First:** Convert Chat, Session Sidebar, Workspace File Browser, File Preview/Editor, Extension Panes, and Artifacts into composable workspace panes supporting:
   - **2D dynamic tiling** (nested horizontal/vertical split trees with draggable splitters and drag-to-dock drop zones on any side: `left`, `right`, `top`, `bottom`).
   - **Floating windows/dialogs** (pop any pane out over the workspace, drag/resize freely, and dock back into any tiled side).
   - **Exclusive browser tabs/windows** (`/sessions/:sid/panes/:pane_id` and `/sessions/:sid/conversations/:cid/panes/:pane_id`), allowing users to rely on native browser/OS tiling, second monitors, or mobile devices (e.g. previewing a web app or HITL form on an iPhone while working in a session).
   - **Responsive narrow-viewport adaptation** (`<= 860px` switches cleanly via an active pane switcher bar without losing the desktop 2D split tree).
3. **Dual-Scope Layout Persistence:**
   - **Session-attached:** Stored durably in `H.Storage` under `{:session, "workspace"}` (`latest_only_doc?`), projected through conversation SSE `snapshot` (`docs["workspace"]`) and `commit` (`doc_ops["workspace"]`) frames, surviving idle coordinator unloads (`H.Daemon.ColdSession`) and VM restarts.
   - **Reusable across sessions:** Named layout presets and an optional default new-session layout persisted atomically in `<data_dir>/workspace_presets.json` via `H.WorkspacePresets`, applicable to any session from UI or Code Mode.
4. **Code Mode First & Extension-Friendly:**
   - All workspace arrangement (`workspace.*`), artifact lifecycle & HITL waiting (`artifacts.*`), and interactive terminal (`tty.*`) capabilities are first-class authorized namespaces in **Live Code Mode** (`tools.workspace.*`, `tools.artifacts.*`, `tools.tty.*`) as well as direct coordinator tools (`workspace`, `artifacts`, `tty`).
   - `:web` extensions (`H.Extensions.Web`) gain a declarative `:panes` contribution seam (`HWeb.Extensions.panes/0`) so trusted startup extensions can contribute custom dockable/floatable/tab-openable panes addressable by both users and Code Mode.
5. **H Invariants Preserved:**
   - Single-writer session mutations through `H.Session.Server` drain batches; effects outside commits.
   - No PIDs, refs, functions, ports, or credentials in durable records or client payloads; no atom creation from external input (`H.Schema`).
   - Zero-worker durable parking for direct `artifacts` `op: "await"` (surviving VM restarts without replaying unsafe effects) and bounded resident-invocation waiting for Code Mode `tools.artifacts.await(...)`.
   - Strict origin isolation for workspace HTML/webapp previews (`<iframe sandbox="allow-scripts allow-forms">` without `allow-same-origin`, plus strict `Content-Security-Policy: sandbox ...` so workspace code never inherits the owner origin or cookies).
   - Ephemeral OS PTY processes (`H.TTY` + `hi-exec pty`) never auto-replay commands across VM restarts; terminated PTYs surface honest exit status with explicit restart controls.

---

## 2. Phased Delivery Slices

### Phase 1 — Dynamic Tiling Workbench, Exclusive Tabs, Dual Persistence & `workspace.*` Code Mode
- **Core (`:harness`)**:
  - `H.WorkspaceLayout`: pure validated 2D split-tree + floating-window reducer (`default/0`, `validate/1`, `open_pane/2`, `close_pane/2`, `move_pane/5`, `swap_panes/3`, `resize_split/3`, `float_pane/3`, `dock_pane/3`, `update_pane_params/3`, `to_preset_template/1`, `apply_preset/3`).
  - `H.WorkspacePresets`: daemon-owned atomic JSON preset store (`<data_dir>/workspace_presets.json`) with built-in presets (`default-chat`, `review-workbench`, `chat-and-files`, `chat-and-sidebar`) + user-saved presets and default-preset inheritance on root session creation.
  - Session storage & sync: `{:session, "workspace"}` document (`H.Document`, `H.Storage.Engine.latest_only_doc?/1`), `H.Session.Server` `"workspace"` command & coordinator tool execution, SSE `snapshot`/`commit` `docs["workspace"]` projection across `Stream` and `ColdSession`.
  - HTTP & Backend: `GET/POST/DELETE /api/v1/workspace-presets` in `H.HTTP.Router`, `H.Daemon`, and `HWeb.Backend` (`InVM` & `HTTP`).
  - Code Mode & Direct Tool: `H.Tools.Workspace` (`name: "workspace"`, `replay: :unsafe`, `mutating?: false`) + Code Mode built-in adapters `workspace.get`, `workspace.open_pane`, `workspace.close_pane`, `workspace.arrange` in `H.CodeMode.Catalogue.Builtins`, `Contracts`, and `Result`.
  - Extension seam: `:panes` in `H.Extensions.Web` and `HWeb.Extensions`.
- **Web (`:harness_web`)**:
  - `HWeb.DynamicWorkbench`: recursive split-tree & floating-window function components + `WorkbenchResizer`, `WorkbenchDock` (drag-and-drop side docking), and `FloatingPane` JS hooks in `workbench.js`.
  - Reusable `HWeb.Panes.FileBrowserComponent` LiveComponent (extracted cleanly so `SessionLive`, `PaneLive`, and `ReviewLive` share workspace file tree, Git changes, and commit history).
  - `SessionLive` integration: Chat (`#session-main`), File Browser, File Preview (`HWeb.FilePane` / `#session-file-review`), Session Sidebar (`#session-details`), and Extension Panes all work in tiled panes, floating windows, layout presets menu, and narrow-screen pane switcher while preserving all existing DOM contracts and slash commands (`/review`, `workspace:` links).
  - `HWeb.PaneLive`: exclusive full-viewport browser tab route (`/sessions/:sid/panes/:pane_id` and `/sessions/:sid/conversations/:cid/panes/:pane_id`) synced live over conversation SSE.

### Phase 2 — Artifacts Lifecycle, Sidebar Section, `artifacts.*` Code Mode & File/Visual/WebApp Viewers
- **Core (`:harness`)**:
  - `H.Artifact` & `H.Session.Artifacts`: durable `{:session, "artifacts"}` document (`id`, `kind`, `title`, `path`, `url`, `capabilities`, `default_view`, `added_by`, `version`, `spec`, `data`, `status`, timestamps), projected via `docs["artifacts"]` in `Stream` and `ColdSession`.
  - Session command `"artifacts"` (`add`, `update`, `remove`, `submit_input`, `clear_data`) and `H.Tools.Artifacts` + Code Mode `artifacts.list`, `artifacts.get`, `artifacts.upsert`, `artifacts.remove`, `artifacts.open`.
- **Web (`:harness_web`)**:
  - `"session-artifacts"` built-in sidebar section placed **immediately above `"session-conversations"`** in `HWeb.SessionLive.State.ordered_sidebar_items/0` and `SidebarComponents`, with `+ Add artifact` dialog/picker, kind/status badges, capability view selector, open-in-tile / float / open-in-tab / remove controls, and one-click `"Add to Artifacts"` from File Browser and File Preview panes.
  - Dedicated Artifact display & interaction components:
    1. **Markdown (`HWeb.Artifacts.MarkdownPane`)**: Preview, Monaco/Source Editor, and live Side-by-Side Split modes with automatic live refresh when the agent edits the file.
    2. **Text / Code (`HWeb.Artifacts.TextPane`)**: Editable `HWeb.FilePane` with live revision polling, Git diff, conflict detection, and passage commenting.
    3. **Images, SVGs & Canvas (`HWeb.Artifacts.VisualPane`)**: Zoomable live-reloading image viewer with coordinate pin-comments; SVG Preview / Source / Split editor; collaborative 2D Canvas board (`.canvas.json`) editable by both user pointer tools and agent JSON updates.
    4. **Web Applications (`HWeb.Artifacts.WebAppPane`)**: Strictly sandboxed workspace HTML app preview (`sandbox="allow-scripts allow-forms"`, opaque origin) + local dev-server URL iframe preview (`frame-src`), viewport sizer, postMessage element picker / visual pin overlay, and direct comment-to-session submission.
    5. **Interactive Notebook (`HWeb.Artifacts.NotebookPane`)**: Markdown, parameter control, and owner-executed code/shell cells persisted in `.hnb.json` / artifact spec.

### Phase 3 — Structured Input / Form Builder Artifact & HITL `artifacts.await`
- **Form Builder & HITL Inputs (`HWeb.Artifacts.FormPane` + `artifacts.js`)**:
  - Declarative schema + visual Form Builder supporting `text`, `textarea`, `number`, `range`, `select`, `boolean`, `buttons`, `file`, **`microphone`** (Web Audio `MediaRecorder` saving bounded clips to `.h/artifacts/<id>/`), and **`camera`** (webcam snapshot / mobile camera capture saving bounded PNG/JPEG to `.h/artifacts/<id>/` with optional vision attachment).
- **Agent Await & Feedback Loop**:
  - Submitting a form or clicking an action button durably records `artifact.data`, increments response state, optionally writes a legible summary entry, and wakes any waiter on `"artifact:" <> artifact_id`.
  - Direct `H.Tools.Artifacts` `op: "await"` parks the `tool_call` task in `status: "waiting"` with **zero worker processes** and optional wake deadline (surviving VM restarts cleanly).
  - Code Mode `tools.artifacts.await({id, timeout_ms})` (`wait_behavior: "resident_invocation"`) awaits user submission within the live invocation deadline and returns structured `{id, status, action, data, timed_out}` directly to JavaScript.

### Phase 4 — Daemon-Hosted Interactive TTYs (`H.TTY` + `hi-exec pty`) & Browser Terminal (`ghostty-web`)
- **Native POSIX PTY Helper (`hi-exec pty`)**:
  - Extends `clients/tui/src/bin/hi-exec.rs` using `libc::openpty` (zero new Cargo dependencies) with framed stdin/stdout/resize/exit packets and process-group reaping on EOF/signal.
- **Daemon & Remote Execution (`H.TTY`)**:
  - `H.TTY.Supervisor` & `H.TTY.Session` hosting interactive PTYs for local `Host` and `Remote` execution environments (`open`, `list`, `read_scrollback`, `write_input`, `resize`, `close`, PubSub live output stream, HTTP/SSE endpoints `/api/v1/sessions/:sid/ttys*`, `HWeb.Backend` `InVM` + `HTTP` `SSEBridge`).
  - Code Mode `tty.open`, `tty.list`, `tty.read`, `tty.write`, `tty.resize`, `tty.close` + direct `tty` tool, auto-registering/opening Terminal artifacts on the session workspace when requested.
- **Browser Terminal Pane (`HWeb.Artifacts.TerminalPane` + `terminal.js`)**:
  - Dynamic ESM loader for Mitchell Hashimoto's Ghostty WASM VT100 library (`ghostty-web`) with automatic interactive ANSI/VT fallback when assets are not yet installed (confirming external npm package addition per dependency policy before modifying `package-lock.json`).
