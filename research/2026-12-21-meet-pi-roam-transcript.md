# Meet Pi Roam — Armin Ronacher (`@pidotdev`)

- **Video URL:** https://www.youtube.com/watch?v=X0r7XASi8yw
- **Title:** Meet Pi Roam
- **Speaker:** Armin Ronacher (`@mitsuhiko`, Earendil Works)
- **Channel:** Pi (`https://www.youtube.com/@pidotdev`)
- **Date:** 2026-12-21
- **Duration:** 00:18:44 (1124 seconds)
- **Audio SHA-256 (`audio.webm`, format `251-7`):** `9014a8005c15bc3a7b8cb22090aae50a4281272ec4d08fef5bd63a7d76735de5`
- **Transcription Tool:** `sayneat --transcribe --language en` (local `sherpa-onnx` Whisper Turbo, 46 speech windows)

> **Video Description:**
> An introduction to Pi Roam.
>
> Pi Website: https://pi.dev/
> Pi on GitHub: https://github.com/earendil-works/pi

---

## Part 1: Edited Study Transcript (Technical Terms Normalized)

Bracketed timestamps correspond to the `sayneat` speech windows in Part 2. Technical terms mangled by raw phonetic ASR (such as *Earendil*, *Pi Roam*, *Pi Durable*, *agentic library*, *Radius*, *Tic-Tac-Toe*, *`.pi` folder*, *Planta*, and *DeepSeek*) are normalized inline for readability; the unmodified `sayneat` ASR output follows in Part 2.

### Introduction: Pi Roam on Top of Pi Durable (`00:00:00` – `00:01:39`)

**[00:00:00]** Hello, hello. My name is Armin, I'm from Earendil, and today I want to demo **Pi Roam**, which I think is quite cool and we would love to get your thoughts on. What is Pi Roam? Pi Roam is a bunch of things, but most importantly it is an application sitting on top of **Pi Durable**—our agentic library **[00:00:27]** that takes the same ideas Pi had in the terminal (a self-aware, self-extensible harness) and brings them into an environment that is much friendlier and much more capable, including for non-engineers.

**[00:00:54]** Here is my daily-driver Pi Roam instance [running on `saratoga`]. If I ask it *"hi who are you?"*, it is sufficiently self-aware—regardless of the underlying model—to inspect its own environment and explain what it can do. **[00:01:16]** Notice that it already knows about the structure of this running process: it lists coding and shell tools, my installed plugins (a household garden / plant care schedule, a Bambu Lab 3D printer and OpenSCAD models, Discord, canvases, documents, and HTML widgets), connected MCP services (Linear, Sentry, and web search through Radius), and Pi's own session, subagent, model, and plugin-authoring capabilities—and it automatically renames the session `"Hello & introductions"`.

### Inspecting Pi Durable Internals via `Session Info` (`00:01:39` – `00:02:52`)

**[00:01:39]** First, you can see directly that Pi Roam sits on top of Pi Durable by opening the **Session Info** inspector pane (`Overview`, `Trace`, `Prompt`, `Context`, `Tasks`, `Data`). That view might look busy if you aren't familiar with Pi Durable yet, **[00:02:02]** but you can step through every turn: inspect what ran, see all the system prompt entries, active tools, and callable scripts (`Offered to the model: codemode, handoff, read, write, edit, bash`, plus `615` functions `Callable from scripts`), inspect live tasks and the scheduler, and browse the durable documents stored with the session (`pi.agent`, `pi.live`, `pi.inbox`, `pi.usage`, conversation records, and typed entries). **[00:02:27]** Most importantly, because all of this state lives in Pi Durable, the agent itself can build on top of it and support interactions that aren't possible in classic terminal Pi.

### Multiplayer Widgets: Shared Tic-Tac-Toe with Humans and Agents (`00:02:52` – `00:05:18`)

To show that, let's prompt Pi: *"build me a little tic tac toe game in a widget that i can play with another person in the session."* **[00:02:52]** A widget is an interactive side-pane view next to the chat. While the agent builds it, I click **Share** -> **Invite to Hello & introductions** -> **Create link**, copy the invite URL, **[00:03:19]** and open it off-screen in a second browser without installing any desktop app, joining the session as **Peter**.

