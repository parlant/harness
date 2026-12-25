# Pi Roam Plugin Walkthrough — Armin Ronacher (`@pidotdev`)

- **Video URL:** https://www.youtube.com/watch?v=_4m0BP7sQRQ
- **Title:** Pi Roam Plugin Walkthrough
- **Speaker:** Armin Ronacher (`@mitsuhiko`, Earendil Works)
- **Channel:** Pi (`https://www.youtube.com/@pidotdev`)
- **Date:** 2026-12-21
- **Duration:** 00:11:55 (715 seconds)
- **Audio SHA-256 (`audio.webm`, format `251-7`):** `89a1014adf50d7bd705ad4aa8a0b02fa7874621297c3fb2217502244b3857b54`
- **Transcription Tool:** `sayneat --transcribe --language en` (local `sherpa-onnx` Whisper Turbo, 29 speech windows)

> **Video Description:**
> This video shows how to extend Pi Roam with custom plugins.
>
> Pi Website: https://pi.dev/
> Pi on GitHub: https://github.com/earendil-works/pi

---

## Part 1: Edited Study Transcript (Technical Terms Normalized)

Bracketed timestamps correspond to the `sayneat` speech windows in Part 2. Technical terms mangled by raw phonetic ASR (such as *Pi Roam*, *Mistral 5 Flash*, *Radius*, *`/Users/mitsuhiko/Development/kanban-demo/snake.html`*, and *Kanban board*) are normalized inline for readability; the unmodified `sayneat` ASR output follows in Part 2.

### Built-In vs. User Plugins, Contributed "Things," and Sidebar Apps (`00:00:00` – `00:01:14`)

**[00:00:00]** Welcome to this short video on Pi Roam's plugin system. In Pi Roam, you can build custom plugins or install plugins from others, and in fact, most of Pi Roam is built with plugins as well. When you go into the global settings, there is a section on **Plugins** [under `This Pi · owners only`], where you can see some plugins that I built (`Yours`) as well as some plugins that ship out of the box (`Earendil`). **[00:00:26]** You can disable or enable individual plugins unless they are dependencies of other plugins.

Plugins themselves contribute **Things** into the system. For instance, here in global settings, all of these items come from individual plugins: the core harness contributes agent tools (`Agent to agent`, `Code mode`, `Coding tools`, `Context tools`, `Docs`, `Model tools`, `Places and things`, `Plugin tools`, `Port forwards`, `Review tools`, `Subagents`, `Terminal tools`), plugins contribute model providers, and MCP support itself (`MCP server`, `mcp.json`) is a plugin. **[00:00:53]** Plugins can also contribute user interfaces—either settings pages, items within sessions, or apps in the sidebar, so not just sessions live in the sidebar. For example, I built a plugin (`3D Printing`) that talks to my Bambu Lab 3D printer, and I built a plugin (`Plants`) where I manage all of the plants in my household, with its own sidebar app (`Today`, `Plants · 32`, `Log`) alongside regular chat sessions.

### Session Widgets & Multiplayer Identity Attribution (`00:01:14` – `00:03:45`)

**[00:01:14]** Before we look at full plugins, let's look at the smaller little cousin of a plugin: **widgets**. Let's use **Mistral** [`Mistral 5 Flash (Radius)`] today and ask it: *"Build me a little widget that just says hello world."*

What are widgets? **[00:01:36]** Widgets are kind of like throwaway HTML pages—often built for a single session, though they can also be exposed more broadly—that render in a side pane right next to the conversation (`Hello, world! 👋`). Widgets can also talk back into the session and to the agent. Let's ask it: *"Please add two buttons, one yes, one no [typed `one now`], and they should send a message back into the session."* **[00:02:03]** Because I typed `"now"` instead of `"no"`, it builds Version 2 of the `Hello World` widget with **Yes** and **Now** buttons and wires them up. When I click **Yes**, it injects a structured widget message (`<> Hello World Version 2: "Yes"`) back into the transcript as a message from me, and the agent responds: *"Got it — you clicked Yes."*

