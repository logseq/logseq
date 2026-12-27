# Unicode contracts and regression prevention

## Problem

Logseq shares OCaml source across Native and Melange. A host string is indexed in UTF-8 bytes on Native and UTF-16 units in JavaScript. The same untyped integer can also describe a scalar count, a terminal column or an offset in a transformed search string. A well-typed OCaml program can therefore split a character or write to the wrong storage path.

At refactor/lui commit 355aaf4fe, the actual route formatter given 47 ASCII letters followed by 😀x returns the letters and three dots on Native. Web emits a lone high surrogate before the dots. The Native test covers a split pair and the web test covers only whole pairs. Both can pass. The publish excerpt has a separate 4096-unit boundary. Changing one caller leaves other consumers exposed.

## Decision

Keep Unicode algorithms in the pinned Moji library. Validate host text at the boundary, carry typed lengths and positions through operations, and convert back at the consumer. Decode bytes once. Do not guess the encoding of ordinary JavaScript strings. Keep binary data binary. Decode malformed transport or storage input strictly. Replacement belongs only at documented display boundaries. Preserve BOM and NUL unless the input format explicitly consumes them.

### Delivery order

1. Reproduce the route and publish failures against the base. Create a deterministic corpus and independent expected results. Run the same source under Native and Melange. Include malformed input, ordinary ASCII, CJK, combining marks, supplementary scalars, emoji sequences, decomposed Hangul, Indic text and case expansions. Check every budget around a boundary and every split in a short UTF-8 stream.
2. Consolidate UI clipping above the host adapters. Use a UTF-16 budget of 48 for zoom titles and keep complete graphemes. Preserve scalar-safe budgets for wire messages and published excerpts. Keep the existing interactive search window replacement policy. Preserve exact unit sequences for JavaScript-compatible hashing. Keep the ellipsis outside the existing title budget.
3. Route tool byte budgets and search clipping through the existing worker text boundary. Keep UTF-8 parser offsets attached to the source revision. Convert both ends of the same span once through an index for repeated slicing. Preserve the CLI distinction between local sorting and persisted lookup keys. Add negative compile checks for mixed units, positions and lengths. Avoid changes to protected worker specifications or build files.
4. Add an OCaml AST check for new risky operations. Compare diagnostics to the Git base to allow incremental adoption. Test legitimate fixed ASCII syntax, byte payloads and parser failures. Exercise the fast contract suite in CI with a pinned toolchain and the same Moji revision as production. Retain real UI, worker and CLI tests in their existing suites.
5. Keep identity, matching and rendering policies separate. Verify page versus tag identity, original offsets after search normalization, regex handling of whitespace and scalar boundaries, and collisions involving old graph and attachment paths. Verify the existing editor, terminal, PDF and math fixes through their own tests where available. Do not import unmerged PRs wholesale.
6. Re-run the original failures and controls. Check the diff, review new findings, record commands and limits. Enforce the new check in branch protection only after the workflow has produced a trusted successful result and the repository owner has authorized that setting.

### Compatibility decisions

- #15993, #15995, #15997, #16001, #16002, #16005 and #16007 cover byte budgets, transport, file offsets and escapes. Preserve existing authenticated wire formats. Do not change the sync protocol or add an alternate dictionary reader. Include literal and escaped forms in the corpus.
- #16006 and #16009 require distinct search, page and class operations. A normalized search match maps to the original text. A page key can use lowercase and NFC. Case-distinct tag titles must survive one block, including after reload. An existing persisted key changes only with an explicit collision inventory and migration.
- #15996 requires an explicit regex dialect. Keep the current engine until a replacement passes shared fixtures for dot, empty matches, classes, ranges, NBSP and escaped scalars. Record intentional runtime differences. Do not implement a partial regex compiler inside text utilities.
- #16003 and #16010 concern ownership. Old Node Ã© and canonical é can refer to the same directory. A deleted A%20B can leave files that appear to belong to A B. Require trustworthy ownership for recovery. An ambiguous candidate must never be silently adopted, backed up into another graph or deleted. Before a storage rollout, inventory collisions on copies, preserve whole roots and sidecars, require explicit recovery for ambiguous data, and test open, write, restart and rollback in disposable roots. Never infer ownership solely from the list of live graphs.
- #16000 and #16011 through #16013 keep PDF indices, Indic deletion, terminal cell widths and font metrics in their respective consumers. Do not equate grapheme count with glyph width. #15994, #15998, #15999, #16004 and #16008 have separate parser or UI semantics and remain unchanged.

