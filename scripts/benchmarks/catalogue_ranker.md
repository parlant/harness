# Catalogue ranker measurement

Captured on 2026-12-29 in the isolated catalogue worktree. This is a reproducible
synthetic measurement, not a production latency claim or a search-quality score.

Command (no application startup, tools, network or paid provider calls):

```sh
MIX_DEPS_PATH=/private/tmp/h-code-mode-deps-20261229 \
MIX_BUILD_PATH=/private/tmp/h-discovery-catalogue-build \
mix run --no-start scripts/benchmarks/catalogue_ranker.exs
```

Captured stdout:

```text
Elixir 1.20.5 / OTP 29 / schedulers 24
records,queries,matches,elapsed_us
10,25,155,12659
100,25,1550,124975
1000,25,15500,1148590
10000,25,155000,11647010
```

Each row runs five queries five times, after one warm-up suite. Elapsed time is
for all 25 requests, including repeated tokenization, field frequencies, corpus
statistics, scoring and sorting. Counts include every returned match, not only a
page. The dataset, queries and loop are in the script. It does **not** measure
schema callbacks, validation/enrichment, snapshot construction, JSON encoding,
coordinator admission, or dispatch. Run times vary by machine and scheduler load.
At 10,000 records this implementation still scans and sorts a full corpus; no
sublinear search/index performance is claimed.

The ranker is dependency-free weighted lexical BM25 (k1=1.2, b=0.75) with exact
ID and alias priority, NFKC/case folding and camel-case token splitting. Namespace
and authorization filtering happen before corpus statistics. Tests separately
exercise held-out parameter/documentation phrases at 10/100/1,000/10,000 records,
existing builtin natural-language phrases, exact-match precedence, deterministic
ties, and input-order invariance. These synthetic tests are regression checks,
not evidence of general retrieval quality.

`Catalogue.snapshot/1` permits one validated immutable catalogue to be reused
within a request/preparation. It avoids repeated callback/schema/enrichment work
and provides indexed ID lookup for resolve/fingerprint. It is not a process cache
and must be rebuilt from the host's current scope at dispatch boundaries.
