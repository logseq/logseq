import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
import zipfile
from unittest.mock import patch

import desktop_download
from desktop_toolchain import CI, api, main, select_toolchain

REPO = "logseq/logseq"
BRANCH = "master"
PREFIX = "toolchain-win-5.5.2-"
KEY = PREFIX + "hash"
WORKFLOW = ".github/workflows/build-desktop-release.yml"


def make_run(run_id=1, sha="sha", **overrides):
    data = {"id": run_id, "head_sha": sha, "event": "workflow_dispatch",
            "path": WORKFLOW, "head_repository": {"full_name": REPO},
            "head_branch": BRANCH, "conclusion": "success"}
    data.update(overrides)
    return data


def make_artifact(name=KEY, run_id=1, sha="sha", expired=False, **overrides):
    data = {"id": run_id * 10, "name": name, "expired": expired,
            "workflow_run": {"id": run_id, "head_sha": sha}}
    data.update(overrides)
    return data


@patch.dict(os.environ, GITHUB_REPOSITORY=REPO)
@patch("sys.stderr", io.StringIO())
@patch("time.sleep")
@patch("subprocess.check_output")
class ToolchainApiTest(unittest.TestCase):
    def test_retry_unavailable_service(self, request, sleep):
        unavailable = subprocess.CalledProcessError(1, "gh", stderr="gh: Service Unavailable (HTTP 503)")
        request.side_effect = [unavailable, '{"workflow_runs": []}']
        self.assertEqual(api("workflows/build-desktop-release.yml/runs", branch=BRANCH), {"workflow_runs": []})
        self.assertEqual(request.call_args_list[0], request.call_args_list[1])
        sleep.assert_called_once()

    def test_bound_retries_and_propagate_errors(self, request, sleep):
        for status, attempts in [(503, 3), (403, 1), (404, 1)]:
            with self.subTest(status=status):
                request.reset_mock()
                request.side_effect = subprocess.CalledProcessError(1, "gh", stderr=f"gh: Error (HTTP {status})")
                with self.assertRaises(subprocess.CalledProcessError):
                    api("artifacts")
                self.assertEqual(request.call_count, attempts)


class IntelDownloadTest(unittest.TestCase):
    def test_independent_downloads(self):
        for failing in (None, "tree", "switch"):
            with self.subTest(failing=failing), tempfile.TemporaryDirectory() as tmp:
                output = Path(tmp, "outputs")
                ready = threading.Barrier(2)

                def fetch(name):
                    ready.wait(timeout=5)
                    if name == failing:
                        raise ValueError("bad digest")

                with patch.dict(os.environ, RUNNER_TEMP=tmp, GITHUB_OUTPUT=str(output),
                                TREE_ARTIFACT="1", SWITCH_ARTIFACT="2"), \
                     patch.object(desktop_download, "restore_tree", lambda _: fetch("tree")), \
                     patch.object(desktop_download, "download", lambda *_: fetch("switch")):
                    with patch("sys.stdout", io.StringIO()) as log:
                        desktop_download.main()
                    if failing:
                        self.assertIn(f"Could not restore {failing}", log.getvalue())
                expected = {name + "=true" for name in ("tree", "switch") if name != failing}
                self.assertEqual(set(output.read_text().splitlines()), expected)

    def test_switch_without_build_tree(self):
        for failed in (False, True):
            with self.subTest(failed=failed), tempfile.TemporaryDirectory() as tmp:
                output = Path(tmp, "outputs")
                with patch.dict(os.environ, RUNNER_TEMP=tmp, GITHUB_OUTPUT=str(output),
                                TREE_ARTIFACT="", SWITCH_ARTIFACT="42"), \
                     patch.object(desktop_download, "restore_tree") as tree, \
                     patch.object(desktop_download, "download") as download, \
                     patch("sys.stdout", io.StringIO()) as log:
                    if failed:
                        download.side_effect = ValueError("bad digest")
                    desktop_download.main()
                tree.assert_not_called()
                download.assert_called_once_with("42", Path(tmp, "desktop-switch"),
                                                 ["root.tar.zst", "switch.tar.zst"])
                self.assertEqual(output.read_text(), "" if failed else "switch=true\n")
                self.assertEqual("Could not restore switch" in log.getvalue(), failed)

    def test_verify_archive_before_publishing(self):
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, RUNNER_TEMP=tmp, GITHUB_REPOSITORY=REPO):
            destination = Path(tmp, "switch")
            archive = io.BytesIO()
            with zipfile.ZipFile(archive, "w") as bundle:
                bundle.writestr("root.tar.zst", b"root")
                bundle.writestr("switch.tar.zst", b"switch")
            payload = archive.getvalue()
            metadata = {"name": "switch", "digest": "sha256:invalid"}
            names = ["switch.tar.zst", "root.tar.zst"]

            def request(command, **kwargs):
                self.assertEqual(command[-1], "repos/logseq/logseq/actions/artifacts/42/zip")
                kwargs["stdout"].write(payload)

            with patch.object(desktop_download, "api", return_value=metadata), \
                 patch.object(subprocess, "run", request):
                with self.assertRaisesRegex(ValueError, "Digest mismatch"):
                    desktop_download.download("42", destination, names)
                metadata["digest"] = "sha256:" + hashlib.sha256(payload).hexdigest()
                with self.assertRaisesRegex(ValueError, "Unexpected files"):
                    desktop_download.download("42", destination, ["native-tree.tar.zst"])
                self.assertFalse(destination.exists())
                desktop_download.download("42", destination, names)
                self.assertEqual((destination / "root.tar.zst").read_bytes(), b"root")
                self.assertEqual((destination / "switch.tar.zst").read_bytes(), b"switch")

    def test_preserve_configured_sdl_and_check_sdk(self):
        script = Path(__file__).resolve().with_name("desktop-tree.sh")
        with tempfile.TemporaryDirectory() as tmp:
            env = dict(os.environ, RUNNER_TEMP=tmp, RUNNER_OS="macOS", SDK="current")
            tree, sdk = Path(tmp, "native-build"), Path(tmp, "sdl3")
            tree.mkdir()
            sdk.mkdir()
            (tree / ".db").write_text("dune")
            (sdk / "lib").write_text("archived")
            subprocess.run(["bash", script, "save"], env=env, check=True)
            with self.assertRaises(subprocess.CalledProcessError):
                subprocess.run(["bash", script, "restore-build"], env=env, check=True)
            self.assertFalse(Path(tmp, "native-candidate").exists())
            shutil.rmtree(tree)
            (sdk / "lib").write_text("configured")
            subprocess.run(["bash", script, "restore-build"], env=env, check=True)
            self.assertEqual((sdk / "lib").read_text(), "configured")
            subprocess.run(["bash", script, "activate"], env=dict(env, SDK="changed"), check=True)
            self.assertFalse(tree.exists())
            subprocess.run(["bash", script, "activate"], env=env, check=True)
            self.assertEqual((tree / ".db").read_text(), "dune")


