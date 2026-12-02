---
name: logseq-memory-optimization
description: Measure and reduce memory footprint, post-interaction growth, and OCaml allocations in the Logseq native macOS host. Use for startup, window activation, pointer movement, scrolling, outliner edits, and search memory regressions.
---

# Profile Logseq native memory

## Establish a release baseline

- Use the native release bundle and record the Logseq and LUI revisions from `Contents/Resources/native-build.json`. Keep the same graph fixture, renderer, viewport, backing scale, and focus state across builds. Use the main `LogseqNative` PID for host-memory work. The `logseq-db-worker` child only needs to be ready for the workload.
- Measure startup through the first ready frame, then foreground idle. Reproduce the reported trigger in isolation. For a window activation issue, record which app is frontmost during each sample. A visible window can be inactive. Separate activation from clicks and pointer movement, then exercise scrolling, outliner edits, and search as needed.
- Timestamp phase boundaries, verify that the inputs took effect, and record a peak, an idle median, and cumulative allocation per phase. Allow pending work and delayed reclamation to finish before taking the idle median. Repeat the same cycle to tell sustained growth from a steady working set.

Use a disposable copy of the graph and UI state for automated input and profiling. Direct launches should use the bundle's allocator settings. See the [native host build instructions](../../../deps/ui/ocaml_host/README.md).

```sh
run=$(mktemp -d -t logseq-native-memory)
bundle=/path/to/LogseqNative.app
ditto /path/to/fixture-root "$run/graphs"
env LOGSEQ_NO_LOGIN_DAEMON=1 MallocSpaceEfficient=1 \
  LOGSEQ_ROOT_DIR="$run/graphs" LOGSEQ_UI_STATE_DIR="$run/ui" \
  LOGSEQ_BOOT_TRACE=1 LOGSEQ_NATIVE_METRICS="$run/metrics.jsonl" \
  "$bundle/Contents/MacOS/LogseqNative" >"$run/boot.log" 2>&1 &
app_pid=$!
footprint -p "$app_pid" --sample 1 --sample-duration 120 --swapped --wired >"$run/footprint.log"
vmmap -summary "$app_pid" >"$run/vmmap-summary.txt"
```

For scripted interaction, `LOGSEQ_NATIVE_INPUT_FIFO` accepts input through a named pipe. The command syntax is documented beside the FIFO handler in [`logseq_native.ml`](../../../deps/ui/ocaml_host/logseq_native.ml). Preserve a normal release run for reporting memory and latency when using profilers or diagnostic builds.

## Attribute growth and allocation

- Use physical footprint for the macOS memory comparison. Report RSS separately. Examine `footprint` and `vmmap` for the regions that grow, such as IOSurface, allocator zones, or untagged memory, and correlate them with OCaml heap capacity at the same time. These measurements describe overlapping views of the process. [Apple memory analysis](https://developer.apple.com/documentation/xcode/analyzing-the-memory-usage-of-your-metal-app)
- In `LOGSEQ_NATIVE_METRICS`, take the delta of `gc.allocated_bytes` for total OCaml allocation and `gc.host_allocated_bytes` for the host domain. The total is `(minor_words + major_words - promoted_words) * word_bytes`. Capacity, last reported live bytes, and allocation over time answer different questions. `Gc.quick_stat` uses existing GC counters. Its live size can include objects awaiting collection. [OCaml GC counters](https://ocaml.org/manual/5.5/api/Gc.html)
- In a dedicated OCaml profiling run, set `LOGSEQ_NATIVE_ALLOC_PROFILE` to an output file and `LOGSEQ_NATIVE_ALLOC_TRIGGER` to a marker path. Create the marker just before one workload and remove it afterward. The capture can also end at `LOGSEQ_NATIVE_ALLOC_DURATION`. Rank sampled stacks by estimated allocation and group each sample once. A profile started on the host after startup covers that domain and domains it subsequently spawns. For startup attribution, use `LOGSEQ_NATIVE_ALLOC_DELAY=0` without a trigger. [OCaml Memprof](https://ocaml.org/manual/5.5/api/Gc.Memprof.html)
- For retained OCaml data, use `LOGSEQ_NATIVE_HEAP_CENSUS` in a separate run and quit after the phase of interest. Compare combined reachability and relevant root sizes. Individual roots may share the same objects. For native allocations, use Instruments Allocations or launch a dedicated run with `MallocStackLogging=1` and inspect `malloc_history`. Take comparable snapshots in the same phase.

## Choose and verify the change

- Prioritize the biggest retained growth or repeated allocation for the workload. A stable foreground footprint, a rising idle baseline, and a large allocation delta during an operation call for different fixes. Look for duplicate work, short-lived buffers, and unnecessarily retained resources before adding state or caches. Keep changes that improve the release measurements beyond run-to-run variance.
- For an idle reclamation change, measure how much memory returns, the duration of the pause, and the first input-to-present latency after idle. For render and text changes, compare output or geometry and exercise ordinary pointer, scroll, keyboard, and accessibility paths as relevant.
- Re-run the same release scenario and the affected release tests. Report the baseline and new values by phase, the tested build and graph, and any target still unmet. Keep allocation-site microbenchmarks separate from whole-application results.
