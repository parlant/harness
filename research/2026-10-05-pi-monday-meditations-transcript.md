# Monday Meditations (October 5th, 2026): Why Pi Durable, Not Temporal or Effect-TS? — Mario Zechner & Armin Ronacher (`@pidotdev`)

- **Video URL:** https://www.youtube.com/watch?v=f3uwmL0lVQs
- **Title:** Monday Meditations October 5th 2026
- **Speakers:** Mario Zechner (`@badlogic`) & Armin Ronacher (`@mitsuhiko`) — Earendil Works
- **Channel:** Pi (`https://www.youtube.com/@pidotdev`)
- **Date:** 2026-10-05 *(uploaded 2026-10-06)*
- **Duration:** 00:27:26 (1646 seconds)
- **Audio SHA-256 (`audio.webm`, format `251`):** `575aa20c346c727eb8e022955341ecd2c842c9d49b7bb1ee9afbb0cf36bec56c`
- **Transcription Tool:** `sayneat --transcribe --language en` (local `sherpa-onnx` Whisper Turbo, 66 speech windows)

> **Video Description:**
> Welcome to our Monday Meditations! 🌞
>
> Today Mario and Armin are talking why we built Pi Durable, a harness build around a small task-based workflow engine so long-running, multiplayer agents can suspend and resume anywhere. Also: why not Temporal or Effect.ts.

---

## Video Chapters

