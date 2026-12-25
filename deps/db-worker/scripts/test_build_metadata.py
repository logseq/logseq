import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from build_metadata import read_metadata, render_metadata, write_metadata


class BuildMetadataTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.repo = self.root / "repo"
        self.repo.mkdir()
        self.output = self.root / "build" / "build_metadata.ml"
        self.git("init", "-q")
        self.git("config", "user.email", "test@example.com")
        self.git("config", "user.name", "Test")
        (self.repo / "tracked.txt").write_text("one\n")
        self.git("add", "tracked.txt")
        self.git("commit", "-q", "-m", "initial")

    def git(self, *args):
        subprocess.run(
            ["git", *args],
            cwd=self.repo,
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )

    def test_unchanged_revision_preserves_timestamp_and_file(self):
        revision, build_time, changed = write_metadata(
            self.repo, self.output, env={}, now="2026-01-01T00:00:00Z")
        self.assertTrue(changed)
        self.assertEqual(build_time, "2026-01-01T00:00:00Z")
        original = self.output.read_bytes()
        original_stat = self.output.stat()
        self.assertEqual(read_metadata(self.output), (build_time, revision))

        revision2, build_time2, changed2 = write_metadata(
            self.repo, self.output, env={}, now="2026-02-02T00:00:00Z")
        self.assertFalse(changed2)
        self.assertEqual(revision2, revision)
        self.assertEqual(build_time2, build_time)
        self.assertEqual(self.output.read_bytes(), original)
        self.assertEqual(self.output.stat().st_mtime_ns, original_stat.st_mtime_ns)
        self.assertEqual(self.output.stat().st_ino, original_stat.st_ino)

    def test_changed_commit_updates_revision_and_timestamp(self):
        old_revision, old_time, _ = write_metadata(
            self.repo, self.output, env={}, now="2026-01-01T00:00:00Z")
        (self.repo / "tracked.txt").write_text("two\n")
        self.git("add", "tracked.txt")
        self.git("commit", "-q", "-m", "second")

        revision, build_time, changed = write_metadata(
            self.repo, self.output, env={}, now="2026-03-04T05:06:07Z")
        self.assertTrue(changed)
        self.assertNotEqual(revision, old_revision)
        self.assertEqual(build_time, "2026-03-04T05:06:07Z")
        self.assertNotEqual(build_time, old_time)
        self.assertEqual(read_metadata(self.output), (build_time, revision))

    def test_revision_and_time_overrides(self):
        revision, build_time, changed = write_metadata(
            self.repo, self.output,
            env={
                "LOGSEQ_BUILD_REVISION": "override-sha",
                "LOGSEQ_BUILD_TIME": "2026-05-06T07:08:09Z",
            },
            now="2026-01-01T00:00:00Z")
        self.assertTrue(changed)
        self.assertEqual((revision, build_time), ("override-sha", "2026-05-06T07:08:09Z"))

        revision, build_time, changed = write_metadata(
            self.repo, self.output,
            env={"LOGSEQ_REVISION": " fallback-rev ", "LOGSEQ_BUILD_REVISION": "  "},
            now="2026-06-07T08:09:10Z")
        self.assertTrue(changed)
        self.assertEqual((revision, build_time), ("fallback-rev", "2026-06-07T08:09:10Z"))

        revision, build_time, changed = write_metadata(
            self.repo, self.output,
            env={"LOGSEQ_BUILD_REVISION": "override-sha", "LOGSEQ_BUILD_TIME": ""},
            now="2026-07-08T09:10:11Z")
        self.assertTrue(changed)
        self.assertEqual((revision, build_time), ("override-sha", "2026-07-08T09:10:11Z"))

    def test_dirty_and_missing_git_revision(self):
        (self.repo / "tracked.txt").write_text("dirty\n")
        revision, _, _ = write_metadata(
            self.repo, self.output, env={}, now="2026-01-01T00:00:00Z")
        self.assertTrue(revision.endswith("-dirty"), revision)

        no_git = self.root / "plain"
        no_git.mkdir()
        revision, _, _ = write_metadata(
            no_git, self.output, env={}, now="2026-01-01T00:00:00Z")
        self.assertEqual(revision, "dev")

    def test_cli_noop_and_overrides(self):
        script = Path(__file__).with_name("build_metadata.py")
        env = {
            key: value for key, value in os.environ.items()
            if not key.startswith("LOGSEQ_") and key != "DUNE_SOURCEROOT"
        }
        subprocess.run(
            [sys.executable, script, "--repo-root", self.repo, self.output],
            check=True, env=env, stdout=subprocess.DEVNULL)
        content = self.output.read_bytes()
        mtime = self.output.stat().st_mtime_ns
        subprocess.run(
            [sys.executable, script, "--repo-root", self.repo, self.output],
            check=True, env=env, stdout=subprocess.DEVNULL)
        self.assertEqual(self.output.read_bytes(), content)
        self.assertEqual(self.output.stat().st_mtime_ns, mtime)

        override_env = dict(
            env,
            LOGSEQ_BUILD_REVISION="cli-sha",
            LOGSEQ_BUILD_TIME="2026-09-10T11:12:13Z",
        )
        subprocess.run(
            [sys.executable, script, "--repo-root", self.repo, self.output],
            check=True, env=override_env, stdout=subprocess.DEVNULL)
        self.assertEqual(
            self.output.read_text(),
            render_metadata("2026-09-10T11:12:13Z", "cli-sha"))


if __name__ == "__main__":
    unittest.main()
