# Repository Guidelines

For OCaml Unicode, text encoding, offsets, casing, escaping, hashing or truncation, load [ocaml-unicode](.agents/skills/ocaml-unicode/SKILL.md) before editing or reviewing.

## Build, Test, and Development Commands
- `bb dev:lint-and-test` runs linters and unit tests.
- `bb dev:test -v <namespace/testcase-name>` runs a single unit test (example: `bb dev:test -v logseq.some-test/foo`).
- App E2E tests live in `ocaml-e2e/` (Melange/node:test port of the old clj-e2e suite); serve the built app on :3002 (`python3 -m http.server 3002 -d static/` from repo root), then `cd ocaml-e2e && opam exec -- dune build && node parallel-runner.mjs` (or `node --test _build/default/test/test_node/test/<file>.js` for one file).
- CLI E2E tests live in `cli-e2e/`; run with `bb -f cli-e2e/bb.edn test --skip-build` (or `bb -f cli-e2e/bb.edn build` first when needed).
- If a request says only “e2e”, clarify whether it targets `ocaml-e2e/` or `cli-e2e/` before planning changes.

## Error handling and compatibility
- When modifying code, first consider removing compatibility layers rather than extending them.
- Prefer fail-fast over fallback.
- Do not add backward compatibility unless explicitly requested.
- Do not introduce default values to mask invalid state.
- Do not silently recover from programmer errors.
- Keep one clear code path whenever possible.
- Internal code may assume well-formed inputs from controlled callers.

## Language Requirements
- All documentation, source code, and code comments must be written in English.
- This includes plans, research reports, and other agent decision documents, regardless of the conversation language.

## Coding Style & Naming Conventions
- ClojureScript keywords are defined via `logseq.common.defkeywords/defkeyword`; use existing keywords and add new ones in the shared definitions.
- Follow existing namespace and file layout; keep related workers and RTC code in their dedicated directories.
- Prefer concise, imperative commit subjects aligned with existing history (examples: `fix: download`, `enhance(rtc): ...`).
- Clojure map keyword name should prefer `-` instead of `_`, e.g. `:user-id` instead of `:user_id`.
- For i18n work, use `.i18n-lint.toml` as the source of truth for lint scope and exceptions. Inside that scope, shipped UI text must use helpers from `frontend.context.i18n`; console text is exempt. Keep out-of-scope developer-only `(Dev)` labels inline in code/config, not in translation dictionaries.
- Reuse `resources/dicts/en.edn` keys only on exact semantic owner + textual role match. Follow `docs/i18n-key-naming.md` for new or renamed keys. Add English source text in `en.edn`; add non-English entries only when providing real translations; keep complete sentences whole; use placeholders for plain dynamic text; run `bb lang:validate-translations`, `bb lang:lint-hardcoded`, and `bb lang:format-dicts` as needed.
- deps/ui (OCaml/Melange, LUI): `lui_ppx` is enabled — write reactive props as `~p:(reactive f s)` (or `~p:(reactive f s1 s2 .. sn)`) instead of spelling `~p_signal:(Signal.map ...)`. Prefer reactive props (`reactive`, `class_signal`, `attrs_signal`, `text_signal`) over `dyn` whole-subtree remounts; use `dyn`/`if_`/`keyed` only for structural branches. Derive view state via `Signal.map` on `*_state` signals rather than reading the DOM or shared refs.
- The native desktop app (`deps/ui/ocaml_host`, `LogseqNative`) uses the LUI SDL backend (Linux/Windows), NOT the SwiftUI backend — SwiftUI serves macOS only. There must be a single shared UI implementation for web and native: never fork a view module into separate web/native copies (the legacy `native/chrome.ml` split is being removed); host differences belong in small conditional branches or platform seams. Gestures must use backend-neutral LUI press handlers (`on_press`/`on_press_detail`), never DOM event delegation, and structural containers must use host-neutral LUI elements rather than raw-DOM escape nodes.

## Testing Guidelines
- Unit tests live in `src/test/` and should be runnable via `bb dev:lint-and-test`.
- Name tests after their namespaces; use `-v` to target a specific test case.
- For CLJS tests, avoid recompiling when source files have not changed since the last successful `cljs:test`; run against the existing compiled test artifact instead.
- Run lint/tests before submitting PRs; keep changes green.

## *IMPORTANT*: Always respect directory-specific AGENTS.md based on file path
- when editing code in a specific directory, you must recursively read `AGENTS.md` files up the directory tree, and `AGENTS.md` in subdirectories takes precedence over the root-level one

## Commit & Pull Request Guidelines
- Commit subjects are short and imperative; optional scope prefixes appear (e.g., `fix:` or `enhance(rtc):`).
- PRs should describe the behavior change, link relevant issues, and note any test coverage added or skipped.
- Never include the word "Codex" or any agent name in commit subjects, commit bodies, trailers, branch names, PR titles, or PR descriptions.
- PR titles must describe the code change only.
- All PR descriptions and code comments must be written in English.
- Before creating or updating commits or PRs, verify that the generated metadata does not contain "Codex" or any agent name in any casing.

## UI/UX Pull Requests
- Every PR that changes UI or UX must include a before-and-after comparison video showing the experience before and after the change.
- Attach the video to the PR description so it plays inline, for example with `gh pr create --body-file ... --attach ...` or `gh pr edit --body-file ... --attach ...`.
- Keep video files out of Git commits.

## Agent-Specific Notes
- Use repo-local skills discovered under `.agents/skills/`; load the matching `SKILL.md` before editing files or proposing changes.
- **i18n (mandatory)**: Always load `.agents/skills/logseq-i18n/SKILL.md` before any change that adds, edits, or removes user-facing UI text, regardless of whether other skills also apply.
- **deps/ui LUI (mandatory)**: Always load `.agents/skills/logseq-lui/SKILL.md` before any change under `deps/ui/`. Direct `dyn` calls are forbidden; `reactive` is the only reactive form.
- Review notes live in `prompts/review.md`; check them when preparing changes.
- Runtime, sync, CLI, rendering, search, and Graph View engineering guidance is consolidated in `docs/agent-guide/implemented/architecture/2026-08-24-logseq-runtime-and-engineering-guide.md`; current source and tests remain authoritative.
- For db-sync D1 schema changes, add or update a Cloudflare worker SQL migration under `deps/db-sync/worker/migrations/`; do not rely on ad hoc runtime-only schema migration code.
- New properties should be added to `logseq.db.frontend.property/built-in-properties`.
- Avoid creating new class or property unless you have to.
- Avoid shadow var, e.g. `bytes` should be named as `payload`.
- Avoid using `js/Buffer` in browser related code.
- Git commits should include a concise summary.
- When deleting properties in db migration, those properties should be added to `logseq.db-sync.tx-sanitize/migration-deleted-attrs`
- Use spec-dev-tool to manage agent decision documents; run `spec-dev-tool --help` and follow its AGENT WORKFLOW.
- When asked to find simplifications, run `spec-dev-tool guide find-simplifications` from inside this Git worktree and follow the emitted workflow.
