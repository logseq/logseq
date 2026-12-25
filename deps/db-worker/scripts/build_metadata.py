#!/usr/bin/env python3
"""Generate db-worker build metadata; direct Dune builds use bin/dune's fallback rule."""

import os
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path


def env_value(name):
    return os.environ.get(name, "").strip() or None


def ocaml_string(value):
    value = value.replace("\\", "\\\\").replace('"', '\\"')
    return "".join(c if ord(c) >= 32 and ord(c) != 127 else f"\\{ord(c):03d}" for c in value)


def write_metadata(root, output):
    revision = env_value("LOGSEQ_BUILD_REVISION") or env_value("LOGSEQ_REVISION")
    if not revision and (root / ".git").exists():
        try:
            revision = subprocess.check_output(
                ["git", "describe", "--long", "--always", "--dirty"],
                cwd=root, stderr=subprocess.DEVNULL, text=True).strip()
        except (OSError, subprocess.CalledProcessError):
            revision = None
    revision = revision or "dev"
    revision_line = f'let revision = "{ocaml_string(revision)}"'
    build_time = env_value("LOGSEQ_BUILD_TIME")
    try:
        previous = output.read_text(encoding="utf-8")
    except OSError:
        previous = ""
    if build_time is None and revision_line in previous.splitlines():
        return
    if build_time is None:
        build_time = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    content = f'let build_time = "{ocaml_string(build_time)}"\n{revision_line}\n'
    if previous != content:
        output.parent.mkdir(parents=True, exist_ok=True)
        temporary = output.with_name(f".{output.name}.{os.getpid()}.tmp")
        try:
            temporary.write_text(content, encoding="utf-8")
            os.replace(temporary, output)
        finally:
            temporary.unlink(missing_ok=True)


def main():
    args = sys.argv[1:]
    source_root = env_value("DUNE_SOURCEROOT")
    root = (Path(source_root).resolve().parent.parent if source_root
            else Path(__file__).resolve().parents[3])
    if args[:1] == ["--repo-root"]:
        root, args = Path(args[1]), args[2:]
    if len(args) != 1:
        raise SystemExit("usage: build_metadata.py [--repo-root DIR] OUTPUT")
    write_metadata(root, Path(args[0]))


if __name__ == "__main__":
    main()
