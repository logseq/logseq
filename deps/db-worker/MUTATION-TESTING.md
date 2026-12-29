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
--test TARGET                       replace the default test plan with one native executable
--test-args ARGS                    shell-like arguments for --test
--max-mutants N                     cap the deterministic mutant selection
--seed N                            instrumentation seed (default: 42)
--mut-rate N                        mutation opportunity percentage (default: 50)
--build-only                        only validate instrumented compilation
--skip-baseline                     skip the unmutated test run
--no-diff                           omit surviving-mutant diffs from the report
```

The default test plan combines fast native coverage:

- `test/test_query_native.exe`
- `test/native/test_db_native.exe` groups `query-dsl`, `common`, `frontend`, and `endpoint`
- selected fast `db-core` endpoint/wire cases from `test/native/test_db_native.exe`
- `test/native/test_common_native.exe`

The script writes a generated shell wrapper inside the shadow directory and
passes that single wrapper to `mutaml-runner`, so Mutaml's fixed 20-second
per-mutant timeout applies to the whole plan rather than only the first command.
Broader executables such as `test/test_worker_native.exe` still exceed that
timeout on this codebase.

## Run a breadth-first all-module scan

```sh
python3 scripts/mutaml_scan.py --cap-per-module 5 --workers 5
```

The scan samples up to five evenly spaced mutants from each library module,
then runs them in parallel. Unlike the focused smoke runner, it chooses a
module-specific test profile so existing fast coverage is actually exercised:
for example UTF-16/search helpers use `test_search_native.exe`, markdown file
format code uses parser and export coverage, and sync protocol code uses the
bounded sync groups rather than the monolithic worker executable. The fast
`test_common_native.exe` invariant suite is also appended to profiles that do
not already include it; it costs only milliseconds and covers cross-cutting
pure helpers.

Useful options:

```text
--modules MODULE ...               scan only selected module names
--cap-per-module N                 deterministic per-module sample cap (default: 5)
--workers N                        parallel mutant processes (default: 5)
--timeout N                        seconds per mutant (default: 20)
--skip-build                       reuse the existing shadow and copied metadata
--baseline-only                    validate each selected test profile without mutants
```

The first scan builds every native test target used by the profiles in the
instrumented shadow and immediately copies `.muts` metadata into
`_mutations/all-module-metadata/`. Copying is required because a later Dune
invocation can remove Mutaml's undeclared side-effect files from `_build`.
Use `--skip-build` only when iterating on scan analysis without source changes.

Scan artifacts stay below the ignored `_mutations/all-module-scan/` directory
(or `--output-root`):

- `results.json` — per-mutant status, duration, replacement, and log path
- `summary.json` — aggregate and per-module detection counts
- `report.md` — reviewable Markdown report
- `outputs/` — stdout/stderr for each mutant

The scanner activates mutation IDs directly with `MUTAML_MUTANT` instead of
calling `mutaml-runner` once per mutant. This preserves Mutaml's activation
contract while allowing different test profiles and parallelism. Exit status
is interpreted as: zero survived, 124 timeout, and any other nonzero result
killed/failed.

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
`LOGSEQ_MUTAML_SHADOW` to use another directory outside the repository. The
script recreates only directories marked as generated by this tool and refuses
to delete an unrecognized non-empty directory.

Do not run mutation testing by invoking `dune build --instrument-with mutaml`
directly in the real project: compilation may be instrumented, but current Dune
will not preserve the metadata required by `mutaml-runner`.
