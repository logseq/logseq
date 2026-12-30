from __future__ import annotations

import json
import importlib.util
from pathlib import Path
from types import SimpleNamespace

import pytest

SAMPLES = json.loads((Path(__file__).resolve().parents[5] / "test/fixtures/unicode.json").read_text(encoding="utf-8"))


MODULE_PATH = Path(__file__).resolve().parents[4] / "scripts" / "wait_sync_status.py"
spec = importlib.util.spec_from_file_location("wait_sync_status", MODULE_PATH)
wait_sync_status = importlib.util.module_from_spec(spec)
assert spec.loader is not None
spec.loader.exec_module(wait_sync_status)


@pytest.mark.parametrize("graph", ["demo", SAMPLES["mixed"]])
def test_resolved_status_command_is_built_once_and_reused(graph) -> None:
    args = SimpleNamespace(
        cli="~/repo/static/logseq-cli.js",
        root_dir="~/tmp/root",
        config="~/tmp/cli.edn",
        graph=graph,
    )

    command = wait_sync_status.status_command(args)

    assert command[0] == "node"
    assert command[2] == "--root-dir"
    assert command[-2:] == ["--graph", graph]
    assert Path(command[1]).is_absolute()
    assert Path(command[3]).is_absolute()
    assert Path(command[5]).is_absolute()
    assert wait_sync_status.status_command(args) is command


@pytest.mark.parametrize("graph", ["demo", SAMPLES["mixed"]])
def test_run_status_uses_precomputed_command(graph) -> None:
    command = ["node", "/abs/cli.js", "--graph", graph]
    args = SimpleNamespace(status_command=command)
    calls = []

    def fake_run(cmd, capture_output, text):
        calls.append(cmd)
        return SimpleNamespace(
            returncode=0,
            stdout='{"status":"ok","data":{"pending-local":0,"pending-asset":0,"pending-server":0}}',
            stderr="",
        )

    original_run = wait_sync_status.subprocess.run
    wait_sync_status.subprocess.run = fake_run
    try:
        payload = wait_sync_status.run_status(args)
    finally:
        wait_sync_status.subprocess.run = original_run

    assert payload["status"] == "ok"
    assert calls == [command]
