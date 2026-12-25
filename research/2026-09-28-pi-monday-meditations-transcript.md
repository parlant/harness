# Monday Meditations (September 28th, 2026): Bash-Trained Models, Diff UX, Sandboxes, MCP & Code Mode — Armin Ronacher & Mario Zechner (`@pidotdev`)

- **Video URL:** https://www.youtube.com/watch?v=WFG2UpVNe9I
- **Title:** Monday Medications September 28th 2026 *(published on YouTube with typo "Medications" for "Meditations")*
- **Speakers:** Armin Ronacher (`@mitsuhiko`) & Mario Zechner (`@badlogic`) — Earendil Works
- **Channel:** Pi (`https://www.youtube.com/@pidotdev`)
- **Date:** 2026-09-28 *(uploaded 2026-10-06)*
- **Duration:** 00:24:27 (1467 seconds)
- **Audio SHA-256 (`audio.webm`, format `251`):** `e22a255cb5cf748b680c22ec3249fa625781f83c3ebb1666e2dc6d3a609ac3ea`
- **Transcription Tool:** `sayneat --transcribe --language en` (local `sherpa-onnx` Whisper Turbo, 59 speech windows)

> **Video Description:**
> Welcome to our Monday Meditations. In which Mario and Armin are talking about things that might or might not need to change in Pi given the changes in models.

---

## Video Chapters

