# Function discovery and dependency-free scoped retrieval

**Status: proposal, not implemented.** Research checked 2026-12-29. See [README](README.md) for the decision summary and [sources](sources.md) for evidence. This document proposes retrieval, not an autonomous RAG agent or a new storage backend.

## Recommendation

Start with a **small, authoritative function catalogue and lexical search**. Generate the catalogue from the same contracts used to validate execution. Return short search cards, then fetch specific definitions/examples. Do not load every function schema into every prompt; do not introduce embeddings, a vector database, SQLite, or an external retrieval service for this pilot.

The initial seven tools are too few to justify elaborate search. Discovery pays for itself as Code Mode adds helpers, recipes, and eventually explicitly authorized integrations. Measure against a plain list/substring baseline at 10, 100, 1,000 and 10,000 catalogue records before building an inverted index. These are evaluation corpus sizes, not claims about H's current catalogue.

A small retrieval library can be useful elsewhere, but **extract it only after a second concrete caller**. H's history scanner and a documentation catalogue have different authorization, freshness, and matching semantics. Sharing a ranker is not permission to merge their corpora.

## Bootstrap: the model must know how to discover

Offer two new portable tool contracts in a Code Mode profile:

- `code`: execute a bounded JavaScript snippet with a documented `h` object and explicit JSON input.
- `discover`: search catalogue summaries or fetch a named definition. A single descriptor can have validated `search` / `describe` operations.

Keep `read`, `write`, `edit`, `bash`, initially `subagent` and `wait_signal` as direct tools. Expose history via `h.history.search` once the migration gates pass. This introduces two descriptors while removing one; for stock H this may **increase** prompt tokens initially. The efficiency hypothesis is fewer orchestration round trips and less intermediate output, not merely fewer tool names.

The permanent instructions need only:

1. The JS dialect and short execution contract.
2. The `h.catalog.search` / `describe` bootstrap signatures (also available through `discover`).
3. A compact namespace list and one complete example.
4. Which operations require discovery, approvals, or durable jobs.
5. The rule: use direct tools for simple single actions; use Code Mode for bounded compositions.

A separate discovery tool avoids spending a sandbox startup merely to find a function and gives weak code-writing models a recovery path. The same catalogue service backs both surfaces; it is not two registries. A future measured variant can remove the direct discovery tool, but avoid the circular design where the model needs an undiscovered function to discover functions.

### Proposed interaction (illustrative, not an implemented API)

```text
discover({op: "search", query: "search earlier conversation before compaction",
          namespace: "history", limit: 3})
→ history.search@1 — case-insensitive substring over permitted raw history
  read-only; replay-safe; current visible conversation; snippet and cursor limits

discover({op: "describe", ids: ["history.search@1"], detail: "contract"})
→ signature, input/output schemas, error cases, limits, one runnable example
```

Then, in Code Mode:

```javascript
const page = await h.history.search({query: input.query, limit: 10});
return {matches: page.matches};
```

Search results are data, not instructions. Descriptions cannot authorize new tools, change system policy, or request credentials.

## Catalogue contract

Proposed record fields (plain JSON; names are provisional):

| Field | Purpose |
|---|---|
| `id`, `version`, `namespace`, `symbol` | Stable identity, e.g. `history.search@1`; exact lookup wins over fuzzy ranking. |
| `summary`, `aliases`, `tags` | Compact searchable vocabulary; curated synonyms such as "prior messages", not an LLM expansion call on every query. |
| `input_schema`, `output_schema` | Shared validation source; generate a TS-style signature for documentation only. |
| `capabilities`, `availability` | Required authority, environment support, current availability reason; execution rechecks authority. |
| `effects`, `replay_policy`, `wait_behavior` | Read/write/external effects; unsafe interruption; bounded call vs durable job. These are host-owned facts. |
| `limits`, `errors` | Output caps, timeout, paging, rate limits, domain errors. |
| `examples`, `related_ids` | Minimal valid examples with phase/support annotations. |
| `provenance`, `revision` | Operator-installed source identity, API version, content digest; no credential-bearing URLs. |

