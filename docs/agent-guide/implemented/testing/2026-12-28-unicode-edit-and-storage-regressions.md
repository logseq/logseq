# Prevent Unicode regressions across edits and storage

## Problem

On refactor/lui at 18da4dba1e the shared suite passes 531 inputs. A renamed parameter or a local alias hides a fixed prefix cut from the lint. Single inputs cannot expose a stale range after a second edit. Graph identity can also be lost when a resource key is decoded twice.

## Decision

Keep bytes, UTF-16 units and grapheme boundaries distinct at consumer interfaces. Validate production adapters against a small independent model on both targets. Exercise storage in disposable roots only. Do not change page or tag equality, regex dialects, path encodings or existing data. The initial scope is the editor, search and import operations below. Rendering and unrelated parsers keep their existing policies.

### Delivery and dependencies

1. [x] Guard fixed prefix cuts and aliases in scripts/unicode/lint.ml. First reproduce both misses in test_lint.py. Preserve justified binary reads, shadowing, ASCII syntax, diff filtering and parse errors. Run the public lint command on the branch diff.
2. [x] Independently move an actual consumer boundary to typed Moji positions or budgets. Reject mixed units and ambiguous calls through module aliases under both ocamlc and melc. Compile an allowed call as a control. Preserve clipping, invalid boundaries and clamping. Do not change protected worker specs or dune files.
3. [x] Run the same generated edits under Native and Melange in scripts/unicode. Keep an independent list of scalars and known widths. Exercise insert, replacement, deletion and restoration. Compare text and ranges after mutations, include empty and multiline cases and emit a replayable seed and failing step. Inject a fault outside the checkout and confirm that replay fails.
4. [x] Exercise the actual search and rename consumers with an emoji before the line and before repeated matches. Check transformed ranges against original source and verify untouched text. Test a real graph create, write, reopen, delete and recreate cycle with Unicode paths, plus collision controls for literal percent escapes and historic keys. Do not adopt ambiguous roots or change on-disk formats.
5. [x] After steps 1 to 4, keep fast deterministic checks in the approved PR workflow and support larger rotating nightly runs with explicit replay. Run both modes and the affected consumer suites. Check the plan, compare repository-wide validation to baseline, and report any external checks still pending.

## Alternatives considered

### Global string replacement

Raw payloads and ASCII syntax must still allow byte operations. Restrict checks to high-risk calls and use compiler contracts where the project owns the signature.

### Comparing backends alone

Both implementations can share the same error. Derive expected text and positions without production conversion helpers and retain fixed regression cases.

### Acceptance criteria

- Both compilers accept the control and reject the targeted mistakes. Both runtime outputs match independent expectations and each other.
- The deterministic command stays under 15 seconds locally on a warm toolchain, including a temporary build. The existing baseline was 2.9 seconds. Extended tests run separately and reproduce by seed.
- Real consumer tests exercise the affected paths without writing to user graphs. Record remaining identity hazards and any verification gaps.

## Consequences

- AST rules cannot infer every string role. Generated valid inputs complement the existing malformed-input and grapheme tests. A schedule runs only from the repository default branch. Validate workflow configuration locally and distinguish this from observing a hosted run.

### Verification on refactor/lui

The initial run used 18da4dba1e. The final checkout fast-forwarded to fd1f662315, which changed only the LUI pin. A local LUI install had an incompatible text cache signature. Building the pinned 5503b394cfda in an isolated directory and adding it to OCAMLPATH allowed the full UI build to pass.

