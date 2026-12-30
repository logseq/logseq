"""Exercise macOS Launch Services with an isolated copy of the release bundle."""

import hashlib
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


def configure_listener(root, binding):
    config = root / ".logseq/config/config.edn"
    config.parent.mkdir(parents=True, exist_ok=True)
    config.write_text("{:shortcuts {:window/quick-capture " + binding + "}}")


def check_relaunch(source, root, managed=False):
    app = root / "Applications/LogseqNative.app" if managed else root / "Reopen.app"
    app.parent.mkdir(exist_ok=True)
    subprocess.run(["ditto", source, app], check=True)
    info = app / "Contents/Info.plist"
    metadata = plistlib.loads(info.read_bytes())
    metadata["CFBundleIdentifier"] = "com.logseq.reopen." + root.name
    state = root / "Library/Application Support/logseq" if managed else root / "state"
    state.mkdir(mode=0o700, parents=True)
    for folder in ("graphs", "root"):
        (root / folder).mkdir(mode=0o700)
    env = dict(HOME=str(root), LOGSEQ_UI_STATE_DIR=str(root / "state"), LOGSEQ_GRAPHS_DIR=str(root / "graphs"),
               LOGSEQ_ROOT_DIR=str(root / "root"), LOGSEQ_NO_LOGIN_DAEMON="1")
    if managed:
        env = dict(HOME=str(root), LOGSEQ_NO_LOGIN_DAEMON="1")
    fifo = root / "input"
    os.mkfifo(fifo)
    metadata["LSEnvironment"] = dict(env, LOGSEQ_NATIVE_INPUT_FIFO=str(fifo))
    info.write_bytes(plistlib.dumps(metadata))
    subprocess.run(["codesign", "-fs", "-", app], check=True)

    def processes(name):
        lines = subprocess.check_output(["ps", "-axo", "pid=,comm="], text=True).splitlines()
        entries = (line.split(maxsplit=1) for line in lines)
        return [int(pid) for pid, path in entries if path.startswith(str(app) + "/")
                and Path(path).name == name]

    def reopen():
        subprocess.run(["open", "-g", app], check=True)
        wait_for(lambda: len(processes("LogseqNative")) == 1, "No main window process")
        wait_for(lambda: len(processes("LogseqCapture")) == 1, "No unique listener")

    def wait_for_window(pid, visible):
        subprocess.run(["swift", "-", str(pid), str(int(visible))], input="""
import CoreGraphics
import Foundation
let pid = Int(CommandLine.arguments[1])!
let visible = CommandLine.arguments[2] == "1"
let deadline = Date().addingTimeInterval(10)
repeat {
    let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, 0) as! [[String:Any]]
    let found = windows.contains {
        $0[kCGWindowOwnerPID as String] as? Int == pid && $0[kCGWindowLayer as String] as? Int == 0
    }
    if found == visible { exit(0) }
    Thread.sleep(forTimeInterval: 0.1)
} while Date() < deadline
exit(1)
""", text=True, check=True)
        if processes("LogseqNative") != [pid]:
            raise RuntimeError("Closing or reopening replaced the application process")
        assertions = subprocess.check_output(["pmset", "-g", "assertions"], text=True)
        for line in assertions.splitlines():
            if line.lstrip().startswith(f"pid {pid}(") and "PreventUserIdleDisplaySleep" in line:
                raise RuntimeError(f"Logseq prevented idle display sleep: {line.strip()}")

    def quit_main():
        pid, = processes("LogseqNative")
        subprocess.run(["swift", "-", str(pid)], input="""
import AppKit
let app = NSRunningApplication(processIdentifier: Int32(CommandLine.arguments[1])!)!
if !app.terminate() { exit(1) }
""", text=True, check=True)
        wait_for(lambda: not processes("LogseqNative"), "Main application did not quit")
        if not processes("LogseqCapture"):
            raise RuntimeError("Listener exited with the main window")

    control = os.open(fifo, os.O_RDWR)
    try:
        if managed:
            configure_listener(root, '["ctrl+alt+shift+9"]')
            check_recovery(app, state, env, fifo, processes)
            return
        with subprocess.Popen([app / "Contents/MacOS/LogseqNative", "--capture-parent-pipe",
                               "--quick-capture"], env={**os.environ, **env, "LOGSEQ_NATIVE_TEST_DIR": str(root)},
                              stdin=subprocess.PIPE) as panel:
            try:
                smoke = Path(__file__).with_name("native_test_control_smoke.mjs")
                subprocess.run(["node", smoke, root / "control.sock", "--quick-capture"], check=True, timeout=60)
            finally:
                panel.stdin.close()
                if panel.wait(timeout=5) != 0:
                    raise RuntimeError("First capture exited abnormally")
        configure_listener(root, '["ctrl+alt+shift+9"]')
        reopen()
        pid, = processes("LogseqNative")
        wait_for_window(pid, True)
        os.write(control, b"key 26 1024\n")  # Cmd-W on the last tab
        wait_for_window(pid, False)
        subprocess.run(["open", app], check=True)
        wait_for_window(pid, True)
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