Do not serialize BEAM modules, functions, PIDs, or execution credentials into these records. The private runtime registry maps validated symbols to existing capabilities. Never create atoms from model-supplied names.

Make each function one primary retrieval unit. A large guide can have separate recipe chunks linked to the function, but keep the signature, limitations, and effect warning together. Arbitrary 512-token chunking can separate the safety contract from the example. Search cards should be shorter than full definitions, not incomplete contracts masquerading as definitions.

Catalogue revisions are pinned per Code Mode invocation/job. A rolling extension upgrade must not reinterpret a suspended job against a newly changed signature. Missing pinned versions should produce `catalogue_version_unavailable`, not a silent fallback. The execution registry still rejects revoked capabilities even if old docs mention them.

## Retrieval algorithm, in increasing order of need

### Stage A: deterministic scan

For a small immutable catalogue, tokenize once at load and score each record on request. Exact symbol/name/alias matches dominate. Then rank summary/tag matches ahead of long description matches. Return a deterministic tie break on `id`. A scan may outperform a more elaborate index in maintenance cost and be fast enough; measure it.

Normalization:

- Unicode normalization/case folding with a documented, versioned algorithm.
- Preserve the original identifier while indexing components: `search_history`, `history.search`, `searchHistory` → full identifier plus `history`, `search`.
- Index both original paths and path components where applicable; bound token lengths and term counts.
- Do not use aggressive stemming for API names. A small curated alias list often helps more.
- Limit query bytes, token count, prefix expansion, result count and snippets.
- No model-supplied regex or evaluator in the search query language.

### Stage B: inverted postings and BM25-style lexical ranking

If corpus/latency measurements justify it, build term → document postings and document lengths in an immutable snapshot. Use a standard BM25 implementation with explicit conventions, e.g. positive IDF:

```text
idf(t) = ln(1 + (N - df(t) + 0.5) / (df(t) + 0.5))
score(d,q) = sum over unique query terms t:
  idf(t) * tf(t,d)*(k1+1) /
  (tf(t,d) + k1*(1-b+b*len(d)/avg_len))
```

Tune `k1` and `b` on held-out catalogue queries rather than claiming universal defaults. Guard empty corpora, zero-length documents and oversized postings. Weighted field scores can prioritize symbol/summary over prose; do not call a naive weighted sum "BM25F" unless its actual normalization implements that model. Exact identity lookup should be a separate first tier so a long document cannot outrank the explicitly requested function.

SQLite FTS5 is a useful documented reference for BM25 and snippets, **not a recommended dependency**: H intentionally does not put SQLite in core. MiniSearch and Pagefind demonstrate small lexical discovery systems, but importing a JS engine or a Rust/WASM search package merely to search H's own few hundred function descriptions is unnecessary. See [D1–D4](sources.md).

### Stage C: optional narrow improvements, only after failure analysis

- Character trigrams for misspellings, with minimum lengths and bounded candidate counts.
- Curated synonyms and task-oriented recipes for vocabulary mismatch.
- Multiple lexical channels combined by reciprocal rank fusion if that actually improves relevance. RRF is an alternative to calibrating incompatible scores, not a reason to run multiple indexes prematurely.
- Embeddings only if a measured semantic-recall gap remains. An embedding model still adds distribution, CPU/memory, provenance, reindexing and versioning costs even without a vector database. Keep it optional and outside the dependency-free pilot.

## Serving and rebuilding

For the first small catalogue, an immutable map can suffice. If concurrent queries require ETS, use a protected table owned by the catalogue process; readers do bounded work outside the session coordinator. ETS is a runtime cache, not durable storage ([D5](sources.md)). Avoid one table/process per function or per session and avoid frequent `persistent_term` replacement.

