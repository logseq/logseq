"""Rank equivalent Native captures by estimated allocated bytes per run."""
import argparse
import math
import re
from collections import Counter
from pathlib import Path


def memprof(stream):
    size = None
    frames = []
    for number, line in enumerate(stream, 1):
        if match := re.fullmatch(r"Estimated ([1-9]\d*) bytes; alive \d+ bytes", line.strip()):
            if size is not None:
                yield size, frames
            size = int(match[1])
            frames = []
        elif line.strip():
            if size is None or line.startswith("Estimated"):
                raise SystemExit(f"{stream.name}:{number}: invalid Memprof header")
            if match := re.search(r"(?:at|from) (\S+) in file ", line):
                frames.append(match[1])
    if size is not None:
        yield size, frames


def memtrace(stream):
    for number, line in enumerate(stream, 1):
        size, *frames = line.rstrip("\n").split("\t")
        try:
            weight = float(size)
        except ValueError:
            raise SystemExit(f"{stream.name}:{number}: invalid sample weight") from None
        if not math.isfinite(weight) or weight <= 0:
            raise SystemExit(f"{stream.name}:{number}: invalid sample weight")
        for frame in frames:
            if not re.fullmatch(r".+:\d+", frame):
                raise SystemExit(f"{stream.name}:{number}: invalid Memtrace frame {frame!r}")
        yield weight, [frame.rsplit(":", 1)[0] for frame in frames]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("files", nargs="+", type=Path)
    parser.add_argument("--memtrace", action="store_true", help="read memtrace_samples.ml TSV")
    parser.add_argument("--limit", type=int, default=15)
    args = parser.parse_args()
    if args.limit < 1:
        parser.error("--limit must be positive")
    read = memtrace if args.memtrace else memprof
    exclusive, inclusive = Counter(), Counter()
    for path in args.files:
        total = 0
        with path.open() as stream:
            for size, frames in read(stream):
                total += size
                names = [frame.partition(".(fun)")[0] for frame in frames]
                owner = next((f for f in names if not f.startswith(("Stdlib", "Camlinternal"))),
                             names[0] if names else "<unknown>")
                exclusive[owner] += size
                for name in set(names or [owner]):
                    inclusive[name] += size
        if not total:
            parser.error(f"No allocation samples in {path}")
    count = len(args.files)
    total = sum(exclusive.values())
    print(f"{count} runs, mean {total/count:,.0f} estimated allocated bytes per run")
    print("exclusive_B/run\tshare\tinclusive_B/run\tfunction")
    for name, size in exclusive.most_common(args.limit):
        print(f"{size/count:.0f}\t{size/total:.1%}\t{inclusive[name]/count:.0f}\t{name}")


if __name__ == "__main__":
    main()
