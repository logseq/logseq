# E2E coverage inventory

[The inventory](inventory.md) maps the pinned master `clj-e2e` declarations to
`ocaml-e2e` web registrations. Each row links to both declarations when a
match exists. The totals count source registrations. Runtime execution and
assertion equivalence are outside the inventory.

The generator reads Clojure forms and the OCaml syntax tree without loading
either test suite. It includes top-level Clojure `deftest` declarations and
OCaml `Fest.Promise.test` registrations with literal names, including the
local `t` helpers in the editor and LUI parity modules. The default match
requires the same test name in the corresponding module. [Mapping decisions](mapping.edn)
record reviewed moves, merges, exclusions and lane assignments.

| Status | Meaning |
| --- | --- |
| `ported` | Same name in the expected OCaml module. |
| `missing` | No corresponding OCaml registration found, even if related behavior is exercised. |
| `renamed` | The corresponding registration has a different name or module. |
| `merged` | One registration covers multiple master declarations. A namespace move alone is a rename. |
| `not-applicable` | The scenario no longer applies. An exclusion requires a reason in the mapping file. |
| `intentionally-platform-specific` | A mapped registration is assigned to the web, visual or RTC lane. |

The `web-only` lane covers browser contracts such as history, downloads and
tabs, browser rendering internals, and plugin coverage while native plugin
runtime parity is pending. The `visual` lane covers browser layout and
styling assertions. The `rtc` lane covers multi-client sync and currently
runs in the browser. Other scenarios are candidates for `shared-core`.

## Regenerate or check

From the repository root, with Git, Babashka and OCaml 5.5 on PATH:

```sh
bb --config /dev/null ocaml-e2e/coverage/generate.clj
bb --config /dev/null ocaml-e2e/coverage/generate.clj --check
```

The inputs are the master commit in the mapping file and the
`ocaml-e2e/test` Git tree at `HEAD`. Commit changes to OCaml registrations
before refreshing the inventory. To read another committed OCaml tree, append
`--ocaml-ref <ref>` to either command. If a shallow clone lacks the pinned
master commit, fetch that SHA with `git fetch origin <sha>`. Regeneration
works offline once both inputs are present.

Review the mapping when advancing the pinned master commit. Update explicit
decisions in the mapping file and regenerate the inventory. Treat a missing
row as a migration gap until there is evidence for a replacement or an
exclusion. The `--check` command fails on stale output.
