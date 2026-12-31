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


class CliRuntimeStagingTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.checkout = self.root / "checkout"
        skill = self.checkout / build.CLI_SKILL
        skill.parent.mkdir(parents=True)
        skill.write_text("# skill\n", encoding="utf-8")
        root = patch.object(build, "ROOT", self.checkout)
        root.start()
        self.addCleanup(root.stop)
        self.source = self.root / "runtime with space"
        self.source.mkdir()
        (self.source / "logseq-cli.js").write_text("// cli\n", encoding="utf-8")
        (self.source / "db-worker-node.js").write_text("// worker\n", encoding="utf-8")
        (self.source / "db-worker-node-assets.json").write_text(
            '{"assets": []}\n', encoding="utf-8")

    def test_stages_flat_runtime_and_checkout_skill(self):
        destination = self.root / "Resources/cli"
        build.stage_cli_runtime(self.source, destination)
        self.assertEqual((destination / "logseq-cli.js").read_text(), "// cli\n")
        self.assertEqual((destination / "db-worker-node.js").read_text(), "// worker\n")
        self.assertEqual((destination / "db-worker-node-assets.json").read_text(),
                         '{"assets": []}\n')
        self.assertEqual((destination / ".agents/skills/logseq-cli/SKILL.md").read_text(),
                         "# skill\n")
        self.assertEqual(sorted(p.relative_to(destination).as_posix() for p in destination.rglob("*") if p.is_file()),
                         [".agents/skills/logseq-cli/SKILL.md", "db-worker-node-assets.json",
                          "db-worker-node.js", "logseq-cli.js"])

    def test_missing_required_inputs_fail_closed(self):
        for relative in build.CLI_RUNTIME_FILES:
            with self.subTest(relative=relative):
                path = self.source / relative
                content = path.read_bytes()
                path.unlink()
                destination = self.root / "Resources/cli"
                try:
                    with self.assertRaisesRegex(ValueError, "missing required file"):
                        build.stage_cli_runtime(self.source, destination)
                    self.assertFalse(destination.exists())
                finally:
                    path.write_bytes(content)
        skill = self.checkout / build.CLI_SKILL
        content = skill.read_bytes()
        skill.unlink()
        try:
            with self.assertRaisesRegex(ValueError, "Missing CLI skill"):
                build.stage_cli_runtime(self.source, self.root / "Resources/cli")
            self.assertFalse((self.root / "Resources/cli").exists())
        finally:
            skill.write_bytes(content)

    def test_nonempty_or_invalid_manifest_fails_closed(self):
        manifest = self.source / "db-worker-node-assets.json"
        for value in ('{"assets":["assets/data.bin"]}', '{"assets":[],"extra":1}', '[]', 'not json'):
            with self.subTest(value=value):
                manifest.write_text(value + "\n", encoding="utf-8")
                destination = self.root / "Resources/cli"
                with self.assertRaisesRegex(ValueError, "Invalid CLI runtime asset manifest|must be"):
                    build.stage_cli_runtime(self.source, destination)
                self.assertFalse(destination.exists())

    def test_missing_runtime_directory_fails_closed(self):
        with self.assertRaisesRegex(ValueError, "does not exist"):
            build.stage_cli_runtime(self.root / "absent", self.root / "Resources/cli")


if __name__ == "__main__":
    unittest.main()