**[00:02:30]** Widgets are also **multiplayer-aware**. If I share this session via **Share by link** (`Create a link`) and open the resulting `radius.earendil.com` URL in a Safari private window without even logging into an account, **[00:02:55]** I can join the shared session as a guest named `Max`. Max sees the same transcript, opens the `Hello World` widget pane, and clicks **Yes**. **[00:03:21]** Notice what happens in the transcript: the agent replies *"Got it — `@Max` clicked Yes."* And when I switch back to my main Pi Roam window (`Mitsuhiko`, where the composer now shows `2 with access`) and click **Now**, the agent replies *"Got it — `@Mitsuhiko` clicked Now."* Widget interactions carry participant identity, so the agent knows which human in a multiplayer session triggered the UI event.

### Authoring a Workspace Kanban Plugin Live Inside Pi Roam (`00:03:45` – `00:05:28`)

**[00:03:45]** That's widgets, which are deliberately simple. What we want to do next is build a real **plugin** right into our running Pi Roam instance. **[00:04:14]** Still using `Mistral 5 Flash`, I open a new session (`Work without a project`) and prompt Pi:

> *"Please let's build a plugin right into our pi-roam instance that represents a little kanban board as a thing I can add to a workspace. It has three columns: backlog, work, done. When we move an item with drag/drop from backlog to work, a new session should start working on it; when it's done it moves into done and commits. Note that we do not want to deal with worktrees or sandboxes or whatever to keep it simple. Let's discuss what we need to do."*

**[00:05:28]** Let's kick that off so the agent inspects Pi Roam's plugin APIs and drafts a design proposal first.

### Preparing a Target Workspace (`Kanban Demo` & `snake.html`) (`00:05:28` – `00:08:01`)

While the plugin-design session thinks, let's create a project workspace to test the Kanban board on. I create a new workspace in Global named **Kanban Demo**, pointed at `~/Development/kanban-demo` on `This device` (`saratoga`), **[00:05:54]** and configure its workspace session defaults to use `Mistral 5 Flash (Radius)`.

**[00:06:22]** Inside `Kanban Demo`, I start a session: *"Please build me a single HTML file snake game and commit it to a new git repo."* **[00:06:46]** The agent checks the folder, writes `snake.html` (around 360 lines with canvas rendering, keyboard controls, score tracking, pause/restart), runs a syntax check on the inline script, initializes the Git repository, and makes the initial commit. **[00:07:09]** Because Pi Roam does not have an embedded browser preview today, **[00:07:35]** I open `file:///Users/mitsuhiko/Development/kanban-demo/snake.html` directly in Safari behind the Pi Roam window and test a quick round of Snake.

### Clarifying Commit Ownership & Applying the Plugin (`00:08:01` – `00:09:58`)

**[00:08:01]** Switching back to the **Kanban plugin design** session, the agent has outlined a clean three-part architecture:
1. A native workspace view showing **Backlog**, **Work**, and **Done** columns with live-persisted cards (holding an optional session link, commit hash, and error info).
2. A server-side `startCard` operation when moving `Backlog → Work` that guards against duplicate starts, creates a child session in the board's workspace inheriting its folder and session defaults, records the session ID on the card, and dispatches an initial assignment via `SessionControl`.
3. A `Work → Done` completion flow using a plugin-provided `completeCard` tool—asking whether the plugin itself should run `git add`/commits or whether the spawned agent should commit its own intended files before calling `completeCard`.

**[00:08:26]** I reply: *"The agent should do the commits. Please implement."* The agent writes the plugin, compiles/applies it into the running Pi Roam instance, and even creates a test board to verify its own work.

**[00:08:47]** Now inside the `Kanban Demo` project folder in the sidebar, a `+ Kanban board` item appears. Opening it shows an `Add card` form (`Title` + `Instructions for the agent`) above the **Backlog**, **Work**, and **Done** columns (with the rule: *"One card can be in Work at a time. The agent commits its own changes before completing the card."*). **[00:09:11]** The model slightly misunderstood drag-and-drop and rendered explicit action buttons (`Start`, `Edit`, `Remove`, reorder arrows) on each card instead, which works fine for the demo. I add a card titled **Change colors** (*"Change the colors of the snake game. Background color to red"*) and click **Start**.

**[00:09:36]** Moving the card into **Work** immediately spawns a new child session (`Change snake game ...`) in the `Kanban Demo` workspace and displays an `Open session` link right on the card. Once the session finishes and commits, reloading `snake.html` in Safari reveals a bright red page background (*"Oh my god, it looks horrifying"*).

### Second Card Iteration, `<kanban-assignment>`, and Tool Callbacks (`00:09:58` – `00:11:55`)

