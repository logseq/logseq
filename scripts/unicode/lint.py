"""Run the OCaml AST check on changed source and report new findings."""
import argparse
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent


def git(*args):
    return subprocess.check_output(["git", *args]).decode()


def additions(base, tracked_only):
    # Include both paths in the patch so a move does not turn unchanged
    # operations into additions. Git emits two names for each rename.
    diff = git("diff", "--find-renames", "--diff-filter=AMRT", "--name-status", "-z",
               base, "--", "*.ml")
    fields = iter(diff.split("\0")[:-1])
    for status in fields:
        old = next(fields)
        name = next(fields) if status.startswith("R") else old
        source = Path(name)
        if source.is_symlink() or not source.is_file():
            continue
        if status == "A":
            yield name, None
            continue
        paths = [old, name] if old != name else [name]
        patch = git("--literal-pathspecs", "diff", "--no-ext-diff", "--find-renames",
                    "-U0", base, "--", *paths)
        ranges = re.findall(r"^@@ -[0-9,]+ \+(\d+)(?:,(\d+))? @@", patch, re.M)
        yield name, [range(int(start), int(start) + int(count or 1)) for start, count in ranges]

    if not tracked_only:
        untracked = git("ls-files", "--others", "--exclude-standard", "-z", "--", "*.ml")
        for name in untracked.split("\0")[:-1]:
            source = Path(name)
            if not source.is_symlink() and source.is_file():
                yield name, None


def run(binary, files):
    if not files:
        return 0
    result = subprocess.run([binary, *files], stdout=subprocess.PIPE, text=True)
    if result.returncode not in (0, 1) or (result.returncode and not result.stdout):
        raise SystemExit(result.returncode)
    failed = False
    for line in result.stdout.splitlines():
        match = re.fullmatch(r"(.+?):(\d+):\d+-(\d+): .+", line)
        if not match or match[1] not in files:
            raise SystemExit(f"Unexpected diagnostic: {line}")
        ranges = files[match[1]]
        if ranges is None or any(lines and lines.start <= int(match[3]) and int(match[2]) < lines.stop
                                 for lines in ranges):
            failed = True
            print(line)
    return int(failed)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", default="HEAD")
    parser.add_argument("--tracked-only", action="store_true",
                        help="Ignore files created by the CI toolchain")
    parser.add_argument("files", nargs="*", help="Check entire files instead of a diff")
    args = parser.parse_args()
    files = dict.fromkeys(args.files) if args.files else dict(additions(args.base, args.tracked_only))
    with tempfile.TemporaryDirectory() as tmp:
        shutil.copyfile(HERE / "lint.ml", Path(tmp) / "lint.ml")
        subprocess.run(["ocamlc", "-I", "+compiler-libs", "ocamlcommon.cma", "lint.ml",
                        "-o", "lint"], cwd=tmp, check=True)
        status = run(Path(tmp) / "lint", files)
        if not status:
            print(f"PASS Unicode lint ({len(files)} files)")
        raise SystemExit(status)
