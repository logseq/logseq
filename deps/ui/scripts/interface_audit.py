#!/usr/bin/env python3
"""Generate and check OCaml interfaces from project-wide cmt occurrence data.

The generated interface keeps every type and module item, keeps values with
cross-module uses, and hides values that are only implementation helpers.
Values with no uses at all are retained for now so warning-as-error builds do
not force an unrelated dead-code deletion in the same sweep; the summary
reports them as dead exports for follow-up review.

`generate` only writes interfaces for modules that do not yet have one; it
does not refresh existing .mli files after the .ml changes. `check` verifies
the landed state: production .ml coverage, dune copy-rule parity between
.ml/.mli sources, and leftover duplicated external payloads in .mli files.
"""

from __future__ import annotations

import argparse
import os
import re
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import fix_external_attrs
BUILD = ROOT / "_build" / "default"
AUDIT = ROOT / "_build" / "interface-audit"

REFERENCE_OBJECT_MARKERS = (".objs", ".eobjs", ".mobjs")
PRODUCTION_OBJECT_DIRS = (
    "src/.logseq_ui.objs/melange",
    "src/.logseq_ui_host_web.objs/melange",
    "plugin_api/web/.logseq_plugin_api_web.objs/melange",
    "src/contracts/web/.logseq_ui_contracts_web.objs/melange",
    "src/shared/web/.logseq_ui_shared_web.objs/melange",
    "subs/.logseq_subs.objs/melange",
    "web/.logseq_ui_web_services.objs/melange",
    "native/.logseq_ui_native.objs/byte",
    "native/.logseq_ui_host_native.objs/byte",
    "plugin_api/native/.logseq_plugin_api_native.objs/byte",
    "native/services/.logseq_ui_native_services.objs/byte",
    "native/code_editor/.logseq_native_code_runtime.objs/byte",
    "quickjs/.logseq_plugin_quickjs.objs/byte",
    "ocaml_host/.logseq_ocaml_host_platform.objs/byte",
    "ocaml_host/.logseq_native_code_dynlink.objs/byte",
    "ocaml_host/.logseq_native_code_loader.objs/byte",
    "ocaml_host/.logseq_native_host_services.objs/byte",
    "ocaml_host/.logseq_native_entry.objs/byte",
    "ocaml_host/.logseq_native_interaction.objs/byte",
    "ocaml_host/.logseq_renderer_metrics.objs/byte",
)


def normalize_source(path: str) -> str:
    path = path.replace("/.melange_src/", "/")
    if path.endswith(".pp.ml"):
        path = path[: -len(".pp.ml")] + ".ml"
    if path.startswith("src/shared/web/"):
        return "src/shared/" + Path(path).name
    return path


def cmt_info(cmt: Path) -> tuple[str, str]:
    proc = subprocess.run(
        ["opam", "exec", "--switch=logseq-native-release-5.5.2", "--", "ocamlcmt", "-info", str(cmt)],
        cwd=ROOT.parent.parent,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        check=True,
    )
    module = source = ""
    for line in proc.stdout.splitlines():
        if line.startswith("module name: "):
            module = line.removeprefix("module name: ")
        elif line.startswith("sourcefile: "):
            source = line.removeprefix("sourcefile: ")
        if module and source:
            break
    if not module or not source:
        raise ValueError(f"could not read module/source from {cmt}")
    return module, normalize_source(source)


def object_files(root: Path, suffix: str) -> list[Path]:
    files: list[Path] = []
    for dirpath, _dirnames, filenames in os.walk(root):
        if not any(marker in dirpath for marker in REFERENCE_OBJECT_MARKERS):
            continue
        for filename in filenames:
            if filename.endswith(suffix):
                files.append(Path(dirpath) / filename)
    return sorted(set(files))


def write_lines(path: Path, lines: list[str]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join(line + "\n" for line in lines))


def build_index(opam_switch: str, force: bool) -> Path:
    index = AUDIT / "project.ocaml-index"
    references = object_files(BUILD, ".cmt") + object_files(BUILD, ".cmti")
    if index.exists() and not force:
        return index
    include_dirs = sorted({str(path.parent) for path in references})
    cmd = ["opam", "exec", f"--switch={opam_switch}", "--", "ocaml-index"]
    cmd += [str(path) for path in references]
    for directory in include_dirs:
        cmd += ["-I", directory]
    cmd += ["-o", str(index)]
    subprocess.run(cmd, cwd=ROOT.parent.parent, check=True)
    return index


