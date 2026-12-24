# Logseq terminal outline

Open an existing page in a POSIX terminal. Use the UI opam switch with
the pinned LUI version and the matching Logseq CLI and db-worker (including `--content-stdin`).
From `deps/ui`:

```sh
dune exec tui/main.exe -- --graph Work --page "Field notes"
```

The default command is `logseq` on PATH. Pass `--cli /path/to/logseq-cli.js`
to run a local bundle with Node, or `--root-dir DIR` to select another CLI root.
The CLI runs off the terminal thread. Keys typed during a save are queued
until refresh succeeds; a failure cancels queued commands. Draft text goes to
`upsert block --content-stdin` over a pipe, not in the argument list.

Use arrows to move and fold. Press `/` to search visible blocks, `Enter`
to edit, `o` for a sibling or Tab for a child. Enter saves and starts a
sibling; Tab in a sibling draft makes it a child of the preceding block.
Escape saves and exits editing. Ctrl-G discards the draft.
Updates re-read the original block before writing and keep the draft if
the stored title changed. This is not an atomic compare-and-swap: another
writer can still race between the check and the commit.
Press `r` to reload external changes before editing, `?` for help or `q` to quit.

## Tests

The PTY test requires Python 3 and a staged CLI bundle with its db-worker.
It creates a temporary graph and stops the worker before reopening the page.

```sh
dune build tui/main.exe @tui/runtest
python3 tui/smoke.py _build/default/tui/main.exe ../../static/logseq-cli.js
```