class DesktopBuildTest(unittest.TestCase):
    def test_windows_terminal_fixtures_emit_utf8_with_redirected_stdout(self):
        fixtures = Path(__file__).resolve().parents[2] / "deps/ui/test/fixtures"
        data = fixtures / "unicode.json"
        output = subprocess.check_output([sys.executable, fixtures / "unicode_samples.py", data],
                                         env=dict(os.environ, PYTHONIOENCODING="cp1252"))
        sample = json.loads(data.read_text(encoding="utf-8"))["terminal_pty"]
        self.assertIn(f"let terminal_pty = {{js|{sample}|js}}".encode("utf-8"), output)
        packed = "".join(f"\\{b:03d}" for b in sample.encode("utf-8"))
        self.assertIn(f'let terminal_pty = "{packed}"'.encode("ascii"), output)

    def test_worker_key_tracks_worker_inputs_sdk_and_ui_pins(self):
        script = Path(__file__).resolve().with_name("desktop-worker-key.sh")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            worker = root / "deps/db-worker/scripts/install-opam-deps.sh"
            ui = root / "deps/ui/scripts/install-opam-deps.sh"
            worker.parent.mkdir(parents=True)
            ui.parent.mkdir(parents=True)
            worker.write_text("pin_git example git+https://github.com/test/worker.git#main\n")
            pkg = root / "pkg-config"
            pkg.write_text('#!/bin/sh\necho "$SDK"\nexit "$STATUS"\n')
            pkg.chmod(0o755)
            env = dict(os.environ, PATH=tmp + os.pathsep + os.environ["PATH"], RUNNER_OS="Linux",
                       RUNNER_ARCH="X64", ImageOS="ubuntu24", OCAML_VERSION="5.5.2",
                       WORKER_RECIPES="worker", STATUS="0", SDK="first")

            def key(pin="123", lui="a", extra="", **changes):
                (root / "release-pins.txt").write_text(f"test/worker.git main {pin}\nlogseq/lui.git main {lui}\n")
                ui.write_text(f"opam pin add -y -n lui git+https://github.com/logseq/lui.git#{lui * 40}\n" + extra)
                return subprocess.check_output(["bash", script], cwd=tmp, env=dict(env, **changes),
                                               stderr=subprocess.PIPE, text=True)

            original = key()
            self.assertEqual(original, key(lui="b", extra="opam install --deps-only lui"))
            self.assertNotEqual(original, key(extra="pin_git extra git+https://github.com/new/pin#main"))
            self.assertNotEqual(original, key(pin="456"))
            for name in ("WORKER_RECIPES", "SDK", "RUNNER_ARCH", "ImageOS", "OCAML_VERSION"):
                self.assertNotEqual(original, key(**{name: "changed"}))
            with self.assertRaises(subprocess.CalledProcessError):
                key(STATUS="1")
            worker.write_text(worker.read_text().replace("#main", "#missing"))
            with self.assertRaises(subprocess.CalledProcessError) as failure:
                key()
            self.assertIn("Missing worker pin", failure.exception.stderr)

    def test_exact_worker_beats_partial_switch_but_does_not_skip_ui(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp, "output")
            with patch.dict(os.environ, GITHUB_REPOSITORY=REPO, GITHUB_REF_NAME=BRANCH, GITHUB_RUN_ID="4",
                            GITHUB_OUTPUT=str(out), SWITCH_BASE="win-base-new", SWITCH_FAMILY="sdk-",
                            SWITCH_KEY="win-full", SWITCH_PREFIX="win-", SWITCH_WORKER="worker-current"), \
                    patch("sys.argv", ["desktop_toolchain.py"]), patch("desktop_toolchain.api") as request:
                request.side_effect = [{"workflow_runs": [make_run(), make_run(2), make_run(3)]},
                                       {"artifacts": []}, {"artifacts": []}, {"artifacts": []},
                                       {"artifacts": [make_artifact("toolchain-sdk-win-base-old-worker-old")]},
                                       {"artifacts": [make_artifact("toolchain-old-win-base-old-worker-current", 2,
                                                                    sha="wrong")]},
                                       {"artifacts": [make_artifact("toolchain-old-win-base-old-worker-current", 3)]}]
                main()
            self.assertEqual(out.read_text(), "run=3\nartifact=30\nkey=worker-current\n")

    def test_full_switch_wins_with_or_without_worker_suffix(self):
        for platform, suffix in (("Windows", "-worker-current"), ("Windows", ""), ("Linux", ""), ("macOS", "")):
            with self.subTest(platform=platform, suffix=suffix), tempfile.TemporaryDirectory() as tmp:
                out = Path(tmp, "output")
                with patch.dict(os.environ, GITHUB_REPOSITORY=REPO, GITHUB_REF_NAME=BRANCH,
                                GITHUB_OUTPUT=str(out), RUNNER_OS=platform, SWITCH_BASE="win-base", SWITCH_FAMILY="sdk-",
                                SWITCH_KEY="win", SWITCH_PREFIX="win-", SWITCH_WORKER="worker-current"), \
                        patch("sys.argv", ["desktop_toolchain.py"]), patch("desktop_toolchain.api") as request:
                    name = "toolchain-sdk-win-base" + suffix
                    request.side_effect = [{"workflow_runs": [make_run()]}] + ([] if suffix else [{"artifacts": []}]) + [
                        {"artifacts": [make_artifact(name)]}]
                    main()
                reindex = "reindex=true\n" if not suffix and platform == "Windows" else ""
                self.assertEqual(out.read_text(), f"run=1\nartifact=10\n{reindex}key=win-base\n")
                request.assert_called_with("artifacts", name=name, per_page=100)

    def test_preserve_switch_if_producer_can_disappear(self):
        for conclusion, suffix, flag in (
                (None, "", "copy"),
                ("cancelled", "", "copy"),
                ("failure", "-worker-current", "reindex"),
                ("success", "-worker-current", None)):
            with self.subTest(conclusion=conclusion, suffix=suffix), tempfile.TemporaryDirectory() as tmp:
                out = Path(tmp, "output")
                with patch.dict(os.environ, GITHUB_REPOSITORY=REPO, GITHUB_REF_NAME=BRANCH,
                                GITHUB_OUTPUT=str(out), RUNNER_OS="macOS", SWITCH_BASE="intel-base",
                                SWITCH_FAMILY="sdk-", SWITCH_KEY="full", SWITCH_PREFIX="intel-",
                                SWITCH_WORKER="worker-current", GITHUB_RUN_ID="2"), \
                        patch("sys.argv", ["desktop_toolchain.py"]), patch("desktop_toolchain.api") as request:
                    name = "toolchain-sdk-intel-base" + suffix
                    request.side_effect = [{"workflow_runs": [make_run(conclusion=conclusion)]}] + (
                        [] if suffix else [{"artifacts": []}]) + [{"artifacts": [make_artifact(name)]}]
                    main()
                extra = f"{flag}=true\n" if flag else ""
                self.assertEqual(out.read_text(), f"run=1\nartifact=10\n{extra}key=intel-base\n")

    def test_preserve_only_at_risk_release_seeds_on_unsigned_branches(self):
        for conclusion in ("success", None, "failure"):
            with self.subTest(conclusion=conclusion), tempfile.TemporaryDirectory() as tmp:
                out = Path(tmp, "output")
                run = make_run(head_branch="refactor/lui", conclusion=conclusion)
                artifact = make_artifact("toolchain-intel-base-worker-current")
                artifact["workflow_run"]["head_branch"] = "refactor/lui"
                with patch.dict(os.environ, GITHUB_REPOSITORY=REPO, GITHUB_REF_NAME="fix/consumer",
                                GITHUB_OUTPUT=str(out), RUNNER_OS="macOS", SWITCH_BASE="intel-base",
                                SWITCH_FAMILY="", SWITCH_KEY="full", SWITCH_PREFIX="intel-",
                                SWITCH_WORKER="worker-current", GITHUB_RUN_ID="2"), \
                        patch("sys.argv", ["desktop_toolchain.py"]), patch("desktop_toolchain.api") as request:
                    request.side_effect = [{"workflow_runs": []}, {"artifacts": [artifact]}, run]
                    main()
                extra = "" if conclusion == "success" else "reindex=true\n"
                self.assertEqual(out.read_text(), f"run=1\nartifact=10\n{extra}key=intel-base\n")

    def test_only_lui_source_revision_is_independent_of_the_switch(self):
        script = Path(__file__).resolve().with_name("desktop-build-key.sh")
        with tempfile.TemporaryDirectory() as tmp:
            ui = Path(tmp, "deps/ui/scripts/install-opam-deps.sh")
            ui.parent.mkdir(parents=True)
            pins = Path(tmp, "release-pins.txt")

            def key(revision="a", indent="", other="b", recipes="recipes", image="win25"):
                sha = revision * 40
                ui.write_text(f"{indent}opam pin add -y -n lui git+https://github.com/logseq/lui.git#{sha}\n")
                pins.write_text(f"logseq/lui.git {sha} {sha}\nlogseq/rrbvec.git main {other * 40}\n")
                env = dict(os.environ, RUNNER_ARCH="X64", ImageOS=image, OCAML_VERSION="5.5.2",
                           RECIPES=recipes)
                return subprocess.check_output(["bash", script], cwd=tmp, env=env, text=True)

            original = key()
            self.assertEqual(original, key("c", "  "))
            self.assertNotEqual(original, key(other="c"))
            self.assertNotEqual(original, key(recipes="changed-manifest"))
            self.assertNotEqual(original, key(image="win26"))

    def test_source_switch_on_runner_with_sdk_fingerprint(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp, "output")
            with patch.dict(os.environ, GITHUB_REPOSITORY=REPO, GITHUB_REF_NAME=BRANCH,
                            GITHUB_OUTPUT=str(out), SWITCH_BASE="win-base-new", SWITCH_FAMILY="sdk-",
                            SWITCH_KEY="full", SWITCH_PREFIX="win-"), \
                    patch("sys.argv", ["desktop_toolchain.py"]), patch("desktop_toolchain.api") as request:
                request.side_effect = [{"workflow_runs": [make_run()]},
                                       {"artifacts": [make_artifact("toolchain-sdk-win-base-new")]}]
                main()
            self.assertEqual(out.read_text(), "run=1\nartifact=10\nkey=win-base-new\n")

    def test_pin_change_restores_compatible_base_without_claiming_an_exact_hit(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp, "output")
            with patch.dict(os.environ, GITHUB_REPOSITORY=REPO, GITHUB_REF_NAME=BRANCH, GITHUB_RUN_ID="2",
                            GITHUB_OUTPUT=str(out), SWITCH_BASE="win-base-new", SWITCH_FAMILY="sdk-",
                            SWITCH_KEY="win-full", SWITCH_PREFIX="win-"), \
                    patch("sys.argv", ["desktop_toolchain.py"]), patch("desktop_toolchain.api") as request:
                request.side_effect = [{"workflow_runs": [make_run()]}, {"artifacts": []}, {"artifacts": []},
                                       {"artifacts": [make_artifact("toolchain-sdk-win-base-old")]}]
                main()
            self.assertEqual(out.read_text(), "run=1\nartifact=10\nkey=win-base-old\n")

    def test_source_build_installs_only_lui_dependencies(self):
        ui = Path(__file__).resolve().parents[2] / "deps/ui"
        with tempfile.TemporaryDirectory() as tmp:
            opam = Path(tmp, "opam")
            opam.write_text('#!/bin/sh\necho "$@" >> "$LOG"\n')
            opam.chmod(0o755)
            log = Path(tmp, "commands")
            env = dict(os.environ, PATH=tmp + os.pathsep + os.environ["PATH"], LOG=str(log))
            for source in ("0", "1"):
                log.write_text("")
                subprocess.run(["sh", "scripts/install-opam-deps.sh"], cwd=ui,
                               env=dict(env, LUI_DEPS_ONLY=source), check=True)
                calls = [line.split() for line in log.read_text().splitlines()]
                installs = [args for args in calls if args[0] in ("install", "reinstall")]
                self.assertTrue(any("logseq-native-http" in args for args in installs))
                if source == "1":
                    self.assertEqual([args for args in installs if "lui" in args],
                                     [["install", "-y", "--deps-only", "lui"]])
                else:
                    self.assertEqual([args[0] for args in installs if "lui" in args], ["install", "reinstall"])

    def test_tree_round_trip_and_corrupt_archive(self):
        script = Path(__file__).resolve().with_name("desktop-tree.sh")
        with tempfile.TemporaryDirectory() as tmp:
            env = dict(os.environ, RUNNER_TEMP=tmp, RUNNER_OS="Linux", SDK="current")
            tree = Path(tmp, "native-build")
            sdk = Path(tmp, "sdl3")
            tree.mkdir()
            sdk.mkdir()
            (tree / ".db").write_text("dune")
            (sdk / "lib").write_text("sdl")
            (sdk / "link").symlink_to("lib")
            subprocess.run(["bash", script, "save"], env=env, check=True)
            shutil.rmtree(tree)
            shutil.rmtree(sdk)
            subprocess.run(["bash", script, "restore"], env=env, check=True)
            self.assertFalse(tree.exists())
            subprocess.run(["bash", script, "activate"], env=dict(env, SDK="other"), check=True)
            self.assertFalse(tree.exists())
            subprocess.run(["bash", script, "activate"], env=env, check=True)
            self.assertEqual((tree / ".db").read_text(), "dune")
            self.assertTrue((sdk / "link").is_symlink())
            self.assertEqual((sdk / "link").read_text(), "sdl")
            shutil.rmtree(tree)
            shutil.rmtree(sdk)
            Path(tmp, "native-tree.tar.zst").write_bytes(b"broken")
            result = subprocess.run(["bash", script, "restore"], env=env, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(tree.exists())
            self.assertFalse(sdk.exists())

    def test_build_snapshot_requires_exact_key_and_trusted_dispatch(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp, "output")
            for artifact, run, found in [
                (make_artifact("native-tree-current"), make_run(), True),
                (make_artifact("native-tree-old"), make_run(), False),
                (make_artifact("native-tree-current", expired=True), make_run(), False),
                (make_artifact("native-tree-current"), make_run(head_branch="other"), False),
            ]:
                out.write_text("")
                with patch.dict(os.environ, GITHUB_REPOSITORY=REPO, GITHUB_REF_NAME=BRANCH,
                                GITHUB_OUTPUT=str(out)), patch("sys.argv", ["desktop_toolchain.py", "--tree", "current"]), \
                        patch("desktop_toolchain.api") as request:
                    request.side_effect = [{"workflow_runs": [run]}, {"artifacts": [artifact]}]
                    main()
                self.assertEqual(out.read_text(), "run=1\nartifact=10\nsha=sha\n" if found else "")


class CompilerToolchainTest(unittest.TestCase):
    def test_intel_libffi_change_invalidates_artifacts_and_cache_fallback(self):
        root = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory() as tmp:
            for tool in ("xcodebuild", "xcrun", "pkg-config"):
                path = Path(tmp, tool)
                path.write_text('#!/bin/sh\nfor arg do if [ "$arg" = libffi ]; then echo "$FFI"; fi; done\n')
                path.chmod(0o755)

            def keys(ffi):
                env = dict(os.environ, PATH=tmp + os.pathsep + os.environ["PATH"], FFI=ffi,
                           RUNNER_OS="macOS", RUNNER_ARCH="X64", ImageOS="macos15",
                           OCAML_VERSION="5.5.2", PIN_HASH="pins", RECIPES="recipes")
                result = subprocess.check_output(["bash", ".github/scripts/desktop-cache-key.sh"],
                                                 env=env, cwd=root, text=True)
                return dict(line.split("=", 1) for line in result.splitlines())

            old, new = keys("3.8.3"), keys("3.4-rc1")
            self.assertNotEqual(old["family"], new["family"])
            self.assertFalse(old["key"].startswith(new["restore"]))

    def test_project_recipe_does_not_invalidate_build_tools(self):
        root = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory() as tmp:
            worker = Path(tmp, "deps/db-worker")
            worker.mkdir(parents=True)
            manifest = worker / "logseq-db-worker.opam"
            shutil.copy(root / "deps/db-worker/logseq-db-worker.opam", manifest)
            shutil.copytree(root / ".github/actions/setup-desktop-compiler",
                            Path(tmp, ".github/actions/setup-desktop-compiler"))
            Path(tmp, ".github/scripts").mkdir()
            shutil.copy(root / ".github/scripts/desktop-opam.sh", Path(tmp, ".github/scripts"))
            env = dict(os.environ, RUNNER_OS="Linux", RUNNER_ARCH="ARM64", ImageOS="ubuntu24-arm64",
                       OCAML_VERSION="5.5.2", PIN_HASH="old", RECIPES="old")

            def keys(script):
                result = subprocess.check_output(["bash", root / ".github/scripts" / script],
                                                 env=env, cwd=tmp, text=True)
                return dict(line.split("=", 1) for line in result.splitlines())

            def compiler(**changes):
                with patch.dict(env, changes):
                    return keys("desktop-compiler-key.sh")["key"]

            base = compiler()
            old = keys("desktop-cache-key.sh")["key"]
            manifest.write_text(manifest.read_text().replace("depends: [", 'depends: [\n  "new-package"'))
            env.update(RECIPES="new")
            self.assertNotEqual(old, keys("desktop-cache-key.sh")["key"])
            self.assertEqual(base, compiler())
            self.assertEqual(base, compiler(PIN_HASH="new"))
            self.assertNotEqual(base, compiler(RUNNER_ARCH="X64"))
            self.assertNotEqual(base, compiler(ImageOS="ubuntu26-arm64"))
            self.assertNotEqual(base, compiler(OCAML_VERSION="5.6.0"))
            version = keys("desktop-compiler-key.sh")["melange"]
            manifest.write_text(manifest.read_text().replace(version, "8.0.0"))
            self.assertNotEqual(base, compiler())

    def test_new_desktop_branch_can_seed_exact_tools_only_from_release_branch(self):
        for compiler in (True, False):
            key = "compiler-macos15-X64" if compiler else "desktop-base-macos15-X64"
            argv = ["desktop_toolchain.py"] + (["--compiler"] if compiler else [])
            for branch, origin, event, expected in [
                    ("fix/test", "refactor/lui", "workflow_dispatch", True),
                    ("fix/test", "other", "workflow_dispatch", False),
                    ("fix/test", "refactor/lui", "pull_request", False),
                    ("refactor/lui", "fix/test", "workflow_dispatch", False),
                    ("master", "refactor/lui", "workflow_dispatch", False)]:
                with self.subTest(compiler=compiler, branch=branch, origin=origin, event=event), \
                        tempfile.TemporaryDirectory() as tmp:
                    out = Path(tmp, "output")
                    out.touch()
                    run = make_run(head_branch=origin, event=event)
                    artifact = make_artifact("toolchain-" + key)
                    artifact["workflow_run"]["head_branch"] = origin
                    with patch.dict(os.environ, GITHUB_REPOSITORY=REPO, GITHUB_OUTPUT=str(out),
                                    GITHUB_REF_NAME=branch, SWITCH_FAMILY="", SWITCH_PREFIX="",
                                    SWITCH_KEY=key), patch("sys.argv", argv), patch("desktop_toolchain.api") as request:
                        request.side_effect = [{"workflow_runs": []}, {"artifacts": [artifact]}, run]
                        main()
                    self.assertEqual(out.read_text(), f"run=1\nartifact=10\nkey={key}\n" if expected else "")

    def test_only_exact_compiler_from_trusted_workflow(self):
        key = "compiler-linux-a"
        exact = make_artifact("toolchain-" + key)
        for ci in (True, False):
            run = make_run(path=CI[0], event=CI[1]) if ci else make_run()
            argv = ["desktop_toolchain.py", "--compiler"] + (["--ci"] if ci else [])
            for artifact in (exact, make_artifact(exact["name"] + "-other"), make_artifact(exact["name"], expired=True)):
                with self.subTest(ci=ci, artifact=artifact), tempfile.TemporaryDirectory() as tmp:
                    out = Path(tmp, "output")
                    out.touch()
                    with patch.dict(os.environ, GITHUB_REPOSITORY=REPO, GITHUB_OUTPUT=str(out),
                                    GITHUB_BASE_REF=BRANCH, GITHUB_REF_NAME="123/merge" if ci else BRANCH,
                                    SWITCH_KEY=key), patch("sys.argv", argv), patch("desktop_toolchain.api") as api_mock:
                        api_mock.side_effect = [{"workflow_runs": [run]}, {"artifacts": [artifact]}]
                        main()
                    self.assertEqual(api_mock.call_args_list[0].kwargs["branch"], BRANCH)
                    api_mock.assert_called_with("artifacts", name=exact["name"], per_page=100)
                    self.assertEqual(out.read_text(), f"run=1\nartifact=10\nkey={key}\n" if artifact == exact else "")


class DesktopJavaScriptTest(unittest.TestCase):
    def test_both_installs_must_succeed(self):
        script = Path(__file__).resolve().with_name("desktop-js.sh")
        with tempfile.TemporaryDirectory() as tmp:
            pnpm = Path(tmp, "pnpm")
            pnpm.write_text("""#!/usr/bin/env bash
if [[ $1 == --dir ]]; then
  touch ui
  exit "$UI_STATUS"
fi
touch root
exit "$ROOT_STATUS"
""")
            pnpm.chmod(0o755)
            for root, ui in [(0, 0), (1, 0), (0, 2), (1, 2)]:
                with self.subTest(root=root, ui=ui):
                    env = dict(os.environ, PATH=tmp + os.pathsep + os.environ["PATH"],
                               ROOT_STATUS=str(root), UI_STATUS=str(ui))
                    result = subprocess.run(["bash", script], cwd=tmp, env=env)
                    self.assertEqual(result.returncode, ui or root)
                    for marker in ("root", "ui"):
                        Path(tmp, marker).unlink()


class ArchiveToolchainTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.files = [self.home / ".opam/compiler", self.home / "_opam/package"]
        for path in self.files:
            path.parent.mkdir()

    def archive(self, operation, *, check=True, omit_sources=False):
        script = Path(__file__).resolve().with_name("desktop-switch-archive.sh")
        env = dict(os.environ, HOME=self.home, RUNNER_TEMP=self.home, RUNNER_OS="Linux",
                   OMIT_OPAM_SOURCES=str(omit_sources).lower())
        return subprocess.run(["bash", script, operation], cwd=self.home, env=env,
                              check=check, capture_output=True)

    def save_and_clear(self, version):
        for path in self.files:
            path.write_text(version)
        self.archive("save")
        for path in self.files:
            shutil.rmtree(path.parent)

    def test_save_updated_switch_after_restore(self):
        for version in ("original", "updated"):
            self.save_and_clear(version)
            self.archive("restore")
            for path in self.files:
                self.assertEqual(path.read_text(), version)

    def test_installed_only_restore_preserves_full_archive(self):
        switch = self.files[1].parent
        source = switch / ".opam-switch/sources/dune/source.ml"
        installed = switch / "lib/dune/sources/installed.ml"
        for path in (source, installed):
            path.parent.mkdir(parents=True)
            path.write_text("package")
        self.save_and_clear("original")
        self.archive("restore", omit_sources=True)
        self.assertFalse(source.exists())
        self.assertEqual(installed.read_text(), "package")
        for path in self.files:
            self.assertEqual(path.read_text(), "original")
            shutil.rmtree(path.parent)
        self.archive("restore")
        self.assertEqual(source.read_text(), "package")

    def test_restore_preserves_an_existing_switch(self):
        self.save_and_clear("original")
        switch = self.files[1]
        switch.parent.mkdir()
        switch.write_text("local")
        self.assertNotEqual(self.archive("restore", check=False).returncode, 0)
        self.assertEqual(switch.read_text(), "local")
        self.assertFalse(self.files[0].parent.exists())

    def test_corrupt_archive_leaves_no_partial_roots(self):
        for name in ("root", "switch"):
            with self.subTest(name=name):
                self.save_and_clear("original")
                (self.home / f"desktop-switch/{name}.tar.zst").write_bytes(b"corrupt")
                self.assertNotEqual(self.archive("restore", check=False).returncode, 0)
                for path in self.files:
                    self.assertFalse(path.parent.exists())
                    self.assertFalse(list(self.home.glob(path.parent.name + ".*")))
                    path.parent.mkdir()


class SelectToolchainTest(unittest.TestCase):
    def lookup_release(self, key, prefix, artifacts):
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp, "output")
            output.touch()
            with patch.dict(os.environ, GITHUB_REPOSITORY=REPO, GITHUB_REF_NAME=BRANCH,
                            GITHUB_RUN_ID="2", GITHUB_OUTPUT=str(output), SWITCH_FAMILY="",
                            SWITCH_PREFIX=prefix, SWITCH_KEY=key), patch("sys.argv", ["desktop_toolchain.py"]), \
                    patch("desktop_toolchain.api") as request:
                request.side_effect = [
                    {"workflow_runs": [make_run()]},
                    {"artifacts": [a for a in artifacts if a["name"] == "toolchain-" + key]},
                    {"artifacts": artifacts},
                ]
                main()
            return output.read_text()

    def test_release_without_prefix_requires_exact_switch(self):
        other = make_artifact("toolchain-desktop-opam-v1-ubuntu24-arm64-ARM64-5.5.2-old")
        for key in ("Linux-opam-rlui-5.5.2-new", "macOS-ARM64-opam-rlui-v2-5.5.2-new"):
            with self.subTest(key=key):
                self.assertEqual(self.lookup_release(key, "", [other]), "")
                exact = make_artifact("toolchain-" + key)
                self.assertEqual(self.lookup_release(key, "", [exact]), f"run=1\nartifact=10\nkey={key}\n")

    def test_linux_arm_release_can_reuse_a_compatible_switch(self):
        root = Path(__file__).resolve().parents[2]
        env = dict(os.environ, RUNNER_OS="Linux", RUNNER_ARCH="ARM64", ImageOS="ubuntu24-arm64",
                   OCAML_VERSION="5.5.2", PIN_HASH="pins", RECIPES="recipes")
        result = subprocess.check_output(["bash", ".github/scripts/desktop-cache-key.sh"],
                                         env=env, cwd=root, text=True)
        keys = dict(line.split("=", 1) for line in result.splitlines())
        old = "desktop-opam-v1-ubuntu24-arm64-ARM64-5.5.2-old"
        artifacts = [make_artifact("toolchain-compiler-ubuntu24-arm64-ARM64-5.5.2-old", id=11),
                     make_artifact("toolchain-" + old)]
        self.assertEqual(self.lookup_release(keys["key"], keys.get("prefix", ""), artifacts),
                         f"run=1\nartifact=10\nkey={old}\n")

    def select(self, artifacts, runs):
        return select_toolchain(artifacts, runs, repo=REPO, branch=BRANCH,
                                prefix=PREFIX, key=KEY)

    def test_exact_key_wins_over_newer_prefix_match(self):
        exact_run = make_run(1, "exact-sha")
        newer_run = make_run(2, "newer-sha")
        exact = make_artifact(KEY, 1, "exact-sha")
        newer = make_artifact(PREFIX + "other", 2, "newer-sha")
        self.assertEqual(self.select([newer, exact], [exact_run, newer_run]), exact)

    def test_skip_artifact_without_a_workflow_run(self):
        orphan = make_artifact(run_id=2, workflow_run=None)
        trusted = make_artifact()
        self.assertEqual(self.select([orphan, trusted], [make_run()]), trusted)

    def test_latest_prefix_match_when_key_is_absent(self):
        older_run = make_run(1, "older-sha")
        newer_run = make_run(2, "newer-sha")
        older = make_artifact(PREFIX + "older", 1, "older-sha")
        newer = make_artifact(PREFIX + "newer", 2, "newer-sha")
        self.assertEqual(self.select([newer, older], [older_run, newer_run]), newer)

    def test_ci_requires_exact_key_and_trusted_branch_push(self):
        def select(artifact, run):
            return select_toolchain([artifact], [run], repo=REPO, branch=BRANCH,
                                    prefix=PREFIX, key=KEY, source=CI)

        push = make_run(event="push", path=".github/workflows/refactor-lui.yml")
        exact = make_artifact()
        self.assertEqual(select(exact, push), exact)
        self.assertIsNone(select(make_artifact(PREFIX + "other"), push))
        self.assertIsNone(select(exact, make_run()))
        for changes in ({"event": "pull_request"}, {"path": WORKFLOW},
                        {"head_branch": "other"}, {"head_sha": "other"},
                        {"head_repository": {"full_name": "fork/logseq"}}):
            self.assertIsNone(select(exact, {**push, **changes}))

    def test_rejects_ineligible_runs_artifacts_and_platforms(self):
        cases = {
            "cross-branch": ({"head_branch": "other"}, {}),
            "unknown run": ({"id": 2}, {}),
            "missing repository": ({"head_repository": None}, {}),
            "fork": ({"head_repository": {"full_name": "fork/logseq"}}, {}),
            "pull_request": ({"event": "pull_request"}, {}),
            "different workflow": ({"path": ".github/workflows/build-desktop.yml"}, {}),
            "mismatched run id": ({"id": 99}, {}),
            "mismatched sha": ({"head_sha": "other-sha"}, {}),
            "expired": ({}, {"expired": True}),
            "incompatible platform": ({}, {"name": "toolchain-mac-5.5.2-hash"}),
        }
        for case, (run_overrides, artifact_overrides) in cases.items():
            with self.subTest(case):
                artifact = make_artifact(**artifact_overrides)
                run = make_run(**run_overrides)
                self.assertIsNone(self.select([artifact], [run]))


if __name__ == "__main__":
    unittest.main()
