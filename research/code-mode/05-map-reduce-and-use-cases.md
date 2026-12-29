# The first pilot: a systematic test audit

**Status: proposed workflow and acceptance criteria, not an implemented API.** See [execution design](03-tools-and-execution.md) before treating the sketches below as runnable code.

## What Code Mode does—and does not—eliminate

Code Mode can remove the model from the mechanical loop: enumerate files, maintain a coverage ledger, dispatch bounded work, validate reports, and reduce them. It does **not** make semantic test auditing deterministic or replace model judgment with JavaScript. If the task is "understand and improve each test", someone still performs inference for each item. A shell/test runner can determine an exit code; it cannot establish that assertions test the intended behavior.

The useful replacement for today's ad hoc delegation is **one small, consistently specified audit submission per file**, with an explicit input manifest, shared rubric, bounded context, structured evidence and independent validation. Existing subagent machinery is a sensible first inference backend. Code Mode should eliminate *inefficient orchestration of subagents*, not pretend those model calls have disappeared. Do not add a second raw provider API that bypasses account policy and generation recovery.

There are three modes worth measuring separately:

| Mode | Work | Benefit and limitation |
|---|---|---|
| Deterministic inspection | Enumerate, run selected tests in an approved environment, parse output, aggregate. | No per-item LLM cost; cannot judge test quality. |
| Read-only semantic audit | One small audit session per file, produce findings without edits. | Parallelizable with bounded inference; still nondeterministic and potentially expensive. |
| Audit + repair + verify | Audit, inspect production code, propose/apply changes, rerun relevant tests. | Closest to the user's goal; requires disciplined workspace ownership, patch conflict handling and unsafe-effect recovery. |

## Freeze the work list first

A complete audit begins with a **persisted manifest**, not an unbounded live glob in every retry:

- Environment, canonical lease root and selected repository/subproject.
- Base commit plus dirty-worktree fingerprint; do not silently discard uncommitted changes.
- Enumeration rule (tracked tests? untracked included? generated tests excluded?).
- Stable relative path, content digest and item ID for each file, sorted deterministically.
- Rubric/version, model policy, allowed capabilities, verification command policy.
- Item count/size caps, concurrency and aggregate cost/time/call budgets.

Use an environment-aware listing operation eventually; a documented bounded `bash` listing can bootstrap the pilot in a disposable/approved environment. Parse paths as data. Avoid newline-delimited lists when filenames can contain newlines; a future structured list API removes this ambiguity. Shell interpolation of file paths is not safe by default.

**A frozen manifest is not a frozen filesystem.** For the first parallel read-only audit, prefer an immutable input snapshot/resource set covering tests, relevant production code, fixtures and project instructions. Capture explicitly included dirty/untracked files rather than assuming a Git commit describes the user's current work; exclude secrets/generated inputs by policy. Supplying snapshot paths to today's unrestricted `read` is not enforcement—scope the read broker or admit that the child can inspect mutable/out-of-scope data. If a snapshot implementation is deferred, label the run a **live-workspace audit**, record revisions of every inspected dependency, detect changes where possible, and disclose that start/end digests do not prove a consistent snapshot or exclude change-and-revert races. Never label that weaker mode "audited a frozen revision".

A file being enumerated is not proof it was audited. The reducer must join results to the manifest and count missing, duplicate, skipped, changed, failed, interrupted and completed items. If the manifest is empty, report "no files matched" with the enumeration rule, not "all tests passed".

## Per-item contract

Each item receives a small fixed instruction/rubric, file identity, relevant project instructions, authorized workspace and capability policy. It may inspect associated production code and fixtures within bounds; a tiny context is a budget, not an excuse to ignore dependencies.

Proposed output schema:

```text
item_id, path, input_revision,
status: audited | repaired | blocked | failed | skipped,
input_coverage: {snapshot_id, supplied_ranges, total_extent, truncated, disposition},
rubric: [{check_id, disposition, evidence_refs}],
findings: [{severity, claim, file, line_range, evidence, recommendation}],
changes: [{path, base_digest, patch_artifact}],
checks: [{execution_ref, expected_revision, applicability}],
remaining_risks, consumed_budget
```

