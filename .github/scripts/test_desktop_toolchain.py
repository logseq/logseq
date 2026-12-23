import io
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from desktop_toolchain import CI, api, select_toolchain

REPO = "logseq/logseq"
BRANCH = "master"
PREFIX = "toolchain-win-5.5.2-"
KEY = PREFIX + "hash"
WORKFLOW = ".github/workflows/build-desktop-release.yml"


def make_run(run_id=1, sha="sha", **overrides):
    data = {"id": run_id, "head_sha": sha, "event": "workflow_dispatch",
            "path": WORKFLOW, "head_repository": {"full_name": REPO},
            "head_branch": BRANCH}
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


class ArchiveToolchainTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.files = [self.home / ".opam/compiler", self.home / "_opam/package"]
        for path in self.files:
            path.parent.mkdir()

    def archive(self, operation, *, check=True):
        script = Path(__file__).resolve().with_name("desktop-switch-archive.sh")
        env = dict(os.environ, HOME=self.home, RUNNER_TEMP=self.home, RUNNER_OS="Linux")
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

    def test_restore_preserves_an_existing_switch(self):
        self.save_and_clear("original")
        switch = self.files[1]
        switch.parent.mkdir()
        switch.write_text("local")
        self.assertNotEqual(self.archive("restore", check=False).returncode, 0)
        self.assertEqual(switch.read_text(), "local")
        self.assertFalse(self.files[0].parent.exists())

    def test_corrupt_second_archive_leaves_no_partial_roots(self):
        self.save_and_clear("original")
        (self.home / "desktop-switch/switch.tar.zst").write_bytes(b"corrupt")
        self.assertNotEqual(self.archive("restore", check=False).returncode, 0)
        for path in self.files:
            self.assertFalse(path.parent.exists())


class SelectToolchainTest(unittest.TestCase):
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