- [00:00 — Personal introduction](https://www.youtube.com/watch?v=WFG2UpVNe9I&t=0s)
- [01:00 — The shift toward bash tools](https://www.youtube.com/watch?v=WFG2UpVNe9I&t=60s)
- [02:14 — Transcript readability issues](https://www.youtube.com/watch?v=WFG2UpVNe9I&t=134s)
- [05:39 — Snapshotting and diff tools](https://www.youtube.com/watch?v=WFG2UpVNe9I&t=339s)
- [08:54 — Commit size and workflow](https://www.youtube.com/watch?v=WFG2UpVNe9I&t=534s)
- [10:35 — UX for agentic engineering](https://www.youtube.com/watch?v=WFG2UpVNe9I&t=635s)
- [13:56 — Sandboxing and tool control](https://www.youtube.com/watch?v=WFG2UpVNe9I&t=836s)
- [16:20 — Custom tools and MCP](https://www.youtube.com/watch?v=WFG2UpVNe9I&t=980s)
- [19:02 — The future of code mode](https://www.youtube.com/watch?v=WFG2UpVNe9I&t=1142s)
- [22:28 — Final thoughts on evaluation](https://www.youtube.com/watch?v=WFG2UpVNe9I&t=1348s)

---

## Part 1: Edited Study Transcript (Technical Terms Normalized)

Bracketed timestamps correspond to the `sayneat` speech windows in Part 2. Speaker attributions (`Armin` vs. `Mario`) were verified against turn boundaries in the video, and phonetic ASR errors (such as *Sentry*, *Claude Code*, *Pulumi*, *hunk / Dan from Modem*, *Glimpse*, *exe.dev*, *Vercel*, *Cloudflare Durable Objects*, *auth*, *RAG-filtered OpenAPI*, and *Chef*) are normalized inline for readability; the unmodified `sayneat` ASR output follows in Part 2.

### Personal Introduction & Model Shift Toward Bash (`00:00:00` – `00:02:14`)

**[00:00:00] Armin:** Welcome from the world of snot and coughs! Mario and I are right at the beginning of the *"kids bring all their school sicknesses home"* wave.

**Mario:** Everybody sends their kids to school or kindergarten, and one week later everybody is sick.

**Armin:** Small anecdote: **[00:00:24]** I started my career at **Sentry** right when we had our first kid, and now my friend **David [Cramer]**, founder of Sentry, just had his first kid and is posting on Twitter asking *"How do you manage to work with kids?"* It works—first time!

**Mario:** **[00:00:51]** It just requires adjustment.

**Armin:** And we are now also adjusting to the models changing.

**Mario:** What a segue! You're getting really good at this.

**Armin:** Today we want to talk about how the newer frontier models behave, what implications that has for harnesses, and how we might—or might not—respond in Pi. **[00:01:19]** I'm always thinking about it.

**Mario:** Right. The issue Armin identified recently with the release of **[Claude] Opus 5.5** is that it largely stopped using the `edit` tool and now uses `bash` for almost everything.

**Armin:** Well—Python *via* `bash`!

**Mario:** Exactly. That might be token-efficient, **[00:01:45]** or it might introduce correctness issues—where an ad-hoc Python mutation script fails to give the model clear signal when an edit didn't do what it intended. And from a UX perspective, a user watching a transcript scroll by no longer gets a clean inline diff, just a huge, opaque `bash` call with embedded Python. So what do we do, Armin?

### Transcript Readability: When Do Humans Even Read Transcripts? (`00:02:14` – `00:05:41`)

**[00:02:14] Armin:** Two macro trends matter here. First, for the token-maxers of the world: *why do you even care about the transcript* if you only inspect the final artifact? Second: *not everything is a coding agent.* **[00:02:40]** Some domains need tighter control, and the less reliably a model uses structured tools, the more harness-level control you give away. So let's start with: what's the point of the transcript?

**[00:03:04] Mario:** With respect to seeing diffs during implementation, the live transcript is meaningless to me 99% of the time. If I have multiple agents running, watching transcripts scroll by is a waste of my time. I inspect the resulting artifacts and file changes *after* the agent thinks it's done, inside a proper editor or IDE like VS Code where I have real diff views, code navigation, and a debugger. **[00:03:33]** That's a far better use of my time than babysitting `edit` tool calls mid-flight.

**Armin:** Same for me, except in two specific situations. First, when I ask the agent to **[00:03:58]** operate on infrastructure—configuring CI, touching remote services, applying **Pulumi** changes—then I really care what commands it's running. Second, **[00:04:24]** when I'm having an interactive design conversation with the agent—asking it to read files, understand the codebase, maybe spike a tiny proof of concept, and discuss tradeoffs with me. **[00:04:49]** In Pi, that conversational transcript no longer collapses cleanly because the `bash` tool inputs are now humongous multi-hundred-line Python file writes that don't collapse like structured `edit` calls did. The verbosity and ugliness of those raw `bash` payloads actively hurt readability during design discussions.

**[00:05:14] Mario:** Touching staging or production systems where you need to inspect individual commands before things go sideways definitely makes sense. We looked at how other harnesses like Codex and **Claude Code** handle the disappearing-`edit`-tool problem—Armin, what is Claude Code doing?

### Shadow Git-Index Snapshotting vs. Real Git Diff Tools (`00:05:41` – `00:10:35`)

**[00:05:41] Armin:** On all the newer models (`5`, `5.1`, and `Opus 5.5`), Claude Code enables a mode that does two things. First, it actually *reinforces* the model's natural bias with a prompt instruction telling it to just use `bash`. Second, it **snapshots** your workspace **[00:06:07]** using a separate shadow Git index per agent run (not a full user-facing `git worktree`, just a separate index tracking the repo's files). Before and after every `bash` tool call, it diffs **[00:06:30]** the local working tree against that shadow index and synthesizes a fake `edit`-style diff card into the UI.

There are two big problems with that approach:
1. **Cross-repo work breaks immediately:** **[00:06:56]** We have `pi` and we have `radius`, and fairly often I ask an agent in one repo to edit or commit something in a sibling repo. The moment the agent touches files outside the snapshotted directory, shadow-index diffing misses it completely.
2. **Performance & indirection:** Scanning large repos with untracked or loosely tracked files before and after every shell command isn't particularly fast, **[00:07:21]** and it introduces a confusing layer of indirection between what *you* consider the diff (against `HEAD`) and what the harness's shadow index considers the diff. **[00:07:46]** At that point, just lean on real Git and make reviewing against the Git checkout great! Also, even when you *do* care about the live transcript, nobody can read a 300-line synthesized diff while it's streaming—**[00:08:11]** what you actually want in the transcript is a concise **summary** of what the command is about to do.

**Mario:** Biggest takeaway: **we need better diff tools.**

**Armin:** Yes—having tried lots of diff tools, **[00:08:35]** including agent-integrated ones like **`hunk`** (from our friend Dan at Modem), none of them quite nail the full workflow yet, especially multi-stage changes.

**[00:09:01] Mario:** Before you even commit, you sometimes want point-in-time file snapshots. I built that into my custom **`pi-review`** extension—a desktop review UI built on Daniel's **Glimpse** framework—**[00:09:24]** and after using it for months, I realized I barely use pre-commit snapshots anymore because I force my work into tiny commits by line count. Though that doesn't scale to every workflow—**[00:09:48]** some tasks inevitably produce large diffs.

**Armin:** Small PRs were the goal before agents and remain the goal after agents, except **[00:10:11]** shipping confidence and testing complexity sometimes force larger feature-flagged branches where intermediate checkpoints matter—even though final review is still against `main`.

### RL Trajectory Shifts & Tool-Summary Band-Aids (`00:10:35` – `00:13:54`)

**[00:10:35] Mario:** When I first started building Pi, almost every frontier model had clearly been RL-trained on the same four-tool trajectory: `read`, `write`, `edit`, `bash`. Now RL has shifted toward *"you only need `bash`"*—OpenAI's GPT-5.x models started doing that first, **[00:11:01]** now Claude does the same, and other labs will follow. Changes in post-training RL directly reshape the UX of agentic engineering, and we just have to let the RL flow over us and adapt!

**Armin:** We've been very good at *not fighting the RL*, **[00:11:28]** whereas classic Pi's UX—being the thinnest possible terminal layer over raw model tool calls—is approaching the limits of that thinness. **[00:11:51]** Notice what happens if you control the inference stack (like OpenAI or Anthropic): you're already running small auxiliary models alongside the frontier model for speculative decoding or reasoning-trace summarization. **[00:12:17]** Some newer ChatGPT/Codex models expose an explicit **commentary channel** alongside tool calls to separate brief progress updates **[00:12:41]** from the final assistant answer. Without owning the inference stack, you could spend extra tokens or run **Chef** to classify/summarize tool calls, **[00:13:06]** and we should give users primitives to experiment with transcript visualization.

**Mario:** The simplest cross-model trick right now is adding a required `description` or `summary` field **[00:13:30]** as the **very first parameter** in the tool's JSON schema so it streams in first. That works as a band-aid, though long-term we'll probably stop visualizing individual low-level tool calls altogether.

### Why Per-Tool Approval Gates & Secondary Judge LLMs Fail (`00:13:54` – `00:17:46`)

**[00:13:54] Armin:** Which raises the question: why did harnesses separate `edit` from `bash` in the first place? A huge historical reason was **approval gates**—which Pi never had, whereas Claude Code had *"allow `edit` by default, prompt before `bash`."* Once every edit *is* a `bash` call, either users turn approvals off completely ("YOLO mode") or harnesses bolt on a **second classifier LLM** ("auto mode") **[00:14:18]** to judge whether each `bash` command is safe. Mario, what do you think of secondary approval models?

**Mario:** First of all, **approval gates were always bullshit.** I don't know a single engineer who actually uses them—they're an enterprise-readiness compliance checkbox. **[00:14:46]** Second, having a smaller judge LLM decide whether a tool call is safe is deeply flawed because safety almost never depends on the isolated command string alone; it depends on the **entire conversation and workspace context**. **[00:15:13]** Asking Haiku or some tiny classifier to stare at one `bash` command and guess whether it's destructive is hopeless. **Just put your agent in a real sandbox and call it a day.**

**Armin:** Agreed—we've reached the point where **[00:15:37]** **the coding agent has subsumed every other agent format.** Even for non-coding domains, you're giving the model a Turing-complete scripting environment, so your only real security boundary is constraining the environment around it.

**[00:16:02] Mario:** Didn't you see a harness whose sandboxed Code mode still let scripts shell out to unsandboxed `bash`?

**Armin:** Right—in setups like Codex, **Code mode** itself runs inside a tight sandbox on the trusted harness side, but if Code mode can invoke the `bash` tool, **[00:16:29]** you end up with **two distinct sandboxes**: the in-harness script sandbox (`codemode`) and the execution-environment VM/container sandbox (`exe.dev`, Vercel sandboxes, Cloudflare Durable Objects / containers) where `bash` runs. **[00:16:55]** Once you've committed to Turing-complete execution inside that outer sandbox, the harness itself has almost zero fine-grained control over what happens *inside* the sandbox. For Pi, the architectural questions are: **[00:17:20]** do we expose the right primitives both for custom transcript UX and for building self-running durable agents?

### The End of Custom Tools, `pi-history-handoff`, MCP Auth & Dual-Channel Structured Output (`00:17:46` – `00:22:34`)

**[00:17:46] Armin:** In many ways, this marks **the end of bespoke custom tools** exposed directly to the model.

**Mario:** Custom tools were rarely helpful in my own workflows anyway. **[00:18:09]** The *only* custom tool I built recently that genuinely earns its keep is **`pi-history-handoff`**—inspired by Codex's experimental self-handoff—where the LLM itself can decide to reset/compact its context into a clean handoff summary, paired with a search tool **[00:18:31]** to query the pre-compaction history.

**Armin:** What's fascinating right now is seeing a **total commitment to `bash` / Code mode** happening at the exact same time as a **massive resurgence of MCP**. **[00:18:56]** Why? Because **MCP solves OAuth / authentication and remote capability boundaries**, while **Code mode** is how you actually wire and compose those capabilities together!

**[00:19:16] Mario:** You dug into the MCP spec recently: MCP requires a JSON `inputSchema` for tools, while `outputSchema` / structured output is optional. Yet in practice you want **two distinct output channels**: an unstructured, token-miserly text summary when feeding directly to an LLM, **[00:19:43]** and a **structured JSON channel** so scripts inside Code mode can programmatically filter, join, and post-process MCP results. Does the ecosystem actually provide both today?

**Armin:** Mostly there's still just one channel. When we built **Radius**, we wanted users to reconfigure Radius simply by talking to their agent. **[00:20:06]** After testing several approaches, **OpenAPI worked best**: we added an endpoint where the agent describes its task and gets back a **RAG-filtered subset of relevant endpoints plus their OpenAPI schemas**, which you can even serve over MCP. **[00:20:31]** Notice that in that architecture, MCP is reduced purely to **authenticated JSON-RPC** (`RPC + auth`). **[00:20:55]** Instead of dumping raw 50 KB API payloads straight into the LLM's context window, MCP returns structured JSON to **Code mode**, and the agent's script filters and transforms it before returning a tiny result to the model. **[00:21:19]** The catch is that most existing MCP servers *don't* return structured JSON—they return bespoke pre-compressed Markdown for direct LLM consumption!

**Mario:** So our message to MCP server authors is: **[00:21:43]** **provide structured output (`outputSchema` / `structuredContent`), because harnesses are going full Code mode!** Also, in Pi we've always maintained the dual-channel split between *what the model sees* and *what the harness / UI event stream sees* for tools **[00:22:07]** and transcript entries—whereas if you go 100% raw `bash`-only, you collapse everything down to a single `stdout/stderr` string and lose structured UI events completely. Composing **MCP + Code mode** preserves structured data, though models vary in how well they're trained for it.

### Evaluating Code Mode Across Models, Local LLMs, and Chef Workflows (`00:22:34` – `00:24:27`)

**[00:22:34] Armin:** When **Astra** released, I analyzed a ton of Codex transcripts. Astra *loves* Code mode—sometimes absurdly so, writing a Code mode script just to call `apply_patch`, adding a totally unnecessary layer of indirection! **[00:23:00]** Every model family treats Code mode differently, and because Code mode's API surface is way larger than 4–6 flat tool definitions, it demands serious evaluation.

**[00:23:23] Mario:** There's huge tension with **local models** too—smaller local models are going to suck at Code mode.

**Armin:** Honestly, the number-one reason I want Code mode inside Pi isn't even MCP—it's **Chef** [Earendil's workflow/classifier primitive]: step one generates scriptable code/state-machine steps that Chef can evaluate repeatedly **[00:23:51]** to decide which branch to take on each iteration, without burning frontier-model reasoning loops on every deterministic check. Unless MCP servers adopt structured outputs broadly, Code mode is even more compelling for stateful workflows than for MCP.

**[00:24:12] Mario:** Interesting times. Should we go back to bed and die of man-flu like the babies we are?

**Armin:** I think so. Happy Monday!

**Mario:** Happy Monday!

---

## Part 2: Raw `sayneat` ASR Segment Log (`whisper`)

Verbatim segment output from `sayneat --transcribe --language en --transcript-format markdown`:

**[00:00:00] Speaker:** Yeah, welcome from the world of snot and coughs. Yes, Mario and I, we are at the beginning of the Kids Bring All Your Sicknesses at Home Wave. Yeah, everybody sends their kids to school or kindergarten and then a week later everybody is sick. So small little anecdote here.

**[00:00:24] Speaker:** I started my career at Sentry pretty much exactly coinciding with us getting our first kit. And now David, a friend of mine, founder of Sentry, now he has his first kit. And now he has sort of like... Now he's learning all that stuff and then like sharing on Twitter, it's like, "How do you manage to work with kids?" Like, it works. It's just... Yeah. First time.

**[00:00:51] Speaker:** It just requires adjustment. And we are now also adjusting to the models changing. What a segue. What a segue. You're really good at this now. So we decided we want to talk a little bit about how the new models behave and what implications to have on harnesses and how we might or might not respond to that.

**[00:01:19] Speaker:** I'm always thinking about it. Right, so the problem that Armin identified recently with the release of Opus 5.5 was that it stopped using the edit tool and just basically uses bash for everything now. Yeah, well, Python, why a bash? Exactly. That might be token efficient. It might have some correctness issues like you identified.

**[00:01:45] Speaker:** The code might not necessarily give the model signal that the edit didn't actually do what it's supposed to do. So that's not cool. And from a UX perspective, you as the user watching a transcript flow by don't get a nice diff anymore necessarily, but just a super complicated, token efficient bash call with Python intermixed. And that's not great. So the question is, what do we do, Armin? What do we do?

**[00:02:14] Speaker:** So maybe I think there are two macro trends, I would say, that affect us too. But I think at least for the token makers of the world, why do we even care about the transcript? It's one. You only look at the end result. And then the second thing worth discussing is not everything is a coding agent.

**[00:02:40] Speaker:** And some things want to have more control and like the less likely an agent is that using the things you want them to use, the more control you're sort of giving away in one form or another. So maybe we start with like, what's the point of the transcript? Yeah. I mean, for me, the transcript.

**[00:03:04] Speaker:** The transcript with respect to seeing diffs and so on is meaningless for me 99% of all the time. If I have more than one agent open, I'm not looking at all the transcripts rolling by. That's a waste of my time. I'm basically looking at the result, the artifacts, the file changes they made after they think they're done. And I do this in a proper IDE or editor with a nice diff tool where I have code navigation, might even be able to debug things like VS Code.

**[00:03:33] Speaker:** And that seems to be a much better spend of my time than watching transcripts go by and seeing edit tool calls and kind of interfering when I see something stupid being generated or edited. I think it's the same for me. Like I don't, I don't watch the transcript as it's doing except for a handful of cases. One of which is if I ask it to, for instance,

**[00:03:58] Speaker:** do something with a computer. I'm not saying a computer use, but like for instance, like, like for instance, configure CI or figure out some like access to a remote service, like apply Pulumi things. Then I really care about what it's doing. But for the most part, the transcript to me doesn't have, at least when it implements stuff, I don't really care about it. I do, however, have the situation where

**[00:04:24] Speaker:** I have a conversation with the agent about how to solve a particular problem in order for it to have a better understanding of what we're doing. It is encouraged to read files, understand the code base and so forth. And then you have this intermittent read some stuff, maybe do a POC, then we discuss. And so most of the transcript now.

**[00:04:49] Speaker:** no longer collapses as nice in Pi as it used to because like all their I mean it probably already had a lot of like bash commands in there that already didn't compress all that well but now the inputs to those tool calls are humongous because they are all the writes now and they don't collapse so the transcript now for me becomes harder to read when I do still want it just because all the the verbosity and the ugliness of the tool calls in there

**[00:05:14] Speaker:** Yeah, I can see that something that touches a production system or even a staging system where you want to actually see individual commands to judge whether something's going to go to shit real soon. That makes sense. I don't know if there's a good solution to that. We looked at what other harnesses like Codex or Cloud Code are doing and I think you looked into Cloud Code. What's their solution here?

**[00:05:41] Speaker:** So Cloud Code on all the new models, which is Fable 5, 5.1 and Opus 5.5 uses, I forgot the name, they had a really funny name for this, but it's basically a mode where two things are happening. One is it basically pushes with a prompt instruction to the agent to just use bash. So like they're reinforcing even the thing that sort of it does by hand, out of the box anyways. But then what they are doing is they're snapshotting.

**[00:06:07] Speaker:** by writing into a separate Git worktree all the files that you're working on anyway. So in addition to the Git, it's not the user worktree in the traditional sense, but it writes into a separate index. So it maintains for each repo you're working on a separate index just for one authentic run. And then after and before each tool call it compares the state of that

**[00:06:30] Speaker:** local checkout to the work tree it had before and then it synthesizes a diff into the UI as if an edit tool call happened. So you can see the snapshot as it was taking place there. And I think this is sort of, well, so I think that there are two kind of interesting things here. One is that I actually sometimes do perform edits from the wrong working directory.

**[00:06:56] Speaker:** And the reason for this is for instance we have pi, we have radius. Every once in a while I have to work on two things and actually do let it commit to the other thing. That will not work with that work-through approach anyway. So like the moment you're outside of this place where you are, it doesn't work. The other thing is it's actually not super fast either because like you might have a lot of files in there which are at least not sufficiently tracked by Git so that you can very trivially make that work.

**[00:07:21] Speaker:** So it's a little bit unclear, I think, if it's a good trade-off. It also means in a way that what you generally consider to be the diff, which is against your commit, and what then the coding agent thinks, which is against some sort of other index, like it's another form of indirection. I'm actually not convinced that that's a particularly necessary trade-off.

**[00:07:46] Speaker:** think at that point just commit to gif to git and like make the diff experience versus the git checkout work really well um so i don't know i actually i think that there's another sort of like small wrinkle on it which is like if you actually do want to watch the transcript like let's let's just assume you have a use case where you do want to watch the transcript you can't read that stuff anyways as it's happening so you could only ever read it once it's done

**[00:08:11] Speaker:** which like that's a little bit weird anyways. So in a way, if you do want to read the transcript, you probably want a summary of what it's about to do. I guess the biggest takeaway here is we need better div tools. Yes. And I also like having tried a lot of div tools now.

**[00:08:35] Speaker:** And sort of diff tools that also are Gentic integrated like friend of ours, the TUNC. Then for modems, which I think is pretty neat, but it is also not quite what I want, I feel like. So there's definitely, at least for the coding use case, I think like the diff needs to work better. It needs to support also like multi-stage commits.

**[00:09:01] Speaker:** like in a PR like maybe not even multi-stage commits but you before you even commit you want to take snapshots of your your files at specific times um i have this in my custom pi pi review extension which is like a desktop ui using daniel's glimpse framework

**[00:09:24] Speaker:** And I've used this for months, right? And I just found I don't even need that anymore. I don't need these snapshots before I do a commit. I don't care so much anymore, but mostly because I try to break down my stuff into very small commits in terms of lines of code. But I guess that's not a scalable solution because some workflows might

**[00:09:48] Speaker:** just result in a large diff and you might want to have the snapshots. Yeah, it's hard. I mean, like obviously the goal should be make very small PRs. And I think generally that has been true before and after agents. There are situations where this doesn't fully work because in addition to like the size of the PR, there's also the

**[00:10:11] Speaker:** confidence that you have in shipping it or the complexity of testing it. So you might actually have a commit even with feature flags that you're not willing to merge yet because you want to test it properly. And then these have a tendency to getting a little bit larger. And then you actually might want to do these checkpoints in between. But then when you review it with the agent, it's actually versus the main branch.

**[00:10:35] Speaker:** Yeah, I think so when I started working on Pi my realization was that all the models back then were pretty much RL'd on the same trajectories apparently because they assumed a base set of tools and with those they could really work well which was read/write/edit/bash and I guess the times are changing now and the RL is now geared towards you only need bash. GPT models started doing that already last year I think when they

**[00:11:01] Speaker:** came out with the first five point whatever and now claude does the same and it stands to reason that other models would do the same so along with these changes in rl the interesting part is that it has a large effect on ux of agentic engineering and we just need to adapt man yeah so i don't think we have been pretty good i think at not fighting the rl um

**[00:11:28] Speaker:** or at least like projecting where it should go. But I don't think we have to particularly good at being creative about the UX around it should be. It's like the UX and Pi is basically the thinnest layer over what the models are doing, which probably has like a shelf life that we're sort of approaching.

**[00:11:51] Speaker:** I think there are two interesting things here. If you had control over the LLM, in the sense that you are in fact opening eye and tropic, or you run your own LLM, you increasingly are running more than one LLM simultaneously. So you're running your large model, it does some stuff, and then you run a smaller model for either predictive decoding or because you, for instance, want to already truncate the reasoning output. So on their side, they're already doing this.

**[00:12:17] Speaker:** So basically, there's an almost natural idea now that in addition to the tool call, you might get some commentary around. And it's very little today is being done. A little bit is coming up with some of the HTTPD models. They have this commentary channel. I think mainly used now for like this.

**[00:12:41] Speaker:** I'm migrating that the assistant message that comes at the end from the assistant messages coming between. But if you were to run your own inference stack, then theoretically you could actually. So like, this is a short summary of the description. You could invest some extra tokens to summarize it, but that's tricky as it streams in. But then you could also run Chef on it to sort of classify what's going on. So I don't know.

**[00:13:06] Speaker:** there's probably going to be some experimentation that people might want to run around how to visualize these tool calls in a transcript um so yeah i don't know i i think that the simplest trick at the moment that works across many models is just you have your tool definition and you add a description summary whatever fields that the model has to fill out

**[00:13:30] Speaker:** make it the first parameter first field within the tool calls argument then you get it as the first thing usually we should experiment with that i think that could work as a band-aid ultimately i think we will have to give up on visualizing individual tool calls so that just leads us to the other thing which is like why was it useful in the first place to have this separate tool calls

**[00:13:54] Speaker:** And a big reason was the approval gates, which Pi obviously never really had. But for instance, in Claude, it was used to, you can have this allow edits by default, which was gated on it using the edit tool. And then it would ask for everything else. But obviously, like the whole thing now moved into a world where either nobody gives a shit anymore or alternatively, they run a second LLM.

**[00:14:18] Speaker:** to check the approval with to see like should you run this or not so this is this auto mode and what do you think about that like the the idea of of running a second classifier or model to make some determinations here so first of all the approval gates were always bullshit i don't know a single engineer who who is actually using that it's like a check box

**[00:14:46] Speaker:** that your harness needs to have to become enterprise ready or something but nobody is actually using that. So those went away anyways even if having a second model judge whether a tool call is good or not is highly problematic still in my opinion. Because for that the model doesn't just have to look at the tool call usually it also has to look at the full context for it to actually make sense.

**[00:15:13] Speaker:** Like I can just have a haiku or a Terra or Luna model look at the single bash call and say, yeah, this is not dangerous or this is not destructive in a way that we don't want it to be destructive. I don't know, man. It's just put your fucking agent in the sandbox. Call it a day. Yeah. So I think like we're, we're definitely, um, most likely.

**[00:15:37] Speaker:** now reaching the point where the coding agent has fully subsumed every other agent format. So if you do want to use it in a non-coding environment, you're probably going to give it a programming language which is Turing complete, where good luck. So you gotta constrain everything around it.

**[00:16:02] Speaker:** Did you say something like there's a code mode implementation in one harness that actually gives the model also bash fully? I mean, this is basically for the most part, like code mode now is it exposes all the tools that the agent has, right? So code mode in itself might be tightly sandboxed, but then you can call bash in codex via code mode. So then you need to separately sandbox the whole thing anyways.

**[00:16:29] Speaker:** We have like one sandbox and another sandbox, which sort of makes sense, I guess, because like CodeMode theoretically runs where the harness runs, which is more trusted. And then the bash runs where you're sort of xd.dev or oversell workers or like Cloudflare durable object sandbox kind of sits. But it is all basically in a way really, like we have now fully committed to this code thing, right? I think like at this point.

**[00:16:55] Speaker:** which is better get these sandboxes really tightly controlled but like within the capabilities of that sandbox, the harness basically at this point no longer plays a role. Or at the very least it has so little control because the models are so, yeah, programming language/bash trained. I think the question is just, I think within Pi for the most part is like,

**[00:17:20] Speaker:** how do we make it so that people can experiment with how they want to see the transcript? Like, do we have enough primitives right now to tinker with it? And then for someone who builds an agent that is supposed to be self-running a durable object or something similar, how should one structure that? Do we have enough primitives within Pi to make it acceptable?

**[00:17:46] Speaker:** i think that is going to be a lot of interesting like if something someone has thoughts up there i think we would love to hear um but yeah it's in a way it's the it's the end of custom tools in many ways yeah i i do have to say that custom tools have historically been not very helpful to my workflows at least so

**[00:18:09] Speaker:** I just recently built a new tool called PI History Handoff which is sort of like the new codex experimental feature where the LLM decides it wants to basically clear the context and just leave a summary of itself there. It's a fancy form of compaction plus a tool to give the LLM a way to

**[00:18:31] Speaker:** search in the compacted history. That's the only thing recently that I built that makes sense for my workflows. But other than that, I don't really have many custom tools. I think one thing is super interesting right now is that we're simultaneously seeing a full commitment to bash. At the same time, we see a full resurgence of MCP. And I still don't really fully know how to

**[00:18:56] Speaker:** put these things together because like I think MCP solves the off thing, which is important. It does set some constraints on the tool execution, but then the way we wire it together is like code mode. So it is interesting, I would say like where this all lands today.

**[00:19:16] Speaker:** Yeah, so I think you looked into MCP a little bit more recently and my understanding is that the input schema must be defined for an MCP tool, but the output schema can be, but it's optional. And for the most part, you actually need two channels, right? You need one channel that goes to the LLM, which is likely unstructured to conserve some tokens.

**[00:19:43] Speaker:** and you would need a second channel that is structured so you can use an MCP tool as part of code mode, for example. What's the state of that? Like, do we actually have those two channels for the output or is there just one channel? For the most part, there's just one channel. I think it's what is interesting is like, so we when we build radius, we want it to be so that you can.

**[00:20:06] Speaker:** talks to your agent and reconfigures radius. And we tried a bunch of things. And what we actually found to work the best today with these models is Open API. So we actually, we added an endpoint where you can describe your task and what you get back is a REC filtered. These are the endpoints that you might want to use plus the Open API schema. And you can actually expose that via MCP. So like it is actually very possible to use this pattern against MCP.

**[00:20:31] Speaker:** The only problem is like MCP actually at that point really only does off. It's like it's RPC plus off, which is a very, very narrow way of using MCP. And if you were to build a server that works like this, you would only output structured output, which MCP is not, like if you wanted to put this in a traditional MCP.

**[00:20:55] Speaker:** where you take the entire output and stash it into the context. That doesn't really work. So there's an in-between field now where you could actually use MCP almost like an RPC system, which only outputs structured data. And then your code mode hopefully has enough utility in it to sort of do filtering and post-processing, whatever.

**[00:21:19] Speaker:** But most MCP servers don't work like this today. Like most MCP servers output like various compressed markdown. Plain text, whatever, yeah. So the protocol is actually really useful now. The servers are like not sure if they should target one versus the other. Yeah, it's interesting. So I guess the takeaway for future MCP server authors and existing MCP server maintainers is...

**[00:21:43] Speaker:** provide structured output because we're going to go full code mode. I think so. I think, I think that this is probably what's going to happen. Yeah. Yeah. That kind of makes it. I still would like, I can buy the difference between what the model sees and what harness or consumer of events sees as mostly always been there.

**[00:22:07] Speaker:** including for tools and for uh entries in the transcripts and and i think you have to say like if you are bash only there's only one output right sure sure if you're bash only you're kind of you're kind of yeah foobard but i think a future where we compose via mcp plus code mode that kind of makes sense i worry though that the models aren't as trained on that just yet i mean i analyzed a lot of codex um

**[00:22:34] Speaker:** transcripts so when when astra released i i did a whole bunch of like work just in the codex harness so that i can see how it behaves and um i can see that astra loves to use code mode even for situations where it wouldn't have to like i've seen it uses code mode to apply patch which is like why would you do that it's just like a level of interaction that was not really necessary

**[00:23:00] Speaker:** But there are differences in how code mode works in the different models, right? And so the surface area of code mode is obviously much bigger than the surface area of just a regular tool code channel. So I think this requires a lot of testing and evaluation and it's unclear where it's going.

**[00:23:23] Speaker:** There's also some tension with local models because I guarantee you that local models will suck at code mode. So yeah. I think the interesting use case why I really want to get code mode into Pi is not even MCP. It is actually Jeff. Because for Jeff to make sense, you need step one, generate some code that then Jeff can evaluate over and over. So it's like you basically create like a state machine or like a workflow.

**[00:23:51] Speaker:** where on every iteration, Chef makes the determination of which path to go down to. So it will become a really useful primitive to have within PyHarness. I'm actually more convinced that it's useful for Chef and less convinced that it's useful for MCP right now, unless the MCP servers are changing. But we'll see.

**[00:24:12] Speaker:** Well, interesting times. Should we go back to our beds and die of man flu? Like the babies we are. I think so. Alright. Happy Monday. Happy Monday.
