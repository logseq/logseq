"""Exercise macOS Launch Services with an isolated copy of the release bundle."""

import json
import os
from pathlib import Path
import plistlib
import signal
import subprocess
import sys
import tempfile
import time


def wait_for(condition, description):
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        if condition():
            return
        time.sleep(0.1)
    raise TimeoutError(description)


def check_relaunch(source, root):
    app = root / "Reopen.app"
    subprocess.run(["ditto", source, app], check=True)
    info = app / "Contents/Info.plist"
    metadata = plistlib.loads(info.read_bytes())
    metadata["CFBundleIdentifier"] = "com.logseq.reopen." + root.name
    for folder in ("state", "graphs", "root"):
        (root / folder).mkdir()
    env = dict(LOGSEQ_UI_STATE_DIR=str(root / "state"), LOGSEQ_GRAPHS_DIR=str(root / "graphs"),
               LOGSEQ_ROOT_DIR=str(root / "root"), LOGSEQ_NO_LOGIN_DAEMON="1")
    fifo = root / "input"
    os.mkfifo(fifo)
    metadata["LSEnvironment"] = dict(env, LOGSEQ_NATIVE_INPUT_FIFO=str(fifo))
    info.write_bytes(plistlib.dumps(metadata))
    subprocess.run(["codesign", "-fs", "-", app], check=True)
    (root / "state/ui-preferences.json").write_text(json.dumps({
        "ls-shortcuts": '{:window/quick-capture ["ctrl+alt+shift+9"]}'}))

    def processes(name):
        lines = subprocess.check_output(["ps", "-axo", "pid=,comm="], text=True).splitlines()
        entries = (line.split(maxsplit=1) for line in lines)
        return [int(pid) for pid, path in entries if path.startswith(str(app) + "/")
                and Path(path).name == name]

    def reopen():
        subprocess.run(["open", "-g", app], check=True)
        wait_for(lambda: len(processes("LogseqNative")) == 1, "No main window process")
        wait_for(lambda: len(processes("LogseqCapture")) == 1, "No unique listener")

    def quit_main():
        os.write(control, b"key 26 1024\n")
        wait_for(lambda: not processes("LogseqNative"), "Main window did not close")
        if not processes("LogseqCapture"):
            raise RuntimeError("Listener exited with the main window")

    control = os.open(fifo, os.O_RDWR)
    try:
        reopen()
        wait_for(lambda: (root / "graphs/Demo/db.sqlite").exists(), "Missing test graph")
        quit_main()
        reopen()
        quit_main()
        with subprocess.Popen([app / "Contents/MacOS/LogseqNative", "--capture-parent-pipe",
                               "--quick-capture"], env={**os.environ, **env},
                              stdin=subprocess.PIPE) as panel:
            try:
                wait_for(lambda: processes("LogseqQuickAdd") == [panel.pid], "Wrong capture process")
                time.sleep(0.5)  # Let AppKit register the floating window before reopening.
                reopen()
                if panel.poll() is not None:
                    raise RuntimeError("Opening the main window closed Quick Add")
            finally:
                panel.stdin.close()
                panel.wait(timeout=5)
        quit_main()
    finally:
        os.close(control)
        for name in ("LogseqNative", "LogseqCapture", "LogseqQuickAdd", "logseq-db-worker"):
            for pid in processes(name):
                try:
                    os.kill(pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
        # Only the isolated test worker may survive shutdown of its last client.
        time.sleep(0.3)
        for pid in processes("logseq-db-worker"):
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="reopen-", dir="/private/tmp") as directory:
        check_relaunch(Path(sys.argv[1]), Path(directory))
    print("Relaunch with the listener and floating panel passed")
