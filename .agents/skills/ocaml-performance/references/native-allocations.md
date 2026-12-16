# Native OCaml allocation tuning

## Choose the measurement

Use a release build and separate copies of the same graph. Record the Logseq
commit, actual LUI build and pin in `deps/ui/scripts/install-opam-deps.sh`,
OCaml switch, graph revision, route sequence, viewport, scale and cache state.
For dense tables and references, the [Native benchmark graphs](https://github.com/logseq/db-benchmark-graphs/tree/master/native)
provide repeatable data. For isolated macOS idle or Enter runs, follow
`scripts/README.md` and its profiling limits.

Keep each Native executable with the code editor plugin from the same build.
For an unpackaged host the plugin lives at
`../native/code_editor/logseq_code_editor.cmxs` relative to the executable.
Rebuild and stage both when changing the SDK. A stale plugin can fail at
first flush with a missing OCaml symbol. Give every capture fresh output
paths, including any sidecar files that append route boundaries.

| Question | Measurement |
| --- | --- |
| How much OCaml memory did the action allocate? | Set `LOGSEQ_NATIVE_METRICS` to a fresh JSONL path. Subtract the last settled pre-action `gc.allocated_bytes` from the first settled post-action value. Keep the settling rule fixed. |
| Where did it allocate? | Rank weighted call stacks in separate diagnostic runs. Use `Gc.allocated_bytes ()` around a warmed isolated operation to test a suspected cause. |
| Did patch traffic change? | Take the `patch_ops` delta over the same action. Split creation, insertion, property writes and removal by node kind, component and property key. |
| What survived? | Use a separate live allocation profile or heap census. Measure process footprint and RSS separately when those are the target. |

Check the current field definitions in `deps/ui/ocaml_host/renderer_metrics.ml`.
The host exports `gc.allocated_bytes` from GC word counters after subtracting
promotions and `gc.host_allocated_bytes` from `Gc.allocated_bytes ()`. Use the
same field throughout a comparison. Record layout count and verify the route
and visible content. Exclude tree dumps, screenshots and logging from the
measured interval. Repeat paired runs and report medians, spread and any
outliers. Avoid interpreting a small change in overlapping samples as a
reliable whole-page win.

## Capture a single action with Gc.Memprof

Use the existing controls in `deps/ui/ocaml_host/logseq_native.ml`. In the
isolated host launch environment, set these paths before starting the app.

```sh
capture=$(mktemp -d)
export LOGSEQ_NATIVE_ALLOC_PROFILE="$capture/action.prof"
export LOGSEQ_NATIVE_ALLOC_TRIGGER="$capture/record"
export LOGSEQ_NATIVE_ALLOC_DURATION=15
```

Wait for the preceding route to settle. Create the trigger with
`touch "$capture/record"`, allow a host loop to observe it, perform the action,
then remove the trigger with `rm "$capture/record"` after the result settles.
The duration caps the recording. Wait for the profile to finish writing.
Use a fresh process and fresh paths for each run. Without a trigger,
`LOGSEQ_NATIVE_ALLOC_DELAY=0` includes startup. Clear the profiling variables
before measuring application totals or latency.

The host samples allocation stacks and writes estimated bytes. Its default
`alive` column does not track deallocation. `LOGSEQ_NATIVE_ALLOC_LIVE=1`
enables lifetime tracking and forces major collections. Avoid combining
`LOGSEQ_NATIVE_HEAP_CENSUS` with the allocation profile. When using
`scripts/native_profile_run.py`, identify this mode with
`--external-profiler ocaml-memprof`.

Run the ranker from the repository root with profiles from equivalent actions.
Keep baseline and candidate inputs separate.

```sh
tools=.agents/skills/ocaml-performance/scripts
python3 "$tools/rank_allocations.py" "$capture/action.prof"
```

## Cross-check with Memtrace

Memtrace also samples through Memprof. Use a separate diagnostic executable
and recording, with the same start and stop conditions. An uninstrumented
host does not record a Memtrace file just because an environment variable
is set. In an isolated build linked with `memtrace`, bracket the action with
`Memtrace.start_tracing` and `Memtrace.stop_tracing`. Keep this instrumentation
out of production. Record the sampling rate and version. Check the exit status
and decode the entire file before using the result. If a reader fails or
shutdown stalls, discard the capture and investigate the tool separately.
For Memtrace 0.2.3 on OCaml 5.5, check whether long source columns overflow
the location codec and whether callbacks after stop wait on a closed writer.
Keep any tool fixes isolated and identical across builds.

With Memtrace installed in the analysis switch, decode each file once. The
reader weights each allocation by its sample count, word size and sampling
rate. It reverses the stack and inline locations to put the allocation site
first. Set `trace` to the binary trace path before running the commands.

```sh
tools=.agents/skills/ocaml-performance/scripts
build=$(mktemp -d)
cp "$tools/memtrace_samples.ml" "$build/"
(cd "$build" && opam exec -- ocamlfind ocamlopt -thread -package memtrace \
  -linkpkg memtrace_samples.ml -o decode)
"$build/decode" "$trace" > "$build/action.tsv" &&
  python3 "$tools/rank_allocations.py" --memtrace "$build/action.tsv"
```

The ranker averages over files. Each
allocation belongs to the nearest frame outside Stdlib and Camlinternal,
falling back to the leaf if all frames are internal. Anonymous functions
are grouped with their enclosing function. Inclusive bytes include each
function once per stack. Never sum that column. Inspect raw source lines
and callers before deciding which code to change.

## Optimize and verify

- Separate expensive construction from repeated updates. Count same-value
  writes, transient nodes and writes to already-mounted nodes. In Store
  replay preserve batch boundaries for totals. Use individual operations
  only for attribution because they incur different overhead.
- For runtime property writes, replay the same ordered inputs on both builds.
  Set up the node kinds before measuring. Check the emitted operation count
  and values as well as allocated bytes. Report which writes were included.
  Replaying emitted patches alone misses setters that produced no patch.
  Test duplicate writes, nested callbacks, removal and rollback separately.
  Keep the latest property map after a callback that can mutate the node.
- When comparing independent runs, repeat the baseline to identify variable
  IDs, temporary paths and scheduling differences. Keep a consistent mapping
  for node and parent IDs. Compare the ordered changes to each node and each
  parent's child list. Inspect any differences in order across nodes before
  accepting the result.
- Inspect hot loops for repeated scans, intermediate lists and repeated
  encoding of static values. For text, compare caret units and hit targets
  across grapheme clusters, ligatures, bidi runs, missing glyphs, negative
  advances, newlines and narrow wraps. Include randomized differential
  checks against the previous implementation when practical.
- Compare Web and Native frames against their own baselines. Verify editing,
  keyboard focus, selection, hover, link routing, resize and scroll recycling
  as applicable. Check identity across reactive updates and ownership across
  mount and disposal. Preserve layout through typed LUI elements.
- Recheck the unprofiled application. A smaller tree can increase allocations
  during shaping or layout. Revert that experiment if the user metric regresses.
  A verified algorithmic improvement may leave patch counts unchanged.
