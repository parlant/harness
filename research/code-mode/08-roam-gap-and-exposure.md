# Pi Roam gap: useful script-only capabilities, not just a JavaScript runner

**Status: source-grounded capability comparison and proposed H follow-up.**
Upstream features below are not claims of H implementation.
H's implemented behavior is defined in the [Code Mode architecture](../../docs/architecture/code-mode.md).
This note supersedes the original research's pre-implementation assumptions about
whether H has a live bridge. It does not approve native MCP, a generic plugin/app
framework, durable script replay, or new dependencies.

## Bottom line

Roam lets an agent **operate the application alongside its users**: make shared
artifacts, accept input from those artifacts, coordinate other sessions, reach
connected services, and—with separately granted authority—change the application
itself. The user gains a plan editor, a form, a canvas, a review thread or a live
preview, not just a shorter transcript of shell commands. Code Mode is the
composition interface; plugins, data ownership, UI and permissions supply those
capabilities. They could in principle be direct tools, but Roam keeps most of them
out of the top-level model tool list.

- [Source-confirmed capability inventory](#concrete-capability-inventory-what-becomes-possible)
- [End-to-end workflows](#end-to-end-user-workflows-enabled-by-the-combination)
- [Demo-only custom applications](#demo-only-custom-apps-evidence-of-extensibility-not-stock-promises)
- [Candidate H slices](#which-h-gaps-are-small-adapters-and-which-are-new-systems)
- [Evidence and pinned source register](#evidence-method-and-pinned-source-register)

## What the first H session revealed

Read-only inspection of session `diy-harness-e39c27` found the `code_mode` harness
and grants for both `code` and `discover`, but only ordinary `bash` and `edit`
calls in the transcript at inspection time. There was no runner invocation to
fail. An offline check of the installed application reproduced the offered tool
surface and Code Mode guidance; this was **not a capture of the historical
provider request** and does not establish why the model chose each call.

H defaults to `code_mode_exposure: :on`. The model can complete an ordinary coding
task without using the bridge because the directly offered tools duplicate most
of its useful capabilities. The installed prompt at that inspection explained
composition but also explicitly endorsed direct tools for single actions. This observation is not a claim about
later prompt changes in the working tree. One session is evidence of a product
expectation mismatch, not a model-quality or token-efficiency benchmark.

## Three different Pi comparisons

Upstream source references are pinned to
[`d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb`](https://github.com/earendil-works/pi/tree/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb)
(2026-12-28), not a claim about every later Pi release.

| Surface | Observed policy | Consequence for H |
| --- | --- | --- |
| Pi terminal coding agent | Code Mode is initially inactive. Enabling it normally adds `codemode` beside direct tools. `on` is the default; `only` hides direct tools. | H's mixed default is consistent with Pi terminal. Making H exclusive by default would be a separate product choice, not copying Pi's default. |
| Pi Roam | The inspected demo retains core coding tools and exposes most non-core features through Code Mode. Its instance showed six directly offered tools and 615 script-callable functions, including 411 MCP functions. | Many Roam tasks naturally require Code Mode because the useful capability is not directly offered. Counts describe that demo instance, not installed/authorized capabilities in every Roam instance. |
| Pi Durable / Roam execution | The separate durable implementation journals results and reconstructs deterministic execution with nested tasks and parking. | This is larger than H's deliberately non-resumable live snippets. It is not required to improve H's guidance or expose a mode selector. |

Sources: [terminal activation](https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/packages/coding-agent/docs/cli.md#enable-codemode),
[terminal modes and contracts](https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/packages/coding-agent/docs/codemode.md),
[prompt implementation](https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/packages/coding-agent/src/extensions/codemode/tool.ts),
[Roam demo inventory and timestamps](../2026-12-21-meet-pi-roam-transcript.md#key-visual-ui--architectural-details),
and [durable source/test references](sources.md#e10--pi-durable-code-mode).
These are source/demo observations, not independently executed upstream recovery tests.

## Capability breadth and a reason to enter Code Mode

H has implemented live composition, authorized lexical discovery, contract/result
projections, extension opt-in adapters, signal waits and exact-request subagent
adapters. Its stock catalogue is still primarily filesystem/shell/history plus
subagents and signals. Most of those are also directly offered in `on` mode;
history is already an exception when both Code Mode entry points are granted.

Roam demonstrates a much broader application surface: session/context operations,
agent messaging, shared structured app state, widgets, integrations and MCP tools.
Its core coding tools can remain direct while those other tasks require scripts.
H does not yet have the corresponding broad daemon-native catalogue or shared
human/agent app model. `hi-mcp` is a separate CLI, not a native authorized Code Mode
MCP catalogue. See the [MCP proposal](../../docs/architecture/mcp.md) and
[app/state gap register](../pi-family-feature-gap-analysis-for-h.md#g5--agent-accessible-structured-state-in-one-bounded-app-p2-roam-things-gap).

**H has the composition mechanism, but not Roam's breadth of script-only utility.**
Hiding `bash`/`edit` makes scripts necessary for existing work; it does not close
this capability gap. More wrappers or a larger advertised count are not a goal.

## Concrete capability inventory: what becomes possible

This inventory follows **actual agent tool definitions and their worker
registrations**, not just UI names or the list of exported SDK methods. Roam's
[`installedTool` implementation][exposure] makes a tool `deferred: true` with
`callers: ["tools"]` unless it explicitly declares `direct: true`. Its
[`CodeModeTool` contract][tool-contract] requires a structured result on success. This is
why `api(...)` can reveal operations that are absent from the model's direct tool
list, and why scripts can join their results without parsing chat prose.

**Reading the names:** a prefix followed by `make`, `read`, etc. below denotes
separate functions; for example `pi__markdown_documents__document` + `read` is
`await tools.pi__markdown_documents__document__read({document})`. These are Pi's
APIs, **not H APIs**. Availability still depends on installed plugins, the tool
configuration in effect, the agent's permissions, connected services and current
call-time checks. Not every session receives all of them.

The capability descriptions are source-confirmed at the pin. The **user benefit**
explains what that surface enables; suggested combined workflows below are not
benchmarks or tests we ran. The inventory is representative, not an enumeration
of all 615 functions from a different, earlier demo instance.

### A. Produce and collaborate on artifacts, rather than only chat about them

**1. Shared plans, reports and notes.**
[`pi__markdown_documents__document`][documents] exposes `make`, `read`, `edit`,
`write`; [`pi__things__workspace__open`][open-tool] shows the result beside the
conversation.

- **Agent can:** create a named report, read its current text, and apply exact
  replacements to the shared document—not merely write a Markdown file or send
  another chat message.
- **User can:** edit the same live text with other people, see cursors/agent edits,
  select passages, and send comments with quotations back to the agent. A plan
  remains a visible, editable object after the turn ends.
- **Boundary:** documents cap at 2 MiB; exact edits are all-or-nothing, but a whole
  `write` can replace intervening typing in the changed stretch. Read before
  rewriting. There is no widget-style version-selection API for documents.
  Comment delivery requires the document to live in a session and the person to
  have Send there; merely inheriting a workspace document does not suffice.
- **H delta:** file editing, a file pane, review comments and chat exist. A shared
  application document with live concurrent editing/cursors is a new product/state
  surface, not evidence that H lacks all artifact display or comment delivery.

**2. Interactive forms, checklists and small dashboards.**
[`pi__html_widgets__widget`][widgets] exposes `make`, `read`, `write`, `edit`,
`state`, `change_state`, `errors`, `frames`, `run`.

- **Agent can:** produce versioned HTML/CSS/JS, initialize/update its shared JSON
  state, inspect browser errors, discover open widget frames, and execute a small
  inspection/repair script inside a selected open frame.
- **User can:** use a purpose-built interface instead of repeatedly describing
  choices in chat: check items, fill a form, change parameters, submit structured
  input to the agent, and keep collaborating on the same state.
- **Boundary:** `run` is **inside one widget frame**, not arbitrary browser or
  desktop control. It requires Write and an open frame, with a bounded reply wait.
  Widget versions are at most 2 MiB and state 1 MiB. Sends require a widget living
  in a session and the person's Send right there. Attribution to the viewing person
  does **not** prove a deliberate click: the browser `pi.send` implementation has
  no per-send gesture/confirmation requirement, and agent-authored/frame code can
  invoke it. State/errors/user values are untrusted input; upstream state mutation uses the
  widget's Read permission,
  while frame inspection/execution uses Write. Do not assume a "Viewer" label
  always means no mutation. The declared sandbox boundary was inspected, not
  independently penetration-tested here.
- **H delta:** no equivalent agent-authored widget host or shared widget-state API.
  A safe owner-only pilot still needs rendering isolation, authenticated callbacks,
  storage ownership and revision rules—not just another catalogue entry.

**3. Visual collaboration on a canvas.**
[`pi__canvas__board`][canvas] exposes `make`, `view`, `read`, `draw`, `change`,
`erase`. `view` provides a coordinate-labelled PNG and item JSON; `read` returns
items without the image.

- **Agent can:** inspect a sketch visually and structurally, add boxes/arrows/text,
  then adjust identified items rather than regenerate a whole screenshot.
- **User can:** draw beside the agent, watch its drawing cursor, follow another
  participant's view, and send the currently viewed region with a note. "Connect
  these two components" can refer to the shared board, not an uploaded screenshot.
- **Boundary:** responses are paged; a render reports items it could not draw.
  Draw permission is separate from Read. The human UI is a sketch pad, not a full
  diagram editor: the pinned guide explicitly leaves selecting/moving shapes and
  connectors to agent tools. Erase can remove other participants' items. Sending a
  region requires the board to live in a session and the person's Send right there.
- **H delta:** uploads can supply images, but H lacks a shared canvas and Code Mode
  image-return surface; H's live `Result` projection does not carry image blocks.

**4. Two-way code-review threads.**
[`pi__vcs__tools`][review] exposes `comments`, `comment`, `reply`, `resolve`.

- **Agent can:** read submitted review comments, leave its own line-anchored risks
  or explanations, reply in the original thread, and resolve/reopen it.
- **User can:** review a diff, send selected comments to the agent, and see its
  answers against the code rather than reconcile separate chat messages. Private
  draft comments are not exposed before Send.
- **Boundary:** new agent comments target current-file/new-side lines; old-side
  comments come from the human pane. Repository/machine access is checked. Resolving
  a thread is bookkeeping, not proof that a fix or test is correct.
- **H delta:** H already has Git/file review and comments submitted as input. The
  missing piece is a script-callable structured thread lifecycle, not "Git review"
  from scratch.

### B. Coordinate people, helpers and independent sessions

**5. Delegate work with structured answers.**
[`pi__subagents__tools`][subagents] exposes `spawn`, `send`, `answer`, `list`,
`update`, `stop`. `spawn` supports fresh or pre-turn forked context, a tools
allowlist, `wait`, one-shot `once`, and a result `schema` for waiting/one-shot work.

- **Agent can:** fan out independent investigations and receive schema-shaped
  `{result}` values for deterministic collection. It can also keep a named helper,
  message it later, change its model/location/grants, or stop it.
- **User can:** watch helpers in their own tabs, message them directly, choose a
  helper's model, stop/archive it, and navigate from its report to its transcript.
- **Boundary:** spawn/update/stop are main-agent-only; namespaces are granted
  whole. `tools: []` gives no ordinary tools, but schema-bound work retains the
  direct `reply` tool. Without a wait, reports arrive asynchronously;
  the instructions discourage polling. Helpers share the folder unless explicitly
  separated. Stopping main does **not** automatically stop its helpers.
- **H delta:** H already has substantial delegation and child navigation. Pi's
  same-session helper conversations, optional context fork and schema-bound
  one-shot replies differ from H's fresh child sessions and live Code Mode's
  submission-scoped `wait` ownership, `start` handoff and `await` observation.
  Ordinary direct `subagent` cancellation has a different, broader contract.
  This is a narrower ergonomics/contract gap, not a claim that H cannot parallelize
  agents; the cancellation contracts are not interchangeable.

**6. Communicate across independent sessions.**
[`pi__agent_to_agent__messages`][a2a] exposes `list`, `send`, `answer`, `stop` and
an administrative `inbox` setting.

- **Agent can:** discover reachable peer sessions, send a question/update to
  another agent (follow-up or steer), and inspect recent final answers/state.
- **User can:** keep separate project agents and ask one to coordinate with another
  without manually copying messages between conversations. Network and inbox
  controls determine who can initiate contact.
- **Boundary:** main agents only. Initiation requires effective A2A configuration
  at both sessions, then the same-network/open-inbox relationship or Admin at the
  target. Admin bypasses the network/inbox test, not missing A2A configuration.
  A reply grant permits one return message, not unrestricted transcript access or
  stopping rights; the caller's current tool/switch checks still apply. `send` returns
  a delivery receipt, not the peer's answer. `stop` affects whichever run is
  active when it lands, **not an exact submission**. Sharing a session can expose
  its agent's power over peers; upstream explicitly warns about that.
- **H delta:** H's subagent controls are ownership/delegation-oriented, not a
  general agent-network and replies-only inbox model. Do not bypass H's child
  restrictions to simulate this with arbitrary session IDs.

**7. Ask people for decisions or missing capabilities.**
[`pi__things__workspace` request tools][requests] include `ask`, `requests`,
`withdraw`, `request_schema`, `request`, `ask_elevation`, `drop_elevation`.

- **Agent can:** ask a structured choice/free-text question, request that a person
  create a needed Thing with public fields prefilled, or request Admin authority
  at its own session or an ancestor place. Calls return receipts; replies arrive
  separately, so the
  script need not wait indefinitely.
- **User can:** answer a concrete pending request or review a setup form instead
  of translating prose into configuration, and grant/decline elevation with a
  chosen expiry or until revoked.
- **Boundary:** requests do not grant authority until approved. Elevation outside
  the session makes that session Private. Prefill must not include secrets.
  Answers are visible to transcript readers. An elevation is Roam resource
  authority, not OS root. Normal session agents are not automatically Admin of
  their own session.
- **H delta:** H has durable owner tool approvals and signals, but not this general
  question/setup/elevation request product. A bounded question tool could precede
  any multi-principal role or generic Thing model.

**8. Reconfigure or organize work without filesystem indirection.**
[`pi__sessions__session`][sessions] exposes `make`, `config`, `configure`,
`archive`; `pi__sessions__defaults` offers place-level `make`, `config`,
`configure`. [`pi__things__workspace`][places] adds `workspaces`, `things`,
`open`, `rename`, `preview_move`, `move`, `archive`, `restore`, and more.

- **Agent can:** inspect reachable project resources and their callable namespaces,
  create a session, change an allowed model/thinking/location, organize artifacts,
  or open the relevant artifact for the user.
- **User can:** ask for a project setup or navigation change conversationally,
  then see it in the same UI/settings as a manual edit. Defaults shape future
  sessions; they do not silently reconfigure existing ones.
- **Boundary:** session creation does not submit a task. Main and helper settings
  have different scopes. Resource creation does not itself award the agent a new
  role. Model/location/share changes require their corresponding rights; these
  are not all one atomic operation. `open` shows a reachable object; it does not
  authorize access to it.
- **H delta:** many underlying owner session commands exist, but there is no stock
  equivalent script-callable resource/settings catalogue. Exposing a narrow owner
  command is less work than adopting Roam's Places/Things hierarchy; the latter
  is a separate data/permissions architecture.

### C. Reach services, specialist models and running programs

**9. Call connected MCP tools and manage connection setup.**
Roam constructs [`mcp__<alias>__<advertised-tool>`][mcp] functions dynamically.
`pi__mcp__server` adds `make`, `config`, `configure`, `reconnect`, `ask_sign_in`;
`pi__mcp__files` manages which machine/project configurations participate.

- **Agent can:** compose authorized service queries/actions, combine structured
  results, diagnose a disconnected integration, and ask a person to authenticate.
  Concrete operations depend on what that server actually advertises: a docs
  search or issue lookup is an example, not a built-in promise.
- **User can:** connect a service once, make it available to appropriate projects,
  sign in through a UI request, and use that service from chat without a new
  hand-written integration for every operation.
- **Boundary:** Use is rechecked at calls; failures may resolve with `isError`.
  Creating/configuring servers needs elevated rights; stdio starts programs and
  needs machine Work. Project `mcp.json` participation defaults off. A resolved
  sign-in request is not proof of connection: re-read `config` for `connected`.
- **H delta:** `hi-mcp` can already do explicit shell-invoked requests, but does not
  provide this daemon-owned catalogue, scope, sign-in and lifecycle integration.
  Follow the existing MCP proposal; do not mistake a tool registry for auth.

**10. Generate images and call decision models.**
[`pi__model_tools__tools`][models] exposes `models`, `classify`, `generate_images`.

- **Agent can:** discover allowed image/classifier models, ask typed Boolean,
  choice or score questions over state and supported images, and generate/edit
  visual assets. Scripts can aggregate judgments or pass an image into another
  supported operation without dumping base64 into chat.
- **User can:** ask for an illustration or image variants in the same workspace,
  or receive structured triage/classification of a collection rather than one
  long conversational answer. Generated images have viewable output and saved
  file paths on the session machine.
- **Boundary:** these are additional provider calls with costs, not free JavaScript
  computation. Provider access/tool switches still apply; check `stopReason` and
  `errorMessage`. Image generation requires a machine and is marked not to replay
  after restart. Roam registers these tools rather than exposing the terminal
  package's ambient `models.*` global; do not conflate the two integrations.
- **H delta:** H has chat-provider selection and subagent inference, not these
  stock classifier/image tool contracts or Pi's `image(...)` output helper.

**11. Share an interactive terminal with the user.**
[`pi__terminals__tools`][terminals] exposes `open`, `send`, `read`, `capture`,
`list`, `close`.

- **Agent can:** drive a REPL/editor/interactive program, send key presses, read
  incremental output or capture its screen, and run a persistent dev server.
- **User can:** watch the same terminal and, with machine Use, type into it. The
  tool card opens that terminal; the user need not reconstruct its state from
  shell-result snippets. Read-only participants can watch without sending keys.
- **Boundary:** needs a compatible pi-env daemon and machine Work. At most eight
  agent-opened running terminals per session at this pin. Incremental reads share
  a cursor between the session's agents; `capture` is a snapshot. Closing kills
  the program. Source says the terminal is held by pi-env across server/page
  disconnects; this is not a persistence test we executed. Plain commands should
  still use `bash`.
- **H delta:** ordinary shell/remote execution is implemented; a jointly operated
  PTY with reconnectable UI and explicit process lifecycle is a distinct feature.

**12. Make a running application reachable as a preview.**
[`pi__ports__forwards`][ports] exposes `list`, `open`, `close` for the current
conversation's machine.

- **Agent can:** request a URL for a local dev-server port and later close the
  forward; private is the default, public is explicit. `url` may initially be
  `null`, so the agent must check availability before promising a working link.
- **User can:** as an owner, open a preview, copy its link, or deliberately share
  a demo without manually setting up a tunnel. Machine Settings shows forwards.
- **Boundary:** opening requires machine Work, enabled tools and a supported
  carrier. This device requires Radius sign-in/remote access to open; existing
  forwards can still be listed, closed or made private when opening is unavailable.
  An SSH machine without a carrier cannot forward. Private URLs admit the signed-in
  owner, not every project collaborator; public URLs admit anyone with the link.
  Human management needs ownership and machine Use. Disabling the tool does not
  close existing forwards. It is not an embedded browser.
- **H delta:** no corresponding managed preview/tunnel catalogue in stock H;
  serving H's own web UI or running a shell server is not this feature.

### D. Help users configure and extend the application itself

**13. Recover earlier evidence after context reduction.**
[`pi__context__tools`][context-tools] exposes `search` and `read` over the calling
conversation, with item IDs, neighboring entries, ranges and pre-context tails.

- **Agent can:** find a past decision and quote original messages after compaction
  or handoff rather than treating a summary as the only evidence.
- **User can:** continue a long-running project without repeatedly pasting its
  earlier decisions into the latest context.
- **Boundary:** search is not global session search: it covers that conversation's
  user/assistant text, not tool results, thinking or summaries. Read includes tool
  names, not their arguments/results. Indexed search can report `incomplete`;
  reads and hit counts are bounded. `handoff` itself is direct-only, as noted below.
- **H delta:** `history.search` already exists with different raw-history substring
  semantics. Richer search/read-by-ID ergonomics are incremental; conversation
  continuity is not an absent H capability.

**14. Find application documentation and configure instructions.**
[`pi__docs__tools`][docs-tools] exposes `list`, `read` with section/outline/part
selection. [`pi__prompt__instructions`][prompt-tools] offers `make`, `read`,
`write`; related kinds manage AGENTS.md, skills and template switches.

- **Agent can:** retrieve the installed application's/plugin's own manuals on
  demand, learn a tool contract, and—when authorized—set project instructions or
  configuration rather than relying on remembered product behavior.
- **User can:** ask how the current installation works or request a repeatable
  project setup, with the same instructions/settings visible in the UI.
- **Boundary:** docs are selected by known IDs, not arbitrary file paths. Writing
  instructions/settings needs agent Admin because it changes future authority or
  prompts. A skill/template arriving in the prompt is not itself a Code Mode call.
- **H delta:** H has repository docs, AGENTS.md and catalogue contracts; a bounded
  installed-doc lookup would be a small adapter. Roam-style inherited shared
  instructions/settings would be a larger configuration feature.

**15. Create, install, apply and diagnose plugins.**
[`pi__control__plugins`][plugins] includes `list`, `config`, `errors`, `new`,
`sources`, `install`, `update`, `remove`, `retry`, `check_updates`, `switch`,
`apply`, `restart`.

- **Agent can:** scaffold a plugin repository, edit it with ordinary coding tools,
  apply changed plugin code to the running application, inspect build/page errors,
  and repair it. `errors` exposes page-runtime reports beyond build success.
- **User can:** ask the agent to add a purpose-built application or change a UI,
  inspect the plugin's status/changes, and use the result in the running product.
- **Boundary:** every agent call requires Work on This device; this is trusted
  server code with access to Pi's data, not safe untrusted widget code. There is
  no per-call human confirmation for all of these operations. Restart is
  main-agent-only and depends on supervision/preflight. Source reports that a
  failed build retains last-good code; a successful demo is not proof that every
  rollout, migration or recovery is safe.
- **H delta:** owner-installed trusted startup extensions exist; automatic
  installation, live apply and self-repair are deliberately not current H
  guarantees. Do not approve them as part of an exposure/prompt improvement.

**16. Manage sharing and resource access, with explicit authority.**
The [`pi__things__workspace` sharing tools][sharing] include `roles`, `candidates`,
`set_role`, `set_role_extra`, `preview_private`, `set_private`, `preview_invite`,
`invite`, `revoke_invite`, and group management.

- **Agent can:** help an authorized user organize collaborators, preview a sharing
  change, and create/revoke an invitation rather than merely explain where to click.
- **User can:** share one place/resource and work with other people and agents in
  the same UI; preview which machines/resources a newcomer would indirectly reach.
- **Boundary:** sharing writes require Admin/Share, not merely possession of the
  function name. Invite expiry/use limits and public reachability matter. Giving
  someone access to an agent can give them its indirect capabilities. This review
  does not certify that all ACL paths enforce the documented policy.
- **H delta:** H is owner-authenticated, not a multi-principal collaboration system.
  These tools depend on a new security model, not just HTTP endpoint wrappers.

## End-to-end user workflows enabled by the combination

These are **illustrative compositions of source-confirmed features**, not claims
that we executed them. The extra value comes from the product's state/UI/actions;
Code Mode joins those operations and filters intermediate data.

| User request | Agent's tool sequence | What the user gets beyond ordinary coding/chat | Important qualification |
| --- | --- | --- | --- |
| “Make a release plan we can edit together, and incorporate my comments.” | Document `make` → workspace `open` → receive selected-text comments → document `read`/`edit`. | A live shared plan beside chat, not repeated pasted versions. | Concurrent rewrites still need care; comments do not automatically approve every edit. |
| “Turn these options into a checklist, and use my selections for the next step.” | Widget `make` → `change_state` → `open`; the widget calls browser `pi.send` after user interaction; agent later reads state. | A small tailored interface with shared state and attributed feedback. | Browser `pi.send` is not a separately registered host tool, but agent-authored/frame code can invoke it; sender attribution is not proof of user intent. |
| “Sketch the architecture with me.” | Canvas `view`/`read` → `draw`/`change`; user sketches or sends a region with a note. | Both parties edit one visual object, with image and item coordinates available to the agent. | This is a bounded sketch canvas, not a fully fledged diagram/CAD editor. |
| “Address my review comments and explain the risky changes.” | Review `comments` → ordinary coding/testing → `reply`/`comment` → `resolve` when dealt with. | Replies stay attached to code; review state is visible. | Resolving is not verification; test evidence remains separate. |
| “Run the demo and give me a preview link.” | Terminal `open` with readiness check → inspect result → port `open`. | A live terminal plus a reachable application URL. | Requires pi-env/carrier access; public exposure must be deliberate. |
| “Ask the other project agent for its latest conclusion.” | A2A `list` → `send`; peer replies separately, or authorized `answer` reads its current final output. | Coordination across continuing projects without copy/paste. | A receipt is not an answer and does not expand transcript access. |
| “Summarize our connected service's data into a report.” | Discover the actual MCP namespace → call its advertised query → filter/join → document `make`/`open`. | A service-backed artifact in the workspace. | The service/query must exist and be granted; no universal issue/CRM/search tool is implied. |

For a small concrete example, the pinned document/open tool contracts allow this
**Pi-only** script, with creation rights and both namespaces enabled:

```javascript
const { document } = await tools.pi__markdown_documents__document__make({
  name: "Release checklist",
  markdown: "# Release checklist\n\n- [ ] Review changes\n- [ ] Run tests\n"
});
await tools.pi__things__workspace__open({ thing: document });
return { document };
```

This is an actual new application artifact. Replacing it with `fs.write` in H
could create a Markdown file that H can already display in its
[file pane and review/comment workflow](../../clients/web/README.md). It would **not** provide Roam's shared live document editing,
named cursors or application-document lifecycle. Conversely, H should not add a
second document system when a normal repository file meets the user's need.

## Demo-only custom apps: evidence of extensibility, not stock promises

The December 21 screencasts add vivid examples of what an installed plugin can
supply. Their custom APIs were not part of the source-confirmed tool inventory
above; do not invent callable names for them or assume they ship with Roam.

| Observed custom app | Agent capability shown | User capability shown | Evidence/limit |
| --- | --- | --- | --- |
| Plants | Query which plants need care; append watering records to the same app data. | Today/Plants/Log views, check off care, undo it in the UI and have the agent see the change. | [Meet, 12:00–13:39](../2026-12-21-meet-pi-roam-transcript.md): a demonstrated shared-data workflow, not a restart/concurrency test. |
| 3D printing and parametric models | Query/control the printer's light; interpret parameter changes and modify model colour. | Live printer status, shared 3D viewport/sliders; edit parameters without touching source. | [Meet, 08:33–11:35](../2026-12-21-meet-pi-roam-transcript.md): custom hardware/plugin integrations, not generic Code Mode powers or independently tested physical safety. |
| Workspace Kanban | Receive a card assignment in a new session and report completion/commit through the custom plugin. | Start a card, follow its linked session and see completed cards with commit references. | [Walkthrough, 08:01–11:35](../2026-12-21-pi-roam-plugin-walkthrough-transcript.md): actual UI used **Start buttons**, not requested drag/drop; no worktree isolation or crash-boundary proof. |
| Discord / Linear / Sentry / web search | Listed as installed namespaces or connected services in that instance. | Potential service access through the agent, conditional on those integrations. | [Meet inventory](../2026-12-21-meet-pi-roam-transcript.md#key-visual-ui--architectural-details): a listing does not establish every read/write action or its permissions. |

## What not to count as another Code Mode capability

- **`@` mentions:** user input expansion supplies resource IDs and bounded context.
  The pinned [mentions guide][mentions] explicitly says “No tools.” A demo
  namespace label alone is not evidence of a script-callable mention operation.
- **`handoff`:** context search/read are script-callable, but the pinned
  [`handoff` definition][handoff] is `direct: true`, `callers: ["model"]`. It is
  not a nested Code Mode operation.
- **Widget `pi.state`, `pi.presence`, `pi.send`, `pi.download`:** these are the
  [widget's browser bridge][widget-browser], not additional host tools in the
  agent's `tools` object, although agent-authored widget/frame code can invoke
  them. They complete the human/agent loop; downloads need user confirmation,
  whereas `pi.send` has no equivalent per-send confirmation. Presence is transient
  rather than durable state.
- **Server SDK methods:** `SessionControl.send`, document `writeText`, canvas
  `add`, etc. are implementation methods, not automatically exposed agent APIs.
- **“Can run shell”:** a shell can implement many services from scratch, but is
  not equivalent to an installed, permissioned, shared UI/state integration.
  The reverse also matters: a new wrapper adds little if it only renames a shell
  action without improving its contract or user workflow.

## Guidance and deliberate exposure controls

Pi terminal explicitly instructs:

> Use codemode to batch independent tool calls (Promise.allSettled), chain them,
> or filter large output, instead of many separate calls.

H needs a similarly actionable preference, adapted to H's result envelopes,
concurrency limits, workspace ownership and no-replay guarantees. `on` should still
allow a single direct action; it must not be described as disabling Code Mode.
`only` should deliberately route adapted operations through scripts, retaining
necessary direct controls and tools not fully adapted. Neither mode grants new
authority, confines host I/O, or guarantees fewer model tokens.

**Implemented today:** `code_mode_exposure: :on | :only` is a trusted daemon/session
startup option. It is not a public agent field, CLI flag, slash command or web
setting. Embedded operators can supply it to their existing startup call, for
example `H.serve(code_mode_exposure: :only)` alongside their normal options. That
starts a daemon; it is not a command to modify an already running session. Do not
start another daemon against a live data directory to change this setting.

**Proposed next:** retain the compatible `on` default, strengthen guidance, and
add explicit per-conversation owner controls, with one effective value shared by
prompt generation and tool exposure. See the
[copy-paste implementation prompt](09-guidance-and-exposure-prompt.md) for the
proposed CLI, slash command, API and web selector. None of those new controls is
available merely because this document describes it.

## Inspectability

Roam's inspector separates tools offered to the model from functions callable by
scripts. H needs to make this distinction understandable, starting with the
selected exposure, its source and its effect in the mode control. A broader
prompt/catalogue inspector remains a separate [G1 investigation](../pi-family-feature-gap-analysis-for-h.md#g1--session-and-task-inspector-p1-productobservability-gap).
Do not label a reconstructed context as the actual historical provider request.

## Durability is a separate, intentional gap

H persists the outer unsafe invocation and minimal child-cancellation identities,
not inner calls/results or an interpreter checkpoint. Signal consumption and
ordinary child submissions have their own durable records. Recovery cancels owned
work; it does not resume JavaScript, recreate children or resubmit work. Partial
effects remain. Pi Durable's journal/reconstruction design is a separate scope,
not something to add to make Code Mode more likely to be selected.

## Which H gaps are small adapters and which are new systems?

These are candidate slices, **not approved implementation scope**. Prefer one
concrete workflow and honest evidence over matching Roam's function count.

| Candidate | Existing H foundation | Missing contract/product work | Why a user might choose it |
| --- | --- | --- | --- |
| Installed documentation lookup | Repository docs, authorized catalogue and extension metadata. | Bounded allowlisted doc IDs, version/source indication, section/paging support; no arbitrary file-path reader disguised as docs. | “Explain what this installation can do” with current evidence. Relatively small first script-only utility. |
| Review-thread tools | Existing file/Git review and user comments delivered as input. | Stable thread IDs, author/state semantics, agent reply/resolve commands and corresponding UI persistence. | Close the review feedback loop without losing the connection to code. A narrow product extension, not a general app framework. |
| Structured helper results | Existing child sessions, submission IDs and wait/start/await. | Optional schema validation/repair policy and bounded result projection; avoid confusing valid JSON with a correct finding. | Collect comparable findings from several reviewers. Existing orchestration, stronger result contract. |
| General question/request | Existing owner authentication, approvals, commands and durable records. | One explicit question/reply lifecycle with idempotency and cancel/restart semantics; no generic elevation/RBAC requirement for an owner-only question. | Answer a clear choice in the UI while the agent does other work. |
| One shared artifact | Existing web panes and session storage infrastructure. | Choose a document **or** widget; define a sole data owner, permissions, concurrent edits, callback attribution and rendering safety. | Co-edit a plan or use an agent-created checklist. This is new shared app state, not just an adapter. |
| Native MCP | Existing CLI experiment and documented proposal. | Owner-managed transports/auth, lifecycle, grants, bounded schemas/results and ambiguous-effect handling. | Bring a genuinely missing service into the catalogue. Do not add a dozen fictitious built-in integrations. |
| Shared terminal / preview | Existing shell and remote environments. | PTY/process ownership, reconnectable UI and input permissions; separately, tunnel/carrier auth and public-exposure policy. | Use the agent's running app or interactive program directly. Requires infrastructure beyond `exec.bash`. |
| Plugin apply / sharing / broad Things model | Trusted startup extension seams and owner-only app. | Live-code repair/versioning, multi-principal authorization or a general application data model, respectively. | Large possible product gains, but separate architectural/security projects; not prerequisites for the smaller slices. |

## Bounded follow-up order

1. **Guidance and user choice now:** implement the linked prompt, retain `on` as
   the default, test `only` and explain direct-control exceptions. Fake providers
   verify what is offered and persisted; they cannot measure real model preference.
2. **One useful capability next:** choose a concrete missing workflow, then add
   its authorized typed adapter through existing boundaries. If it requires MCP
   or application state, follow that feature's transport/ownership design first.
   Do not invent a generic Things framework or arbitrary proxy.
3. **Evaluate the whole task:** compare mixed and exclusive exposure on batching,
   dependent calls and output filtering. Count discovery, source, results, retries,
   latency and correctness, not just the top-level tool count. Any paid evaluation
   needs separate approval. More Code Mode calls alone are not success.
4. **Keep wider projects separate:** app UI/state, sharing/RBAC, durable replay
   and high-cardinality integrations need their own acceptance and failure tests.

## Evidence method and pinned source register

This expansion inspected upstream source and plugin READMEs at the immutable pin,
including the tool definitions and worker/harness paths that register them. It
also checked H's [current roadmap](../../docs/roadmap.md),
[Code Mode contract](../../docs/architecture/code-mode.md), and
[subagent contract](../../docs/architecture/subagents.md) for overlap. No upstream
code was executed, no providers/services authenticated, no paid model calls made,
and no runtime/performance/security or recovery guarantee independently certified.
The custom-app examples rely on the separately labelled December 21 recordings.

**Source disagreements matter:** the pinned sessions README's agent section
says a creator is Admin, while its introductory section and the session tool's
[`MAKER_NOTE`][maker-note] say an agent receives no maker role. This document follows the tool implementation.
Some older cross-plugin prose also calls A2A planned, whereas the dedicated A2A
worker registers its tools at this pin. Do not use an isolated README sentence or
an older demo's dotted namespace spelling as an exact current tool contract.

Every row below links a human-readable contract and actual registration/definition
code. All upstream links in this register use the same pin. It is a navigation aid,
not a claim that every internal export in these files is exposed as an agent tool.

| Capability | Contract / user behavior | Tool or registration evidence |
| --- | --- | --- |
| Script-only exposure | [CodeModeTool contract][tool-contract] | [Default `deferred`/`callers` installation][exposure] |
| Documents | [README][documents] | [Worker/tool definitions][documents-code] |
| Widgets | [README][widgets] | [Worker/tool definitions][widgets-code]; [browser bridge—not tools][widget-browser] |
| Canvas | [README][canvas] | [Worker/tool definitions][canvas-code] |
| Review threads | [README][review] | [Four tool definitions][review-code]; [worker][review-worker] |
| Subagents | [README][subagents] | [Tool definitions][subagents-code]; [worker][subagents-worker]; [empty-allowlist reply exception][reply-exception] |
| Agent-to-agent | [README][a2a] | [Tool definitions][a2a-code]; [worker][a2a-worker]; [initiation policy][a2a-rules] |
| Human requests | [Harness guide][places] | [Question/setup/elevation definitions][requests] |
| Sessions/defaults | [README][sessions] | [Session tools][sessions-code]; [defaults and registration][session-defaults] |
| Places/open/sharing | [Harness guide][places] | [Workspace inventory][places-code]; [open][open-tool]; [share][sharing]; [invites][invites] |
| MCP | [README][mcp] | [Dynamic tools and registrations][mcp-code]; [management tools][mcp-management] |
| Image/classifier models | [README][models] | [Calls][models-code]; [guarded registration][models-worker]; [Roam `models: false` global][models-global] |
| Interactive terminals | [README][terminals] | [Tool definitions][terminals-code]; [worker][terminals-worker] |
| Port forwards | [README][ports] | [Tool definitions][ports-code]; [worker][ports-worker] |
| Context/history | [README][context-tools] | [Search/read][context-code]; [worker][context-worker]; [direct-only handoff][handoff] |
| Documentation | [README][docs-tools] | [List/read][docs-code]; [worker][docs-worker] |
| Prompt configuration | [README][prompt-tools] | [Tool definitions/registration][prompt-code] |
| Plugin lifecycle | [README][plugins] | [Registered names][plugin-names]; [worker/tool definitions][plugins-code] |
| Mentions | [README: no tools][mentions] | Input-expansion companion, excluded from tool count. |

[exposure]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/harness/installed-tool.ts#L31-L39
[tool-contract]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/harness/harness-part.ts#L90-L118
[documents]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/markdown-documents/README.md
[documents-code]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/markdown-documents/worker.ts#L49-L195
[widgets]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/html-widgets/README.md
[widgets-code]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/html-widgets/worker.ts#L65-L350
[widget-browser]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/html-widgets/frame.ts#L59-L173
[canvas]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/canvas/README.md
[canvas-code]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/canvas/worker.ts#L61-L259
[review]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/vcs/README.md
[review-code]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/vcs/tools.ts#L26-L158
[review-worker]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/vcs/worker.ts
[subagents]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/subagents/README.md
[subagents-code]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/subagents/tool.ts#L98-L257
[subagents-worker]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/subagents/worker.ts#L53-L74
[a2a]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/agent-to-agent/README.md
[a2a-code]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/agent-to-agent/tools.ts#L72-L177
[a2a-worker]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/agent-to-agent/worker.ts#L32-L41
[requests]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/harness/request-tools.ts#L37-L205
[places]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/harness/README.md#L64-L154
[places-code]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/harness/agent-tools.ts#L204-L318
[open-tool]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/harness/open-tool.ts#L30-L51
[sharing]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/harness/share-tools.ts#L133-L396
[invites]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/harness/invite-tools.ts
[sessions]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/sessions/README.md
[sessions-code]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/sessions/session-tools.ts#L87-L295
[session-defaults]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/sessions/tools.ts#L80-L196
[maker-note]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/harness/agent-make.ts#L36-L38
[mcp]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/mcp/README.md
[mcp-code]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/mcp/worker.ts#L68-L142
[mcp-management]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/mcp/agent-tools.ts#L107-L242
[models]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/model-tools/README.md
[models-code]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/model-tools/model-calls.ts#L80-L256
[models-worker]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/model-tools/worker.ts#L43-L95
[models-global]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/harness/codemode.ts#L33-L52
[terminals]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/terminals/README.md
[terminals-code]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/terminals/tools.ts
[terminals-worker]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/terminals/worker.ts#L13-L35
[ports]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/ports/README.md
[ports-code]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/ports/agent-tools.ts#L54-L132
[ports-worker]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/ports/worker.ts#L24-L58
[context-tools]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/context/README.md
[context-code]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/context/history-tools.ts
[context-worker]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/context/worker.ts#L34-L95
[handoff]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/context/handoff.ts#L8-L34
[docs-tools]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/docs/README.md
[docs-code]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/docs/docs-tools.ts#L23-L91
[docs-worker]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/docs/worker.ts
[prompt-tools]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/prompt/README.md
[prompt-code]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/prompt/agent-tools.ts#L61-L87
[plugins]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/control/README.md
[plugins-code]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/control/worker.ts
[plugin-names]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/control/tool-names.ts
[mentions]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/mentions/README.md#L28-L54

[a2a-rules]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/agent-to-agent/rules.ts#L72-L85
[reply-exception]: https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/harness/tool-allowlist.ts#L43-L55