## Alternatives considered

### Replace every string or shadow the standard String module

This would also affect ASCII parsers, raw binary buffers and intentionally exact JavaScript offsets. Adopt typed boundaries first and remove duplicate algorithms when their callers migrate.

### Run the same tests twice without expected outputs

Two implementations can agree on the same incorrect result. Compare each with an independent example or invariant and also compare matching operations across runtimes.

## Consequences

The guards cover new OCaml operations and run examples against production adapters. Consumer tests run separately where platform dependencies already exist. Updating storage identity or the regex engine requires an explicit follow-up decision.

### Acceptance criteria

- The shared boundary examples pass on Native and Node. A deliberately mixed byte and UTF-16 operation fails compilation on both. The failing route example is red on the base and green after the change, including the 46 and 48 letter controls.
- Legal text round-trips exactly. Clipping respects limits and boundaries. Streaming decoders preserve completed scalars and detect unfinished input. Case expansion highlights cover original spans.
- The lint detects a newly introduced unsafe operation, tolerates pre-existing diagnostics and safe controls, and reports parser errors. CI runs the fast checks on PRs targeting refactor/lui. No remote branch settings change as part of this work.
- Existing behavior outside the fixes stays covered. Record any missing dependencies or untested platforms and explicitly separate compatibility decisions from shipped changes.

### Risks

- A grapheme can consume the last available unit and be omitted. A raw substring may be legitimate in a parser. The check must allow precise exceptions without disabling entire directories. Typed offsets do not prove text identity, so source ownership remains necessary. Version differences between the host and Moji must not change persisted keys silently. Roll back a failing consumer independently of the guard. No schema, stored text or directory rewrite is required for these fixes.

### Implementation and evidence

The implementation was exercised on macOS in an isolated worktree based on 355aaf4fe. Local tests used OCaml 5.5.2, Melange 7.0.1-55, Dune 3.24.2, Node 24 and Moji a682256998f51d977e37d91300de6091c6e5fde8. The build and fast checks use Node 22. The worker and UI test step uses Node 24 for Web Locks. No production graph was opened or rewritten.

| Milestone | Evidence | Outcome |
| --- | --- | --- |
| Shared contracts | Build real UI, worker and parser adapters in a temporary Dune project. Generate all ordered pairs from 23 scalars plus the empty string and the whole corpus. Test every short stream split, scalar prefix, byte budget and unit budget. | 531 inputs passed on each runtime. Compare encoded output bytes and unit counts. Both compilers accepted the positive probe and rejected four mixed-unit, position or length expressions. |
| UI title | Replay the real zoom reducer with an emoji, a combining sequence and a joined emoji across unit 48. Check an exact pair fit and ordinary ASCII. | Three failures before the fix. After moving the cutoff into Ui_unicode, 9,413 UI checks ran with zero failures and one expected failure. A malformed short title is sanitized without adding an ellipsis. Chromium also verified the title and unmodified block body. |
| Worker limits | Build a published payload with 4,095 ASCII characters followed by an emoji and a trailing letter. Call getBlock and inspect with exact 65,000 and 65,001 byte charges including overhead. | Both tests failed before the fixes. Published excerpts now use Worker_text.truncate_utf8 with a 4,096 unit limit. Both tool paths charge Worker_text.utf8_length. |
| Parser and transport | Native accepted a position inside a UTF-8 scalar and returned malformed packed input unchanged. | Both cases failed the new checks before the fix. Native checks continuation bytes in constant time on valid parser text and uses strict Moji.Utf8.of_string for packed data. Melange retains one Moji index per non-ASCII source. Out-of-range stops still clip to the end. All 467 native sync tests passed. |
| Lint and CI | Run the AST checker against the original files as well as the diff. Test positive and negative syntax, multiline changes, staged and untracked files, renames with and without edits, pre-existing findings and parse failures. | It reported the original UI cut, the publish cut and both erroneous row charges. Five lint tests, the current diff, actionlint and six CI approval assertions passed. |
| Consumers | Run native search, 61 targeted DB tests, 207 Melange worker tests, 482 CLI tests, UI contracts, native Ghostty and lifecycle tests, and four Chromium tests. | All passed. Browser reload retained one UUID for École, école and decomposed École, and two stable tag UUIDs for #Étoile and #étoile on one block. Native paste also preserved both tag identities. |

