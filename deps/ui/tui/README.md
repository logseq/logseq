# Logseq terminal outline

Open an existing page in a POSIX terminal. Use the UI opam switch with
the pinned LUI version and a matching Logseq CLI and db-worker.
From `deps/ui`:

```sh
dune exec tui/main.exe -- --graph Work --page "Field notes"
```

The default command is `logseq` on PATH. Pass `--cli /path/to/logseq-cli.js`
to run a local bundle with Node, or `--root-dir DIR` to select another CLI root.
Reads and writes run synchronously through the CLI. Block text is passed as
a command argument and may be visible in process listings.

Use arrows to move and fold. Press `/` to search visible blocks, `Enter`
to edit, `o` for a sibling or Tab for a child. Enter saves and starts a
sibling; Tab in a sibling draft makes it a child of the preceding block.
Escape saves and exits editing. Ctrl-G discards the draft.
Press `r` to reload external changes before editing, `?` for help or `q` to quit.

## Tests

The PTY test requires Python 3 and a staged CLI bundle with its db-worker.
It creates a temporary graph and stops the worker before reopening the page.

```sh
dune build tui/main.exe @tui/runtest
python3 tui/smoke.py _build/default/tui/main.exe ../../static/logseq-cli.js
```
