#!/usr/bin/env python3
"""Generate build metadata for the native db-worker binary.

Matches deps/db-worker/vite.config.mjs and cli/vite.config.mjs so bundled
native workers report the same git revision and ISO-8601 build timestamp
as Node/CLI builds. Build scripts generate bin/build_metadata.ml before
Dune; the Dune fallback rule invokes this script for direct Dune builds.
"""

import argparse
from datetime import datetime, timezone
import os
from pathlib import Path
import re
import subprocess
import sys


def non_empty_env(env, name):
    value = env.get(name)
    if value is None:
        return None
    value = value.strip()
    return value or None


def git_revision(root):
    if not (root / ".git").exists():
        return None
    try:
        result = subprocess.run(
            ["git", "describe", "--long", "--always", "--dirty"],
            cwd=root,
            check=False,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
        )
    except OSError:
        return None
    if result.returncode != 0:
        return None
    revision = result.stdout.strip()
    return revision or None


def resolve_revision(root, env):
    return (
        non_empty_env(env, "LOGSEQ_BUILD_REVISION")
        or non_empty_env(env, "LOGSEQ_REVISION")
        or git_revision(root)
        or "dev"
    )


def utc_now(now=None):
    if now is not None:
        return now
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def resolve_build_time(previous_revision, previous_time, revision, env, now=None):
    explicit = non_empty_env(env, "LOGSEQ_BUILD_TIME")
    if explicit is not None:
        return explicit
    if previous_revision == revision and previous_time:
        return previous_time
    return utc_now(now)


def ocaml_escape(value):
    escaped = []
    for char in value:
        if char == "\\":
            escaped.append("\\\\")
        elif char == '"':
            escaped.append('\\"')
        elif char == "\n":
            escaped.append("\\n")
        elif char == "\r":
            escaped.append("\\r")
        elif char == "\t":
            escaped.append("\\t")
        elif ord(char) < 32 or ord(char) == 127:
            escaped.append(f"\\{ord(char):03d}")
        else:
            escaped.append(char)
    return "".join(escaped)


def ocaml_unescape(literal):
    value = []
    index = 0
    while index < len(literal):
        char = literal[index]
        if char != "\\":
            value.append(char)
            index += 1
            continue
        index += 1
        if index >= len(literal):
            return None
        escape = literal[index]
        index += 1
        if escape in ('\\', '"', "'"):
            value.append(escape)
        elif escape == "n":
            value.append("\n")
        elif escape == "r":
            value.append("\r")
        elif escape == "t":
            value.append("\t")
        elif escape == "b":
            value.append("\b")
        elif escape == " ":
            while index < len(literal) and literal[index] in " \t\n\r":
                index += 1
        elif escape.isdigit():
            digits = escape
            while index < len(literal) and len(digits) < 3 and literal[index].isdigit():
                digits += literal[index]
                index += 1
            value.append(chr(int(digits, 10)))
        elif escape == "x" and index + 2 <= len(literal):
            value.append(chr(int(literal[index:index + 2], 16)))
            index += 2
        else:
            value.append(escape)
    return "".join(value)


_METADATA_PATTERN = re.compile(
    r'^let build_time = "((?:[^"\\]|\\.)*)"\n'
    r'let revision = "((?:[^"\\]|\\.)*)"\n?$'
)


def read_metadata(path):
    try:
        text = path.read_text(encoding="utf-8")
    except OSError:
        return None, None
    match = _METADATA_PATTERN.match(text)
    if match is None:
        return None, None
    build_time = ocaml_unescape(match.group(1))
    revision = ocaml_unescape(match.group(2))
    if build_time is None or revision is None:
        return None, None
    return build_time, revision


def render_metadata(build_time, revision):
    return (
        f'let build_time = "{ocaml_escape(build_time)}"\n'
        f'let revision = "{ocaml_escape(revision)}"\n'
    )


def write_metadata(root, output, env=None, now=None):
    env = os.environ if env is None else env
    root = Path(root)
    output = Path(output)
    previous_time, previous_revision = read_metadata(output)
    revision = resolve_revision(root, env)
    build_time = resolve_build_time(previous_revision, previous_time, revision, env, now)
    content = render_metadata(build_time, revision)
    try:
        unchanged = output.read_text(encoding="utf-8") == content
    except OSError:
        unchanged = False
    if not unchanged:
        output.parent.mkdir(parents=True, exist_ok=True)
        temporary = output.with_name(f".{output.name}.{os.getpid()}.tmp")
        try:
            temporary.write_text(content, encoding="utf-8")
            os.replace(temporary, output)
        finally:
            if temporary.exists():
                temporary.unlink()
    return revision, build_time, not unchanged


def default_repo_root(env=None):
    env = os.environ if env is None else env
    source_root = non_empty_env(env, "DUNE_SOURCEROOT")
    if source_root is not None:
        return Path(source_root).resolve().parent.parent
    return Path(__file__).resolve().parents[3]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo-root", type=Path)
    parser.add_argument("target", type=Path)
    options = parser.parse_args()
    root = options.repo_root if options.repo_root is not None else default_repo_root()
    write_metadata(root, options.target)
    return 0


if __name__ == "__main__":
    sys.exit(main())