**[00:09:58]** Notice that the card form we generated doesn't support pasting screenshots yet—we could easily ask Pi to add image attachments to the plugin—so instead I create a second card titled **Tweaking** with instructions *"Please make the colors really nice."* and click **Start**.

**[00:10:23]** Clicking `Open session` on the active card jumps straight into the spawned session (`Tweaking — Snake c...`), where we can see the structured prompt payload injected by `SessionControl`:

```xml
<kanban-assignment board="01a298e2-b88f-776b-a73b-c481ff849d22" card="01a298e3-e5c1-776b-a73b-c56a18b18579">
<title>Tweaking</title>
<instructions>Please make the colors really nice.</instructions>
</kanban-assignment>

Implement the instructions and run the appropriate checks.
```

**[00:10:48]** Watching the child agent work: it inspects `snake.html`, replaces the harsh red background with a midnight-and-teal palette (centralized in CSS variables with coral food and checked contrast ratios), validates the HTML/JS and `git diff`, commits only that card's changes, and calls the plugin's custom Kanban completion tool to report the commit hash back to the board.

**[00:11:12]** Returning to the **Kanban board** item in the sidebar, **Work** is empty and **Done** now lists both completed cards—**Change colors** (`Commit: 8df527ec100968c8c8fdb886057746eaafea0755`) and **Tweaking** (`Commit: 4bbe817b34bf27c4fcbac0fdad111918e196b482`)—each retaining its `Open session` link. Reloading Safari shows the redesigned dark-teal Snake UI.

**[00:11:35]** That's a simple end-to-end example of building custom workflows inside Pi Roam that completely orchestrate agents. Building and sharing plugins is still very much work in progress, already super fun to play with, and we'd love your feedback on where to take it next.

---

## Key Visual, UI & Plugin Architecture Details

- **Desktop host & runtime topology (`00:00:22` – `00:00:46`):**
  - Native macOS **Pi Roam** window connected to host `saratoga` (green status dot in top-left pill; user `Mitsuhiko` in top-right).
  - Left sidebar mixes project folders (`3D Models`, `Pi`, `Plants`, `Radius`), custom sidebar apps contributed by plugins (e.g., `🌱 Plants` with `Today 4`, `Plants · 32`, `Log`, and `Kanban board`), regular sessions, and `Archive`.
  - Session status bar displays active model & provider (`Claude Opus 5.5 (Radius)` or `Mistral 5 Flash (Radius)`), thinking effort (`medium`), execution-target icon, context-window meter (e.g., `12.6K/1M`), cache-hit ratio (`CH 98%`), and cumulative session cost (`<$0.01`, `$0.03`).
