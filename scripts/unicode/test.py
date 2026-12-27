"""Compile the production text adapters together without building the app."""
from pathlib import Path
import shutil
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
UI = ROOT / "deps/ui/src/shared"
WORKER = ROOT / "deps/db-worker"


def build_sources(root, target):
    dest = root / target
    dest.mkdir()
    native = target == "native"
    sources = [
        HERE / "contracts.ml",
        UI / target / "ui_text.ml", UI / "ui_text.mli",
        UI / "ui_unicode.ml", UI / "ui_unicode.mli",
        WORKER / "runtime" / ("native" if native else "melange") / "unicode.ml",
        WORKER / "spec/platform/unicode.mli", WORKER / "runtime/unicode_common.ml",
        WORKER / "lib/worker_text.ml", WORKER / "lib/gp_utf8.ml",
    ]
    if not native:
        sources.extend([ROOT / "cli/lib/cli_text.ml", HERE / "web_contracts.ml"])
    for source in sources:
        shutil.copyfile(source, dest / source.name)
    stanza = ("(executable (name contracts) (libraries moji))" if native else
              "(melange.emit (target js) (alias js) (module_systems commonjs)"
              " (libraries moji-melange melange.js) (preprocess (pps melange.ppx)))")
    (dest / "dune").write_text(stanza + "\n")


def check_types(root, compiler, package):
    include = Path(subprocess.check_output(["ocamlfind", "query", package], text=True).strip())
    if compiler == "melc":
        include /= "melange"
    probe = root / "units.ml"
    cmd = [compiler, "-I", include, "-i", probe]
    probe.write_text("open Moji\nlet f t = truncate ~max_bytes:(measure Bytes t) t\n")
    subprocess.run(cmd, cwd=root, check=True, stdout=subprocess.DEVNULL)
    for expression in ["truncate ~max_bytes:(measure Units t) t",
                       "convert ~src:Units ~dst:Bytes t (end_offset Bytes t)",
                       "truncate ~max_bytes:(end_offset Bytes t) t",
                       "span ~start:(end_offset Units t) ~stop:(end_offset Bytes t)"]:
        probe.write_text(f"open Moji\nlet f t = {expression}\n")
        result = subprocess.run(cmd, cwd=root, text=True, capture_output=True)
        if result.returncode != 2 or "expected of type" not in result.stderr:
            raise SystemExit(f"{compiler} missed a unit error in {expression}: {result.stderr}")
    print(f"PASS {compiler} type contracts")


def main():
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "dune-project").write_text("(lang dune 3.23)\n(using melange 1.0)\n")
        check_types(root, "ocamlc", "moji")
        check_types(root, "melc", "moji-melange")
        for target in ("native", "web"):
            build_sources(root, target)
        subprocess.run(["dune", "build", "--root", ".", "native/contracts.exe", "@web/js"],
                       cwd=root, check=True)
        native = subprocess.check_output(["_build/default/native/contracts.exe"], cwd=root)
        web = subprocess.check_output(["node", "_build/default/web/js/web/contracts.js"], cwd=root)
        subprocess.run(["node", "_build/default/web/js/web/web_contracts.js"], cwd=root, check=True)
        if native != web:
            raise SystemExit("Native and Melange Unicode results differ")
        print(f"PASS Native and Melange Unicode contracts ({len(native.splitlines())} inputs)")


if __name__ == "__main__":
    main()