- Run `python3 scripts/unicode/test_lint.py` and `python3 scripts/unicode/lint.py --base origin/refactor/lui`. Seven lint tests pass, including typed aliases and coercions. The three equivalent fixed prefix cuts originally produced one diagnostic. All three now fail. The rule reports a bare function alias at its binding and a partial call before the bounds can escape. A binary prefix or intentionally aliased byte parser needs a local `[@unicode.allow "reason"]`. This is a syntactic check. Higher-order data flow and aliases outside changed lines are outside its coverage.
- Run `python3 scripts/unicode/test.py`. The compiler checks compile the actual UI interfaces with OCaml 5.5.2 and Melange 7.0.1-55. Both reject bytes and offsets in place of UTF-16 lengths. The opaque host offset is consumed only where the original string is sliced. Direct use and module aliases trigger the fatal unicode_unit alert elsewhere in the UI. The control calls compile. Whitespace and invalid budgets are covered.
- The fast command passed 531 fixtures and 16 sequences of 64 edits on each runtime in 2.66 seconds locally. The shared generator also drives Edit_model selection and replacement in packed-byte and JS UTF-16 modes. The history stack generates inverse edits. It does not exercise application undo persistence. The independent oracle counts widths from literal data and rebuilds expected text from complete scalars. Grapheme deletion and malformed input remain separate tests.
- In an isolated copy, substituting a UTF-16 start for a byte start in the prefix slice failed at seed 0, step 2. The selected byte range was [7,13) and the UTF-16 range was [3,5). Step 1 passed. The unchanged source passed `python3 scripts/unicode/test.py --seed 0 --steps 2`. Keep failing seeds and the shortest observed prefix in a regression test.
- Run `python3 scripts/unicode/test.py --extended --seed 19968`. The 65,536 edits passed in 3.24 seconds. A batch starting at 65535 exercised seed wraparound. These are individual local runs including compilation, without dependency installation. The nightly workflow checks out refactor/lui at 02:23 UTC with a different batch each day. It needs to land on master before GitHub schedules it. Both workflows passed actionlint and the shared install script passed shellcheck. No branch protection settings changed.
- From deps/ui run `dune build`, `dune runtest test/contracts`, `dune build @test/melange` and `node _build/default/test/ui_test/test/test_main.js`. The suite reported 9,413 checks with one expected failure and zero unexpected failures. The changes preserve current clipping limits and ellipsis policy.
- From deps/db-worker build `js_api ./bin/main.exe test/test_worker_native.exe @test/test_node test/native/test_db_native.exe test/native/test_search_native.exe`. Native search passed. The six native groups selected by the workflow passed 195 tests. Node 24 passed all 209 Melange worker tests. Use Node 24 for this suite because its browser fixtures need Web Locks. The separate test_worker_native executable initially failed the two bulk retraction checks for EAVT and AEVT with stale local dependencies. The base executable reproduced both. Rebuilding with persistent_sorted_set_ocaml 82c3a28 and DataScript 3c0db17 as pinned in deps/db-worker restored both root promotions. All 223 checks passed, including deleting the final datom and reopening both indexes. The native job runs this executable too.
- Native lifecycle tests write distinct titles under space and percent-escaped names, reopen both databases, delete one and verify the sibling after recreation. A local process test created a graph named 测试😀 under a Unicode root, wrote 重启😀é, stopped the worker and reissued the query from a new worker. Both returned entity 193. The Markdown mirror checks repeated links after emoji. Both search runtimes check two highlights after an expanding case map.
- The published storage formats remain unchanged. A read-only call to the built asset path function still mapped both A B and A%20B to /A%20B/assets/file in browser mode. Legacy Node Ã© and native é can both encode as ~C3~A9. Same-runtime graph checks cannot prove cross-runtime ownership. Resolving either ambiguity needs explicit recovery and a separate migration decision. No schema change or data repair is part of this work.

### Review and rollout

Nine read-only passes covered correctness, data contracts, regression, failure modes, migrations, performance, coverage, repository conventions and maintenance cost. No schema bump or sync migration is required. Keep the typed budget, shared model and workflow setup. Keep the host offset behind a compiler alert so both platforms share one string slice and ordinary UI consumers get a diagnostic pointing to the safe operation. The one intentional use has an expression-scoped exemption.

An injected difference in the Melange output at seed 8 was initially reported only as a batch mismatch. The runner now identifies the row and prints the replay command. The injected run failed at row 540. The original passed with `--seed 8 --steps 64`. Editor-only failures name the unit mode and the UI suite command. The adapter runner alone does not exercise the full editor.

The implemented document passes spec-dev-tool validation. The base reported 19 invalid documents. After relocating 12 supporting reports with their images and completing seven proposal structures, all 49 decision documents pass. Verify the hosted Unicode, Native and web jobs after publishing. Require the checks on refactor/lui only after a trusted run and explicit authorization.