This is a proposal. H's current subagent result is not this schema automatically. The pilot needs a validator and a bounded repair path for malformed model reports. Invalid output is not success; preserve the original report as an authorized artifact and mark the item `invalid_result`/failed. Code execution can validate structure, not the truth of claims. A claimed test pass must link to a committed host-owned `execution_ref`, scoped to the job/item and binding normalized command, environment, actual input revision, timing, outcome and bounded output/artifacts. Resolve those facts from the record, not model-authored exit codes. A successful old run, a different workspace, a run before the patch, timeout, or no applicable tests selected does not verify the repair. If test selection cannot be established from reliable runner evidence, mark verification inconclusive.

Require complete supplied/read extent for the test file and an explicit disposition for every mandatory rubric check before marking the audit contract complete. Truncated input must be fetched through bounded pages or reported blocked/incomplete. Track **report received**, **audit contract completed**, and **semantic quality evaluated** separately: neither full input delivery nor schema validation proves the model understood every line. The reducer can prevent unsupported mechanical completion claims; semantic completeness remains an evaluation/human-review question.

A rubric should ask for meaningful assertions, negative/boundary cases, fixture isolation, lifecycle cleanup, flakiness, unintended network/accounts, error paths, and correspondence with production behavior. For H, use fake providers and disposable storage, `--no-start`, and only required supervised children. Read-only mode cannot run tests through unrestricted `bash`; that grants execution and may mutate files even when the intent is "just test".

## Safe scheduling strategies

### A. Sequential audit + repair (recommended first repair pilot)

Process one item at a time in the same workspace, with per-operation existing leases. Check revisions before edits and after each verification. Persist the item's result, then continue. This is easiest to explain and avoids simultaneous edits to shared fixtures. The model context for each file is fresh, while the parent has a compact ledger.

Per-operation leases do not make a whole multi-step audit transaction atomic. Another authorized writer could change the workspace between read and edit; use revision checks and stop/reconcile on change. Consider a separate *explicit job reservation* only if the existing lease semantics cannot support the UX, not a parent Code Mode tool holding the current lease while children wait for it.

### B. Parallel read-only audit, serial repair

Audit an immutable snapshot with bounded parallelism, or explicitly use the weaker live-workspace consistency contract above. Aggregate findings, then serialize approved repairs in a shared workspace and rerun affected tests. This is the best early demonstration of map/reduce without worktree merge machinery. H's current read-only child policy offers `read` and history, not shell; use precomputed authorized test evidence or a separately approved test phase.

### C. Isolated parallel repairs (later)

Prepare one explicitly authorized disposable Git worktree per item or non-overlapping batch; record each base revision. Git worktree creation and cleanup are unsafe effects with their own intent/outcome. Same-repository worktrees can still share metadata, dependencies, ports and external resources. They are **not security sandboxes**.

Merge patches serially with preconditions; conflicts become review items, not blind retries. Changes to shared production files/fixtures invalidate overlapping audit evidence. Run affected tests and then an integration suite on the combined state. Passing each test independently does not prove the combined repair is valid.

Never exploit H's exact-directory lease key by passing narrower `cwd` values for overlapping work. A code batch uses the same canonical root rule as direct tools. Separate worktrees require actual preparation, not invented `cwd` strings.

### Common to every repair strategy: invalidate stale evidence

A later serial repair can invalidate earlier test evidence just as a parallel merge can. Bind each check/report to its actual revision, invalidate or mark stale every affected item when shared production code/fixtures change, and rerun required checks against the final combined state. Where dependency impact is unknown, conservatively rerun the relevant suite rather than claiming unaffected status. Final reporting distinguishes "verified at an intermediate revision" from "verified on the final result"; run an integration verification for all repair strategies, not only isolated worktrees. If final verification is skipped, fails or exceeds budget, expose that limitation prominently.

## Proposed small durable map job

Do not serialize arbitrary JS closures or infer a durable DAG from arbitrary JavaScript. The useful first durable facility is a **host-defined `audit_map` job**: validated manifest + one item template/rubric + bounded scheduler + reducer. It is not a generic workflow engine.

Illustrative plan submitted by a short Code Mode invocation:

```javascript
// Proposed later API; not available in H today.
return await h.jobs.startAuditMap({
  manifest_id: input.manifest_id,
  mode: "read_only",
  rubric_id: "test-audit-v1",
  concurrency: 2,
  on_item_failure: "continue",
  budget: {max_items: 100, max_cost_usd: 10, max_elapsed_ms: 3600000}
});
```