**[00:03:40]** Inside the **Tic Tac Toe** widget (`Version 2`, showing `Here now: Mitsuhiko, Peter`), I take seat `X` (`Mitsuhiko`) and Peter takes seat `O`. I place `X` in the center, and Peter places `O` on the right edge. Because this is a multiplayer widget visible to both humans and the session's agent, I can ask in chat: *"please play a turn for me."* The agent knows *who* sent that message (`Mitsuhiko`), places my `X` in the top-left corner, and explains the fork strategy. **[00:04:05]** We're using `Claude Opus 5.5` here—maybe a bit slow and overkill for Tic-Tac-Toe—and now from the other browser tab, Peter types *"now play one for me."* Knowing the sender is `Peter`, the agent places `O` in the bottom-right corner to block my diagonal threat (while candidly telling Peter his opening edge move already lost the game).

**[00:04:26]** Having Peter join straight from a web browser via a share link without installing an application makes it effortless to bring anyone into a live session—and you can also grant permanent access via **Radius** accounts. **[00:04:55]** At its core, Pi Roam is a web/desktop application where plugins can live **both in the UI and inside the harness**.

### Everything Is a Plugin: "Places," "Things," and Code Mode (`00:05:18` – `00:08:33`)

**[00:05:18]** How does this relate to classic Pi, which is minimal and simplistic, whereas Pi Roam looks like a wild everything-app? **[00:05:39]** The key is that **everything contributed to a Pi Roam installation is a plugin**. In **Settings -> Plugins**, you can toggle almost any capability on or off, strip Pi Roam down to the bare bones, or rebuild it into something completely different. **[00:06:05]** For example, right now **Home** just drops into the Coding app. If I go to Plugins and toggle on the built-in **Build your Pi** onboarding plugin, returning to Home immediately launches the guided onboarding tour (*"Craft anything, with anyone, anywhere — Your Pi is made of things... Things live in places, and Global is your first."*).

**[00:06:32]** Plugins contribute what we call **Things** into **Places** (such as `Global`, a project workspace, or a session). Opening **Global** settings shows all the Things configured at the root of my instance: **[00:06:57]** `MCP server (3)` and `mcp.json`, `Model provider (3)`, `Prompt templates` (loaded from your `.pi` folder), `AGENTS.md files`, `Skills`, `Radius`, `This device`, `Vault`, `Backup`, and `Agent tools (12)`. **[00:07:19]** Under `Agent tools`, you have the standard `Coding tools` (`read`, `write`, `edit`, `bash`) and **`Code mode`**. If you turn off `Code mode`, code mode disappears—and in fact **almost every non-core tool in Pi Roam is exposed exclusively through Code mode** rather than flooding the model's top-level tool schema (over 600 script-callable functions).

**[00:07:44]** For example, if I start a new session and ask *"make a picture of a puppy"*, the agent discovers via Code mode that image-generation functions exist (`pi-ai` / `gemini-3-pro-image`), writes a tiny script in Code mode to invoke them, **[00:08:08]** and renders the generated puppy image right into the session while I move on to other tasks.

### Domain Plugins Beyond Coding #1: Live 3D Printer & Parametric OpenSCAD (`00:08:33` – `00:12:00`)

**[00:08:33]** We're building Pi Roam inside Pi Roam, so you already expect it to write code. What's more interesting is what happens beyond coding. Using just the coding tools inside Pi Roam, I built myself a **3D Printing** plugin for my Bambu Lab printer (**Big Toasty**). Clicking `3D Printer` in the sidebar opens a live status dashboard (`Finished`, `100% · Layer 224 of 224`, nozzle/bed temperatures, loaded AMS filaments `A1–A4`, and a `Light: On` button).

