# CodeMirror ML extensions for rich Logseq blocks

## Problem

A block has one CodeMirror document, yet separate input handlers decide which delimiters to insert, which reference to complete and where the caret belongs. The link shortcut, paste handler and form construct links independently. Completion and template insertion often splice text and move the selection in separate updates. Host offsets differ between Melange and native. An extra parse per key would affect large blocks and a leaked key handler would change code or math input.

## Decision

Install five composable CodeMirror ML extensions through the rich block compartment. Register typed behavior on static facets so the document determines which rules are available. Resolve only the relevant rule for each event. Keep plain documents and the separate code and math editors free of these extensions.

- Syntax shares inline recognition with the reader. Use one token projection for the active block. Recognize quote, number, math and code prefixes before handing structural changes to the outliner. Keep reader rendering independent of editor state and preserve atomic references, delimiters and Unicode offsets.
- Auto pair owns typed delimiter decisions, skip, matching deletion, fullwidth commitment and math context. Apply the final edit and caret together. Keep preedit and native event delivery at the host boundary.
- Links owns Markdown insertion, link forms, selection-aware paste and caret target recognition. Logseq supplies form data, clipboard formats and navigation.
- Macros owns the templates for Cloze, functions, media and timestamps, URL conversion and argument syntax. Keep expansion, rendering, flashcard state, plugin registration and player access in Logseq.
- Completion owns trigger recognition, local range replacement, paired closers and completion keys. Logseq supplies graph results, popup presentation, focus and session identity. A stale response must not change another block.

Migrate the callers before removing the old implementations. Preserve graph effects, saved document syntax, preferences, selection direction, IME safety and structural history. Keep a single projection into the host edit model. Share the five extensions across native and web.

`Block_document` installs the extensions in one compartment. Switching to source removes their providers and clears pending delimiters. The host retains one edit model and translates native byte offsets at the transaction boundary. `Block_text` shares those boundary rules with configured completions. Local command transactions carry the new selection, including reverse selections. The application keeps the history that also covers structural edits.

The reader and editor use `Macro_syntax` for argument and delimiter handling. Pasting a selection, submitting a link and following a destination share the links extension. Plugin slash actions use the same insertion path as menu choices. The old document insertion event has no remaining producer or listener.

The browser regression suite exercises a saved Cloze after an astral character. The shared tests inspect transaction counts, preedit, source reconfiguration, stale form submission, nested macro links and configured commands on both offset conventions. For performance, alternate baseline and updated builds after warmup, verify text, caret and neighboring row identity before comparing input and layout distributions, and sample native allocations separately.

## Alternatives considered

### Independent host handlers

The same content would continue to have different rules depending on its entry point. Every new host would have to duplicate those decisions.

### A second parser for the editor

The existing projection tokenizes the active block when its source changes. A separate editor parser would duplicate that work. Reuse the inline matcher and its runs for completion context. Selection changes can reuse the projection. The view still receives the changed range.

### Put graph services in editor state

Asynchronous results and view lifetimes make these unsuitable for synchronous document transactions. Preserve explicit host callbacks and session checks.

### Acceptance criteria

- All five behaviors are supplied by the rich compartment. Plain and source documents retain normal source editing, including literal slash and Mod+Enter.
- Exercise keyboard, menus, paste, IME and both host offset conventions. Check text, selection and saved values. Cover the current shortcut catalog, slash actions, dynamic commands and cancellation.
- Remove superseded code and verify that local replacements publish text and selection together.
- Compare the same warmed rendering workloads against cc25c98f78. Check input distributions, layouts, patches, adjacent row identity and host allocations. Investigate regressions before shipping.
- Run the editor suites, Unicode checks and CI. Record the before and after experience.

## Consequences

- Split scalar boundaries, stale triggers and pasted links with nested punctuation can corrupt a replacement. Test these at the host boundary.
- A facet that performs work for every input could raise steady-state cost. Keep command registration static and reuse source slices without materializing a second copy of the block.
- Display refresh and first-input scheduling vary. Record repeated paired measurements and distinguish initial from steady input.