def production_targets() -> list[tuple[Path, str, str]]:
    rows: list[tuple[Path, str, str]] = []
    seen_outputs: set[Path] = set()
    for rel_dir in PRODUCTION_OBJECT_DIRS:
        directory = BUILD / rel_dir
        if not directory.is_dir():
            continue
        for cmt in sorted(directory.glob("*.cmt")):
            module, source = cmt_info(cmt)
            source_path = ROOT / source
            if not source_path.is_file():
                continue
            if any(part in {"test", "tools", "js_app"} for part in source_path.relative_to(ROOT).parts):
                continue
            output = source_path.with_suffix(".mli")
            if output.exists() or output in seen_outputs:
                continue
            seen_outputs.add(output)
            rows.append((cmt, module, source))
    return rows


def compile_probe(opam_switch: str) -> Path:
    probe_source = ROOT / "scripts" / "ocaml_interface_probe.ml"
    probe = Path(tempfile.gettempdir()) / "logseq-ocaml-interface-probe.exe"
    if probe.exists() and probe.stat().st_mtime >= probe_source.stat().st_mtime:
        return probe
    subprocess.run(
        [
            "opam", "exec", f"--switch={opam_switch}", "--", "ocamlfind", "ocamlopt",
            "-package", "merlin-lib.index_format,merlin-lib.ocaml_utils", "-linkpkg", str(probe_source), "-o", str(probe),
        ],
        check=True,
    )
    return probe


