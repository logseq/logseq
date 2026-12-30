"""Exercise diagnostics and diff filtering through the public lint command."""
from pathlib import Path
import json
import subprocess
import sys
import tempfile
import unittest

SAMPLES = json.loads((Path(__file__).resolve().parents[2] / "test/fixtures/unicode.json").read_text(encoding="utf-8"))

LINT = Path(__file__).resolve().with_name("lint.py")


class LintTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.file = self.root / "sample.ml"

    def lint(self, status, *args):
        result = subprocess.run([sys.executable, LINT, *args], cwd=self.root,
                                text=True, capture_output=True)
        self.assertEqual(result.returncode, status, result.stderr + result.stdout)
        return result.stdout if status != 2 else result.stderr

    def test_operations(self):
        self.file.write_text("""
module S = String
let clip title = S.sub title 0 48
let shorten text max_units = String.sub text 0 (min max_units (String.length text))
let truncate_utf16 s limit = if String.length s > limit then String.sub s 0 limit else s
let excerpt u max_units = U16.to_string (U16.sub_u u 0 max_units)
let key block = Stdlib.String.lowercase_ascii block.title
let consume size text = size := !size + String.length text + 96
let width message = let size_bytes = String.length message in size_bytes
let scalar text i = Char.code text.[i]
let high u = u >= 0xd800
let write buf u = Buffer.add_utf_8_uchar buf u
let empty title = (String.sub title 0 1 [@unicode.allow " "])
""")
        report = self.lint(1, self.file.name)
        for rule, count in dict(cut=5, case=1, size=2, unit=1, surrogate=1, encoding=1).items():
            self.assertEqual(report.count("unicode-" + rule), count, report)

    def test_prefix_and_aliases(self):
        self.file.write_text("""
let excerpt value = String.sub value 0 48
let excerpt title = let slice = String.sub in slice title 0 48
module S = Stdlib.String
let cut = S.sub
let prefix v = cut v 0 48
let clip v = Stdlib.String.sub v 0 12
let partial v = String.sub v 0
let local v = let module Cut = String in Cut.sub v 0 48
let variable v limit = String.sub v 0 limit
""")
        report = self.lint(1, self.file.name)
        for line in (2, 3, 5, 7, 8, 9, 10):
            self.assertIn(f"sample.ml:{line}:", report)
        self.assertEqual(report.count("unicode-cut"), 7, report)

    def test_typed_substring_aliases(self):
        self.file.write_text("""
type slice = string -> int -> int -> string
module S = String
let cut = (String.sub : string -> int -> int -> string)
let clip value = cut value 0 48
let nested = ((S.sub : slice) : slice)
let coerced = (Stdlib.String.sub :> slice)
let direct v = (String.sub : slice) v 0 48
let allowed = ((String.sub : slice) [@unicode.allow "Binary parser offsets"])
let unrelated = (String.length : string -> int)
""")
        report = self.lint(1, self.file.name)
        for line in (4, 6, 7, 8):
            self.assertIn(f"sample.ml:{line}:", report)
        self.assertEqual(report.count("unicode-cut"), 4, report)

    def test_controls(self):
        self.file.write_text("""
(* String.sub title 0 48 *)
let sample = "String.lowercase_ascii title"
let magic payload = (String.sub payload 0 4 [@unicode.allow "Four binary signature bytes"])
let read_bytes = (String.sub [@unicode.allow "Binary parser offsets"])
let no_cut value = String.sub value 0 0
let safe v = let module S = struct let sub x _ _ = x end in S.sub v 0 4
let untouched v = let slice x _ _ = x in slice v 0 4
let header token = String.lowercase_ascii token
let matches text prefix = String.sub text 0 (String.length prefix) = prefix
let clip title = Ui_unicode.truncate_utf16 title (Ui_unicode.utf16_budget 48)
let bytes text = Unicode.utf8_length text
let prefix title = (String.sub title 0 2 [@unicode.allow "Validated ASCII header"])
""")
        self.lint(0, self.file.name)

    def test_syntax_error(self):
        self.file.write_text("let title = (")
        self.assertIn("sample.ml", self.lint(2, self.file.name))

    def git(self, *args):
        return subprocess.check_output(["git", *args], text=True, cwd=self.root).strip()

    def test_renamed_file(self):
        self.git("init", "-q")
        self.file.write_text("let legacy title = String.sub title 0 5\n" + "let ok = ()\n" * 8)
        self.git("add", self.file.name)
        base = self.git("write-tree")
        self.git("mv", self.file.name, "moved.ml")
        self.lint(0, "--base", base, "--tracked-only")
        with (self.root / "moved.ml").open("a") as moved:
            moved.write("let key tag = String.lowercase_ascii tag\n")
        report = self.lint(1, "--base", base)
        self.assertIn("moved.ml:10:", report)
        self.assertNotIn("unicode-cut", report)

    def test_git_base(self):
        self.git("init", "-q")
        old = "let old title = String.sub title 0 5\nlet f text = String.sub text 0\n  12\n"
        self.file.write_text(old)
        self.git("add", "sample.ml")
        base = self.git("write-tree")
        self.file.write_text(old + "let added = 1\n")
        self.lint(0, "--base", base)
        self.file.write_text(old.replace("12", "13"))
        self.git("add", "sample.ml")
        (self.root / "new.ml").write_text("let bad tag = String.uppercase_ascii tag")
        report = self.lint(1, "--base", base)
        self.assertNotIn("sample.ml:1:", report)
        self.assertIn("sample.ml:2:", report)
        self.assertIn("new.ml:1:", report)
        unicode_file = self.root / f"{SAMPLES['tools_page']}.ml"
        unicode_file.write_text("let bad tag = String.uppercase_ascii tag")
        self.assertIn(f"{unicode_file.name}:1:", self.lint(1, "--base", base))
        tracked = self.lint(1, "--base", base, "--tracked-only")
        self.assertIn("sample.ml:2:", tracked)
        self.assertNotIn("new.ml", tracked)


if __name__ == "__main__":
    unittest.main()
