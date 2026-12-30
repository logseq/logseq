"""Compile the production text adapters together without building the app."""
import argparse
from itertools import zip_longest
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
UI = ROOT / "deps/ui/src"
WORKER = ROOT / "deps/db-worker"


def build_sources(root, target, seeds, steps):
    dest = root / target
    dest.mkdir()
    native = target == "native"
    sources = [
        HERE / "contracts.ml", ROOT / "deps/ui/test/unicode_edits.ml",
        UI / "contracts" / target / "ui_unicode_host.ml", UI / "contracts/ui_text.ml",
        UI / "contracts/ui_unicode.ml", UI / "contracts/ui_unicode.mli",
        WORKER / "runtime" / ("native" if native else "melange") / "unicode.ml",
        WORKER / "spec/platform/unicode.mli", WORKER / "runtime/unicode_common.ml",
        WORKER / "lib/worker_text.ml", WORKER / "lib/gp_utf8.ml",
    ]
    if not native:
        sources.extend([ROOT / "cli/lib/cli_text.ml", HERE / "web_contracts.ml"])
    for source in sources:
        shutil.copyfile(source, dest / source.name)
    fixtures = ROOT / "test/fixtures"
    with (dest / "unicode_samples.ml").open("w", encoding="utf-8") as output:
        subprocess.run([sys.executable, fixtures / "unicode_samples.py", fixtures / "unicode.json"],
                       stdout=output, check=True)
    schedule = "; ".join(str(seed) for seed in seeds)
    (dest / "cases.ml").write_text(f"let seeds = [{schedule}]\nlet steps = {steps}\n")
    stanza = ("(executable (name contracts) (libraries moji))" if native else
              "(melange.emit (target js) (alias js) (module_systems commonjs)"
              " (libraries moji-melange melange.js) (preprocess (pps melange.ppx)))")
    (dest / "dune").write_text(stanza + "\n")


def check_types(root, compiler, package):
    include = Path(subprocess.check_output(["ocamlfind", "query", package], text=True).strip())
    if compiler == "melc":
        include /= "melange"
    root = root / compiler
    root.mkdir()
    flags = [compiler, "-alert", "@unicode_unit", "-I", ".", "-I", include]
    interface = "ui_unicode.mli"
    shutil.copyfile(UI / "contracts" / interface, root / interface)
    subprocess.run([*flags, "-c", interface], cwd=root, check=True)
    probe = root / "units.ml"
    cmd = [*flags, "-i", probe]
    probe.write_text("""open Moji
let f t = truncate ~max_bytes:(measure Bytes t) t
let clip t = Ui_unicode.truncate_utf16 "abc" (measure Units t)
let drop = Ui_unicode.drop_js_whitespace
""")
    subprocess.run(cmd, cwd=root, check=True, stdout=subprocess.DEVNULL)
    for path in ("Ui_unicode", "Alias"):
        probe.write_text(f"module Alias = Ui_unicode\nlet f = {path}.leading_space_end\n")
        result = subprocess.run(cmd, cwd=root, text=True, capture_output=True)
        if result.returncode != 2 or "(alert unicode_unit)" not in result.stderr:
            raise SystemExit(f"{compiler} missed host offset alert for {path}: {result.stderr}")
    for expression in ['Ui_unicode.truncate_utf16 "abc" (measure Bytes t)',
                       'Ui_unicode.truncate_utf16 "abc" (end_offset Units t)',
                       "truncate ~max_bytes:(measure Units t) t",
                       "convert ~src:Units ~dst:Bytes t (end_offset Bytes t)",
                       "truncate ~max_bytes:(end_offset Bytes t) t",
                       "span ~start:(end_offset Units t) ~stop:(end_offset Bytes t)"]:
        probe.write_text(f"open Moji\nlet f t = {expression}\n")
        result = subprocess.run(cmd, cwd=root, text=True, capture_output=True)
        if result.returncode != 2 or "expected of type" not in result.stderr:
            raise SystemExit(f"{compiler} missed a unit error in {expression}: {result.stderr}")
    print(f"PASS {compiler} type contracts")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--extended", action="store_true", help="Use the nightly sequence count")
    parser.add_argument("--seed", type=int, help="Replay one seed, or start an extended batch")
    parser.add_argument("--steps", type=int, help="Stop after this many edits in each sequence")
    args = parser.parse_args()
    first = args.seed if args.seed is not None else 0
    count = 256 if args.extended else (1 if args.seed is not None else 16)
    steps = args.steps if args.steps is not None else (256 if args.extended else 64)
    if not 0 <= first < 65536 or not 1 <= steps <= 4096:
        parser.error("seed must be 0..65535 and steps must be 1..4096")
    seeds = [(first + i) % 65536 for i in range(count)]
    print(f"Checking {count} seeds starting at {first}, {steps} edits each", flush=True)
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "dune-project").write_text("(lang dune 3.23)\n(using melange 1.0)\n")
        check_types(root, "ocamlc", "moji")
        check_types(root, "melc", "moji-melange")
        for target in ("native", "web"):
            build_sources(root, target, seeds, steps)
        subprocess.run(["dune", "build", "--root", ".", "native/contracts.exe", "@web/js"],
                       cwd=root, check=True)
        native = subprocess.check_output(["_build/default/native/contracts.exe"], cwd=root)
        web = subprocess.check_output(["node", "_build/default/web/js/web/contracts.js"], cwd=root)
        subprocess.run(["node", "_build/default/web/js/web/web_contracts.js"], cwd=root, check=True)
        lines = native.splitlines(keepends=True)
        seen = []
        for row, (left, right) in enumerate(zip_longest(lines, web.splitlines(keepends=True)), 1):
            result = left or right
            seed = int(result.split()[0][5:]) if result.startswith(b"seed=") else None
            if left != right:
                hint = (f"Replay with python3 scripts/unicode/test.py --seed {seed} --steps {steps}"
                        if seed is not None else "")
                raise SystemExit(f"Unicode output differs at row {row}\nNative {left!r}\nMelange {right!r}\n{hint}")
            if seed is not None:
                seen.append(seed)
        if seen != seeds:
            raise SystemExit("Unexpected edit seed sequence")
        inputs = len(lines) - count
        print(f"PASS Native and Melange Unicode contracts ({inputs} fixtures, {count * steps} edits)")


if __name__ == "__main__":
    main()