**[00:08:58]** Because it's a full plugin—contributing both UI and harness tools—I can open a chat session and ask: *"is the light in the 3d printer on?"* The agent queries the printer Thing, reports *"Yes, the chamber light on Big Toasty is on"*, and when I reply *"turn it off"*, **[00:09:25]** we watch the physical printer's chamber light switch off live in the dashboard. (It finished printing right before I started recording, otherwise you'd see the live camera feed too.)

**[00:09:53]** Modern frontier models are surprisingly good at parametric 3D modeling, so my 3D Printing plugin also contributes interactive **OpenSCAD model views** alongside the chat. In an earlier **Penguin 3D model** session, the agent generated a Christmas-hat penguin and exposed live parameter sliders (`SIZE`, `plumpness`, `POSE`, `flipper_angle`, `head_tilt`, `eye_size`, `beak_length`, `Wear a Christmas hat`) right next to the interactive 3D viewport—and when I drag five sliders without touching any code and ask *"what did i change?"*, the agent diffs the slider state (`Before` vs. `Now`) and summarizes the exact dimensional impact (`40 x 43 x 69 mm`, plus slicer filament/support warnings for Bambu Studio). **[00:10:19]** Switching to a **Knitted koala** session, I can either drag sliders myself or ask *"please change the color of the head to something more festive"*, **[00:10:42]** and the agent updates the 3D model's head color to green. I can share that session with my child so we collaborate with the agent together. **[00:11:09]** **[00:11:35]** Anyone who joins the session sees the exact same 3D viewport and live sliders in real time.

### Domain Plugins Beyond Coding #2: Household `Plants` App & Structured Data (`00:12:00` – `00:14:06`)

**[00:12:00]** Pushing that idea further: in my **Plants** workspace, I imported all 32 of our household plants from the **Planta** app and had Pi Roam build a full plant-management plugin (`Today`, `Plants · 32`, `Log`). Switching the model to **DeepSeek** (`DeepSeek V4.1 Flash (Radius)`) for fast responses, **[00:12:26]** I ask: *"which plants need watering?"*

The agent queries the structured plant database managed inside Pi Durable—the exact same store backing the `Plants` sidebar UI (`Water · 3`: `Primula Amalia` in Kids, 3 days overdue; `Dracaena Cintho` in Dining room, 2 days overdue; `Areca palm big` in Bedroom, due today)—and summarizes indoor vs. winter balcony schedules. **[00:12:48]** I tell the agent: *"mark the overdue plants as watered. i did it now."* It runs a script logging entries `474–476` (including `Areca palm big` due today). Flipping to the `Today` view confirms all three are checked off—and if I click **Undo** / uncheck the bedroom palm in the UI, **[00:13:12]** both humans and agents immediately see the updated state because it lives in Pi Durable's core store, enriched with external plant databases (`GBIF`) rather than relying purely on LLM memory. **[00:13:39]** Pi Roam isn't just for chat; it manages durable application data shared between people, custom UIs, and agents.

### Session-Level Things: Shared Terminals & Multiplayer Drawing Canvas (`00:14:06` – `00:16:57`)

**[00:14:06]** Finally, Things don't only live at the Global or Workspace level; **[00:14:31]** you can attach Things directly inside an individual **session**. For example, I can open a session **Terminal** pane (running in `~/Library/Application Support/Pi/scratch/<session-id>` on `saratoga`), launch `python3`, run `import sys; sys.version`, and ask in chat: *"what do you see in the terminal?"* **[00:14:56]** Because the terminal is a session Thing, the agent inspects it and reports that I have an idle Python 3.9.6 REPL from Apple's Xcode command-line tools sitting at `>>>`.

Closing a widget or terminal never loses it—you can reopen any session Thing from the top bar—and I can also add a **Board** (collaborative drawing canvas) to the session. **[00:15:20]** I have the same Board open on Peter's browser screen: as Peter sketches an angry black `X` with slanted eyebrows in the top-left, **[00:15:45]** I draw a red heart in the bottom-right. The canvas document is synced live across participants *and* visible to the agent. When I ask *"what do you see on the board?"*, the agent snapshots the canvas and accurately describes Peter's determined black `X` ("maybe about the tic-tac-toe game, since he's playing O and losing to your X") and my three-stroke red heart.

**[00:16:08]** Then I prompt: *"please draw something on it for fun."* **[00:16:34]** Using the exact same canvas primitives via Code mode, the agent places rectangles and ellipses in the empty top-right corner to draw a waving robot labeled `beep boop, hi! - Pi`.

### Fine-Grained Access Control, Open-Source Stack & Optional Radius Networking (`00:16:57` – `00:18:44`)

**[00:16:57]** Underneath the fun demos, **access control** governs every Place and Thing. Opening the **Share** modal shows roles for every human *and* for the session's agent itself (`Mitsuhiko (you): Owner · from Global`, `Peter: Participant`, `Hello & introductions [agent]: Editor`, plus expiring invite links). You can down-level or strip the agent's permissions so it cannot touch sensitive Things, and you can up-level or down-level human participants at any time. **[00:17:24]** And the exact same Thing model scales cleanly from global settings, to project workspaces (like my 3D printer or Plants app), down to single sessions.

**[00:17:45]** It's still early and plenty of pieces are missing, but we're really excited about what this architecture enables. Connecting a Pi Roam instance to **Radius** makes remote networking and sharing seamless out of the box, **[00:18:14]** **but everything is fully open source**: you can run Pi Roam entirely on your own machine or infrastructure without Radius, built on our open-source **Pi Durable** engine and core plugin/application framework (`https://github.com/earendil-works/pi`). If you're technical and want to explore or build on it, we'd love to hear your feedback. **[00:18:43]** Thank you!

---

## Key Visual, UI & Architectural Details

- **Self-description & topology (`00:01:28`):**
  - Pi introduces itself as *"Pi, the agent in Pi Roam, an experimental agentic operating system from Earendil. This Pi Roam installation runs on your own machine (`saratoga`), and I work inside it with you."*
  - Top-level (`Global`) sessions without a project workspace use a per-session scratch directory on macOS: `~/Library/Application Support/Pi/scratch/<uuid>` (`00:14:46`).
- **Pi Durable `Session Info` Inspector (`00:01:55` – `00:02:23`):**
  - Six inspector tabs next to `Chat`: **`Overview`**, **`Trace`**, **`Prompt`**, **`Context`**, **`Tasks`**, **`Data`**.
  - **`Tasks` tab:** Displays `Live tasks` / `Subagents` (*"No live tasks: nothing runs or waits"*) and `Scheduler`.
  - **`Prompt` / `Context` tab (`00:02:08`):**
    - **Offered directly to the model (6 top-level tools):** `codemode`, `handoff`, `read`, `write`, `edit`, `bash`.
    - **Callable from scripts (via `codemode`):** `615` functions across namespaces including `pi.docs.agent`, `pi.docs.tools`, `pi.harness.things`, `pi.harness.codemode`, `pi.harness.places`, `pi.mentions.mentions`, `pi.subagents.tasks`, `pi.sessions.archive`, `pi.context.tools`, `pi.agent-to-agent.messages`, `pi.control.tools`, `pi.html-widgets.widget`, `pi.mcp.server` (`411` MCP functions!), `pi.mcp.files`, `mitsuhiko.discord.channel` (`16`), `mitsuhiko.printing-workshop`, `printing-models` (`11`), etc.
    - **Lifecycle hooks:** `pi.tool:afterTool`, `pi.generation:afterRun`, etc.
  - **`Data` tab (`00:02:18` – `00:02:23`):**
    - Durable session documents: `pi.agent`, `pi.live`, `pi.inbox`, `pi.usage` (tracking per-model `input`, `output`, `cacheRead`, `cacheWrite`, `reasoning`, `totalTokens`, and exact USD `cost` breakdown with `"totalFromProvider": false`), `Conversation record`, `Agent thing (the server's rows)`, and numbered `Entries` (`#8 pi.harness.input`, `#11 pi.system`, `#12 pi.assistant`, `#19 pi.assistant`, `#25 pi.tool-result`, `#27 pi.assistant`).
- **Built-in `Earendil` Plugin Catalog (`00:05:50` – `00:06:06`):**
  - `Agent harness`, `Agent to agent`, `Backup` (*Always on*), `Build your Pi` (interactive onboarding tour), `Canvas` (live multiplayer sketch boards with cursors), `Coding` (projects & sessions), `Coding tools` (`read`, `write`, `edit`, `bash` + transcript cards), `Commands and keys` (command palette & shortcuts), `Context tools` (search/read earlier conversation messages & `handoff` to a fresh session), `Desktop app bridge` (*Required*), `Docs` (lets every agent read Pi Roam's docs and every plugin's docs), `Files` (browsing, previews, downloads/uploads, uncommitted changes & diffs), `German` (built-in localization), `Home`, `HTML widgets` (every version kept, each in a sandboxed iframe of its own), `Machines` (`This device` and remote machine connections), `Markdown documents`.
- **Unified RBAC for Humans AND Agents (`00:17:06` – `00:17:10`):**
  - The **Share** sheet treats the session's own agent (`Hello & introductions — Editor`) as a principal alongside humans (`Mitsuhiko (you) — Owner · from Global`, `Peter — Participant`) and scoped/expiring invite links (`Participant · unlimited · expires Dec 21, 2026 at 11:17 PM`), allowing owners to restrict what an agent can mutate inside a Place.

---

## Part 2: Raw `sayneat` ASR Segment Log (`whisper`)

Verbatim segment output from `sayneat --transcribe --language en --transcript-format markdown`:

**[00:00:00] Speaker:** Hello, hello. My name is Armin. I'm from Arendelle and I want to demo a little bit Pyroam today, which I think is quite cool and we would love to get your thoughts on it. So what is Pyroam? Pyroam is a bunch of things, but most importantly, it is an application sitting on top of PyDurable, our Enchantic library, which...

**[00:00:27] Speaker:** quite a few of you might know, that allows you to take the same ideas that Pi had in the terminal, which is to be a self-aware, self-extensible harness, but bring it into an environment that's much more friendly and much more capable for non-engineers. And I think it's best to show you how it works and to explain why we find it so interesting.

**[00:00:54] Speaker:** So, this is my pyroam instance and I prepared it a little bit for this demo, but this in fact is the one that I'm using for the most part. So you can say things here, "Who are you?" And it is sufficiently self-aware for the most part that it can, regardless of the model, do some quite useful things in here.

**[00:01:16] Speaker:** And the first thing that you will realize here is that it knows a bit about the structure of this process and it shows you that I have some plugins here. A garden, a 3D printer and things. And I will show this in a bit. And it also has connected MCP servers.

**[00:01:39] Speaker:** So the first thing I want to show you is that it is in fact sitting on top of PyDurable. And one way to see this is to go here into session info and you can see all the things that are going on in PyDurable. This might be quite distracting a little bit if you're not familiar with it, but you can...

**[00:02:02] Speaker:** You can step through it, you can see what it was doing, you can see the pieces that contribute to the prompts and you can also see basically the tasks that are going on and the data is stored. So we have the provider stored with the session and the usage is stored. So all the documents that PyDorbal has are stored here. So you can...

**[00:02:27] Speaker:** You can dive deep if you want to, but most importantly, it means that the agent can build on top of PyDorable. So the first thing I want to show you is that you can have interactions here that are not really possible with ClassicPy. So the first example here will be build me a little tic-tac-toe.

**[00:02:52] Speaker:** game in a widget. So a widget is a thing that it can show on the side that I can play with another person in the session. And while it's building this, I wanna show you that I can invite other people here. So I can share the session with a link. So I'm just going to create this link, copy this, and then open it up in...

**[00:03:19] Speaker:** another browser so i'm going to continue there so you will not see the other browser because um i i just joined it um off screen recording but you can see here that another person joined so i have peter here um he is me and another browser tab um and so i can

**[00:03:40] Speaker:** join this seat now in the Dicta Tour game and the other one can join it here. So I have the first turn, I will put it here. Peter will put it there. But then because this is an interactive widget that multiple people can interact with, I can also ask the agent to say like, please play a turn for me. And the agent knows who is talking to it and will play a turn.

**[00:04:05] Speaker:** This is Opus, maybe not the fastest one and a little bit wasteful for this interaction. It's like, now play one for me. So I did this in the other tab. And so Peter was now saying that he wants to have one and the agent is going to play one for Peter.

**[00:04:26] Speaker:** Anyways, you get the idea, right? This is a place where humans and agents can interact. And also what I think is quite important is that having Peter join on just the browser without any application is actually quite nice. So you can bring anyone into this by just sharing a link, but they can also share them to Radius accounts so that you can have...

**[00:04:55] Speaker:** permanent members in a session if you want to. Right, so that's the first thing. So this is really just a web application with a lot of bells and whistles that allow plugins to exist. And these plugins can exist both in the UI, but they can also sit in a harness. So they can do a lot. So.

**[00:05:18] Speaker:** How do all these things work? How can it do stuff here? How can it interact? How does the multiplayer aspect work? And most importantly, how does this relate to what you know about Pi, which is it is minimal, it is simplistic, and this is sort of crazy system, right?

**[00:05:39] Speaker:** So the first way to think about this is that this is all based on plugins. So if I go to my settings and I go to my plugins here, I can turn everything on and off. So anything that has been contributed to this Roam installation is just a plugin. So you can rip this down to the most bare bone if you want to and you can rebuild it into something else entirely.

**[00:06:05] Speaker:** So for instance, here if I go to the home, I just have the coding app, right? But if I go back to the settings and then I turn on one of the default plugins, which is called Build Your Pi, this is an onboarding helper. So if I now go back here, I see that there is an onboarding experience that has been added. So this was just a plugin, right?

**[00:06:32] Speaker:** Let me go back to the coding session. And so these plugins, they contribute to what we call things. This is an everything app in many ways. The things that it can contribute are almost anything. And so normally you see them, for instance, when you go to the settings. So in this case, you can see the things that have been added. So in my global workspace, which is the root of everything.

**[00:06:57] Speaker:** I have some MCP servers added. I have some prompt templates. These are the provider just reads the HMD files and so not the HMD files, the .py folder where you can have prompt templates. I have my RAIDIS connection here. I have a whole bunch of stuff. And then I also have the agent tools. And so the agent tools are...

**[00:07:19] Speaker:** kind of what you expect, the coding tools, which are read, write, edit, run bash. I have the code mode tool, which if I turn it off, there is no more code mode. And I have a lot of other tools available, and most of these tools, in fact, all of them, with very few exceptions, are only exposed via code mode. So for instance, I can run Jeff, I can generate images, and these are just running...

**[00:07:44] Speaker:** within code mode. So I can make a new session here and select make me a picture of a puppy. And this will figure out via code mode that it has access to image tools. So it uses the PI AI library underneath to generate me an image. But it does so just via code mode. And then

**[00:08:08] Speaker:** I can just leave this running and eventually we have the picture here. So far, I think so unsurprising. But I do want to show you what you can do beyond coding because I'm pretty sure that you know that you can program stuff with it. So we're building Pyroam and Pyroam. So I can look at this, just have this picture. But I want to show you what interactions you can have in it that go beyond what just Pyroam is. And the first one I want to show you is

**[00:08:33] Speaker:** I added the plugin here, I built it myself with just the coding tool, where I can interact with my 3D printer. So I have a 3D printer here. This is an updated view. I can turn the light on and off. So this PI built, right? It's like I used PI Rome to build this plugin, but now I can see my printer here and I can interact with it and I can see what it's doing.

**[00:08:58] Speaker:** But because it is a plugin, I can also say like, is the light in the 3D printer on? Right, because it has access to this thing here. So it should be able to check the current state of the 3D printer. And it says it's on. As I like, turn it off. And then we can just watch it here and it should turn off my light.

**[00:09:25] Speaker:** Ta-da, it did it, right? Unfortunately, by the time I started recording this recording, it has already finished printing, otherwise you would have seen the video feed here. Why is this important that I have a 3D printer in my app? Well, it's not, but it's a demonstration of what it can do. What is more interesting is that these modern models are really quite good at 3D stuff, and so you can have little...

**[00:09:53] Speaker:** interactive components where you're talking to the agent and it builds you a thing here that you can work with, right? And so I had an earlier session here where I made a 3D model. I also made it so that I can do these changes here to how the model works. I can make the eyes very small or very large. I can...

**[00:10:19] Speaker:** tilt the head more or not at all or the other way right and this is contributed by my 3d plugin so i can i can do more things here so i have a knitted koala here also very christmasy i can say like please change the color of the head to something more

**[00:10:42] Speaker:** uh festive i mean it's already a festive color um and let's see what it does um right it picked green but i could also have done it right so i can work together with the agent i can share the session with my child and we can have an interaction together in it um so it is is a very fun thing to do

**[00:11:09] Speaker:** And it works because, again, this is a core contribution that you can bring right into it, and it goes way beyond a very basic system of just, yeah, I would say, like, it is so interesting mostly because it is natively multiplayer, and it is natively really open to...

**[00:11:35] Speaker:** to collaboration so if another person joins into the session they also see the same sliders they can also move them and so forth um so um that is that is one example of this um this might not be too interesting in a way because i think you have seen something like this before but where it gets i think more interesting is when you look at how far you can push this

**[00:12:00] Speaker:** And so one example here is I have a project here called plants. And in the plants project, I added all my plants. And these plants are, I imported them from my application called plant that we're using. And so I had it built out a little plant management system right here in the agent. So I can say like, let me do this with DeepSeek. That's a little quicker.

**[00:12:26] Speaker:** "which plants need watering" right and it will use basically this this plant database that we have running here and this is not just an arbitrary database this is part of what the system underneath pyroam supports and I also have a view for all these plants here right so I can see like these three need watering

**[00:12:48] Speaker:** So it will have these, I can say like, mark the overdue plants as watered, I did it now. And then if I go here, I can see, well, it watered them. You can select actually the bedroom plant wasn't watered.

**[00:13:12] Speaker:** And then I should be able to go here and see it again, right? So I can interact with it, it can interact with it, but at the same time, this is stored within the core of the system of what PyDorver can do. And so I can let other people into this. I build it out in a way that it will also read some online plant databases. So it is not just completely relying on its own model to do something here.

**[00:13:39] Speaker:** it can manage this together with specific data that I want. As you can see some of the plants that we have sitting around here that are managed by the system. And I want to show this mostly because I think it is quite interesting to show what you can do with it because as mentioned, the system supports way more than just having authentic interactions with it. It can manage data.

**[00:14:06] Speaker:** So the last thing I want to show on the things part is how they really work, right? So far we have seen the sessions, right? I have some sessions here outside of a project. I have some sessions here within Pi, for instance, right? I can work on Pi. I can work on my 3D models. But I can also place...

**[00:14:31] Speaker:** items within the context of a session that you can interact with. So one thing that I can add here is, well, I can have these views, so I can have a terminal here, which is like, I don't know, I can do, I can talk to it too and say like, what do you see in the terminal? This again, not very surprising.

**[00:14:56] Speaker:** I think you have seen this plenty. But it is, again, a thing that the agent can interact with. So you can see what's going on here. I have seen the screen. But I can also play other things in the session, right? So we have already seen that it can play this widget. I'm just going to close this. When it's closed, you can find it here again. One thing that I want to add here is I want to add...

**[00:15:20] Speaker:** a board and the reason i want to add the board is because this i think is one of the better ways to demonstrate how far multiplayer actually goes in this product so this board i have now also opened on another screen so the second person peter that can also do stuff here right so i can draw i'm now drawing on this other screen

**[00:15:45] Speaker:** And I'm drawing something here, and then I can add something here. And this is fully multiplayer, right? So this document is managed as part of Pyroam. And this document is again visible to the agent. So I can say like, what do you see on the board? And the agent will be able to take a picture and look at it.

**[00:16:08] Speaker:** So this is the world's most simplest drawing tool. But I think it's a really good demonstration of how the system works. And I can also say, please draw something on it for fun. And then the agent can also draw on it. I don't know what it's going to draw. It's going to draw something.

**[00:16:34] Speaker:** Let's see. What does he end up drawing? Right, so it drew a robot. Wow. But it has access to the same tools and I think it's a very, very fun interaction you can have with it. And you can let your imagination go wild as how far this can go.

**[00:16:57] Speaker:** I do want to point out like this system is really quite powerful. First of all, because you have access controls of everything, right? So you can control the rights of everything. So I can take the agent's control away as much as possible so that they will not be able to play with my things here to the same degree that it would otherwise. I can up-level and down-level other participants in this conversation. And of course, I can...

**[00:17:24] Speaker:** take the same idea of things within sessions and I also have it here on the project level so my 3D printer is here and yeah and I can build some really cool things with it and we're really curious to see how you like it

**[00:17:45] Speaker:** what you might want to build with it. It is early, there are a lot of things still missing, but we're quite excited about where we landed so far and really what it enables you to do. The last thing I want to say is that all the components that it's sitting on are made better in a way by having this run through our system. So if you connect your Pyroam instance with Radius, it's automatically available.

**[00:18:14] Speaker:** networked from somewhere else, but it's fully open source. You can run it on your own infrastructure, on your own computer. You don't have to use RAIDES if you don't want to. And it's fully built and our open source library is durable and also there's some really interesting other stuff in there, like our core plugin and application framework. So there's a lot to explore and if you're sufficiently techy, we would really love to see what you want to do with it and what your feedback is. Thank you so much.

**[00:18:43] Speaker:** you
