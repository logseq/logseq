"""Exercise the shipped Windows on Arm ZIP with a clean WebView2 profile."""
from contextlib import closing
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import time
from urllib.request import urlopen


def smoke(app, work):
    root = work / "root"
    registry = root / "server-list"
    database = root / "graphs/Demo/db.sqlite"
    search = root / "graphs/logseq_db_Demo-search.sqlite"
    # Only the packaged DLLs and Windows system libraries should be available.
    windows = Path(os.environ["SystemRoot"])
    env = dict(os.environ, LOGSEQ_WEB_DESKTOP_ROOT=str(root),
               WEBVIEW2_USER_DATA_FOLDER=str(work / "webview"),
               PATH=f"{windows / 'System32'};{windows}")
    with subprocess.Popen([app], env=env, cwd=work) as host:
        try:
            deadline = time.monotonic() + 90
            while not (registry.exists() and database.exists() and search.exists()):
                if host.poll() is not None:
                    raise RuntimeError(f"WebView2 host exited with {host.returncode}")
                if time.monotonic() >= deadline:
                    raise TimeoutError("WebView2 did not initialize the Demo graph")
                time.sleep(0.5)
            pid, port = map(int, registry.read_text().split())
            with urlopen(f"http://127.0.0.1:{port}/healthz", timeout=10) as response:
                health = json.load(response)
            if (health["pid"], health["repo"], health["status"]) != (pid, "logseq_db_Demo", "ready"):
                raise RuntimeError("Unexpected Demo worker identity or status")
            print(f"WebView2 host {host.pid} started Demo worker {pid}")
        finally:
            # The worker holds SQLite exclusively. Stop this test's process tree
            # before reopening the database and recovering its WAL.
            if host.poll() is None:
                subprocess.run(["taskkill", "/PID", str(host.pid), "/T", "/F"], check=True)

    with closing(sqlite3.connect(database.as_uri() + "?mode=rw", uri=True)) as db:
        if db.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
            raise RuntimeError("Demo graph failed SQLite integrity check")
        if not db.execute("SELECT 1 FROM kvs LIMIT 1").fetchone():
            raise RuntimeError("Demo graph has no persisted data")
    print("Reopened the populated Demo SQLite graph")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        smoke(Path(sys.argv[1]).resolve() / "app.exe", Path(directory))