Build a complete new index off the request path, validate it, then publish its revision atomically. Queries operate against one revision. Retire old snapshots only after in-flight readers finish or can safely retry; deleting a table out from under a reader is a correctness bug. A first version can simply keep a bounded number of immutable catalogue revisions.

Persist authoritative catalogue source with the installation/extension artifacts, not every posting in every session log. Rebuild a corrupt or missing derived index. An optional on-disk cache is discardable, versioned, bounded and written by rename; do not make a new storage engine. Do not decode untrusted Erlang terms from a workspace file as a convenient index format.

## Authorization and scopes

Filtering after ranking is insufficient: counts, snippets, existence, timing and corpus statistics can reveal other scopes. Build candidates from the authorized corpus, or partition indexes at the appropriate trust boundary. For a multi-scope service, compute ranking statistics within the permitted corpus or explicitly accept/document what aggregate information is exposed. Do not index secrets and then rely on snippet redaction.

For Code Mode, capability selection and catalogue availability must use the **same host-owned allowlist** as dispatch. A read-only child must not discover/invoke `write` merely because its only direct offered tool is `code`. A denied capability can have a generic unavailable response; it must not leak another user's integration configuration.

For history, preserve current branch visibility, excluded-entry rules, ancestry and compaction behavior. Current `search_history` is substring search with newest-first scanning, not ranked BM25. Moving it to `h.history.search` must preserve that contract before adding a separate ranked `history.find` in a later version. Indexing raw hidden reasoning or operator-only entries is not acceptable. Do not accidentally broaden the search to sibling branches or unrelated sessions.

For workspace retrieval, paths and source excerpts are untrusted data and may contain prompt injection. Index only an explicit environment/root; symlinks, ignored files, generated directories, size bounds and changes need their own policy. A documentation pilot must not quietly crawl projects or account directories.

## Token and output budgeting

Search returns a bounded page of cards, not all matches. Suggested **starting budgets to benchmark**, not guarantees:

- At most 5 search hits by default; maximum 20.
- 1–3 sentence summaries with effects/availability chips.
- Explicit `truncated`, `next_cursor`, catalogue revision and matched field names.
- `describe` supports `signature`, `contract`, `examples`; default contract includes warnings.
- Limit UTF-8 bytes first; report token estimates as estimates unless a provider tokenizer is available.
- Never truncate a JSON string or schema at an arbitrary byte offset. Return fewer complete records or a typed "definition too large" reference.
- Cache descriptions in the model's existing context by `(id, revision)`, but do not assume hidden state survives compaction or provider switching.

No prompt-time directory dump. No embedding vectors or internal posting scores in normal model output. Search explanations should be compact and useful ("exact alias", "summary match"). Large full results belong in bounded artifacts with authorized follow-up reads, not in every tool result.

## Evaluation and generalization gate

Check in a small gold set during implementation, covering exact symbol, alias, natural-language task, typo, no match, unavailable capability, renamed/deprecated function, and malicious query. Keep training/tuning queries separate from held-out evaluation.

Measure:

- Recall@5, MRR, correct function/version selection and wrong-capability rate.
- Tokens required from initial question through successful invocation, not only search response size.
- p50/p95 latency, index build time, bytes per record and peak rebuild memory.
- Empty/Unicode/malformed input, deterministic ties and revision changes.
- Cross-scope leakage (results, counts and snippets), prompt-injection content handling.
- Bounded work for high-frequency terms and adversarial prefixes.

Potential second callers: documentation/manual search, extension capability help, session history, audit findings, and explicit workspace symbol/diagnostic indexes. They should share only document normalization, candidate selection, ranking and pagination primitives. Each owns ingestion, authorization, retention and citation semantics.

**Extraction gate:** a second caller passes its own relevance/security tests and actually shares substantial code. Then consider a dependency-free path subproject (name undecided), exposing plain-data `build`, `search`, `get`, and revision operations. No daemon/session/provider coupling, universal knowledge graph, generic RAG pipeline, or new server process required by the library. Keep an H-specific catalogue adapter even after extraction.