### Local checks and rollout

Run from the repository root with the pinned compiler, Moji packages, ocamlfind, Dune and Node on PATH. The fast checks need no application bundle or user graph.

```sh
python3 scripts/unicode/test_lint.py
python3 scripts/unicode/lint.py --base HEAD
python3 scripts/unicode/test.py
actionlint .github/workflows/refactor-lui.yml
bb .github/scripts/test_ci_approval.clj
```

Use the merge base of the target branch instead of HEAD to include committed work. Pass file names directly to audit whole files. CI uses the PR base and tracked source only. The parser reports changed expressions that intersect added lines. It checks common text cuts, byte counts, ASCII casing, unit reads, surrogate comparisons and packed-byte writes. This is a syntax check. It cannot follow arbitrary aliases, prove the origin of an integer or identify every variable containing text. For a necessary operation annotate only that expression with a reason, for example `(String.sub title 0 2 [@unicode.allow "Validated ASCII header"])`. Exercise the corresponding control in a test. A syntax error fails the check independently of the diff.

Add a failing real consumer test for each new bug. Add reusable scalar or stream examples to scripts/unicode/contracts.ml and host-specific cases to web_contracts.ml. When a new unsafe pattern is recognizable, add a positive example and a legitimate counterexample to test_lint.py. Keep protocol bytes, UI graphemes, normalized search spans and rendered cell widths distinct.

The workflow includes a separate **Unicode lint and cross-runtime tests** job after the existing approval gate. Native and web jobs run the consumer tests against their builds. After a trusted run, the repository owner can require the new job and the existing native and web checks on refactor/lui. No remote workflow was triggered or branch protection modified for this local change.

### Compatibility evidence and remaining limits

- The CLI sort key follows Moji. Its persisted lookup key follows the host lowercase and NFC rules. The web tests cover a recent case mapping and exact lone-surrogate units separately from display replacement. Version 3 vector inputs retain their previous replacement character when a pair crosses unit 2,048. The publish-only change therefore requires no vector rebuild. Interactive search retains the tested replacement character if the 50-unit preview prefix ends in a pair. Search highlighting maps expansions such as İ to their original UTF-16 span, including after an emoji.
- Read-only probes of the actual regex adapters agreed on ASCII ranges, the empty string, escaped U+4E2D and a single dot against an emoji. A single dot and a one-character class against 中, and a whitespace escape against NBSP, matched on Melange and failed on Native. Keep these as explicit engine differences pending a dialect decision. Do not silently redefine existing queries.
- Read-only probes reproduced the Node graph key collision between legacy Ã© and UTF-8 é at `~C3~A9`. The browser asset path for both A B and A%20B was `/A%20B/assets/file`. No path encoder changed. Resolve ownership and test recovery on isolated copies before any migration. These risks remain open.
- The editor suite covered grapheme deletion and transposition. Native tests covered terminal input split across writes, cell layout and math fallback widths. A standalone probe of the production PDFium matching function passed paired and single-scalar offsets, an invalid pair and discretionary hyphen controls. Full PDFium rendering and selection on Linux and Windows were not exercised.
- The broad native runs also reproduced four failures on the unchanged base. Two bulk retraction checks concern EAVT and AEVT leaf promotion. Two render-resource checks concern block-display-properties (31 and 32). The 1,321-case DB run had only those two render-resource failures. Repository-wide document validation reports the same 19 pre-existing invalid documents as the base. The implementation document is checked separately.
