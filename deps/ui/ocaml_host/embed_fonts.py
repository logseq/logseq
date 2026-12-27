"""Generate the private macOS font payload from the packaged font files."""

import json
import sys
from pathlib import Path


def main():
    paths = sorted(map(Path, sys.argv[2:]))
    print("let names = [" + "; ".join(json.dumps(path.name) for path in paths) + "]")
    if sys.argv[1] == "resources":
        print("let files = []")
        return
    print("let files = [")
    for path in paths:
        data = path.read_bytes()
        print(f"  ({json.dumps(path.name)}, \"\\")
        for offset in range(0, len(data), 128):
            print("".join(f"\\x{byte:02x}" for byte in data[offset:offset + 128]) + "\\")
        print('  ");')
    print("]")


if __name__ == "__main__":
    main()