- **Global Settings -> Plugins (`This Pi · owners only`, `00:00:32` – `00:00:37`):**
  - Tracks atomic plugin transactions (`Plugins — No changes pending`, `Last apply: #200 · Dec 21 at 2:16 PM`, `+ Add plugin`, `Plugin updates` / `Check automatically`).
  - **`Yours` (user-authored plugins on Armin's instance):**
    - `3D Printing` — *"3D modelling and printing for a Bambu Lab printer, together in a session: parametric models with a live 3D view and sliders, slicing with Bambu Studio, and the printer's live status."*
    - `Discord` — *"Connects a workspace to a Discord server: each allowed channel becomes a session whose agent reads the channel's messages and answers there."*
    - `Plants` — *"A household's plants, cared for together by people and agents: every plant, its photos, its care schedule and an append-only log of everything done to it, with care profiles from public plant databases (GBIF) and the agent's knowledge."*
    - `Sidechat` — *"Ask about a session's conversation on the side while its agent keeps working: a throwaway fork with read-only tools, in a pane beside the transcript."*
  - **`Earendil` (first-party plugins shipped with Pi Roam):**
    - `Agent harness` (*"The agent's runtime on a session's worker: the kinds' tools and parts, and the agents' things tools."*), `Agent to agent` (*"A session's main agent messages, asks and stops other sessions' agents in its network, and replies to those that wrote to it."*), `Backup` (*"Always on: backups need it"* — toggle locked on), `Build your Pi`, `Canvas` (*"Shared boards people and agents sketch on together, live, with everyone's cursors."*), plus `Coding`, `MCP`, model providers, etc.
- **Contributed "Things" in Global Settings (`00:00:42` – `00:00:46`):**
  - `Agent tools` (`Agent to agent`, `Code mode`, `Coding tools`, `Context tools`, `Docs`, `Model tools`, `Places and things`, `Plugin tools`, `Port forwards`, `Review tools`, `Subagents`, `Terminal tools`), `AGENTS.md files`, `Backup`, `Instructions`, `MCP server (3)`, `mcp.json`, `Model provider (3)`, `Prompt templates`, `Public address`, `Radius`, `Session defaults`, `Skills`, `This device`, `Vault`, plus owner-only `Plugins`, `Policy`, `All people`.
- **Multiplayer widgets & `radius.earendil.com` relay (`00:01:51` – `00:04:05`):**
  - Widgets are versioned (`< Version 2 >`) side-pane HTML views attached to a session (`Chat` + `Hello World` tab bar).
  - Guest links route through `radius.earendil.com`; unauthenticated guests pick a display name (`Max`), see a scoped sidebar (`Hello World Widget` + `Archive`) and multiplayer composer (`Message the people here... @Pi asks Pi`), and widget callbacks attribute the exact clicking user (`@Max` vs. `@Mitsuhiko`).
- **Kanban plugin orchestration APIs (`00:08:12` – `00:11:24`):**
  - Server-side `startCard` creates a child session in the board's workspace inheriting folder (`~/Development/kanban-demo`) and model defaults (`Mistral 5 Flash`), records the session ID on the card, and sends an XML `<kanban-assignment board="..." card="...">` prompt via `SessionControl`.
  - Child sessions receive a plugin-contributed `completeCard` tool that moves the card from **Work** to **Done** and records the Git commit SHA (`8df527ec...`, `4bbe817b...`) alongside the persistent `Open session` link.

---

## Part 2: Raw `sayneat` ASR Segment Log (`whisper`)

Verbatim segment output from `sayneat --transcribe --language en --transcript-format markdown`:

**[00:00:00] Speaker:** I want to show you how plugins work in Pyroam and what you can do with them and find it interesting. So before we get started, I've prepared something here so I will just quickly archive those away. The first thing I want to show you is just the relationship of plugins with the Pyroam instance. So when you go to the global settings,

**[00:00:26] Speaker:** all the way down here, you see the list of plugins and you can see I have a few on my own and a bunch of built-in ones. And you can turn them all off. And these plugins are contributing things into the instance. So for instance, the core will contribute agent tools. It might contribute things like model providers, even the MCP support in itself is a plugin. So plugins contribute things and things are either just settings.

**[00:00:53] Speaker:** which is what shows up here. But things can also be stuff that is added to a session or the sidebars. So for instance, my 3D printer shows up here. I have a little plant management app. I have another demo where I show how this works. So it's not just sessions that show up here. It can also be these things. And so before we get started on building a plugin,

**[00:01:14] Speaker:** I also want to show you what widgets are. So widgets are basically a smaller little cousin of a plugin. So you can for instance say like, "Build me a little..." Let's use Mistral here for good measure. "Build me a little widget into the..." Yeah, "Build me a little widget that just says hello world."

**[00:01:36] Speaker:** And I think it's good to show the widgets first because they show you a little bit how the system operates. So a widget is basically just a little HTML page that shows up on the site. And it is in a way a more throwaway kind of thing, right? So we have a widget here, just says "Hello world", but please add two buttons, one yes, one no, and they should send a message back into the agent.

**[00:02:03] Speaker:** into the session, let's say. And so this will now be a small little change here. And when you interact with it, you can send a message back into the agent. So we do yes, you can see a yes was sent. If I click no, I wrote now, I guess it took me very literal.

**[00:02:30] Speaker:** Yeah. Okay, anyways, you see I clicked them, stuff happened. And so this is one of the first things that is worthwhile understanding is that you don't even have to necessarily build a plugin, you can also build widgets and the widgets can interact with this. And they also multiplayer aware. So if I take this here and I share this quickly, share by link, create a link, I copy this quickly.

**[00:02:55] Speaker:** And let me quickly go to Safari and I join this link just without an account for now. I'm now a second person in this session. Unfortunately, I have to do this differently. I have to do new private window because otherwise I'm logged in. So I joined this as a second person and say, "My name is Max." Then I can also open this widget here.

**[00:03:21] Speaker:** "Hello world" and also can click this and got it, Max clicked yes. So it understands who is doing this because the person that interacts with the widget is in fact the sender of that message. So that's one thing that you should keep in mind is we basically have a multiplayer with the widgets as well.

**[00:03:45] Speaker:** So widgets are a good way to get very simple forms of automation going that require interaction between the agent, but mostly within the context of a session. It's very unlikely they're going to put a widget on a workspace. But maybe you want to have reusable things, right? So what I want to build in this demo is a little Kanban board where interacting with the Kanban board basically orchestrates a little army of agents.

**[00:04:14] Speaker:** So how would we do this? Well, we can start out here and say, please let's build a plugin right into, let's also use Mistral, I want to see if it should also work here. Let's build a plugin right into our Pyroam instance that

**[00:04:35] Speaker:** represents a little can then board as a thing I can add to a workspace. It has two three columns, backlog, work done. When we move an item with drag drop from backlog to work, a new session should start working on it.

**[00:05:01] Speaker:** When it's done, it moves it into done and commits. Note that we do not want to deal with work trees or sandboxes or whatever here to keep it simple. Let's discuss what we need to do. So let's figure this out. Let's see if it is able to do this.

**[00:05:28] Speaker:** And while it's doing that, let's create a little project here. So we create a new project. Let's pick a folder, let's put it into development, Kanban demo. Let's call this Kanban demo. And we're just going to set this here. Actually, let me quickly, I want to set the session defaults here to be...

**[00:05:54] Speaker:** Okay, so here we have a Kanban never. And the goal here will be to place our Kanban board here, so that when we interact with an agent here, we're building something out. But let's start a very basic session here. Let's build a little HTML based Tetris game, or as to a snake game. Single file.

**[00:06:22] Speaker:** Let's let it do that and then and also initialize a git repo and commit it. So let's let it do that and in the meantime we quickly check if it's going to figure this out.

**[00:06:46] Speaker:** Let's wait until it's done.

**[00:07:09] Speaker:** So in the meantime, we have a snake game here. One thing that's important is that today we don't yet have a way to open this in the browser. So there's no browser today. So I will quickly open this here instead. Users. So we call development Kanban demo should

**[00:07:35] Speaker:** Oops, I guess here. I don't know how Safari works. Users_mutsu_equal_development_canban_demo_dev_snake.shamana. Yeah, open this, I guess. Okay, so if a little snake came here, that's what we're going to work with for now.

**[00:08:01] Speaker:** So we have a proposal here for the Kanban board, backless.session. I'm not going to look now what it's doing. Should it plug in self run git add or should the agent do the comments?

**[00:08:26] Speaker:** And let's have it built this out.

**[00:08:47] Speaker:** Okay, let's see. It should have created a Kanban for me already, but it's still verifying something. So let's see if we see our Kanban board here. I think it sort of misunderstood a little bit, the assignment.

**[00:09:11] Speaker:** but we have it here. So I should be able to add something here. Let's say there's the game right now. So let's say change the colors of the snake game background color to red. It was reloaded it while I was doing stuff. Change colors. Right so we have a card here and the idea is that if you click start, it starts a new session here.

**[00:09:36] Speaker:** it automatically gets the instruction from the Kanban board. And we should be able to just watch it here. So put it here into work. It has a link to go to the session. And it's done. So theoretically, if we reload this... Oh my god, it looks horrifying.

**[00:09:58] Speaker:** Let's take a picture. See if I can, I can't upload a picture here. But we could build this out, right? It's like, please make the colors really nice. Tweaking. Add the cart, go to start. And we see how it's doing the work here.

**[00:10:23] Speaker:** And then eventually should go to done. And we can see how it uses tools to then go back. So it's done here, but at the end it also, I believe has done a commit. No, it hasn't done it yet. It's still doing work here.

**[00:10:48] Speaker:** I guess it has committed. Well, I guess it didn't make it super pretty, but it did do some changes here. And our board should update in a second.

**[00:11:12] Speaker:** I guess it's still verifying something. And it updated the Canva board again. So this is a very simple example of how you can build your own workflows that completely orchestrate agents.

**[00:11:35] Speaker:** And so if you have ideas of what you want to express with it, you have pretty significant freedom. The last thing I want to say here is that this entire experience of building and sharing plugins is also very much work in progress. But I think it's already pretty fun to play with and we'd love to get your feedback.
