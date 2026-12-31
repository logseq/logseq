import json
import subprocess
import sys
import tempfile
from pathlib import Path


with tempfile.TemporaryDirectory() as directory:
    source = Path(directory) / "en.edn"
    output = Path(directory) / "dicts_gen.ml"
    command = [Path(sys.argv[1]).resolve(), directory, output]
    source.write_text(r'{:label "\u4e2d\ud83d\ude00x"}', encoding="utf-8")
    subprocess.run(command, check=True)
    samples = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
    assert samples["han_grin"] + "x" in output.read_text(encoding="utf-8")

    for label in (samples["rare_nfd_emoji"], samples["mixed"]):
        source.write_text('{:label "' + label + '"}', encoding="utf-8")
        subprocess.run(command, check=True)
        assert label in output.read_text(encoding="utf-8")

    for invalid in (r"\ud83dx", r"\ude00", r"\ud83d\u0041", r"\u00zz"):
        source.write_text('{:label "' + invalid + '"}', encoding="utf-8")
        assert subprocess.run(command, capture_output=True).returncode != 0, invalid
