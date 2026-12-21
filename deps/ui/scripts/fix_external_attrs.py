#!/usr/bin/env python3
"""Restore Melange runtime attributes on .mli external declarations.

Compiler-printed interfaces drop external attributes such as [@@mel.new],
[@@mel.send], [@@mel.scope] and type-level [@mel.*] markers. Those attributes
are the JavaScript codegen contract, so an .mli that loses them silently
changes the emitted JS (e.g. `Map()` instead of `new Map()`).

This codemod parses every `external` declaration in an .ml and its sibling
.mli, and for each exported external:

- if the type + payload strings match modulo attributes/whitespace, the .mli
  declaration is replaced with the exact .ml declaration text;
- if the type genuinely differs (interface intentionally wider/narrower), the
  .mli type is kept but missing trailing [@@...] attribute blocks are copied
  from the .ml declaration and the case is reported.
"""

from __future__ import annotations

import re
import sys
from dataclasses import dataclass, field
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

EXTERNAL_RE = re.compile(r"\bexternal\s+([a-z_][A-Za-z0-9_']*)\s*:")
MODULE_OPEN_RE = re.compile(r"\bmodule\s+([A-Z][A-Za-z0-9_']*)\s*=\s*(sig|struct)\b")


@dataclass
class External:
    name: str
    qname: str
    start: int
    end: int
    text: str
    type_text: str
    strings: list[str] = field(default_factory=list)
    attrs: list[str] = field(default_factory=list)


def _skip_comment(text: str, i: int) -> int:
    depth = 0
    while i < len(text):
        if text.startswith("(*", i):
            depth += 1
            i += 2
        elif text.startswith("*)", i):
            depth -= 1
            i += 2
            if depth == 0:
                return i
        else:
            i += 1
    return i


def _skip_string(text: str, i: int) -> int:
    # text[i] == '"'
    i += 1
    while i < len(text):
        c = text[i]
        if c == "\\":
            i += 2
        elif c == '"':
            return i + 1
        else:
            i += 1
    return i


def _skip_quoted(text: str, i: int) -> int:
    # {id| ... |id} quoted strings
    m = re.match(r"\{([a-z_]*)\|", text[i:])
    if not m:
        return i
    tag = m.group(1)
    end = text.index("|" + tag + "}", i + m.end())
    return end + len(tag) + 2


def _skip_brackets(text: str, i: int) -> int:
    # text[i] == '['; balance [ ] honouring strings/comments
    depth = 0
    while i < len(text):
        if text.startswith("(*", i):
            i = _skip_comment(text, i)
        elif text[i] == '"':
            i = _skip_string(text, i)
        elif text[i] == "{" :
            j = _skip_quoted(text, i)
            if j != i:
                i = j
                continue
            i += 1
        elif text[i] == "[":
            depth += 1
            i += 1
        elif text[i] == "]":
            depth -= 1
            i += 1
            if depth == 0:
                return i
        else:
            i += 1
    return i


def _module_path(text: str, pos: int) -> str:
    stack: list[str] = []
    i = 0
    while i < pos:
        if text.startswith("(*", i):
            i = _skip_comment(text, i)
            continue
        if text[i] == '"':
            i = _skip_string(text, i)
            continue
        m = MODULE_OPEN_RE.match(text, i)
        if m:
            stack.append(m.group(1))
            i = m.end()
            continue
        m = re.match(r"[A-Za-z0-9_']+", text[i:])
        if m:
            word = m.group(0)
            if word == "end" and stack:
                stack.pop()
            i += len(word)
            continue
        i += 1
    return ".".join(stack)


def parse_externals(text: str) -> list[External]:
    results: list[External] = []
    for m in EXTERNAL_RE.finditer(text):
        name = m.group(1)
        i = m.end()
        # find the '=' payload separator: first '=' followed by a string literal
        pm = re.compile(r"=\s*\"").search(text, i)
        if not pm:
            continue
        type_text = text[i : pm.start()]
        j = pm.end() - 1  # at opening quote
        strings: list[str] = []
        attrs: list[str] = []
        end = j
        while True:
            # skip whitespace and comments
            while j < len(text):
                if text.startswith("(*", j):
                    j = _skip_comment(text, j)
                elif text[j].isspace():
                    j += 1
                else:
                    break
            if j < len(text) and text[j] == '"':
                lit_end = _skip_string(text, j)
                strings.append(text[j + 1 : lit_end - 1])
                j = lit_end
                end = j
            elif text.startswith("[@", j) or text.startswith("[@@", j):
                blk_end = _skip_brackets(text, j)
                attrs.append(re.sub(r"\s+", " ", text[j:blk_end].strip()))
                j = blk_end
                end = j
            else:
                break
        results.append(
            External(
                name=name,
                qname=_module_path(text, m.start()) + "." + name,
                start=m.start(),
                end=end,
                text=text[m.start() : end],
                type_text=type_text,
                strings=strings,
                attrs=attrs,
            )
        )
    return results


def _strip_attrs(text: str) -> str:
    out = []
    i = 0
    while i < len(text):
        if text.startswith("(*", i):
            i = _skip_comment(text, i)
        elif text.startswith("[@", i):
            i = _skip_brackets(text, i)
        else:
            out.append(text[i])
            i += 1
    return "".join(out)


def _norm(text: str) -> str:
    return re.sub(r"\s+", "", _strip_attrs(text))


def fix_file(mli: Path, report: list[str]) -> bool:
    ml = mli.with_suffix(".ml")
    if not ml.is_file():
        return False
    ml_text = ml.read_text()
    mli_text = mli.read_text()
    ml_exts = {e.qname: e for e in parse_externals(ml_text)}
    changed = False
    edits: list[tuple[int, int, str]] = []
    for ext in parse_externals(mli_text):
        impl = ml_exts.get(ext.qname)
        if impl is None:
            if ml_exts:
                report.append(f"{mli.relative_to(ROOT)}: no impl external for {ext.qname}")
            continue
        if _norm(ext.type_text) == _norm(impl.type_text) and ext.strings == impl.strings:
            if ext.text != impl.text:
                edits.append((ext.start, ext.end, impl.text))
                changed = True
        else:
            missing = [a for a in impl.attrs if a not in ext.attrs]
            report.append(
                f"{mli.relative_to(ROOT)}: type/payload differs for {ext.qname}; "
                f"kept interface type, restored attrs: {missing or 'none'}"
            )
            if missing:
                edits.append((ext.end, ext.end, " " + " ".join(missing)))
                changed = True
    if edits:
        out = mli_text
        for start, end, repl in sorted(edits, reverse=True):
            out = out[:start] + repl + out[end:]
        mli.write_text(out)
    return changed


def main() -> int:
    report: list[str] = []
    changed_files = []
    for mli in sorted(ROOT.rglob("*.mli")):
        if "_build" in mli.parts:
            continue
        if fix_file(mli, report):
            changed_files.append(mli.relative_to(ROOT))
    for line in report:
        print("note:", line)
    print(f"updated {len(changed_files)} interface(s)")
    for f in changed_files:
        print(" ", f)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
