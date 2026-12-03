# Shared web/native E2E driver architecture

This directory is the canonical home of Logseq's shared end-to-end scenarios.
The goal is write-once coverage for product behavior that is common to the web
app and the experimental native desktop host.

## Layers

1. **Shared scenarios** (`lib/shared_*.ml`) express product behavior only:
   open a page, edit blocks, move through the outliner, copy/paste, undo, and
   inspect the resulting block tree. They must not use CSS selectors, screen
   coordinates, browser APIs, SDL details, or platform-specific timing.
2. **Driver contract** (`lib/e2e_driver.ml`) is the narrow boundary consumed
   by those scenarios. It exposes semantic actions and semantic readbacks.
   New operations should be added only when a real shared scenario needs
   them.
3. **Platform adapters** implement the contract. `lib/e2e_driver_web.ml`
   adapts the existing Playwright infrastructure. The native adapter will
   use the host's explicit test-control endpoint once that lands; a small
   real-input smoke lane remains separate and is not the primary native
   corpus.
4. **Lane tests** (`test/test_shared_*.ml`) bind scenarios to a concrete
   adapter. A scenario file should be runnable unchanged by web and native
   lanes.

## Rules

- Shared scenarios must assert product state (block tree, editing text,
  route/page identity, clipboard-visible structure), not implementation
  details.
- Web-only DOM assertions stay in existing web tests or in explicitly
  web-only lanes.
- Native input injection belongs at the host input-event boundary, not by
  calling high-level outliner operations directly.
- Asynchronous platforms must expose quiescence through the driver instead
  of pushing fixed sleeps into scenarios. Temporary sleeps in the first web
  slice mark places where the native contract needs an explicit settled
  signal.
- The xdotool/computer-use harness is a smoke lane for real input and OS
  integration. It must not become the main semantic native driver.

## Milestone mapping

- Phase 0: machine-generated clj-e2e coverage inventory (separately owned).
- Phase 1: this driver contract plus the first web editor/outliner/
  clipboard slice.
- Phase 2: native semantic test-control endpoint and native adapter.
- Phase 3: maintained real-input smoke lane.
- Phase 4: expand shared coverage by product area.
- Phase 5: RTC and additional native platforms.
