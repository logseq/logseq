#!/usr/bin/env python3
"""Verify a Journal bot listener against a temporary graph and a local agent stub."""

import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time


BOT = "journal-e2e"
SUFFIX = os.environ.get("CLI_E2E_UNICODE", "")
REQUEST = "Report from an isolated graph" + SUFFIX
REPLY = "Journal bot received the request" + SUFFIX


def run_agent_stub():
    for line in sys.stdin:
        request = json.loads(line)
        method = request["method"]
        if "id" not in request:
            continue
        result = {}
        if method == "thread/start":
            result = {"thread": {"id": "journal-e2e-thread"}}
        if method == "turn/start":
            result = {"turn": {"id": "journal-e2e-turn"}}
        print(json.dumps({"id": request["id"], "result": result}), flush=True)
        if method != "turn/start":
            continue
        prompt = request["params"]["input"][0]["text"]
        revision = re.search(r'Set "revision" in your final JSON to "(\d+)"', prompt)[1]
        assert REQUEST in prompt
        params = {"threadId": "journal-e2e-thread", "turnId": "journal-e2e-turn"}
        reply = {"revision": revision, "conclusion": REPLY, "details": [],
                 "tasks": [], "memory": [], "markdown_asset": ""}
        print(json.dumps({"method": "item/completed", "params": {
            **params, "item": {"type": "agentMessage", "text": json.dumps(reply)}
        }}), flush=True)
        print(json.dumps({"method": "turn/completed", "params": {
            **params, "turn": {"id": "journal-e2e-turn", "status": "completed"}
        }}), flush=True)


def run_test(cli_bin, root_dir, config, graph):
    cli = ["node", cli_bin, "--root-dir", root_dir, "--config", config,
           "--graph", graph, "--output", "json"]
    listen = [*cli, "bot", "listen", "--bot", BOT]
    log_path = Path(root_dir) / "journal-bot-e2e.log"
    agent = Path(root_dir) / "journal-bot-agent"
    agent.write_bytes(Path(__file__).read_bytes())
    agent.chmod(0o700)
    env = {**os.environ, "LOGSEQ_BOT_CODEX_BIN": str(agent.resolve())}

    def wait_for(process, predicate, reason):
        for _ in range(80):
            if process.poll() is not None:
                break
            if predicate():
                return
            time.sleep(0.25)
        raise AssertionError(f"{reason}\n{log_path.read_text()}")

    with log_path.open("w") as log:
        process = subprocess.Popen(listen, env=env, stdout=log, stderr=log)
        try:
            wait_for(process, lambda: "Listening for [[" in log_path.read_text(),
                     "Journal bot did not register and start listening")
            duplicate = subprocess.run(listen, env=env, capture_output=True,
                                       text=True, timeout=10)
            assert duplicate.returncode != 0, duplicate.stdout
            assert "already holds" in duplicate.stdout + duplicate.stderr
            subprocess.run([*cli, "upsert", "block", "--content",
                            f"{REQUEST} [[{BOT}]]"],
                           check=True, capture_output=True, text=True, timeout=15)

            def reply_published():
                expression = (
                    '[:find ?reply . :where [?reply :block/title "' + REPLY +
                    '"] [?reply :block/parent ?request] '
                    '[?request :block/page ?journal] [?journal :block/journal-day _]]'
                )
                result = subprocess.run([*cli, "query", "--query", expression],
                                        check=True, capture_output=True, text=True, timeout=15)
                return isinstance(json.loads(result.stdout)["data"]["result"], int)

            wait_for(process, reply_published, "The bot reply was not saved under its Journal request")
        finally:
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
    print("Journal bot registered, rejected a duplicate listener, and published a reply")


if __name__ == "__main__":
    if sys.argv[1] == "app-server":
        run_agent_stub()
    else:
        run_test(*sys.argv[1:])
