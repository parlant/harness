# Monday Meditations (October 12th, 2026): Self-Modifying Software & Harnesses — Mario Zechner & Armin Ronacher (`@pidotdev`)

- **Video URL:** https://www.youtube.com/watch?v=o8B0_OlCL78
- **Title:** Monday Medications October 12th 2026 *(published on YouTube with typo "Medications" for "Meditations")*
- **Speakers:** Mario Zechner (`@badlogic`) & Armin Ronacher (`@mitsuhiko`) — Earendil Works
- **Channel:** Pi (`https://www.youtube.com/@pidotdev`)
- **Date:** 2026-10-12
- **Duration:** 00:14:16 (856 seconds)
- **Audio SHA-256 (`audio.webm`, format `251`):** `a00ea3de09e148c223fe00cbbc92492f46e11a86d0175897816f99279bdcdde2`
- **Transcription Tool:** `sayneat --transcribe --language en` (local `sherpa-onnx` Whisper Turbo, 34 speech windows)

> **Video Description:**
> Mario and Armin are talking about self modifying software and harnesses.

---

## Video Chapters

- [00:00 — The rise of self-modifying](https://www.youtube.com/watch?v=o8B0_OlCL78&t=0s)
- [01:09 — Defining the harness concept](https://www.youtube.com/watch?v=o8B0_OlCL78&t=69s)
- [02:17 — Limitations and boundaries](https://www.youtube.com/watch?v=o8B0_OlCL78&t=137s)
- [04:29 — Engineering requirements](https://www.youtube.com/watch?v=o8B0_OlCL78&t=269s)
- [06:55 — Learning from the industry](https://www.youtube.com/watch?v=o8B0_OlCL78&t=415s)
- [09:27 — The future of computing](https://www.youtube.com/watch?v=o8B0_OlCL78&t=567s)
- [12:25 — Closing thoughts](https://www.youtube.com/watch?v=o8B0_OlCL78&t=745s)

---

## Part 1: Edited Study Transcript (Technical Terms Normalized)

Bracketed timestamps correspond to the `sayneat` speech windows in Part 2. Speaker attributions (`Mario` vs. `Armin`) were verified against the video and turn boundaries, and phonetic ASR errors (such as *Claude Code*, *Pi Durable*, *slop something up*, *Superconductor / Rex*, and *David Cramer*) are normalized inline for readability; the unmodified `sayneat` ASR output follows in Part 2.

### The Rise of Self-Modifying Software & Harnesses (`00:00:00` – `00:01:11`)

**[00:00:00] Mario:** Hi Armin, welcome to Monday Meditations.

**Armin:** Hello.

**Mario:** So what are we going to talk about today? I heard the new cool thing is self-modifying software, right?

**Armin:** Yeah. Interestingly enough, despite the fact that this has been a topic for quite some time, over the last two weeks **[00:00:24]** it has popped up quite a bit more than before—in two ways. First, people started building or playing with the idea of a **self-modifying harness**—and in an extreme version of that, starting with *no* harness, just one initial prompt, and letting the model **[00:00:50]** build the harness and then build the software into the harness. Second, closely related to what we're doing right now, we're modernizing and rethinking how **plugins** should work in a harness. So maybe let's start there: Mario, what *is* a self-modifying harness, **[00:01:11]** and why is everybody talking about it right now?

### Defining the Self-Modifying Harness (Claude Code "Mods" vs. Pi) (`00:01:11` – `00:02:29`)

**[00:01:11] Mario:** It's a `while` loop that can write additional `while` loops on top of itself! *[laughs]* I think the whole discussion kicked off when Anthropic declared they had just invented self-modifying software by adding "mods" to **Claude Code**—so I congratulate them on that invention. **[00:01:36]** Plugin systems have existed for years, and Pi was doing self-extension before it was cool. That said, we've been pounding on the self-modifying part since late last year because we believe it's the future, and it's nice to see everyone hopping on that train—even OpenAI just published a blog post ending with *"we believe in a future where software **[00:02:03]** is malleable and adapts to the user."*

### Boundaries, Fork Divergence, and What Stays Fixed (`00:02:03` – `00:04:52`)

**Armin:** It's pretty obvious that malleable software is a good idea—and also that it's *really hard*. One question worth exploring is: if software modifies itself, should there be limits to that, or should it turn into **[00:02:29]** whatever it wants? For instance, we spent a lot of time figuring out the durable part of the harness. If the only predefined thing in your software is the harness and everything else builds itself, why should even the harness be fixed? **[00:02:55]** We don't necessarily know yet what the "durable" piece of software is in the long run—not in the workflow-durability sense, mind you, just *what remains fixed*. **[00:03:18]** Even with the latest frontier models, having software completely rewire itself without any boundaries doesn't seem right.

**Mario:** There are different levels to it. **[00:03:39]** **Level one** is personal software: I sit down in my garage and tell the agent, *"write me this bespoke piece of software or game,"* and as I use it I say, *"hey, change this and fix that."* Evolving personal software for yourself over time works great. **[00:04:01]** The problems start the moment you **share** it with somebody else: how do they stay up to date? How do they evolve their own changes in their copy and share improvements back with you? Suddenly you have two diverging source trees, and merging arbitrary agent-generated rewrites across different people and agents is bad **[00:04:26]** and simply will not work.

**Armin:** For software targeted at software developers, you can get away with a lot. But if the goal is to bring malleable software to the broader economy—to people who aren't software engineers—**[00:04:52]** you need much more stability.

### Engineering Primitives: Multi-File Plugin Reload & Crash Isolation (`00:04:52` – `00:07:09`)

**Armin:** Right now it feels like it's not *just* about malleable software; we're looking for well-defined services and building blocks that the platform provides for the agent to hook into—**[00:05:17]** fixed points inside an otherwise malleable system.

**Mario:** That's something I've tried to communicate over the past 12 months: **you still need fundamental primitives that constrain what the agent can fuck up.** Take the simplest possible example. Suppose you have a plugin system in a coding harness and you tell your agent, **[00:05:46]** *"Build me a new plugin,"* and that plugin consists of four files. How does the harness's plugin loader know *when* to reload? It doesn't! Watching files gives you no signal of when the agent has finished editing a coherent multi-file change—it's like the halting problem. You can speculatively reload on every edit until the files happen to parse and load together, **[00:06:14]** which is wasteful and broken, or you give the agent an **explicit transactional primitive** to trigger the reload once it knows all four files are ready.

And even that tiny problem immediately reveals the next one: what if the agent loads a buggy plugin into the harness, **crashes the harness**, and now the user can no longer talk to the agent to fix the bug because the harness is dead? **[00:06:40]** TL;DR: you need thoughtfully engineered primitives that constrain the agent and isolate errors the agent makes without breaking the host application itself.

### Industry Hype vs. Maintenance Reality (`00:06:40` – `00:09:17`)

**Armin:** Figuring out *which* primitives we need is still in a learning phase across the whole industry. **[00:07:09]** Plugins need well-defined shape, sandboxing, and network communication boundaries—yet excitement often runs way ahead of what anyone has actually solved. **[00:07:33]** When we open-sourced **Pi Durable**, there was an immediate flurry of people building on top of it, even as Pi Durable itself was changing and getting rewritten because we discovered things it didn't do yet. Turning that early excitement into a long-term stable base is an interesting conundrum.

**[00:08:00] Mario:** As we already saw last year: **it's very easy to slop something up; it's very hard to keep something alive.** I give any of these projects only as much lifetime as the maintainers are willing to actually maintain that garbage—including our own garbage, obviously. Ultimately these ecosystems live and breathe through the humans who use them, **[00:08:26]** keeping those humans entertained and giving them a **stable playground** where they know *"I can come back to this tomorrow and it will still work."* That's the real differentiator. I don't know if we'll ever get one universal standard that solves everything, though we might get partway there in a couple of years.

**[00:08:50] Armin:** Some pieces establish themselves simply by surviving long enough—**MCP** at this point isn't going away, so it has utility from its sheer continued existence.

### Why Multi-Surface Durable Plugins Are Harder Than MCP (`00:09:17` – `00:11:20`)

**[00:09:17] Armin:** We haven't found an equivalent standard for **plugins** yet, because plugins are much trickier.

**Mario:** *Way* trickier! MCP is literally just: *"What RPC methods do you have? Great, let me send you a JSON blob."* A real plugin system has to span **multiple surfaces**, be **networked**, be **durable**, **[00:09:42]** and as soon as you include **rendering surfaces**, you're dealing with completely different UI stacks—web, native desktop, mobile, whatever. That alone is a massive pain, so I'm not bullish on a universal cross-platform standard for full UI+harness plugins anytime soon (though I suspect the Superconductor / Rex folks might be building something in that direction).

**[00:10:04] Armin:** There's definitely a growing desire for it, even if it's going to be an agent war.

**Mario:** It's going to be a lot of pain. And then you have to extend all of it into the cloud too, because ultimately you don't want to babysit local computers—you just want to talk to an agent regardless of where it runs or whether it uses a persistent VM or an ephemeral **[00:10:31]** sandbox (like **David Cramer** joked yesterday: *"if you're using persistent VMs, you suck, man"*).

**Armin:** We can almost all imagine what that future looks like, even if the path there isn't clear yet: I'd love to stop thinking about *where* my computing resources live and have them just be there **[00:10:58]** at the right moment.

**Mario:** I actually want *less* computer in my life—I have three laptops sitting around me right now, and if nothing reminds me they exist, maybe I'll use them less!

### The Harness as a Bootstrapping Compiler & Why Code Mode Isn't Durable (`00:11:20` – `00:14:16`)

**[00:11:20] Armin:** Wrapping up what we've learned: I'm very bullish on **"the human builds the core harness once."** Not that computer-generated harnesses won't exist in the future, **[00:11:45]** but **harness + durability + networking + a principled plugin model**, if designed carefully, forms a stable core platform **[00:12:09]** and foundation to stand on.

**Mario:** It's like a **bootstrapping compiler**: you hand-build the absolute minimum set of rock-solid primitives, and once the compiler can compile itself, the real fun starts.

**Armin:** We're also actively soliciting feedback—we've been getting super helpful early issue reports on Pi Durable while **[00:12:38]** dogfooding it ourselves.

**Mario:** We're suffering through it ourselves, yes! *[laughs]*

**Armin:** Including suffering through the consequences of having **Code mode** and everything that entails. Code mode gives people a taste of self-modification, **[00:13:01]** **but Code mode itself is not durable—you cannot persist new self-written tools back into the harness loop** through ephemeral script execution alone, even though lots of people are trying.

**Mario:** Interesting times. Just remember, kids: we were first! *[laughs]*

**[00:13:23] Armin:** It's great to see validation on self-modifying software now that everyone is jumping in.

**Mario:** Having spent real time in this space already, we know it's much less rosy than it looks in a launch demo—and watching the big players hit **[00:13:48]** the exact same errors with their new "mods" that we already made is going to be entertaining.

**Armin:** All right, that's all for today—we'll gather more feedback this week and share our learnings next time. Have a nice one, bye-bye!

---

## Part 2: Raw `sayneat` ASR Segment Log (`whisper`)

Verbatim segment output from `sayneat --transcribe --language en --transcript-format markdown`:

**[00:00:00] Speaker:** Hi Armin, welcome to Monday Meditations. Hello. So, what are we going to talk about today? I heard the new cool thing is self-modifying software, right? Yeah, interestingly enough, I think despite the fact that this has been a topic for quite some time, this last two weeks it has

**[00:00:24] Speaker:** popped up quite a bit more than it did before. And I think there were two ways in which this has come up a little bit. One is people started to build or play with the idea of self-modifying harness. And in sort of an extreme version of this, maybe even you started with no harness, just one initial prompt, and then you let the model.

**[00:00:50] Speaker:** sort of build the harness and then build the software into the harness and stuff like this. Yeah, and then obviously also I think maybe a little bit related to what we are doing is we're also now modernizing like or rethinking how plugins should work in a harness. So maybe we start talking about like Mario, what is a self-modifying harness?

**[00:01:11] Speaker:** And why is everybody talking about it right now? So it's a while loop that can write additional while loops on top of it. Yeah, it's quite interesting, actually. I think the whole discussion started when Anthropic declared they have now invented self-modifying software by adding mods to cloud code. So I congratulate him for that invention.

**[00:01:36] Speaker:** I mean, plugin systems have existed for years and the Pi was doing this before it was cool. It was pretty obvious. That being said, we've been pounding on the self-modifying parts since early or end of last year. And we think that's the future. And it's very nice to see everybody hopping on the train of that. Like, I think even OpenAI now, what did they do? They also had a blog post where at the end they're like, we believe in the future where the software...

**[00:02:03] Speaker:** is malleable and adapts to the user. So I think it is very obvious in a way that this is a good idea. It is also really hard. And I think one of the things that I thought would be interesting to talk about is if the software sort of modifies itself, which it should, are there any limits to that? Or should it be...

**[00:02:29] Speaker:** turning into whatever it wants. And I think an interesting part here is that, for instance, we spent quite a bit of time figuring out like the durable part of the harness. So actually making like, if the only thing in your software is the harness and everything builds itself, like why is the harness the thing that should be defined? And I actually think that the harness is not any different than any other piece here.

**[00:02:55] Speaker:** In a way, we don't necessarily know in the future of like what is sort of the durable piece of software, not in a sense of like the durable harness, but like what remains. But it's kind of interesting to sort of explore this right now. And yeah, and...

**[00:03:18] Speaker:** I don't know to which degree we have a running hypothesis here, but even with the greatest and latest models, having software that completely rewires itself without any boundaries doesn't seem entirely correct, I would say. Yeah, I mean, there are different levels to it, right?

**[00:03:39] Speaker:** Like I can sit down in my garage and say, hey agent, write me this bespoke piece of software. And then I start using the software and I tell it, hey, can you please just change this and fix this? And it's not necessarily some kind of production software, but it might be a game or whatever, and that can also be self-modifying. So that's level one, right?

**[00:04:01] Speaker:** personal software that you evolve for yourself over time now what happens if you share this with somebody else how do they keep up to date how can they get their own stuff into their version of this and share it back with you and so on that's where the problems start because now you now you have two different source trees basically um and merging that across agents across different people is bad

**[00:04:26] Speaker:** and will not work. So I think an interesting part here is that as far as software for software developers, you can probably get away with a lot. But surely the goal here should be that this goes to the economy at large and sort of sits with someone who is not as much of a software engineer and then...

**[00:04:52] Speaker:** you probably need a little bit more stability. And so, one of the developments right now is like it's not just about like malleable software. It almost feels like we're now looking for more and more services and building blocks that everything should provide for the agent to hook into.

**[00:05:17] Speaker:** um so like while the whole thing is malleable then there's like this fixed points yeah maybe or less so yeah i i mean that's also something that that i've tried to communicate over the past 12 months or so that you still need some kind of fundamental primitives and those kind of constrain the agent and what it can up right i give you the simplest example um let's assume we have a plugin system in the coding harness and then you tell your agent

**[00:05:46] Speaker:** Build me a new plugin and that plugin consists of four files. Now the harness itself, the plugin system itself, how does it know when to reload? It doesn't. It has no signal of when the agent is done editing everything. So that alone is a huge problem. And it sounds trivial, but if you don't have, it's like the halting problem, right? So, okay, then you have multiple choices. You can just reload plugins and try until they kind of load correctly.

**[00:06:14] Speaker:** that's wasteful um or you provide the agent with mechanisms to uh trigger the to reload for example when when it knows it's done but just this tiny little problem already shows you that you need some kind of primitives and those primitives need to be thought out because if i load a new plugin into my harness and it crashes the harness and i cannot longer work with the agent because the agent doesn't respond anymore because the harness is dead

**[00:06:40] Speaker:** that's bad right and um so yeah i i tldr is we need primitives for this um that constrain the agent uh and that also can deal with errors the agent makes without breaking the application itself i think one area that um so i i think like this which primitives we need i think we're like in the learning phase i think we have some some hypothesis right now of of which ones we need and that's probably the industry as a whole sort of is learning that

**[00:07:09] Speaker:** like you need a way for plugins to have shape. There's a lot of like concerns about, not necessarily concerns, but like there's a lot of complexity that goes in plugin systems for like sandboxing, for network communication. So like there's these areas around it. But then I feel like there's the excitement runs ahead of maybe what everybody has figured out.

**[00:07:33] Speaker:** Like I find like when we released PyDurable, there was a flurry of people like building on it to the degree where then like PyDurable itself changes and gets rewritten because like maybe they also need something it doesn't do yet. So like how to harness that excitement and also into like a long-term sort of like stable base, I think it's an interesting conundrum right now.

**[00:08:00] Speaker:** yeah i'm not sure i mean as we already saw last year it's very easy to stop something up it's very hard to keep something alive so i give all of these projects as much lifetime as the maintainers are willing to actually maintain that garbage including our own garbage obviously so yeah i think ultimately these kinds of ecosystems live and breathe just through the humans that use them

**[00:08:26] Speaker:** and keeping those humans entertained and giving them a stable playground where they know I can come back to this and it will work. I think that's the differentiator here. I'm not sure if we will ever end up in a situation where we have like this one standard where everybody plugs into that solves all of these problems. But I feel like we might get there in a couple of years, at least on some level.

**[00:08:50] Speaker:** There definitely some things are slowly establishing themselves mostly just for being there. Like MCP at this point is like, it's not going away. So it now has utility just for its continued existence. So there are definitely some sort of pieces that establish themselves. I don't think we have necessarily...

**[00:09:17] Speaker:** I haven't found that yet for the plugin piece because it's trickier. A lot trickier. Like MCP is just what RPC methods do you have and then let me send you a fucking JSON thing. And the plugin system that needs to cover different surfaces, needs to be networked, needs to be durable, whatever. Entirely different kind of worms.

**[00:09:42] Speaker:** also um as soon as you have rendering surfaces you're then talking about different uh stacks like if web you have native you have whatever the you want to that alone is a pain in the ass so uh yeah i'm not not bullish on the standard for that although i think maybe the super logical guys with rex are kind of sort of building something like this i have a feeling

**[00:10:04] Speaker:** Yeah, I think there's definitely a growing desire there to be something, but it's going to be an ancient war. It's going to be a lot of pain. It's going to be a lot of pain, yeah. And then you have to extend all of that into the cloud as well, because you don't want to have computers around anymore. You just want to talk to an agent and it doesn't matter where it runs and it doesn't matter if it has a persistent VM or ephemeral.

**[00:10:31] Speaker:** thing like David Kramer just said yesterday, I think, like, if you're using persistent VMs, you suck, man. That's just basically what he said. I think the crazy thing is like, we can, I think we can almost all imagine what the future should be, but the path towards it still seems to be not entirely clear. Like, I would love to no longer think about where my computing resources are, and they just magically are.

**[00:10:58] Speaker:** at the right point at any point in time yeah i actually want less computer life so yeah maybe that helps with that goal i mean if i don't have something that reminds me like i have three laptops just on this in this area here if i don't have something that reminds me that they exist maybe i don't use them as much anymore

**[00:11:20] Speaker:** So I don't know what we learned this week, but I think we're like everybody else, we're very much excited about what almost like computing could be now that we already... I think like friends, I'm very bullish on the human has created the harness once. Just because I think like the harness in itself is one of the pieces that maybe sort of creates...

**[00:11:45] Speaker:** a little bit of like a core on which software, it doesn't mean like there will not be a harness in the future that is like computer generated, but like as a building block, harness plus durability plus networking and sort of the plugin piece that seems to be something where if it's designed correctly, can be a useful platform.

**[00:12:09] Speaker:** useful foundation for you to stand on um but it's kind of like a kind of like a bootstrapping compiler in that sense yeah like you build out the absolute minimum on primitives and then once you can compile the compiler the fun starts and it's kind of sort of similar here so this was the part i think where we want to solicit a little bit of feedback more from people like what they did with it what they ran into i think we're getting some really useful i think issue reports also on durable early on which is really really helpful and obviously run on our own

**[00:12:38] Speaker:** kind of experiences with it. They're suffering through themselves, yes. I'm also suffering now through the consequences of living code mode and all the interesting sort of things that this causes. But I think we're going to see a lot more experimentation with people like trying to get the harness to be more self-modifiable.

**[00:13:01] Speaker:** code mode is sort of, oh, they're giving people this idea a little bit. But it's like, code mode itself is not durable in a sense, like you cannot put more self-written tools into the loop. I know a lot of people are trying to do this. Yeah, we'll see. Yeah, interesting times. Just remember, kids, we were the first.

**[00:13:23] Speaker:** Exactly. It's great to see a little bit of validation on the self-modifying software piece, but now it's full on, I think. The thing is, we had some time in this space now and we realized that it's less rosy than you think it is. And it's going to be interesting to see the big players deal with all of this pain.

**[00:13:48] Speaker:** because at least for some of these new mods or whatever you want to call them, I already see the same errors that we made. So yeah, interesting times. All right, I think that's all for today. Just a little bit of rambling. We're probably going to solicit some more feedback this week and then maybe we'll all talk about the learnings. Goodie, have a nice one. Bye bye.
