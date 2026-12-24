"""Exercise terminal editing against an isolated Logseq CLI graph on POSIX."""

import fcntl
import json
import os
import pty
import select
import struct
import subprocess
import sys
import tempfile
import termios
import time


def session(command, steps):
    master, slave = pty.openpty()
    attrs = termios.tcgetattr(slave)
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 12, 80, 0, 0))
        with subprocess.Popen(command, stdin=slave, stdout=slave, stderr=slave) as process:
            try:
                for keys, expected in steps:
                    os.write(master, keys.encode())
                    output = bytearray()
                    deadline = time.monotonic() + 15
                    while expected.encode() not in output:
                        remaining = max(0, deadline - time.monotonic())
                        if not select.select([master], [], [], remaining)[0]:
                            raise AssertionError((expected, output))
                        output.extend(os.read(master, 8192))
                os.write(master, b"q")
                assert process.wait(timeout=5) == 0
                # Read in canonical mode to clear macOS's transient PENDIN flag.
                os.write(master, b"\n")
                assert select.select([slave], [], [], 2)[0]
                assert os.read(slave, 1) == b"\n"
                assert termios.tcgetattr(slave) == attrs
            finally:
                if process.poll() is None:
                    process.kill()
    finally:
        os.close(master)
        os.close(slave)


def smoke(executable, cli_path, root):
    args = ["--root-dir", root, "--graph", "TerminalTest"]
    command = [executable, "--cli", cli_path, "--page", "Home", *args]

    def cli(*op):
        out = subprocess.check_output(["node", cli_path, *args, "--output", "json", *op])
        return json.loads(out)["data"]

    cli("graph", "create")
    try:
        cli("upsert", "page", "--page", "Home")
        session(command, [
            ("", "No blocks yet"),
            ("\r", "EDIT"),
            ("Plan\r\t", "CHILD"),
            ("\x1b[200~q/中文😀\x1b[201~\x1b", ">   • q/中文😀"),
            ("\r", "EDIT"),
            ("\x7f!\x1b", ">   • q/中文!"),
        ])
        cli("server", "stop")
        session(command, [("", "q/中文!"), ("/中文\r", ">   • q/中文!")])
        parent, = cli("show", "--page", "Home")["root"]["block/children"]
        assert parent["block/title"] == "Plan"
        child, = parent["block/children"]
        assert child["block/title"] == "q/中文!"

        def concurrent_edit():
            yield "", "Plan"
            yield "\r draft", "Plan draft"
            cli("upsert", "block", "--id", str(parent["db/id"]), "--content", "Remote")
            yield "\x1b", "Block changed"
            yield "\x07r", "Remote"

        session(command, concurrent_edit())
        parent, = cli("show", "--page", "Home")["root"]["block/children"]
        assert parent["block/title"] == "Remote"
    finally:
        cli("server", "stop")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        smoke(sys.argv[1], os.path.abspath(sys.argv[2]), directory)
