# Cmd-K search baseline · Phase 1

**331 of 555 intended UUIDs ranked first.** All 155 exact canonical pages
(including 50 short CJK pages) won. The worker retrieved 470 targets before
combination. Increasing candidate limits alone recovered only five of the
85 retrieval misses. No search behavior was changed.

## Failure set

| Diagnosis | Tasks | Development example | Observation |
|---|---:|---|---|
| Not retrieved | 60 | g0-033 | A phrase hit coexists with the intended separated-terms block. The latter never reaches the pool, even in the wider replay. |
| Not retrieved | 20 | g0-098 | Transposed mixed-language inputs returned nothing. These are all the zero-result errors. |
| Truncated | 5 | g0-059 | A late block behind 125 archives was missing from 100 candidates but appeared with expanded limits. |
| Misranked | 45 | g0-003 | Alias page first, intended canonical UUID second. This scores the selectable UUID, not any downstream redirect. |
| Misranked | 40 | g0-030 | A page outranked the desired phrase block. Some tasks intentionally share input but not destination. |
| Misranked | 29 | g0-099 | Abbreviations produced competing pages. |
| Misranked | 25 | g0-062 | Short internal body hits lost to other matches. |

No absent-index or filtered target misses; backend and visible UUID lists
agreed on this corpus. All 45 negatives were valid empty responses (15 each:
other page, newly hidden ancestor, renamed alias). The separate Cmd-K state
test checked composition, commit, deferred Enter with a late file response
and an in-flight graph change. It does not drive an OS input method.

**Slowest traces.** The three slowest distinct tasks were short page prefixes
g2-080 (3.983 ms, 239 candidate rows), g1-080 (3.934 ms, 240) and g0-080
(3.858 ms, 240). All ranked the late target first. The slowest truncated
block g2-059 took 3.611 ms for 100 rows. Pool sizes count overlapping
retrieval paths before deduplication. These timings do not isolate SQL cost.

## Measurements

Native release worker, refactor/lui at 0e9e6b8cac, Apple M4 Pro VM,
macOS 26.6.2, OCaml 5.5.2, bundled SQLite 3.50.4, Node 24.21.0 for
Melange Cmd-K replay. Five independent in-memory graphs, each with 189
synthetic pages and 214 blocks plus built-ins. One shuffled warmup pass
then ten shuffled passes per graph (6,000 measured calls). Times in ms
are nearest-rank percentiles of synchronous search including snippets,
breadcrumbs and matched count. They exclude graph setup, diagnostic replay,
transport, debounce, files, UI and paint. Not a large-graph or release gate.

