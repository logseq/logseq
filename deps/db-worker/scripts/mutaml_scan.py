#!/usr/bin/env python3
"""Breadth-first Mutaml scan for db-worker library modules.

`mutaml_core.py` runs one uniform test plan through `mutaml-runner`. That is
intentionally simple for smoke testing, but a whole-library scan needs a
different test profile for search, outliner, export, sync, and database code.
This scanner keeps the same instrumented shadow build, copies mutation
metadata before any later Dune invocation can clean it up, and directly
activates sampled mutants with `MUTAML_MUTANT` in parallel.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import json
import math
import os
import pathlib
import shlex
import shutil
import subprocess
import sys
import threading
import time
from collections import Counter, defaultdict

import mutaml_core

DB_WORKER_ROOT = pathlib.Path(__file__).resolve().parent.parent
SCAN_CACHE = DB_WORKER_ROOT / "_mutations" / "all-module-scan"
METADATA_CACHE = DB_WORKER_ROOT / "_mutations" / "all-module-metadata"
OUTPUT_MARKER = ".logseq-mutaml-scan-output"
BUILD = mutaml_core.BUILD_CONTEXT


def dbgroup(regex: str, cases: str | None = None) -> tuple[str, list[str]]:
    args = ["test", regex]
    if cases:
        args.append(cases)
    args.append("--color=never")
    return "test/native/test_db_native.exe", args


def exe(path: str, args: list[str] | None = None) -> tuple[str, list[str]]:
    return path, args or []


PROFILE_SPECS: dict[str, list[tuple[str, list[str]]]] = {
    "core": [
        exe("test/test_query_native.exe"),
        dbgroup("^(query-dsl|common|frontend|endpoint)$"),
        dbgroup("^db-core$", "23,81-82,87-88,151-152,156-158"),
        exe("test/native/test_common_native.exe", ["--color=never"]),
    ],
    "outliner": [
        dbgroup(
            "^(outliner|outliner-op|outliner-page|outliner-core|outliner-copy-paste|outliner-cut-paste-prop|outliner-cut-paste-undo|outliner-page-updated-at|outliner-op-construct|outliner-move-undo|outliner-pipeline|outliner-tree|outliner-property)$"
        ),
        dbgroup("^(handler-block|handler-comments|handler-property|handler-transaction)$"),
    ],
    "pipeline": [dbgroup("^(pipeline|markdown-mirror)$")],
    "render": [dbgroup("^(render-delta|render-resource|render-affected-keys)$")],
    "undo": [dbgroup("^(undo-redo|db-listener)$")],
    "misc": [
        dbgroup(
            "^(misc-migrate|master-migrations|misc-plain-value|misc-commands|misc-publish|misc-state|misc-worker-util)$"
        )
    ],
    "worker": [dbgroup("^(db-worker|misc-state|misc-worker-util)$")],
    "db": [
        dbgroup("^(db-core|db_test|connection-lifetime)$"),
        exe("test/native/test_validate_native.exe", ["--color=never"]),
        exe("test/native/test_build_native.exe", ["--color=never"]),
        exe("test/native/test_create_graph_native.exe"),
    ],
    "node": [dbgroup("^(node-sync|db-worker|shared-service)$")],
    "gp-fast": [dbgroup("^(gp-extract|gp-mldoc|gp-text|gp-block|gp-property)$")],
    "gp-export": [dbgroup("^gp-exporter$")],
    "export": [exe("test/native/test_export_native.exe")],
    "markdown": [
        dbgroup("^(gp-text|gp-block|gp-mldoc|markdown-mirror)$"),
        exe("test/native/test_export_native.exe"),
    ],
    "search": [exe("test/native/test_search_native.exe")],
    "validate": [exe("test/native/test_validate_native.exe", ["--color=never"])],
    "view": [
        exe("test/native/test_view_native.exe", ["--color=never"]),
        exe("test/native/test_db_view_native.exe", ["--color=never"]),
    ],
    "publish": [
        exe("test/native/test_publishing_native.exe", ["--color=never"]),
        dbgroup("^misc-publish$"),
    ],
    "sync": [
        exe(
            "test/native/test_db_sync_native.exe",
            [
                "test",
                "^(checksum-invariants|checksum-verification|large-title-invariants|snapshot-outbox|snapshot-assets|journal-truth-regressions)$",
                "--color=never",
            ],
        )
    ],
    "sync-heavy": [
        exe(
            "test/native/test_db_sync_native.exe",
            ["test", "^(sync-failure-recovery)$", "--color=never"],
        )
    ],
    "sim": [
        exe(
            "test/native/test_db_sync_sim_native.exe",
            [
                "test",
                "^(history-properties|history-preservation|history-interleavings)$",
                "--color=never",
            ],
        )
    ],
    "time": [
        exe("test/native/test_time_native.exe", ["--color=never"]),
        exe("test/native/test_common_native.exe", ["--color=never"]),
    ],
}

# Integration-heavy profiles share one lock because they use the same sync/node
# executables and fixed resources; pure/fast profiles can run concurrently.
INTEGRATION_LOCK = threading.Lock()
PROFILE_LOCKS = {
    name: INTEGRATION_LOCK for name in ["node", "sync", "sync-heavy", "sim"]
}


def profile_for(module: str) -> str:
    if module in {"db_query_dsl", "db_inputs", "page_ref"}:
        return "core"
    if module.startswith("outliner_") or module in {"delete_blocks"}:
        return "outliner"
    if module in {"undo_redo", "history_stack"}:
        return "undo"
    if module.startswith("render_"):
        return "render"
    if module in {"worker_pipeline", "worker_util"}:
        return "pipeline"
    if module == "gp_exporter":
        return "gp-export"
    if module.startswith("gp_") or module == "mldoc_schema":
        return "gp-fast"
    if module in {"markdown_blocks", "markdown_file_format"}:
        return "markdown"
    if module.startswith("search_") or module in {"worker_text", "string_scan"}:
        return "search"
    if module in {"db_validate", "worker_db_validate"}:
        return "validate"
    if module in {"db_view", "entity_view"}:
        return "view"
    if module.startswith("publishing_") or module in {"worker_publish"}:
        return "publish"
    if module.startswith("export_") or module in {"sqlite_export", "worker_export"}:
        return "export"
    if module in {"sync_apply", "sync_client", "sync_download", "sync_upload"}:
        return "sync-heavy"
    if module.startswith("sync_") or module in {
        "db_sync_checksum",
        "db_sync_coerce",
        "db_sync_order",
        "db_sync_snapshot",
        "db_sync_tx_sanitize",
    }:
        return "sync"
    if module in {"db_worker_node", "server_list", "shared_service"}:
        return "node"
    if module in {"worker_core", "worker_message", "worker_state", "worker_db_fix"}:
        return "worker"
    if module in {"commands", "macro_util", "plural"}:
        return "misc"
    if module in {"date_time_util", "common_date"}:
        return "time"
    db_prefixes = (
        "db_",
        "graph_",
        "sqlite_",
        "kv_",
        "ldb",
        "entity_",
        "wal_",
        "pending_",
        "slow_query",
        "asset_backup",
    )
    if module.startswith(db_prefixes) or module in {
        "graph_gc",
        "graph_store",
        "graph_registry",
        "graph_storage_key",
    }:
        return "db"
    return "core"


def eprint(*args: object) -> None:
    print(*args, file=sys.stderr)


def profile_commands(profile: str) -> list[list[str]]:
    commands = []
    for target, args in PROFILE_SPECS[profile]:
        commands.append([str(BUILD / target), *args])
    common_target = "test/native/test_common_native.exe"
    if all(target != common_target for target, _ in PROFILE_SPECS[profile]):
        commands.append([str(BUILD / common_target), "--color=never"])
    return commands


def build_targets() -> list[str]:
    return sorted({target for specs in PROFILE_SPECS.values() for target, _ in specs})


def copy_mutation_metadata() -> None:
    source_dir = BUILD / "lib"
    if not source_dir.is_dir():
        raise RuntimeError(f"missing instrumented library build directory: {source_dir}")
    shutil.rmtree(METADATA_CACHE, ignore_errors=True)
    METADATA_CACHE.mkdir(parents=True)
    copied = 0
    for source in sorted(source_dir.glob("*.muts")):
        shutil.copy2(source, METADATA_CACHE / source.name)
        copied += 1
    if copied == 0:
        raise RuntimeError(f"no .muts files found in {source_dir}")


def prepare_shadow(args: argparse.Namespace) -> None:
    mutaml_core.check_mutaml_install(args.opam_switch)
    if not args.skip_build:
        mutaml_core.copy_shadow_tree()
        env = os.environ.copy()
        env["DUNE_CACHE"] = "disabled"
        env["MUTAML_SEED"] = str(args.seed)
        env["MUTAML_MUT_RATE"] = str(args.mut_rate)
        mutaml_core.run(
            [
                "opam",
                "exec",
                f"--switch={args.opam_switch}",
                "--",
                "dune",
                "build",
                *build_targets(),
                "--instrument-with",
                "mutaml",
            ],
            cwd=mutaml_core.SHADOW_ROOT,
            env=env,
        )
        copy_mutation_metadata()
    elif not METADATA_CACHE.exists():
        copy_mutation_metadata()

    missing = []
    for target in build_targets():
        if not (BUILD / target).exists():
            missing.append(target)
    if missing:
        raise RuntimeError(
            "missing built native test targets in the Mutaml shadow: " + ", ".join(missing)
        )


def selected_indexes(count: int, cap: int) -> list[int]:
    if count <= cap:
        return list(range(count))
    return sorted({math.floor((i + 0.5) * count / cap) for i in range(cap)})


def load_tasks(cap: int, modules: list[str]) -> tuple[list[tuple[str, dict, str]], dict[str, int], list[str]]:
    tasks = []
    counts = {}
    zero_modules = []
    wanted = set(modules)
    for path in sorted(METADATA_CACHE.glob("*.muts")):
        module = path.stem
        if wanted and module not in wanted:
            continue
        mutants = json.loads(path.read_text())
        counts[module] = len(mutants)
        if not mutants:
            zero_modules.append(module)
            continue
        profile = profile_for(module)
        for index in selected_indexes(len(mutants), cap):
            if index < len(mutants):
                tasks.append((module, mutants[index], profile))
    unknown = wanted.difference(counts)
    if unknown:
        raise RuntimeError("unknown mutation modules: " + ", ".join(sorted(unknown)))
    return tasks, counts, zero_modules


def prepare_output_root(output_root: pathlib.Path) -> pathlib.Path:
    output_root = output_root.expanduser().resolve()
    marker = output_root / OUTPUT_MARKER
    if output_root.exists():
        if not output_root.is_dir():
            raise RuntimeError(f"output path is not a directory: {output_root}")
        if any(output_root.iterdir()) and not marker.exists():
            raise RuntimeError(
                "refusing to write scan artifacts to an unrecognized non-empty directory: "
                f"{output_root}"
            )
    else:
        output_root.mkdir(parents=True)
    marker.write_text("generated by deps/db-worker/scripts/mutaml_scan.py\n")
    return output_root


def setup_roots(output_root: pathlib.Path, clean: bool) -> pathlib.Path:
    run_root = output_root / "run"
    if clean:
        shutil.rmtree(run_root, ignore_errors=True)
    (output_root / "outputs").mkdir(parents=True, exist_ok=True)
    run_root.mkdir(parents=True, exist_ok=True)
    deps = run_root / "deps"
    deps.mkdir(exist_ok=True)
    deps_root = DB_WORKER_ROOT.parent
    for name in ["graph-parser", "db-worker"]:
        target = deps_root / name
        link = deps / name
        if target.exists():
            if link.is_symlink() and link.resolve() == target.resolve():
                continue
            if link.exists() or link.is_symlink():
                raise RuntimeError(f"scan dependency path already exists: {link}")
            link.symlink_to(target, target_is_directory=True)
    return run_root


def write_wrappers(output_root: pathlib.Path) -> dict[str, pathlib.Path]:
    wrapper_dir = output_root / "wrappers"
    wrapper_dir.mkdir(parents=True, exist_ok=True)
    paths = {}
    for name in PROFILE_SPECS:
        lines = ["#!/bin/sh", "set -e"]
        for cmd in profile_commands(name):
            lines.append(" ".join(shlex.quote(part) for part in cmd))
        path = wrapper_dir / f"{name}.sh"
        path.write_text("\n".join(lines) + "\n")
        path.chmod(0o755)
        paths[name] = path
    return paths


def clean_mutation_env() -> dict[str, str]:
    env = os.environ.copy()
    env.pop("MUTAML_MUTANT", None)
    return env


def baseline(profile: str, wrapper: pathlib.Path, run_root: pathlib.Path, timeout: int):
    wd = run_root / "baseline" / profile
    wd.mkdir(parents=True, exist_ok=True)
    start = time.monotonic()
    proc = subprocess.run(
        ["/usr/bin/timeout", str(timeout), str(wrapper)],
        cwd=wd,
        env=clean_mutation_env(),
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    return proc.returncode, time.monotonic() - start, proc.stdout.decode("utf-8", "replace")


def run_one(task, wrapper: pathlib.Path, run_root: pathlib.Path, output_dir: pathlib.Path, timeout: int):
    module, mutant, profile = task
    number = mutant["number"]
    wd = run_root / "work" / f"{module}-{number}"
    wd.mkdir(parents=True, exist_ok=True)
    output_path = output_dir / f"{module}-{number}.log"
    env = clean_mutation_env()
    env["MUTAML_MUTANT"] = f"lib/{module}:{number}"
    start = time.monotonic()
    lock = PROFILE_LOCKS.get(profile)
    if lock:
        lock.acquire()
    try:
        with output_path.open("wb") as out:
            proc = subprocess.run(
                ["/usr/bin/timeout", str(timeout), str(wrapper)],
                cwd=wd,
                env=env,
                stdout=out,
                stderr=subprocess.STDOUT,
            )
        status = proc.returncode
    finally:
        if lock:
            lock.release()
    duration = time.monotonic() - start
    shutil.rmtree(wd, ignore_errors=True)
    return {
        "module": module,
        "profile": profile,
        "status": status,
        "duration": round(duration, 3),
        "mutant": mutant,
        "output": str(output_path),
    }


def status_label(status: int) -> str:
    if status == 0:
        return "survived"
    if status == 124:
        return "timeout"
    return "killed"


def module_summaries(results: list[dict], counts: dict[str, int]) -> dict[str, dict]:
    grouped = defaultdict(list)
    for result in results:
        grouped[result["module"]].append(result)
    summary = {}
    for module, rows in grouped.items():
        labels = Counter(status_label(row["status"]) for row in rows)
        summary[module] = {
            "available": counts.get(module, 0),
            "sampled": len(rows),
            "killed": labels["killed"],
            "timeout": labels["timeout"],
            "survived": labels["survived"],
            "detected": labels["killed"] + labels["timeout"],
        }
    return summary


def write_report(
    path: pathlib.Path,
    results: list[dict],
    counts: dict[str, int],
    zero_modules: list[str],
    baselines: dict[str, dict],
    args: argparse.Namespace,
    elapsed: float,
) -> None:
    labels = Counter(status_label(row["status"]) for row in results)
    total = len(results)
    detected = labels["killed"] + labels["timeout"]
    per_module = module_summaries(results, counts)
    strongest = sorted(
        per_module.items(), key=lambda item: (-item[1]["detected"], item[1]["survived"], item[0])
    )[:10]
    weakest = sorted(
        per_module.items(), key=lambda item: (item[1]["detected"], -item[1]["survived"], item[0])
    )[:15]

    lines = [
        "# db-worker all-module Mutaml scan",
        "",
        "## Method",
        "",
        f"- Mutation rate: {args.mut_rate}%; seed: {args.seed}",
        f"- Sample: up to {args.cap_per_module} evenly spaced mutants per module",
        f"- Timeout: {args.timeout} seconds per mutant",
        f"- Workers: {args.workers}",
        "- Test profile: selected from the module name so existing focused suites run where available",
        "",
        "## Overall",
        "",
        f"- Executed: {total} mutants across {len(per_module)} modules in {elapsed / 60:.1f} minutes",
        f"- Killed: {labels['killed']}",
        f"- Timeout: {labels['timeout']}",
        f"- Survived: {labels['survived']}",
        f"- Detection rate: {(detected / total * 100) if total else 0:.1f}%",
        "",
        "## Profile baselines",
        "",
        "| profile | exit | seconds |",
        "|---|---:|---:|",
    ]
    for profile, row in sorted(baselines.items()):
        lines.append(f"| `{profile}` | {row['rc']} | {row['duration']:.2f} |")
    lines += [
        "",
        "## Strongest sampled modules",
        "",
        "| module | detected/sampled | available |",
        "|---|---:|---:|",
    ]
    for module, row in strongest:
        lines.append(f"| `{module}` | {row['detected']}/{row['sampled']} | {row['available']} |")
    lines += [
        "",
        "## Weakest sampled modules",
        "",
        "| module | detected/sampled | available |",
        "|---|---:|---:|",
    ]
    for module, row in weakest:
        lines.append(f"| `{module}` | {row['detected']}/{row['sampled']} | {row['available']} |")
    lines += [
        "",
        "## Surviving mutants",
        "",
        "| module | mutant | line | replacement |",
        "|---|---:|---:|---|",
    ]
    for row in sorted(
        (r for r in results if r["status"] == 0),
        key=lambda r: (r["module"], r["mutant"]["number"]),
    ):
        mutant = row["mutant"]
        repl = (mutant.get("repl") or "<null>").replace("|", "\\|").replace("\n", " ")
        if len(repl) > 140:
            repl = repl[:137] + "..."
        lines.append(
            f"| `{row['module']}` | {mutant['number']} | {mutant['loc']['loc_start']['pos_lnum']} | `{repl}` |"
        )
    lines += [
        "",
        "## Modules without sampled mutants",
        "",
    ]
    if zero_modules:
        lines.append(", ".join(f"`{module}`" for module in zero_modules))
    else:
        lines.append("None.")
    lines.append("")
    path.write_text("\n".join(lines))


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Run a parallel breadth-first Mutaml scan over db-worker library modules.",
        formatter_class=argparse.ArgumentDefaultsHelpFormatter,
    )
    parser.add_argument("--cap-per-module", type=int, default=5)
    parser.add_argument("--workers", type=int, default=5)
    parser.add_argument("--timeout", type=int, default=20)
    parser.add_argument("--modules", nargs="*", default=[], help="optional module-name filter")
    parser.add_argument("--output-root", type=pathlib.Path, default=SCAN_CACHE)
    parser.add_argument("--skip-build", action="store_true", help="reuse the existing shadow build and copied metadata")
    parser.add_argument("--baseline-only", action="store_true")
    parser.add_argument("--skip-baseline", action="store_true")
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument("--mut-rate", type=int, default=50)
    parser.add_argument("--opam-switch", default="5.5.2")
    return parser.parse_args(argv)


def main(argv: list[str]) -> int:
    args = parse_args(argv)
    if args.cap_per_module < 1 or args.workers < 1 or args.timeout < 1:
        eprint("cap, workers, and timeout must be positive")
        return 2
    if not 0 <= args.mut_rate <= 100:
        eprint("--mut-rate must be between 0 and 100")
        return 2

    try:
        prepare_shadow(args)
        output_root = prepare_output_root(args.output_root)
        run_root = setup_roots(output_root, clean=not args.baseline_only)
        output_dir = output_root / "outputs"
        if not args.baseline_only:
            shutil.rmtree(output_dir, ignore_errors=True)
            output_dir.mkdir(parents=True)
        wrappers = write_wrappers(output_root)
        tasks, counts, zero_modules = load_tasks(args.cap_per_module, args.modules)

        baselines = {}
        if not args.skip_baseline:
            for profile in sorted({task[2] for task in tasks}):
                rc, duration, output = baseline(profile, wrappers[profile], run_root, args.timeout)
                baselines[profile] = {"rc": rc, "duration": round(duration, 3)}
                print(f"baseline {profile}: rc={rc} {duration:.2f}s", flush=True)
                if rc != 0:
                    (run_root / f"baseline-{profile}.log").write_text(output)
            bad = [profile for profile, row in baselines.items() if row["rc"] != 0]
            if bad:
                raise RuntimeError("baseline failure in profiles: " + ", ".join(bad))
        if args.baseline_only:
            print("baseline-only complete", flush=True)
            return 0

        print(
            f"running {len(tasks)} mutants across {len({task[0] for task in tasks})} modules with {args.workers} workers",
            flush=True,
        )
        started = time.monotonic()
        results = []
        results_path = output_root / "results.json"
        with concurrent.futures.ThreadPoolExecutor(max_workers=args.workers) as pool:
            futures = [
                pool.submit(run_one, task, wrappers[task[2]], run_root, output_dir, args.timeout)
                for task in tasks
            ]
            for index, future in enumerate(concurrent.futures.as_completed(futures), 1):
                results.append(future.result())
                if index % 10 == 0 or index == len(futures):
                    results_path.write_text(json.dumps(results, indent=2))
                if index % 50 == 0 or index == len(futures):
                    print(f"completed {index}/{len(futures)}", flush=True)
        elapsed = time.monotonic() - started
        results.sort(key=lambda row: (row["module"], row["mutant"]["number"]))

        summary = {
            "total": len(results),
            "killed": sum(1 for row in results if status_label(row["status"]) == "killed"),
            "timeout": sum(1 for row in results if row["status"] == 124),
            "survived": sum(1 for row in results if row["status"] == 0),
            "modules": module_summaries(results, counts),
            "zero_modules": zero_modules,
            "baselines": baselines,
            "elapsed_seconds": round(elapsed, 3),
        }
        results_path.write_text(json.dumps(results, indent=2))
        (output_root / "summary.json").write_text(json.dumps(summary, indent=2))
        report_path = output_root / "report.md"
        write_report(report_path, results, counts, zero_modules, baselines, args, elapsed)
        print(f"results: {results_path}", flush=True)
        print(f"report: {report_path}", flush=True)
        print(
            f"overall: {summary['killed']} killed, {summary['timeout']} timeout, {summary['survived']} survived",
            flush=True,
        )
        return 0
    except (RuntimeError, ValueError, subprocess.CalledProcessError) as error:
        eprint(f"error: {error}")
        return 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
