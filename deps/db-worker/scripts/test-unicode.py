"""Run db-worker tests with multilingual fixtures in a disposable sibling workspace.

Run with --baseline first to compare the original data under the same conditions.
Use an explicit per-file vocabulary: identifiers, syntax, offsets and intentional
ASCII edge cases are not arbitrary text. Replace matching expectations too.
"""

import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SAMPLES = ROOT.parents[1] / "test/fixtures/unicode.json"
# These tests embed the same word in markup and in decoded results.
EMBEDDED = {"gp_extract", "gp_property", "gp_text", "gp_mldoc", "markdown_mirror"}


def expand(path, values, samples):
    suffix = samples["worker_text"]
    source = path.read_text()
    # {} places text inside syntax such as [[page references]].
    replacements = {}
    for template in values:
        if template.endswith("{graph}"):
            # Graph names must fit a percent-encoded path component.
            name = template.removesuffix("{graph}")
            replacements[name] = name + samples["worker_graph"]
        else:
            replacements[template.replace("{}", "")] = (
                template.replace("{}", suffix) if "{}" in template else template + suffix
            )
    choices = "|".join(map(re.escape, sorted(replacements, key=len, reverse=True)))
    seen = set()

    def append(match):
        seen.add(match[1])
        value = replacements[match[1]]
        if path.name.endswith("_melange.ml"):
            # Melange needs a JS string literal for non-ASCII text.
            return "{js|" + value.replace(r'\"', '"') + "|js}"
        return value

    if path.stem.removeprefix("test_").removesuffix("_native") in EMBEDDED:
        pattern = rf"(?<![\w-])({choices})(?![\w-])"
    elif path.name.endswith("_melange.ml"):
        pattern = rf'(?<!\\)"({choices})"'
    elif path.suffix == ".cjs":
        pattern = rf"""(?<=['"])({choices})(?=['"])"""
    else:
        pattern = rf'(?<=")({choices})(?=\\?")'
    result = re.sub(pattern, append, source)
    if missing := replacements.keys() - seen:
        raise ValueError(f"{path.name}: unused Unicode fixtures: {sorted(missing)}")
    path.write_text(result)


def run(root, baseline):
    # Preserve relative paths to QuickJS, graph-parser fixtures and the JS bundle.
    work = root / "deps/db-worker"
    shutil.copytree(
        ROOT, work, symlinks=True,
        ignore=shutil.ignore_patterns("_build", "node_modules", ".cpcache", "*.sqlite"),
    )
    (root / "test").mkdir()
    (root / "test/fixtures").symlink_to(SAMPLES.parent, target_is_directory=True)
    for sibling in ("ui", "graph-parser"):
        (root / "deps" / sibling).symlink_to(ROOT.parent / sibling, target_is_directory=True)
    (root / "node_modules").symlink_to(ROOT / "node_modules", target_is_directory=True)
    if not baseline:
        samples = json.loads(SAMPLES.read_text(encoding="utf-8"))
        fixtures = json.loads((ROOT / "scripts/unicode-fixtures.json").read_text())
        for file, values in fixtures.items():
            path = (work / file).resolve()
            if not path.is_relative_to(work):
                raise ValueError(f"Fixture outside test workspace: {file}")
            expand(path, values, samples)

    subprocess.run(["dune", "build", "js_api", "@test/test_node"], cwd=work, check=True)
    env = os.environ.copy()
    for key in ("HOME", "TMPDIR", "LOGSEQ_ROOT_DIR", "LOGSEQ_WORKER_DB_DIR", "LOGSEQ_WORKER_KV_DIR"):
        directory = work / "_build" / key
        directory.mkdir()
        env[key] = str(directory)
    failed = False
    for command in (
        ["dune", "runtest"],
        ["node", "scripts/node-smoke.cjs"],
        ["node", "--test", "scripts/secret-kv-regression.cjs", "scripts/service-retry-regression.cjs"],
        ["node", "scripts/graph-storage-recovery.cjs"],
    ):
        failed |= subprocess.run(command, cwd=work, env=env).returncode != 0
    return failed


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", action="store_true")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir=ROOT.parent, prefix=".db-worker-") as temp:
        raise SystemExit(run(Path(temp).resolve(), args.baseline))
