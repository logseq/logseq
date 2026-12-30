import threading
import unittest
from pathlib import Path
from unittest.mock import patch

import build


class NativeBuildTest(unittest.TestCase):
    @patch.object(build.sys, "platform", "darwin")
    def test_parallel_targets_overlap_and_keep_separate_inputs(self):
        both_started = threading.Barrier(2)
        inputs = {}

        def compile_target(project, targets, environment, build_dir, jobs=None):
            both_started.wait(timeout=5)
            inputs[project.name] = (targets, environment.copy(), jobs)
            return build_dir

        root = Path("native-build")
        with patch.object(build, "dune_build", compile_target):
            paths = build.build_targets(root, {"OCAMLPATH": "sdk"}, "host", ["test"], True)
        self.assertEqual(paths, (root / "db", root / "ui"))
        self.assertEqual(inputs["db-worker"], (["bin/main.exe"], {"OCAMLPATH": "sdk"}, 2))
        self.assertEqual(inputs["ui"], (["host", "test"], {
            "OCAMLPATH": "sdk", "LOGSEQ_MACOS_FONTS": "resources"}, None))

    def test_worker_failure_stops_serial_build_before_host(self):
        with patch.object(build, "dune_build", side_effect=RuntimeError("worker")) as compile_target:
            with self.assertRaisesRegex(RuntimeError, "worker"):
                build.build_targets(None, {}, "host", [], False)
        compile_target.assert_called_once_with(build.ROOT / "deps/db-worker", ["bin/main.exe"], {}, None, jobs=None)

    def test_parallel_failures_propagate_and_restore_placeholders(self):
        for failing in ("db-worker", "ui"):
            with self.subTest(failing=failing):
                def compile_target(project, *args, **kwargs):
                    if project.name == failing:
                        raise RuntimeError(failing)

                with patch.object(build, "dune_build", compile_target), \
                     patch.object(build, "materialize_windows_symlink_placeholders", return_value={"original": b"source"}), \
                     patch.object(build, "restore_windows_symlink_placeholders") as restore:
                    with self.assertRaisesRegex(RuntimeError, failing):
                        build.build_targets(None, {}, "host", [], True)
                restore.assert_called_once_with({"original": b"source"})


if __name__ == "__main__":
    unittest.main()