The values are example operator choices, not recommended universal defaults. The response is a job/task handle, not a JS promise expected to survive for an hour. Each item starts through H's existing subagent/generation admission path with deterministic submission request IDs; the coordinator parks on settlement. A pure reducer works over committed item reports. Resume schedules only undispatched items whose inputs/policy still match. It does not re-run an interrupted unsafe test or edit.

A later generic `map` can be justified if a second concrete workflow requires it. It should use explicit typed operation plans, not captured functions. Model-generated *planning* may be sandboxed JS; durable *execution* is H's explicit transitions and tasks.

For short, read-only operations, a bounded `h.batch`/map helper could instead run within one invocation. Bound fan-out and total child operations, including nested use. `Promise.all` is not a concurrency limit and must not bypass host admission. The first release can support sequential calls only.

## Failure, retries and budgets

- **Item failure:** record it and continue or stop according to the precommitted job policy; reducer always reports incompleteness.
- **Provider backoff:** use `H.Session.Server.Generation`'s durable sleeping deadline and disabled ReqLLM transport retries. The job reports an active retry, not an operator error or fresh item spawn.
- **Budget exhaustion:** stop admitting new items; already dispatched work follows the documented cancellation/drain policy. Account for nested calls and concurrent reservations, not only parent model turns. A monetary cap based on provider estimates can overshoot during in-flight requests; disclose that rather than promising a hard billing ceiling.
- **Runner crash:** interrupt the snippet; do not rerun it from the top. Persisted child effects remain visible. Explicit durable map state can continue under its own policy.
- **Unsafe child ambiguous at crash:** mark interrupted/needs reconciliation. Offer evidence and an explicit new attempt, never an automatic "retry failed" batch that reruns it.
- **Invalid or stale report:** mark blocked/failed and require a new bounded submission, not an infinite self-correction loop.
- **Cancellation:** stop admission first, propagate task-scoped cancellation, fence late messages and reap owned external execution. Cancelling an await is not necessarily cancelling a separately launched job; the handle/API must make that distinction explicit.
- **User changes the repository:** compare revisions and pause affected work. Never silently audit different snapshots under the same item identity.

## Acceptance experiment

Use a disposable fixture repository containing known test defects, shared fixtures, duplicate file basenames, paths with spaces, a deliberately flaky check, a test with an external-effect stub, an empty file set, an item changed after enumeration, a dependency-only change, a mid-read change, a later repair invalidating an earlier pass, a truncated audit input and a successful command selecting no tests. No real paid provider calls in automated tests.

Compare: (1) normal parent-agent manual delegation, (2) deterministic job with one fixed per-file audit session, (3) bounded batch inspection without per-item model calls. Online model experiments, if desired, are separate opt-in runs with an explicit budget and record model/version/settings; fake-provider tests cannot establish real-model audit quality.

Measure coverage precision (no false "audited" claims), findings on seeded defects, false positives, change correctness, reproducibility across runs, prompt/output/cached tokens, model turns, tool calls, CPU/RSS, elapsed time, cost and human reconciliation effort. Count enumeration, discovery, child bootstrapping, retries and the final reducer—not only the central map call. "Code Mode saved tokens" is not established by one shorter transcript.

## Other concrete uses

| Use case | Code Mode contribution | Important boundary |
|---|---|---|
| CI/test-log triage | Parse, group failures, join to file/commit, emit a small summary. | Preserve source artifacts and truncation markers; logs are untrusted. |
| Cross-file inventory | Aggregate exports, dependencies, TODOs or configuration values from bounded reads. | Regex/string parsing is not a sound compiler analysis; label uncertainty. |
| History-assisted handoff | Search several terms, deduplicate entry IDs, produce cited evidence. | Current visible history only; keep excluded entries excluded. |
| Release-readiness checklist | Join approved test/build evidence, missing docs and version checks. | Signing, publishing and deployment remain separately approved unsafe operations. |
| Repetitive configuration edits | Prepare a proposed patch set with per-file preconditions. | Review/apply serially; no automatic replay after ambiguous write. |
| Integration result reduction | Query explicitly authorized APIs, filter locally, return compact data. | Network/credential capabilities are future work, not implicit WASI access or current MCP support. |
| Multi-environment diagnostics | Dispatch bounded checks, summarize per-environment results. | Capability and remote-disconnect policy remain H-owned. |

Do not begin with arbitrary cron schedules, automatic deployment DAGs, recursive self-spawning agents or a general Airflow replacement. The audit pilot should earn the next abstraction.
