# Mutation testing with Mutaml

`deps/db-worker` uses [Mutaml](https://github.com/jmid/mutaml) for mutation
testing of the target-independent core library in `lib/`. Platform runtimes,
the Melange worker entry point, and executable entry points are outside the
initial scope.

## Setup

Install Mutaml in the opam switch used for the db-worker:

```sh
opam install --switch=5.5.2 mutaml
```

The normal db-worker dependency script does not install Mutaml because it is a
test-analysis tool rather than a build dependency.

## Run a focused smoke test

```sh
python3 scripts/mutaml_core.py db_query_dsl --max-mutants 5 --no-diff
```

Positional arguments are core module names. Both `db_query_dsl` and
`lib/db_query_dsl.ml` are accepted. Omit module names to run every instrumented
core module; that can produce thousands of mutants and is intended for long
analysis runs rather than routine development.

Useful options:

```text
--test test/test_query_native.exe   native test executable (default)
--max-mutants N                     cap the deterministic mutant selection
--seed N                            instrumentation seed (default: 42)
--mut-rate N                        mutation opportunity percentage (default: 50)
--build-only                        only validate instrumented compilation
--skip-baseline                     skip the unmutated test run
--no-diff                           omit surviving-mutant diffs from the report
```

`test/test_query_native.exe` is the default because it is fast enough for
Mutaml runner's fixed 20-second per-mutant timeout. Broader executables such as
`test/test_worker_native.exe` currently exceed that timeout on this codebase.

## Output

Runs write these ignored artifacts in `deps/db-worker`:

- `mutaml-report.json` — machine-readable runner results
- `_mutations/` — stdout/stderr for each mutant

A surviving mutant is reported as `passed` by Mutaml: the test suite did not
kill that behavior change. These are candidates for missing assertions or
stronger test coverage.

## Why the script uses a shadow build

Mutaml 0.4 writes `.muts` metadata as a preprocessor side effect. Dune 3.3 and
newer remove those undeclared files from sandboxed preprocessing actions, while
Dune language 3.2 still preserves them. `scripts/mutaml_core.py` therefore
creates a temporary native-only copy of the worker outside the Dune project,
rewrites only the generated copy to `(lang dune 3.2)`, builds it with
`--instrument-with mutaml`, and runs the report from the real source tree. The
shadow copy is disposable and the normal Dune 3.23 build is unchanged. It is
stored in `~/.cache/logseq-db-worker-mutaml-shadow` by default; set
`LOGSEQ_MUTAML_SHADOW` to use another directory outside the repository.

Do not run mutation testing by invoking `dune build --instrument-with mutaml`
directly in the real project: compilation may be instrumented, but current Dune
will not preserve the metadata required by `mutaml-runner`.
