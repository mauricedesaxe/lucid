import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

import changes


class TouchedTest(unittest.TestCase):
    def test_docs_only_change_runs_only_the_docs_job(self) -> None:
        self.assertEqual(
            changes.touched(["docs/spec.md"]),
            {"ci": False, "docs": True, "mac": False, "worker": False},
        )
        # LucidKit's tests decode the example in the annotations format document.
        self.assertTrue(changes.touched(["docs/annotations.md"])["mac"])

    def test_each_area_reaches_its_own_job(self) -> None:
        self.assertTrue(changes.touched(["mac/Lucid/App.swift"])["mac"])
        self.assertTrue(changes.touched(["worker/src/index.ts"])["worker"])
        self.assertTrue(changes.touched(["worker/wrangler.jsonc"])["worker"])
        # The Mac job runs its Swift checks script, so a change to it runs that job too.
        self.assertEqual(
            changes.touched(["ci/swift_checks.py"]),
            {"ci": True, "docs": False, "mac": True, "worker": False},
        )
        self.assertTrue(changes.touched(["ci/quiet_mac.py"])["mac"])
        self.assertEqual(
            changes.touched([".github/workflows/preview.yml"]),
            {"ci": True, "docs": False, "mac": False, "worker": False},
        )

    def test_a_change_to_the_job_definitions_runs_every_job(self) -> None:
        for path in (".github/workflows/ci.yml", "ci/changes.py"):
            self.assertEqual(set(changes.touched([path]).values()), {True}, path)

    def test_no_path_runs_no_job(self) -> None:
        self.assertEqual(set(changes.touched([]).values()), {False})


class RangeTest(unittest.TestCase):
    def setUp(self) -> None:
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.git("init", "-q")
        (self.root / "LICENSE").write_text("x\n")
        self.base = self.commit("base")
        (self.root / "docs").mkdir()
        (self.root / "docs" / "spec.md").write_text("y\n")
        self.head = self.commit("docs")

    def git(self, *args: str) -> str:
        git = shutil.which("git")
        assert git is not None
        config = ["-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"]
        done = subprocess.run(  # noqa: S603 -- fixed git commands in a temporary repository
            [git, *config, *args], cwd=self.root, check=True, capture_output=True, text=True,
        )
        return done.stdout.strip()

    def commit(self, message: str) -> str:
        self.git("add", "-A")
        self.git("commit", "-q", "-m", message)
        return self.git("rev-parse", "HEAD")

    def paths(self, base: str, head: str) -> list[str] | None:
        cwd = Path.cwd()
        os.chdir(self.root)
        try:
            return changes.changed_paths(base, head)
        finally:
            os.chdir(cwd)

    def test_reads_the_paths_between_two_commits(self) -> None:
        self.assertEqual(self.paths(self.base, self.head), ["docs/spec.md"])

    def test_a_path_git_would_quote_still_reaches_its_job(self) -> None:
        (self.root / "mac").mkdir()
        (self.root / "mac" / "\u00c9cran.swift").write_text("let x = 1\n")
        head = self.commit("mac")
        paths = self.paths(self.head, head)
        self.assertEqual(paths, ["mac/\u00c9cran.swift"])
        self.assertTrue(changes.touched(paths or [])["mac"])

    def test_a_name_that_is_not_utf8_still_reaches_its_job(self) -> None:
        git = shutil.which("git")
        assert git is not None
        blob = self.git("hash-object", "-w", "LICENSE")
        subprocess.run(  # noqa: S603 -- fixed git command in a temporary repository
            [git, "update-index", "--add", "--cacheinfo", f"100644,{blob}".encode() + b",mac/\xff.swift"],
            cwd=self.root, check=True, capture_output=True,
        )
        self.git("commit", "-q", "-m", "raw name")
        paths = self.paths(self.head, self.git("rev-parse", "HEAD"))
        self.assertEqual(paths, [os.fsdecode(b"mac/\xff.swift")])
        self.assertTrue(changes.touched(paths or [])["mac"])

    def test_an_unreadable_range_gives_none_so_every_job_runs(self) -> None:
        self.assertIsNone(self.paths("0" * 40, self.head))
        self.assertIsNone(self.paths("", self.head))
        self.assertIsNone(self.paths("f" * 40, self.head))


if __name__ == "__main__":
    unittest.main()