- [00:00 — Origins of Pi Durable](https://www.youtube.com/watch?v=f3uwmL0lVQs&t=0s)
- [02:20 — Limitations of current models](https://www.youtube.com/watch?v=f3uwmL0lVQs&t=140s)
- [05:38 — Defining durable execution](https://www.youtube.com/watch?v=f3uwmL0lVQs&t=338s)
- [09:36 — Harness and external systems](https://www.youtube.com/watch?v=f3uwmL0lVQs&t=576s)
- [12:59 — Agent-driven durability](https://www.youtube.com/watch?v=f3uwmL0lVQs&t=779s)
- [18:18 — Pi Durable architecture](https://www.youtube.com/watch?v=f3uwmL0lVQs&t=1098s)
- [20:30 — Evaluating the Effect library](https://www.youtube.com/watch?v=f3uwmL0lVQs&t=1230s)
- [25:14 — Future directions and roadmaps](https://www.youtube.com/watch?v=f3uwmL0lVQs&t=1514s)

---

## Part 1: Edited Study Transcript (Technical Terms Normalized)

Bracketed timestamps correspond to the `sayneat` speech windows in Part 2. Speaker attributions (`Mario` vs. `Armin`) were verified against turn boundaries in the video, and phonetic ASR errors (such as *Pi Durable*, *Earendil Works*, *Absurd*, *Vercel*, *Cloudflare Durable Objects*, *Effect-TS*, *`@effect/workflow`*, and *idempotency*) are normalized inline for readability; the unmodified `sayneat` ASR output follows in Part 2.

### Why Classic Pi Wasn't a Substrate for Long-Running Multiplayer Agents (`00:00:00` – `00:02:29`)

**[00:00:00] Mario:** Why did we build **Pi Durable**? Historically, the Pi coding agent assumes one human sitting at one computer (or SSH'd into a remote machine), starting a session, doing one task, and then stopping; the session is mostly ephemeral. **[00:00:25]** That single-user, short-lived design also led Pi to load the entire session history into RAM, which is a historical artifact rather than a fundamental requirement.

**[00:00:50]** But a Slack bot you want to keep alive for *years*, answering multiple people or branching into many conversations in parallel, needs a different substrate. You *can* duct-tape that into Pi—we did it with **Pidolf**, our dormant Discord bot—but the Pi coding agent wasn't designed for it. **[00:01:15]** Earlier this summer, we realized we needed a separate framework that models **long-running, multiplayer agents** whose participants can be users *or other agents*. **[00:01:43]** You shouldn't have to hold every session and every intermediate result in memory; the same agent should be able to run on macOS, Vercel, Cloudflare, E2B, or a compute substrate that isn't even a conventional OS process. **[00:02:05]** Cloudflare Durable Objects, for example, have a very different execution model from a long-lived Node process. That's the origin of Pi Durable.

### Limitations of Append-Only JSONL and Single-Writer Trees (`00:02:29` – `00:05:44`)

**[00:02:29] Armin:** To be clear, Pi's existing JSONL session-tree design is excellent for a single writer, single user, and navigation/rewind across alternative conversation branches. But append-only files **[00:02:53]** are hard to rewrite or compact, and accumulate lots of intermediate data as workloads grow. And if you try to model multiple concurrent subagents within the **same** session, **[00:03:18]** their messages interleave and the single-writer tree would need locking it doesn't currently have. **[00:03:42]** A lot of Pi Durable's design work began with the question *"how do we make the same useful ideas work on a database?"*

**[00:04:07]** "Durable" means that if you stop a process and start it again, it can pick up **all active branches of work**, including concurrently running subagents, without human intervention. Old Pi is reasonably persistent in one sense—the transcript survives—but **[00:04:32]** after a restart the agent loop doesn't automatically continue: a human still needs to type *"continue"*. **[00:04:57]** Moreover, an extension that pauses a tool for approval (or any unanticipated suspension point) has to persist *its own* intermediate state and know precisely how to resume—classic Pi's loop can't generically suspend at arbitrary points. **[00:05:20]** Tool-approval gates themselves may be disappearing, but their inability to pause safely exposes the deeper architectural limitation.

**[00:05:44] Mario:** Let's unpack what durability actually means, because the word gets thrown around too casually.

### The Intent–Effect–Result "Sandwich" & Explicit Replay Policies (`00:05:44` – `00:09:35`)

**[00:05:44] Mario:** In classic Pi, if your computer dies mid-session, you relaunch Pi and type *"continue"*. An extension with background work must independently figure out how to re-arm it. **[00:06:12]** If a tool was executing when the process crashed, it is aborted—the agent must guess whether it should retry it and whether retrying a destructive tool is safe. **[00:06:37]** Classic Pi doesn't track which step of the core agent loop was in flight (`user input → LLM request → model reply → tools → repeat`), so work inside that loop just disappears.

**[00:07:04]** Pi Durable instead decomposes the agent loop into **persisted tasks**. Each task follows a simple sandwich: **[00:07:30]** first write the *intent* to durable storage, then execute the *effect* outside the transaction, then atomically store the *result*. **[00:07:58]** Now on restart you know whether the task was about to execute, was executing, or had already produced a result. The pattern extends to **LLM provider requests**, **tool calls**, and **subagents**—with an explicit **replay policy** on each effect. Reading a file may be replay-safe; a destructive deployment must not silently replay just because the worker restarted. **[00:08:24]** Subagent launches can be replay-safe when the child agent itself has a persisted execution graph and is resumed by its task identity rather than accidentally launched twice.

**[00:08:50]** Structured concurrency inspired the task tree: normally a parent owns a child, waits for it, and outlives it. **[00:09:14]** That describes about 90% of agent tasks, but some independent child work genuinely has to outlive its parent—so Pi Durable provides an escape hatch rather than forcing everything into strict lexical lifetimes. That's the biggest architectural win of Pi Durable.

### Why a Workflow Engine Alone Doesn't Make an Agent Durable (`00:09:35` – `00:13:49`)

**[00:09:35] Armin:** Earendil Works already built **[Absurd](https://github.com/earendil-works/absurd)**, a durable workflow engine on PostgreSQL, originally for a Pi-powered agent called **Leos** that had to suspend and continue across cloud deployments. **[00:10:00]** The idea was to keep expensive sandboxes ephemeral and dispatch agents to whatever worker was available. But we quickly discovered that moving the conversation transcript between workers is nowhere near enough—**[00:10:27]** agents write to filesystems and mutate a whole execution environment, and those files don't magically follow the workflow engine across workers.

**[00:10:53]** So a "durable workflow engine" doesn't automatically mean a durable agent. If the agent depends on files in a disposable sandbox, you must **snapshot or externalize that filesystem state**, or architect the task so the files can disappear safely. **[00:11:17] Mario:** Exactly: the harness's internal execution state can be durable while its external environment is not.

**[00:11:44] Mario:** In the intent–effect–result sandwich, the **intent** is persisted inside the harness, whereas the effect (`write file`, `bash`, external service call, `deploy`) touches an outside system we generally cannot atomically commit with our own storage. To make *external* effects restart-safe you need **idempotency**, preferably an explicit stable key: **[00:12:12]** calling `deploy(id: 123)` again should look up the already-running deployment for `123` instead of starting another. Filesystems don't generally provide that unless you're using a snapshotting FS or equivalent isolation. With Temporal, Absurd, or any separate workflow engine, **[00:12:38]** you also run into the **atomicity gap**: agent-internal state and scheduler state must be committed as a single unit, yet a separate engine can't necessarily include both in the same transaction. **[00:13:02]** That's why Pi Durable makes the **harness itself** a small durable workflow scheduler: app-defined tasks and harness-owned tasks live in the same atomic storage/transition model.

**[00:13:25]** You don't need to stuff gigantic blobs of application data directly into that scheduler database. Persist large blobs in a dedicated durable store, and keep a **durable pointer** inside the harness task state, with a coherent commit protocol for the pointer and the state that depends on it.

### Why Deterministic-Replay Engines Break Under Agent-Modified Code (`00:13:49` – `00:19:07`)

**[00:13:49] Armin:** Traditional durable workflow engines such as Absurd or Temporal assume code is maintained by expert human programmers who understand their deterministic-replay restrictions and version upgrades. **[00:14:12]** Many of these systems restart a suspended workflow by *re-running the old program*, intercepting earlier activities to return their recorded results from a journal. **[00:14:37]** That only works if, a week later, the code still follows compatible branches and checkpoint order—or the programmer explicitly versions every evolution. **[00:15:02]** But now agents are writing and modifying their own tools and workflows; expecting them to maintain a perfect mental model of every suspended task that might wake up months later is unrealistic.

**[00:15:25]** Pi Durable intentionally inverts the traditional ergonomics tradeoff: instead of hiding persistence to make application code *look* like ordinary sequential code, it makes **checkpoints explicit and inspectable** so the agent can see exactly what durable data it stored, load it back, and change behavior safely. **[00:15:51]** Absurd hid an incrementing step counter under the covers (`first visit`, `second visit`, `third visit` through a loop). **[00:16:17]** Pi Durable uses a tiny **named `memo` function**: you choose the memo key yourself, and when its semantics change you explicitly version the key. There's less hidden magic than in Temporal or Absurd.

**Mario:** Yes. The scheduler itself is only about **1,200 lines**—you can read it and reason about the persisted execution graph. **[00:16:41]** Temporal and Absurd *feel* like ordinary JavaScript programs, as if they could restart their call stack for free, but **[00:17:09]** even `setTimeout` must be intercepted and journaled. Imagine `A → B → C`, then the process stops in `C`. **[00:17:32]** To reconstruct the stack, the engine re-enters `A`, then `B`, then `C`, replaying previously recorded activity results instead of repeating their effects. **[00:17:54]** That requires a journal of everything and is brittle as soon as the agent changes code in `A`, `B`, or `C`; Temporal workflow versioning is notoriously difficult.

**[00:18:19]** Pi Durable doesn't pretend to restore a JavaScript call stack. It persists a **tree of self-contained tasks**. Each task can spawn other tasks and wait for them; **[00:18:44]** small units with explicit **intent → effect → persisted result** are trivial to rehydrate as a virtual execution graph, including parallel work.

### Why Not `Effect-TS` or `@effect/workflow`? (`00:19:07` – `00:25:23`)

**[00:19:07] Armin:** Before the question about **Effect-TS**, one note on JavaScript/TypeScript: we chose it partly because agents can write and extend themselves in that ecosystem today. **[00:19:32]** But when you promise durable storage, the underlying on-disk semantics should be stable and language-neutral enough to eventually port the engine to another language without losing a two-year-old Slack bot's data. **[00:19:57]** The code may stay TypeScript forever, but data should not be hostage to TypeScript implementation tricks.

**[00:20:25] Mario:** We didn't build Pi Durable on **Effect-TS** because it doesn't solve our central problem. Effect is fantastic for **in-process structured concurrency**, typed errors, dependency injection, cancellation, logging, and tracing, **[00:20:52]** but **Effect-TS core provides zero durable execution**. A stack of `A → B → C` works beautifully in memory, **[00:21:21]** yet Effect can't restore the call graph after process death. To add durability, you end up building an explicit task/activity engine anyway—**[00:21:47]** exactly what `@effect/workflow` does (its "activities" correspond to our tasks)—but you inherit **the entire Effect ecosystem and generator-based semantics**. **[00:22:11]** We wanted a self-contained, portable foundation rather than forcing all downstream users to buy into Effect's runtime and dependency graph.

**[00:22:35] Armin:** I'm personally using Effect in some *other* TypeScript side projects—software-factory experiments, for example—because **[00:23:02]** it forces some valuable discipline: structured errors instead of thrown exceptions, composed services, and stronger guardrails when agents are writing TypeScript. **[00:23:27]** But I've repeatedly built the same prototype *with* and *without* Effect, and it's not clear the Effect version is always better for the agent; it generally produces more code, which is itself a maintenance cost.

**[00:23:49]** I'd love to see languages like TypeScript natively express some of these ideas—`Effect.gen` and service declarations as language primitives—without needing library-level hacks. **[00:24:13]** But for a **foundation framework**, Effect's ecosystem is "viral": once your database, logging, and error systems depend on Effect, every user inherits that choice. **[00:24:36]** That can be perfectly fine inside *one* application, but it's a harder sell in a low-level library others will build on. **[00:25:00]** We're not dunking on Effect—it is excellent, and for TypeScript *applications* we often recommend it. We just didn't want it as Pi Durable's core substrate.

### Feedback, Open Questions & Dogfooding (`00:25:23` – `00:27:26`)

**[00:25:23] Armin:** We want people to try Pi Durable—start with the **vacation-planning example** in the repository—and tell us whether the task/data model actually solves real problems *before* we rewire more products around it.

**[00:25:48] Mario:** Does that mean Pi coding agent itself might move to Pi Durable?

**Armin:** Possibly, but also we'd build higher-level helpers on top of the core—for instance, better **state-management abstractions**—if users show they're needed. **[00:26:15]** We're fairly confident in the low-level storage structure, but we need to see what sugar makes both human-written and agent-written applications easier. **[00:26:43]** Earendil is betting its own future products on Pi Durable and will dogfood it by building narrowly scoped production tools in the coming weeks, publishing both source and lessons learned. **[00:27:11]** And don't be surprised if new faces join these Monday Meditations. Bye-bye!

---

## Part 2: Raw `sayneat` ASR Segment Log (`whisper`)

Verbatim segment output from `sayneat --transcribe --language en --transcript-format markdown`:

**[00:00:00] Speaker:** Why durable? So Pi, the coding agent, has historically been you are a single human, you sit in front of a computer or you have a remote machine and you SSH into it and you start your Pi session, you do a thing and you stop the Pi session and then you usually don't care about the session anymore. So it's more like a one-to-one relationship. The sessions are ephemeral, more or less.

**[00:00:25] Speaker:** and everything fits snugly into memory as well because pi historically loads the entire session into memory um just to do a bunch of things um it's not entirely necessary it's just a historical artifact stemming from the fact that it's a one-on-one ephemeral session usually not super long right however does that fit all agentic applications

**[00:00:50] Speaker:** i guess the answer is no if you want to have like a slack bot that stays with you for years and years and can answer multiple people in parallel or have threats and answer there pi is not your best option it can be done and we have like piedalf our discord bot who's been asleep for a couple of months because it was not so useful um but it's

**[00:01:15] Speaker:** kind of not what pi the coding agent was built for so early this summer we decided we needed a different kind of substrate a different kind of framework or library or whatever you want to call it where we can ask that that models that allows you to model this kind of agent or agentic application as well long-running agents multiplayer this multiple users or other agents can interact with each other

**[00:01:43] Speaker:** And not everything should be in RAM, in memory, in total. And it should be able to run anywhere. Like Pi is obviously mostly bound to a computer-like system. We also want to run on Vercel, on Cloudflare, on E2B, on whatever you can come up with, where the computing substrate is potentially...

**[00:02:05] Speaker:** different than a process in an operating system. For example, CloudFair Durable objects, it's an entirely different execution model than what you have in a process in Node on your Mac or Windows machine. So yeah, and that was how Durable was born. And I think it's also kind of useful to just point out what maybe some of the classical limitations are of Pi's existing session model.

**[00:02:29] Speaker:** and why it works quite well for the coding agent, but like why it shows some limits. And actually, I think to a large degree, those limitations also share with a lot of other agents. So for a start, it writes JSON-L files, and they're definitely useful. There's nothing fundamentally wrong with them, but they're append.

**[00:02:53] Speaker:** So it's not very easy to rewrite those files. And as you're putting larger and larger workloads into them, they're accumulating a lot of intermediary results potentially that are potentially wasteful. But the second thing is also that if you are going to have sub-agents,

**[00:03:18] Speaker:** you would actually have to split that across dependent sessions. So PI's tree works really, really well, particularly if you are single writer, single user, you can navigate to different part of the tree, rewind the session, do some stuff. But modeling sub-agents into a single session would interleave lines.

**[00:03:42] Speaker:** would require some locking that doesn't exist today. So like, the entire tree system as it exists is very cool, but doesn't have some limitations, let's say. So a lot of the work towards durable, like started I think in some way or another by figuring out how to make this stuff work with a database.

**[00:04:07] Speaker:** And really, I think there are multiple things. Like, durable means you should be able to stop and start it again. So it's like, it suspends and picks up work. And that if you were to have subagents in it, or you were to have multiple parallel things in it, it would extend to all the branches which are active at any point in time. And then the second part is that while Py...

**[00:04:32] Speaker:** is quite durable even today. It is very easy to build stuff with it where you cannot pick up the work and even the core agent loop that we have today, if you were to continue it could not continue on its own. So if you were to shut down and you bring it up, you would have to write continue or something into it to actually continue to work.

**[00:04:57] Speaker:** there are a lot of features that you might want to put into Pi that require extra state to be persisted along the way. So the classic example would be if you interrupt a tool execute in order to ask the user for approval, which again, not really the most useful.

**[00:05:20] Speaker:** case right now because I think tool approvals are largely gone, but you could not really suspend the agent at this point in time and say like, hey, we need to figure out if we can go ahead or not and then continue from there. So it's like the system is quite limited in being able to suspend at points where we didn't intend it unsuspending before. Yeah, I think we should probably just go through what durable means because

**[00:05:44] Speaker:** we throw it around but not a lot of people are actually very familiar with the concept. So in old Pi and not all time Pi coding agent you start a session you let the agent do something your machine dies you spin up Pi again the same session and that Armin said you have to write continue. If there was an extension that did something in the background that extension needs to be written in such a way that it actually spins up the background work again and

**[00:06:12] Speaker:** PI Coding Agent didn't help the extension with that at all. Everybody had to reinvent how to do that. If you had a tool that was being executed when the process crashed, that tool is just aborted and not run again, and the agent has to figure out if it should run it again, and if so, how, and if the tool execution was a destructive thing or not, and so on and so forth.

**[00:06:37] Speaker:** um and then pi doesn't have real concurrency um meaning you always have a single agent loop and if the process dies we do not recover within that agent loop so an agent loop is basically get the user input send it to the llm get the response back check if there's tool calls execute the tools and then do that in a loop until the llm says i'm done

**[00:07:04] Speaker:** in PyCodingAgent, that just goes away. We do not keep track of where we are in that loop basically, right? So with PyDurable, we introduced a bunch of things that make this automatic basically. So it kind of forces you into a durable way of thinking. So first of all, that loop I just described, that is actually decomposed into what we call tasks. And the task is basically just saying

**[00:07:30] Speaker:** I intend to do a thing. I store this in a storage so I can remember it later. I do the thing and then I store the result of the thing I did, right? So this gives me kind of like a sandwich and I can resume at any point here. I can resume in between intent and execution of what we call the effect and in between the effect and the final result and after the result, right?

**[00:07:58] Speaker:** And this is very nice because now you just write a thing that says I'm about to do the thing, I am doing the thing, I did the thing. And if you resume, we know exactly where in this sandwich you were and can resume from there. And this extends to everything. This extends to the request that's being made to the LLM provider. This extends to tools which can now mark themselves as replay safe. For example, a read tool is replay safe.

**[00:08:24] Speaker:** you can just call it again and you get whatever. A sub-agent tool is also replay safe because that same agent runs the same tasks as the main agent. So all of this durability of the execution graph applies to it as well. So that agent can just be spun up again and be told, not even be told, it automatically does continuous from where it left off.

**[00:08:50] Speaker:** and so this is probably the biggest selling point of pi durable we took some inspiration from structured concurrency it doesn't cleanly apply to everything in an agent which to me was a very interesting observation so structured concurrency is basically something owns another thing that does something and this other thing is not allowed to survive

**[00:09:14] Speaker:** past the lifetime of this. This works for like 90% of tasks inside PyTourable, but there's a handful of things that need this child execution to survive the lifetime of the parent. So it's not 100% structured concurrency, but it's very close to that. And it gives you an escape hatch if you don't need it.

**[00:09:35] Speaker:** Yeah, that's durability. I hope any of that makes sense. And I think there's another thing worth mentioning. So if you go to the Arendelle Works GitHub repository, you will find that there's a project called Absurd, which is a durable workflow engine sitting on top of Postgres. And we built that originally to support a Pi-driven agent, which is called Lepos, to basically...

**[00:10:00] Speaker:** continue and suspend across basically a cloud deployment. So when we built this original, the assumption was sandboxed are quite expensive. So we want to build the agent in a way where you just distribute it to any worker that wants to work on it and continue work doing there. And unsurprisingly, the problem that we ran into quite early on, I think a lot of people ran into it, is that there's a lot of state that's not just the agent state.

**[00:10:27] Speaker:** So initially just like transmitting the session transcript around was obviously not enough. Agents love to write to the file system and so forth. And so you very quickly discover that durable workflow engines are great, but unless the agent harness actually really supports them well, that's not enough. So like the agent harness in itself needs to be durable.

**[00:10:53] Speaker:** Now, that doesn't mean that everything becomes durable, right? So it's like if the file system now holds on to really important data, you also need to find a way to either snapshot that or you build the agent around in a way that it can go away. And so I think like for someone who is looking at this and say like, hey, we have a Dora workflow engine, all of our problems are gone. It's like you might still want to use it because it might still be useful. But...

**[00:11:17] Speaker:** just having that did not actually make your agent durable. And in fact, there's still a chance that the agent will not come out particularly durable out of the box if you let the agent just write files to file systems that you never bring back or stuff like this. There's things inside the harness that can all be durable, but the harness also operates on an external environment.

**[00:11:44] Speaker:** And in the effect sandwich, which I described earlier, the intent is the durable part inside the harness, the effect, which is write to a file, execute bash, call some service, deploy something, blah, blah. That is the external system, and you do not have control over that. Well, usually. So the only way to make this part durable as well is to have some kind of, and I can't pronounce the fucking word, im dem potency. Basically, if I say deploy with the ID, blah, blah, blah.

**[00:12:12] Speaker:** and they call this again and the deploy for that ID is already running, it shouldn't trigger again. That's what I'm saying. So if your external system works like this, great. File systems don't work like this unless you have like a snapshotting file system. But yeah, the thing with durability is you can have a workflow engine like temporal or absurd or I don't know what other stuff exists out there. But then you run into issues of atomicity.

**[00:12:38] Speaker:** like for durability to work everything that needs to be durable in one step needs to be atomically persisted and if you have this outside of the agent then anything inside of the agent that needs atomic persistence for durability needs to be shoehorned into that somehow and that really doesn't quite work so that's why we decided for pi durable to actually

**[00:13:02] Speaker:** make it a durable workflow engine itself which solves a lot of problems because it also allows you to build your own tasks that run inside this scheduler and durable scheduler for your own application and it also allows you and that's the second part of durability persistence of state not only of the harness but also of your application now obviously you do not want to

**[00:13:25] Speaker:** stuff every application state you have into the harness storage but what you can do is you persist large blobs for example into your own storage and then inside the harness storage you persist a pointer to that persistent blob and with that it's very easy to have like durable execution and durable storage of state

**[00:13:49] Speaker:** I think another thing worth remembering here is so absurd like Temporal and I think that gazillions of other durable workflow execution engines out there, they were actually largely built on one premise that is now quickly being invalidated and that premise was that

**[00:14:12] Speaker:** you can actually cheat on durability quite a bit by assuming that the code that is durable is sort of maintained by an expert programmer. And I'm saying this because the way almost all the durable workflow engines work today is they either say like your code has to be fully deterministic on the workflow orchestration part so that if I

**[00:14:37] Speaker:** suspend for like a week and I come back in a week later, the code is the same. So I just run through all the checkpoints, I'm pulling the data as it was written into the durable storage and I'm continuing from there. Or it has to be written in a way that is maybe non deterministic, but all the branches that you were taking on the durable information is still compatible or has like explicit code in its upgrades. And

**[00:15:02] Speaker:** The problem with this with LLMs is that we are now living in a world where the agents are writing their own code. And it's not that the agents cannot be expert programmers, but the agents, it is very hard for them to basically maintain like a perfect understanding of all the possible tasks that will ever come by again in a durable state.

**[00:15:25] Speaker:** And so this is an unsolvable problem, but the tradeoff now is less to make it friendly for a programmer by abstracting it away, but to make it a lot more explicit. Because if it's explicit, then the agent can see it, it's like, oh, I wrote this story information away and we need to load it again. So the tradeoff actually now is sort of almost entirely inverse to what we did with Absurd, where we tried to make it as friendly for a human programmer to do. And now it's like as...

**[00:15:51] Speaker:** in your face. So the DLLM is, there's going to be a little bit more code, but the LLLM is going to be explicitly going through checkpoints. So like as an example, state suspension in Absurd was like, yeah, like every time you went to a step, we would increment the counter. And so like if you, if you loop for this four times, then there's a hidden like first time, second time, third time and so forth.

**[00:16:17] Speaker:** in PyDurable, it's just a memo function where you give it a name and that's the name. And if you want to version it, you version it. So there's a lot less hidden magic in Durable than there is in Temporal or Absurd. Yeah, definitely. Like the workflow scheduler is like 1,200 lines of code that you can actually read and understand.

**[00:16:41] Speaker:** And it's very easy to reason about the execution graph. And that is actually the difference to temporal or absurd. In temporal or absurd, you kind of pretend you're writing a box standard JavaScript program and it just will magically pick up from where you left off, right? That's more true for temporal than absurd, I think. And that is, as you said, for humans, a great model because you kind of sort of understand. But then if you actually use it in anger, you figure out.

**[00:17:09] Speaker:** ah they actually have to do a lot of to make this work like something as simple as set time out they have to kind of um hook into and ensure that it works with this and the biggest problem actually with these kinds of workflow engines is that you have an execution graph like function a calls function b calls function c and then somewhere in there

**[00:17:32] Speaker:** We stopped the process and now we restart it and now we have to reestablish the call stack, right? Function A, function B, function C. So how do you do this? You have to replay the fucking shit. And the replay works like this. You go into function A again and function A calls something that says do the thing and instead of actually doing the thing it gives you the last result.

**[00:17:54] Speaker:** the thing did the last time you ran it. Then you take that and you call function b with that and that does the same thing and then you take that and call function c and it's a terrible model actually if you think about it because it requires a journal of everything and it reruns the entire code and if anything as Armin said changes in any of these functions you are fucked. One of the biggest criticisms of temporal is that versioning is just terrible. So what

**[00:18:19] Speaker:** this PyDurable actually do. PyDurable doesn't give you a classic call stack of JavaScript functions. PyDurable gives you a tree of tasks and each task is self-contained. It can call other tasks and wait for them and that's trivial to reestablish compared to a normal JavaScript function call graph and that's the big difference here.

**[00:18:44] Speaker:** The units of work are very small, are very easy. The intent, effect, storage kind of model. And if you want to do more things in parallel, you can. It's very easy. You just create a new task and other tasks can wait for that. And that's it. And it's very super easy to kind of reestablish that virtual call graph, if you want to call that.

**[00:19:07] Speaker:** So since we already talked about the effects. Oh yeah. We should maybe talk about the other elephant in the room, which is effect.js. And before we talk about effect.js, I have a little side note here on the sort of constantly implied elephant in the room, which is JavaScript in the first place. And I think this again is TypeScript.

**[00:19:32] Speaker:** And it's TypeScript because we really like the idea of agents extending themselves. So it's like right now JavaScript seems like a good environment. But I also want to say like in many ways what we are trying to do here is we're trying to build almost like a way of building an agent and that stores itself durably. Durable storage means commitment to some stable

**[00:19:57] Speaker:** system that you should be able to describe in a way where you could rebuild it in a different language, right? So it's like, keep in mind, it's like this is for sure JavaScript right now and might even be JavaScript for a very, very long time. But the goal is that the system in itself is so, like, you should be able to write an agent in this that maintains a two-year-old Slack channel and then you eventually want to rewrite it in TypeScript, but you can pick up the data as it was, right? So that the idea here is like that the underlying system.

**[00:20:25] Speaker:** is a trustworthy foundation to build on. So why did we not use effect.js? Because it didn't solve any of our issues. So out of the box effect.js is great for in memory, in process, structured concurrency, for example, along with a metric ton of other stuff like structured errors, dependency injection, cancellation and logging or telemetry traces and all that. It's fantastic.

**[00:20:52] Speaker:** Truly fantastic. Although I have to say that one of the maintainers recently said he found out he can no longer write EffectTS himself. But it's not a problem because agents understand it. So again, we love EffectTS and I think it's the right solution for many, many problems. But for us, it didn't solve a problem because EffectTS are out of the box. That's exactly zero for durable execution.

**[00:21:21] Speaker:** So the function A, function B, function C thing, that works great in memory, but FACTS doesn't give you any primitives to re-establish that call graph if you have to resume the process. So then the question is, okay, if it doesn't help us with durability, can we get anything else out of it? And how hard would it be to add durability to this? And it turns out adding durability to this

**[00:21:47] Speaker:** basically ends up looking like what we have a task-based workflow engine there is effect as workflow the package or effect slash workflow and it's basically that they call tasks activities and and it's basically the same thing except you also inherit all of effect yes and we didn't want to make that it's not a bet because a lot of people

**[00:22:11] Speaker:** built on effect.js, but we want it to be self-contained and in terms of portability, it's actually very easy to port pi-durable to something else. Ask me how I know. It's less trivial to port effect.js and its generator-based semantics to something else. So ultimately, that's why we decided against effect.js.

**[00:22:35] Speaker:** And I also think like a useful, so I actually think like effect is quite useful. I don't actually think it's particularly useful for durable for a bunch of reasons, but I did in an attempt to use what we built and also to like a lot of the side projects that I'm doing just to figure out like how to build a software factory and things like that are in fact based on effect. And the reason they're based on effect is because I think effect does actually solve

**[00:23:02] Speaker:** some of the guardrail problems today because like for instance it strongly encourages you not to throw exceptions. It strongly encourages you to compose services. So it is a pretty useful crutch almost to get a little bit of structure into a TypeScript project where it would otherwise not have a lot of it when you leave an agent to it. But simultaneously

**[00:23:27] Speaker:** if I then start the same project without effects, like I did this a bunch of times now, like build this with effects, build it without effects, it's actually not entirely clear that the effects solution is also definitely better for the agent. Because for the very least, you actually do end up ironically with more code usually. And more code is still a little bit of a challenge for this.

**[00:23:49] Speaker:** But I think like the effect people are on the right track in general about like expressing software like this. And I already like proposed to at least two of them like, why not try to build like build it into TypeScript, like have a version of TypeScript that expresses effects. Because then a lot of these hacks that are currently there.

**[00:24:13] Speaker:** with like effect gen and like the service declarations might actually become core permittives of a language. I definitely want someone to do some experiments there and see where it goes. But I think like the portability part about it is a pretty big part. Like the effect adds a lot of effect to like...

**[00:24:36] Speaker:** like the effect ecosystem. It's viral basically. It's very viral. Like even using a database usually goes through other effects libraries. And so you inherit all of that, which you might individually want to do if you build an application. I think it's a much tougher sell if you want to build a foundation framework that other people then use because you would basically

**[00:25:00] Speaker:** force that choice onto the user, which is pretty tough. Again, we are absolutely not dunking on the fact we actually really, really like it. And if you're building applications, you should use it. If you build applications with TypeScript. Yeah. So yeah, so that's what we have today. I think like one thing that

**[00:25:23] Speaker:** we want people to play with it and particularly see if the data model that we have makes sense. And I think like the vacation example that we have in the repository is a good starting point because we would like to know that this solves your problems before we fully commit to it and then rewire the world on top of that.

**[00:25:48] Speaker:** But that you mean rewiring PyCoding Agent? For instance, the PyCoding Agent on it, or just to build more functionality that people might want to have because the core doesn't support it yet. I know that some of the people that were playing with it already said, "Hey, maybe there needs to be more abstraction over the state system." Whatever we would want to build on top of that, even just to assist people to building with it.

**[00:26:15] Speaker:** Ideally, we know that the core data storage structure system works. So I have high confidence that this kind of low level API that we now have is a good primitive pending some plus and minuses. But I do agree that, for example, some sugar on top of it, specifically with regards to state management, is probably a good idea, not just for humans, but for agents as well. It's just unclear to me.

**[00:26:43] Speaker:** what a nice abstraction there would look like. And also, we are not just relying on external builders using PyDurable to figure out what works and what doesn't. We are actually betting on this for all of our Errandil products going forward. And in the future, that means in the next couple of weeks, we have a bunch of team members who will use it in anger, build some tools that we actually use in production that are very focused on a specific task, and we will document our journey and what we learned. And obviously,

**[00:27:11] Speaker:** also provide the code that we that we created in a part of that process so other people can get inspired by that also don't be surprised if there's some new faces coming up on these meditations in the future bye
