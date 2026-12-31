---
layout: features
lang: en
permalink: /features/code-mode/
kicker: Built-in opt-in harness
title: Code Mode
lead: "Let the agent discover authorized tools and compose multi-step tool calls in bounded JavaScript instead of spending a separate model round trip on every read, filter, or loop."
description: "Use H Code Mode to run live async JavaScript tool calls in an isolated QuickJS/WASM runner, cut round trips and context noise, and keep host tool authority explicit."
gallery:
  - artwork: farnese_ngi
  - artwork: leopold_gallery_khm
    wide: true
---

* On this page
{:toc}

## Why use Code Mode

In a standard coding session, every file read, search, or check takes a full model turn and places the entire raw tool output into your conversation history. When a task inspects twenty files, compares two command outputs, or filters structured logs to find three matching lines, most of those tokens are intermediate noise.

Code Mode (`code_mode`) gives the agent two tools instead of dumping every raw schema into the prompt:

- `discover` lists authorized tool namespaces, argument schemas, and result shapes without running any code or starting the WASM runtime.
- `code` executes bounded async JavaScript inside a source-built QuickJS WebAssembly interpreter. The script can call authorized host tools, inspect the returned JSON values, loop or branch on real results, run independent calls concurrently with `Promise.all`, and return one concise summary to the model.

## What improves for your session

- **Fewer model round trips**: Chain dependent lookups, retries, and checks inside one `code` turn rather than waiting on a fresh inference request for each step.
- **Cleaner conversation context**: Filter, slice, and aggregate large directory listings or file reads inside JavaScript so only the relevant facts enter the model's context window.
- **Parallel read and coordination work**: Fan out independent read-only inspections or coordinate bounded subagents with `Promise.all`, `agents.wait`, `agents.start`, and `agents.await`.
- **Same durable session model**: Code Mode runs inside the same local H daemon, commits tool results to the same WAL, and streams live progress to both `hi` and `hiweb`.

## Start a Code Mode session

Native H releases ship the `hi-code-mode` QuickJS/WASM executable and configure its path automatically. Existing sessions keep their original harness; choose Code Mode for a new session:

- **In `hiweb`**: Open **New session** from **Workspaces** and choose **Code Mode**, or switch the harness selector in the composer or **Agent settings** before sending the first message in a new session.
- **In `hi`**: Start directly with `hi --harness code_mode`, or run `/harness` to pick **Code Mode** for a new session.

If you run H from source or embed `hiness` from Hex, build `hi-code-mode` from the repository and point `H_CODE_MODE_RUNNER` at the resulting executable. [Follow the Code Mode setup steps](/docs/setup/#try-code-mode).

## Explicit boundaries and safety

Code Mode changes how the agent composes calls; it keeps H's local authority model intact:

- **Isolated interpreter, host-governed tools**: The QuickJS/WASM guest has no ambient filesystem access, network access, package imports, or provider credentials. Every tool call crosses the live bridge back to H, where current host grants and workspace path checks apply. Authorized host tools run with your OS user's permissions.
- **Bounded execution**: Each invocation allows up to 32 concurrent wire calls, 256 calls total, and a 120-second native runtime deadline. Use direct `wait_signal` and `subagent` tools for longer parked waits.
- **Approval and lease boundaries**: Approval-required inner calls fail closed with `approval_required` before running an effect so you can approve them through the direct tool UI. Contended workspace mutations return `workspace_busy` instead of parking inside the script.
- **No blind replay**: Interrupted JavaScript never restarts automatically, and catching an error does not undo an earlier side effect. Inspect your working tree before retrying unsafe work.

[Review Code Mode security limits](/docs/security/#run-code-mode-with-delegated-tool-authority), [read the architecture contract on GitHub](https://github.com/parlant/harness/blob/main/docs/architecture/code-mode.md), or [return to all H features](/features/).
