#!/usr/bin/env python3
"""Run Mutaml against the target-independent db-worker core library.

Mutaml 0.4 writes mutation metadata as undocumented preprocessor side effects.
Modern Dune sandboxes remove those files, while Dune language 3.2 still keeps
them. This script therefore builds a generated native-only shadow copy of the
worker outside the Dune project with `(lang dune 3.2)`, leaving the real
source tree and normal Dune build untouched.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

DB_WORKER_ROOT = Path(__file__).resolve().parent.parent
CACHE_ROOT = Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache"))
SHADOW_ROOT = Path(
    os.environ.get(
        "LOGSEQ_MUTAML_SHADOW", CACHE_ROOT / "logseq-db-worker-mutaml-shadow"
    )
).expanduser()
BUILD_CONTEXT = SHADOW_ROOT / "_build" / "default"
COPY_DIRS = ("lib", "spec", "test", "vendor", "scripts", "sci")


def eprint(*args: object) -> None:
    print(*args, file=sys.stderr)


def run(cmd: list[str], cwd: Path, env: dict[str, str] | None = None) -> None:
    eprint("+", " ".join(cmd))
    child_env = os.environ.copy() if env is None else env
    child_env["PWD"] = str(cwd)
    subprocess.run(cmd, cwd=cwd, env=child_env, check=True)


def split_forms(text: str) -> list[str]:
    forms: list[str] = []
    start: int | None = None
    depth = 0
    in_string = False
    escaped = False
    in_comment = 0
    i = 0
    while i < len(text):
        c = text[i]
        if in_string:
            if escaped:
                escaped = False
            elif c == "\\":
                escaped = True
            elif c == '"':
                in_string = False
        elif in_comment:
            if c == "#" and i + 1 < len(text) and text[i + 1] == "|":
                in_comment += 1
                i += 1
            elif c == "|" and i + 1 < len(text) and text[i + 1] == "#":
                in_comment -= 1
                i += 1
        else:
            if c == '"':
                in_string = True
            elif c == "#" and i + 1 < len(text) and text[i + 1] == "|":
                in_comment = 1
                i += 1
            elif c == ";":
                newline = text.find("\n", i)
                if newline < 0:
                    break
                i = newline
            elif c == "(":
                if depth == 0:
                    start = i
                depth += 1
            elif c == ")":
                depth -= 1
                if depth == 0 and start is not None:
                    forms.append(text[start : i + 1])
                    start = None
        i += 1
    return forms


def transform_dune_file(path: Path) -> None:
    text = path.read_text()
    if "melange" not in text:
        return
    forms = []
    for form in split_forms(text):
        if form.startswith("(melange.emit") or "test_node" in form:
            continue
        form = form.replace("(modes native byte melange)", "(modes native byte)")
        forms.append(form)
    path.write_text("\n\n".join(forms) + "\n")


def copy_shadow_tree() -> None:
    if SHADOW_ROOT.exists():
        shutil.rmtree(SHADOW_ROOT)
    SHADOW_ROOT.mkdir(parents=True)
    ignore = shutil.ignore_patterns("_build", "node_modules", "*.sqlite")
    for dirname in COPY_DIRS:
        shutil.copytree(DB_WORKER_ROOT / dirname, SHADOW_ROOT / dirname, ignore=ignore)
    (SHADOW_ROOT / "runtime").mkdir()
    shutil.copytree(DB_WORKER_ROOT / "runtime" / "native", SHADOW_ROOT / "runtime" / "native")
    shutil.copy2(
        DB_WORKER_ROOT / "runtime" / "unicode_common.ml",
        SHADOW_ROOT / "runtime" / "unicode_common.ml",
    )
    (SHADOW_ROOT / "dune-project").write_text("(lang dune 3.2)\n")
    # Dune 3.2 still lets Mutaml's side-effect metadata survive preprocessing.
    # Match the warning/flag shape used by the real Dune 3.23 project rather
    # than Dune 3.2's stricter historical development-profile flags.
    (SHADOW_ROOT / "dune-workspace").write_text(
        "(lang dune 3.2)\n"
        "(env\n"
        " (_\n"
        "  (flags -warn-error +a)))\n"
    )
    for dune_file in SHADOW_ROOT.rglob("dune"):
        transform_dune_file(dune_file)


def normalize_module(module: str) -> str:
    module = module.strip()
    if module.endswith(".ml"):
        module = module[:-3]
    if not module.startswith("lib/"):
        module = "lib/" + module
    if ".." in Path(module).parts:
        raise ValueError(f"module escapes the core library: {module}")
    return module + ".muts"


def mutation_entries() -> list[str]:
    overview = BUILD_CONTEXT / "mutaml-mut-files.txt"
    if not overview.exists():
        raise RuntimeError(f"missing Mutaml overview file: {overview}")
    entries: list[str] = []
    seen: set[str] = set()
    for line in overview.read_text().splitlines():
        entry = line.strip()
        if entry and entry not in seen and (BUILD_CONTEXT / entry).exists():
            entries.append(entry)
            seen.add(entry)
    return sorted(entries)


def write_selected_mutations(modules: list[str], max_mutants: int | None) -> tuple[int, int]:
    available = mutation_entries()
    if modules:
        requested = [normalize_module(module) for module in modules]
        missing = [entry for entry in requested if entry not in available]
        if missing:
            sample = ", ".join(available[:12])
            raise RuntimeError(
                "no Mutaml metadata for: "
                + ", ".join(missing)
                + f". Available entries include: {sample}"
            )
        selected = requested
    else:
        selected = available

    written: list[str] = []
    total = 0
    remaining = max_mutants
    for entry in selected:
        path = BUILD_CONTEXT / entry
        mutants = json.loads(path.read_text())
        count = len(mutants)
        if remaining is not None:
            count = max(0, min(count, remaining))
            remaining -= count
        if count != len(mutants):
            path.write_text(json.dumps(mutants[:count], separators=(",", ":")))
        if count:
            written.append(entry)
            total += count

    (BUILD_CONTEXT / "mutaml-mut-files.txt").write_text(
        "".join(entry + "\n" for entry in written)
    )
    return len(written), total


def check_mutaml_install(switch: str) -> None:
    result = subprocess.run(
        ["opam", "exec", f"--switch={switch}", "--", "mutaml-runner", "--help"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    if result.returncode != 0:
        raise RuntimeError(
            f"mutaml is not installed in opam switch {switch!r}; "
            f"install it with: opam install --switch={switch} mutaml"
        )


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Build and run Mutaml mutation tests for db-worker's core lib/ modules.",
        formatter_class=argparse.ArgumentDefaultsHelpFormatter,
    )
    parser.add_argument(
        "modules",
        nargs="*",
        help="core modules to mutate (for example db_order or lib/db_order.ml); omit to use every instrumented lib module",
    )
    parser.add_argument(
        "--test",
        default="test/test_query_native.exe",
        help="native test executable target inside the shadow project",
    )
    parser.add_argument(
        "--max-mutants",
        type=int,
        help="cap the total number of mutants, in deterministic metadata order",
    )
    parser.add_argument("--seed", type=int, default=42, help="Mutaml instrumentation seed")
    parser.add_argument(
        "--mut-rate",
        type=int,
        default=50,
        help="percentage of mutation opportunities to instrument (0-100)",
    )
    parser.add_argument(
        "--opam-switch",
        default="5.5.2",
        help="opam switch containing the db-worker dependencies and mutaml",
    )
    parser.add_argument(
        "--build-only",
        action="store_true",
        help="build the instrumented test executable without running tests or mutants",
    )
    parser.add_argument(
        "--skip-baseline",
        action="store_true",
        help="skip one unmutated test run before executing mutants",
    )
    parser.add_argument(
        "--no-diff",
        action="store_true",
        help="suppress per-surviving-mutant diffs in the final report",
    )
    return parser.parse_args(argv)


def main(argv: list[str]) -> int:
    args = parse_args(argv)
    if not 0 <= args.mut_rate <= 100:
        eprint("--mut-rate must be between 0 and 100")
        return 2
    if args.max_mutants is not None and args.max_mutants < 1:
        eprint("--max-mutants must be positive")
        return 2
    target = Path(args.test)
    if target.is_absolute() or ".." in target.parts or target.suffix != ".exe":
        eprint("--test must be a relative native .exe target inside the shadow project")
        return 2

    try:
        check_mutaml_install(args.opam_switch)
        copy_shadow_tree()
        env = os.environ.copy()
        env["DUNE_CACHE"] = "disabled"
        env["MUTAML_SEED"] = str(args.seed)
        env["MUTAML_MUT_RATE"] = str(args.mut_rate)
        run(
            [
                "opam",
                "exec",
                f"--switch={args.opam_switch}",
                "--",
                "dune",
                "build",
                str(target),
                "--instrument-with",
                "mutaml",
            ],
            cwd=SHADOW_ROOT,
            env=env,
        )
        module_count, mutant_count = write_selected_mutations(args.modules, args.max_mutants)
        print(f"Prepared {mutant_count} mutants across {module_count} core modules", flush=True)
        if args.build_only or mutant_count == 0:
            return 0

        exe = BUILD_CONTEXT / target
        if not exe.exists():
            raise RuntimeError(f"built test executable not found: {exe}")
        exe_text = str(exe)
        if not args.skip_baseline:
            baseline_env = os.environ.copy()
            baseline_env.pop("MUTAML_MUTANT", None)
            baseline_env["PWD"] = str(DB_WORKER_ROOT)
            baseline = subprocess.run(
                [exe_text], cwd=DB_WORKER_ROOT, env=baseline_env, check=False
            )
            if baseline.returncode != 0:
                raise RuntimeError(
                    f"unmutated baseline test failed with exit code {baseline.returncode}; not running mutants"
                )

        report_json = DB_WORKER_ROOT / "mutaml-report.json"
        mutations_dir = DB_WORKER_ROOT / "_mutations"
        report_json.unlink(missing_ok=True)
        if mutations_dir.exists():
            shutil.rmtree(mutations_dir)
        run(
            [
                "opam",
                "exec",
                f"--switch={args.opam_switch}",
                "--",
                "mutaml-runner",
                "--build-context",
                str(BUILD_CONTEXT),
                exe_text,
            ],
            cwd=DB_WORKER_ROOT,
        )
        report_cmd = [
            "opam",
            "exec",
            f"--switch={args.opam_switch}",
            "--",
            "mutaml-report",
            str(report_json),
        ]
        if args.no_diff:
            report_cmd.append("--no-diff")
        run(report_cmd, cwd=DB_WORKER_ROOT)
        return 0
    except (RuntimeError, ValueError, subprocess.CalledProcessError) as error:
        eprint(f"error: {error}")
        return 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
