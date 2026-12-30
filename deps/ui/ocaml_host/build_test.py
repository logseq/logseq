import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import patch

import build


class LuiSdkTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.source = self.root / ".release-lui"
        self.library = self.source / "platform/native/lui_host/dune"
        self.library.parent.mkdir(parents=True)
        self.library.touch()
        self.link = self.root / "release-lui"
        here = patch.object(build, "HERE", self.root / "ocaml_host")
        here.start()
        self.addCleanup(here.stop)

    def test_workspace_scopes_checkout_to_build(self):
        environment = {"OCAMLPATH": "existing"}
        with build.lui_sdk(self.source, environment, None, True):
            self.assertTrue(self.link.samefile(self.source))
            self.assertEqual(environment, {"OCAMLPATH": "existing"})
        self.assertFalse(self.link.is_symlink())

    def test_workspace_cleans_up_after_build_error(self):
        with self.assertRaisesRegex(RuntimeError, "compilation failed"):
            with build.lui_sdk(self.source, {}, None, True):
                raise RuntimeError("compilation failed")
        self.assertFalse(self.link.is_symlink())
        self.assertTrue(self.library.is_file())

    def test_workspace_preserves_existing_path(self):
        self.link.mkdir()
        with self.assertRaises(FileExistsError):
            with build.lui_sdk(self.source, {}, None, True):
                self.fail("unexpected build")
        self.assertTrue(self.link.is_dir())

    def test_workspace_requires_native_checkout(self):
        for source in (None, self.root):
            with self.subTest(source=source), self.assertRaises(ValueError):
                with build.lui_sdk(source, {}, None, True):
                    self.fail("unexpected build")
        self.assertFalse(self.link.is_symlink())

    def test_isolated_sdk_rejects_unrelated_opam_library(self):
        (self.root / "install/default/lib/lui/host").mkdir(parents=True)
        with patch.object(build, "dune_build", return_value=self.root) as compile_sdk, \
             patch.object(build, "run") as query:
            query.return_value.stdout = str(self.source)
            with self.assertRaisesRegex(RuntimeError, "Expected lui.host"):
                with build.lui_sdk(self.source, {}, None, False):
                    self.fail("unexpected build")
        self.assertEqual(compile_sdk.call_args.args[1], ["lui.install"])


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