| Group | N | Candidate | Hit@1 | MRR@10 | nDCG@10 | Recall@10 | Labeled | p50 | p95 | p99 |
|---|---|---|---|---|---|---|---|---|---|---|
| All | 600 | 0.847 | 0.596 | 0.707 | 0.812 | 1.000 | 50 | 0.19 | 0.80 | 2.98 |
| split: dev | 360 | 0.847 | 0.598 | 0.709 | 0.813 | 1.000 | 30 | 0.19 | 0.79 | 3.01 |
| split: locked | 120 | 0.847 | 0.595 | 0.706 | 0.813 | 1.000 | 10 | 0.19 | 0.80 | 2.95 |
| split: validation | 120 | 0.847 | 0.595 | 0.704 | 0.809 | 1.000 | 10 | 0.19 | 0.84 | 2.80 |
| bucket: block | 150 | 0.567 | 0.300 | 0.422 | 0.635 | - | 0 | 0.15 | 0.40 | 2.20 |
| bucket: mixed | 80 | 1.000 | 1.000 | 1.000 | 0.992 | 1.000 | 35 | 0.30 | 3.16 | 3.68 |
| bucket: page | 150 | 1.000 | 0.700 | 0.850 | 0.950 | - | 0 | 0.17 | 0.27 | 0.33 |
| bucket: scope | 60 | 1.000 | 1.000 | 1.000 | 1.000 | 1.000 | 15 | 0.14 | 0.24 | 0.28 |
| bucket: short | 100 | 1.000 | 0.750 | 0.863 | 0.891 | - | 0 | 0.67 | 0.90 | 1.44 |
| bucket: typo | 60 | 0.667 | 0.183 | 0.341 | 0.494 | - | 0 | 0.36 | 0.79 | 0.85 |
| language: en | 200 | 0.865 | 0.622 | 0.717 | 0.847 | 1.000 | 40 | 0.18 | 2.45 | 3.35 |
| language: mixed | 200 | 0.765 | 0.471 | 0.613 | 0.752 | 1.000 | 5 | 0.16 | 0.39 | 0.46 |
| language: zh | 200 | 0.900 | 0.680 | 0.779 | 0.831 | 1.000 | 5 | 0.60 | 0.83 | 1.24 |
| intent: accent | 35 | 1.000 | 1.000 | 1.000 | 1.000 | 1.000 | 35 | 0.13 | 0.17 | 0.21 |
| intent: alias | 45 | 1.000 | 0.000 | 0.500 | 0.834 | - | 0 | 0.17 | 0.25 | 0.34 |
| intent: body | 50 | 1.000 | 0.500 | 0.727 | 0.801 | - | 0 | 0.66 | 0.86 | 1.02 |
| intent: canonical | 105 | 1.000 | 1.000 | 1.000 | 1.000 | - | 0 | 0.17 | 0.27 | 0.33 |
| intent: exact | 50 | 1.000 | 1.000 | 1.000 | 0.981 | - | 0 | 0.67 | 0.97 | 1.58 |
| intent: hidden | 15 | - | - | - | - | - | 0 | 0.18 | 0.27 | 0.35 |
| intent: initials | 40 | 1.000 | 0.275 | 0.512 | 0.741 | - | 0 | 0.57 | 0.80 | 0.89 |
| intent: inside | 15 | 1.000 | 1.000 | 1.000 | 1.000 | 1.000 | 15 | 0.13 | 0.21 | 0.35 |
| intent: late | 5 | 0.000 | 0.000 | 0.000 | 0.431 | - | 0 | 2.11 | 2.47 | 3.61 |
| intent: literal | 25 | 1.000 | 1.000 | 1.000 | 1.000 | - | 0 | 0.09 | 0.48 | 0.61 |
| intent: namespace | 35 | 1.000 | 1.000 | 1.000 | 0.981 | - | 0 | 0.34 | 0.47 | 0.56 |
| intent: outside | 15 | - | - | - | - | - | 0 | 0.11 | 0.15 | 0.16 |
| intent: phrase | 60 | 1.000 | 0.333 | 0.639 | 0.822 | - | 0 | 0.15 | 0.26 | 0.32 |
| intent: prefix | 10 | 1.000 | 1.000 | 1.000 | 1.000 | - | 0 | 3.06 | 3.82 | 3.93 |
| intent: renamed | 15 | - | - | - | - | - | 0 | 0.15 | 0.21 | 0.27 |
| intent: separated | 60 | 0.000 | 0.000 | 0.000 | 0.313 | - | 0 | 0.17 | 0.28 | 0.34 |
| intent: typo | 20 | 0.000 | 0.000 | 0.000 | 0.000 | - | 0 | 0.15 | 0.20 | 0.25 |

## Interpretation and reproducibility

- N counts tasks, not repetitions. Empty-intent tasks contribute latency only.
  Candidate recall checks intended UUIDs in the keyword pool before
  combine/hydration. Prefix retrieval itself can read entities. An indexed
  target missing from the normal pool is called truncated only if widening
  both budgets to 10,000 recovers it. Otherwise it is unretrieved.
- Hit and MRR use grade 3 only. nDCG uses gain 2^grade − 1 and log2(rank + 1),
  with no gain for unjudged rows. Recall counts all positive grades only on
  the 50 exhaustive single-target tasks: folded full names and exact blocks
  restricted to the current page. Do not generalize this perfect recall to
  other intents. The legacy scorer still divides precision by min(k, expected).
- The native test exports real Transit results to the Melange test. It runs
  the palette filter, row mapping and group ordering, retaining page/block
  actions only. Timed replays must return the identical backend UUID order.
- Graphs 0–2 are development, 3 validation and 4 locked evaluation. Vocabulary
  and target families are graph-local; templates repeat. This is a synthetic
  stress set, not an estimate of traffic. Do not tune against locked results.
- Two independent automated reviewers graded 1,696 shuffled pairs pooled from
  backend, visible and seeded destinations without ranks, queries, system or
  split. They agreed on 1,646. Adjudication: incidental character overlap 0,
  same-topic team variants and related detail blocks 1. Two visually identical
  duplicate blocks were disambiguated by intended UUID (other copy 2).
  The TSV stores positive grades by zero-based document insertion ordinal:
  3 intended, 2 useful, 1 related. Freeze document order with judgments;
  re-pool when new candidates appear.

From the repository root, after the dependency setup in deps/ui/README.md:

```sh
(cd deps/db-worker && opam exec -- dune build --profile release test/native/test_search_native.exe)
(cd deps/ui && opam exec -- dune build --profile release test)
python3 deps/db-worker/scripts/search-baseline.py --split all --repeats 10
```

Default split: dev. Use --traces PATH for local per-event CSV (IDs, not
queries) and --pool PATH for a shuffled review TSV. Keep the adjacent
.key.tsv mapping separate from reviewers. Never use personal graphs.
