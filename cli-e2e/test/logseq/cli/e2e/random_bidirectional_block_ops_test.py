from __future__ import annotations

import json
import importlib.util
from pathlib import Path
import sys

import pytest

SAMPLES = json.loads((Path(__file__).resolve().parents[5] / "test/fixtures/unicode.json").read_text(encoding="utf-8"))


MODULE_PATH = Path(__file__).resolve().parents[4] / "scripts" / "random_bidirectional_block_ops.py"
spec = importlib.util.spec_from_file_location("random_bidirectional_block_ops", MODULE_PATH)
random_bidirectional_block_ops = importlib.util.module_from_spec(spec)
assert spec.loader is not None
sys.modules[spec.name] = random_bidirectional_block_ops
spec.loader.exec_module(random_bidirectional_block_ops)


@pytest.mark.parametrize("graph, page", [("demo", "Home"), (SAMPLES["tools_graph"], SAMPLES["mixed"])])
def test_default_profile_is_faster_than_high_stress(monkeypatch, graph, page) -> None:
    monkeypatch.setattr(
        random_bidirectional_block_ops.sys,
        "argv",
        [
            "random_bidirectional_block_ops.py",
            "--cli",
            "/tmp/logseq-cli.js",
            "--graph",
            graph,
            "--config-a",
            "/tmp/a.edn",
            "--root-dir-a",
            "/tmp/a",
            "--config-b",
            "/tmp/b.edn",
            "--root-dir-b",
            "/tmp/b",
            "--page",
            page,
        ],
    )
    default_args = random_bidirectional_block_ops.parse_args()
    assert (default_args.graph, default_args.page) == (graph, page)

    monkeypatch.setattr(
        random_bidirectional_block_ops.sys,
        "argv",
        [
            "random_bidirectional_block_ops.py",
            "--cli",
            "/tmp/logseq-cli.js",
            "--graph",
            graph,
            "--config-a",
            "/tmp/a.edn",
            "--root-dir-a",
            "/tmp/a",
            "--config-b",
            "/tmp/b.edn",
            "--root-dir-b",
            "/tmp/b",
            "--page",
            page,
            "--profile",
            "high-stress",
        ],
    )
    high_stress_args = random_bidirectional_block_ops.parse_args()

    assert default_args.root_dir_a == "/tmp/a"
    assert default_args.root_dir_b == "/tmp/b"
    assert default_args.profile == "default"
    assert high_stress_args.profile == "high-stress"
    assert default_args.rounds_per_client < high_stress_args.rounds_per_client


@pytest.mark.parametrize("graph, page", [("demo", "Home"), (SAMPLES["tools_graph"], SAMPLES["mixed"])])
def test_explicit_rounds_override_profile_default(monkeypatch, graph, page) -> None:
    monkeypatch.setattr(
        random_bidirectional_block_ops.sys,
        "argv",
        [
            "random_bidirectional_block_ops.py",
            "--cli",
            "/tmp/logseq-cli.js",
            "--graph",
            graph,
            "--config-a",
            "/tmp/a.edn",
            "--root-dir-a",
            "/tmp/a",
            "--config-b",
            "/tmp/b.edn",
            "--root-dir-b",
            "/tmp/b",
            "--page",
            page,
            "--profile",
            "high-stress",
            "--rounds-per-client",
            "12",
        ],
    )

    args = random_bidirectional_block_ops.parse_args()
    assert (args.graph, args.page) == (graph, page)

    assert args.profile == "high-stress"
    assert args.rounds_per_client == 12
