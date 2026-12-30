"""Emit test constants without normalizing the source or depending on runtime paths."""

import json
import sys
from pathlib import Path

sys.stdout.reconfigure(encoding="utf-8", newline="\n")
samples = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
for name, value in samples.items():
    if not name.isidentifier() or not name.isascii() or not name[0].islower() or "|js}" in value or "\\" in value:
        raise ValueError(name)
    print(f"let {name} = {{js|{value}|js}}")

# Melange byte-mode tests use packed UTF-8 rather than JavaScript text.
print("module Bytes = struct")
for name, value in samples.items():
    encoded = "".join(f"\\{b:03d}" for b in value.encode("utf-8"))
    print(f'  let {name} = "{encoded}"')
print("end")