def check_recovery(app, state, env, fifo, processes):
    # Run the installed-app path with a disposable home and a distinct service name.
    label = "com.logseq.capture." + hashlib.sha256(str(state).encode()).hexdigest()
    plist = Path(env["HOME"]) / "Library/LaunchAgents" / (label + ".plist")
    service = f"gui/{os.getuid()}/{label}"
    profile = {k: v for k, v in os.environ.items() if not k.startswith("LOGSEQ_")}
    profile.update(env, LOGSEQ_NATIVE_INPUT_FIFO=str(fifo))
    main = app / "Contents/MacOS/LogseqNative"
    def capture():
        subprocess.run(["swift", "-"], input="""
import CoreGraphics
import Foundation
guard CGPreflightPostEventAccess() else { exit(3) }
for down in [true, false] {
    let event = CGEvent(keyboardEventSource: nil, virtualKey: 25, keyDown: down)!
    event.flags = [.maskControl, .maskAlternate, .maskShift]
    event.post(tap: .cghidEventTap)
}
""", text=True, check=True)
        wait_for(lambda: len(processes("LogseqQuickAdd")) == 1, "Shortcut did not open Quick Add")
        wait_for(lambda: processes("logseq-db-worker"), "No worker for Quick Add")

    try:
        with subprocess.Popen([main], env=profile) as host:
            try:
                wait_for(lambda: plist.exists() and len(processes("LogseqCapture")) == 1,
                         "Missing managed listener")
                wait_for(lambda: processes("logseq-db-worker"), "Missing test worker")
                wait_for(lambda: (Path(env["HOME"]) / "logseq/graphs/Demo/db.sqlite").exists(),
                         "Missing test graph")
                listener, = processes("LogseqCapture")
                capture()
                for pid in processes("LogseqQuickAdd"):
                    os.kill(pid, signal.SIGKILL)
                host.kill()
                host.wait(timeout=5)
                for pid in processes("logseq-db-worker"):
                    os.kill(pid, signal.SIGKILL)
                os.kill(listener, signal.SIGKILL)
                wait_for(lambda: any(pid != listener for pid in processes("LogseqCapture")),
                         "Listener did not recover")
                if processes("LogseqNative") or processes("logseq-db-worker") or processes("LogseqQuickAdd"):
                    raise RuntimeError("Recovery launched more than the shortcut listener")
                capture()
                if processes("LogseqNative"):
                    raise RuntimeError("Quick Add started the main app")
            finally:
                if host.poll() is None:
                    host.terminate()
        configure_listener(Path(env["HOME"]), "false")
        with subprocess.Popen([main], env=profile) as host:
            try:
                wait_for(lambda: not plist.exists() and not processes("LogseqCapture"),
                         "Disabling the shortcut did not unload the listener")
            finally:
                host.terminate()
    finally:
        subprocess.run(["launchctl", "bootout", service], stderr=subprocess.DEVNULL)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="reopen-", dir="/private/tmp") as directory:
        check_relaunch(Path(sys.argv[1]), Path(directory), "--managed" in sys.argv)
    print("Native relaunch checks passed")
