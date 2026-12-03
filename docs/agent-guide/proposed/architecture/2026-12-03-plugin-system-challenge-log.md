# Plugin System Challenge Log

## Problem

The cross-platform plugin system is a new runtime, SDK, packaging format, and
UI surface built at the same time. Implementation decisions that look correct
in the ADR routinely turn out to have sharp edges in practice: default UI that
does not look good, lifecycle state bugs, memory or latency regressions, and
crashes that only appear with real plugins. Without a single place that
records these findings, the same traps are rediscovered by every later slice
of the work and the SDK never converges on being good to use.

## Proposal

Keep a running log of implementation challenges encountered while building
the plugin system and porting the reference plugins and themes. Each entry
records the symptom, the reproduction evidence (test, probe output,
recording), the root cause once known, and the fix or the open follow-up. The
log is append-only within a release cycle: entries are never rewritten to
hide a wrong first design, only extended with the resolution.

### Entries

#### 2026-12-03 Package rescan forgets live plugin state

Symptom: `Plugin_packages.scan` rebuilt the package table from disk and reset
every entry's `loaded` runtime handle to `None`. A second `autoload` then
tried to activate already-running plugins again, hitting duplicate-plugin-id
rejections from the broker. Found by the `autoload idempotent` case of
`test/quickjs/package_probe.ml`.

Root cause: treating the scan as a pure disk projection instead of a
reconciliation between disk state and live runtime state.

Fix: scan now preserves the `loaded` handle and load error of packages still
present on disk, updates manifest/dir in place, and unloads entries whose
directories disappeared.

#### 2026-12-03 Read-path activation needs a real SDK fixture

Symptom: loading a hand-written no-op source through the read-only plugin
path failed activation because activation invokes the module's `ready`
callback, which only exists when the plugin links the QuickJS SDK.

Root cause: the runtime contract is that every plugin artifact is an SDK-
linked module; a raw source string is not a valid artifact even when empty.

Fix: the lifecycle probe builds a real `empty_read_plugin.ts` fixture through
the same webpack pipeline as shipping plugins. Documented because it means
dev/test tooling cannot shortcut the bundling step when validating packages.

## Alternatives considered

### Pull request descriptions

Recording challenges only in pull request descriptions was rejected: PRs are
reviewed once and then sink, while the traps they document stay relevant for
every later plugin port. A separate issue tracker was rejected for the same
reason the ADR process uses in-repo documents: the log must version together
with the code it describes.

## Acceptance criteria

- Every non-obvious implementation challenge (correctness, UI quality,
  memory, crash) discovered during the plugin system work has an entry here
  with reproduction evidence.
- Ported reference plugins and themes that hit SDK or host gaps reference
  the entries they produced.

## Risks

- Entries written without reproduction evidence degrade into opinion.
  Mitigation: the acceptance criteria require evidence per entry, and
  reviewers of plugin PRs should reject entries that lack it.