def generate(args: argparse.Namespace) -> int:
    references = object_files(BUILD, ".cmt") + object_files(BUILD, ".cmti")
    if not references:
        print("no .cmt files found; build deps/ui first", file=sys.stderr)
        return 2
    cmts_list = AUDIT / "cmts.txt"
    write_lines(cmts_list, [str(path) for path in references])
    index = build_index(args.opam_switch, args.reindex)
    targets = production_targets()
    if args.pattern:
        pattern = re.compile(args.pattern)
        targets = [row for row in targets if pattern.search(row[1]) or pattern.search(row[2])]
    if args.limit:
        targets = targets[: args.limit]
    target_list = AUDIT / "targets.tsv"
    rows = []
    output_by_cmt = {}
    for cmt, _module, source in targets:
        output = str((ROOT / source).with_suffix(".mli"))
        output_by_cmt[str(cmt)] = output
        rows.append(f"{cmt}\t{output}")
    write_lines(target_list, rows)
    if args.dry_run:
        print(f"targets={len(rows)}")
        for row in rows[: args.print_limit]:
            print(row)
        return 0
    probe = compile_probe(args.opam_switch)
    cmd = [str(probe), "--index", str(index), "--cmts", str(cmts_list), "--targets", str(target_list), "--project-root", str(ROOT)]
    proc = subprocess.run(cmd, cwd=ROOT.parent.parent, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if proc.stderr:
        print(proc.stderr, file=sys.stderr, end="")
    if proc.returncode:
        print(proc.stdout, end="")
        return proc.returncode
    total = hidden = dead = 0
    written = 0
    for line in proc.stdout.splitlines():
        output, values, hidden_values, dead_exports = line.rsplit("\t", 3)
        written += 1
        total += int(values)
        hidden += int(hidden_values)
        dead += int(dead_exports)
    external_payloads = 0
    for row in rows:
        output = Path(row.split("\t", 1)[1])
        if not output.exists():
            continue
        text = output.read_text()
        fixed, count = re.subn(r'=\s*"((?:[^"\\]|\\.)*)"\s+"\\1"', r'= "\\1"', text)
        if count:
            output.write_text(fixed)
            external_payloads += count
    print(f"interfaces={written} values={total} hidden_helpers={hidden} dead_exports_retained={dead} normalized_external_payloads={external_payloads}")
    return 0


def inventory(args: argparse.Namespace) -> int:
    targets = production_targets()
    print(f"production targets without .mli: {len(targets)}")
    for cmt, module, source in targets[: args.print_limit]:
        print(f"{module}\t{source}\t{cmt}")
    return 0


COPY_RE = re.compile(r"\(copy\s+(\S+)\s+(\S+)\)")
DUP_PAYLOAD_RE = re.compile(r'=\s*"((?:[^"\\]|\\.)*)"\s+"\\1"')


def source_tree_files() -> list[Path]:
    files: list[Path] = []
    for dirpath, dirnames, filenames in os.walk(ROOT):
        dirnames[:] = [d for d in dirnames if d != "_build"]
        for filename in filenames:
            files.append(Path(dirpath) / filename)
    return files


def check_copy_rules(dune_files: list[Path]) -> list[str]:
    problems: list[str] = []
    for dune in dune_files:
        base = dune.parent
        copies = COPY_RE.findall(dune.read_text())
        copied = {src for src, _dst in copies}
        for src, _dst in copies:
            if not src.endswith(".ml"):
                continue
            mli_src = src[: -len(".ml")] + ".mli"
            if (base / mli_src).is_file() and mli_src not in copied:
                problems.append(f"{dune.relative_to(ROOT)}: copies {src} but not its interface {mli_src}")
            if not (base / src).is_file():
                problems.append(f"{dune.relative_to(ROOT)}: copy source {src} does not exist")
    return problems


def type_attr_blocks(text: str) -> list[str]:
    attrs: list[str] = []
    i = 0
    while i < len(text):
        if text.startswith("(*", i):
            i = fix_external_attrs._skip_comment(text, i)
        elif text[i] == '"':
            i = fix_external_attrs._skip_string(text, i)
        elif text.startswith("[@", i):
            end = fix_external_attrs._skip_brackets(text, i)
            attrs.append(re.sub(r"\s+", " ", text[i:end].strip()))
            i = end
        else:
            i += 1
    return attrs


def check_external_attributes(mlis: list[Path]) -> list[str]:
    """Every .mli external must keep the runtime attributes and payload
    strings of its .ml counterpart: they are the JS codegen contract."""
    problems: list[str] = []
    for mli in mlis:
        ml = mli.with_suffix(".ml")
        if not ml.is_file():
            continue
        impls = {e.qname: e for e in fix_external_attrs.parse_externals(ml.read_text())}
        for ext in fix_external_attrs.parse_externals(mli.read_text()):
            impl = impls.get(ext.qname)
            if impl is None:
                continue
            missing = [a for a in impl.attrs if a not in ext.attrs]
            if missing:
                problems.append(
                    f"{mli.relative_to(ROOT)}: {ext.qname} lost external attribute(s): {', '.join(missing)}"
                )
            if ext.strings != impl.strings:
                problems.append(
                    f"{mli.relative_to(ROOT)}: {ext.qname} external payload differs from implementation"
                )
            impl_type_attrs = type_attr_blocks(impl.type_text)
            mli_type_attrs = type_attr_blocks(ext.type_text)
            missing_type_attrs = [a for a in impl_type_attrs if a not in mli_type_attrs]
            if missing_type_attrs:
                problems.append(
                    f"{mli.relative_to(ROOT)}: {ext.qname} lost type attribute(s): {', '.join(missing_type_attrs)}"
                )
    return problems


def check(args: argparse.Namespace) -> int:
    problems: list[str] = []
    missing = production_targets()
    for _cmt, module, source in missing[: args.print_limit]:
        problems.append(f"missing interface: {module} ({source})")
    if len(missing) > args.print_limit:
        problems.append(f"... and {len(missing) - args.print_limit} more modules without .mli")
    source_files = source_tree_files()
    problems += check_copy_rules([p for p in source_files if p.name == "dune"])
    dupes = 0
    for mli in [p for p in source_files if p.suffix == ".mli"]:
        hits = DUP_PAYLOAD_RE.findall(mli.read_text())
        if hits:
            dupes += len(hits)
            problems.append(f"{mli.relative_to(ROOT)}: {len(hits)} duplicated external payload(s)")
    problems += check_external_attributes([p for p in source_files if p.suffix == ".mli"])
    if problems:
        for line in problems:
            print(line)
        print(f"check: {len(problems)} problem(s)")
        return 1
    print(f"check: OK ({dupes} duplicated external payloads)")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--opam-switch", default="logseq-native-release-5.5.2")
    subparsers = parser.add_subparsers(required=True)
    for name, handler in (("inventory", inventory), ("generate", generate), ("check", check)):
        sub = subparsers.add_parser(name)
        sub.set_defaults(handler=handler)
        sub.add_argument("--print-limit", type=int, default=40)
        if name == "generate":
            sub.add_argument("--dry-run", action="store_true")
            sub.add_argument("--reindex", action="store_true")
            sub.add_argument("--limit", type=int)
            sub.add_argument("--pattern")
    args = parser.parse_args()
    return args.handler(args)


if __name__ == "__main__":
    raise SystemExit(main())
