import os
import tempfile
import time
import unittest
from pathlib import Path

import runner_cleanup

DAY = 86400


def age(path: Path, days: float, *, now: float) -> None:
    stamp = now - days * DAY
    os.utime(path, (stamp, stamp), follow_symlinks=False)


def touch(path: Path, days: float, *, now: float) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("x")
    age(path, days, now=now)
    return path


class CleanTest(unittest.TestCase):
    def setUp(self) -> None:
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.base = Path(temp.name)
        self.now = time.time()
        self.root = self.base / "runner-1"
        touch(self.root / ".runner", 30, now=self.now)
        self.noproc = self.base / "no-proc"

    def clean(self) -> list[Path]:
        return runner_cleanup.clean(self.root, 3, now=self.now, proc=self.noproc)

    def test_removes_old_entries_and_keeps_new_ones(self) -> None:
        old = touch(self.root / "_work/_temp/old.txt", 10, now=self.now)
        new = touch(self.root / "_work/_temp/new.txt", 1, now=self.now)
        old_tmp = touch(self.root / "_diag/a/b.txt", 10, now=self.now)
        age(old_tmp.parent, 10, now=self.now)
        self.clean()
        self.assertFalse(old.exists())
        self.assertFalse(old_tmp.parent.exists())
        self.assertTrue(new.exists())

    def test_keeps_a_folder_holding_a_recent_file(self) -> None:
        old = touch(self.root / "_work/_temp/job/old.txt", 10, now=self.now)
        touch(self.root / "_work/_temp/job/new.txt", 0, now=self.now)
        age(old.parent, 10, now=self.now)
        self.clean()
        self.assertTrue(old.exists())

    def test_touches_nothing_outside_the_runner_folders(self) -> None:
        outside = touch(self.base / "shared-tmp/other-user.txt", 90, now=self.now)
        touch(self.root / "tmp/runner-tmp.txt", 90, now=self.now)
        checkout = touch(self.root / "_work/repo/file.txt", 90, now=self.now)
        runner_file = self.root / ".runner"
        self.clean()
        self.assertTrue(outside.exists() and checkout.exists() and runner_file.exists())
        self.assertTrue((self.root / "tmp/runner-tmp.txt").exists())

    def test_removes_a_symlink_without_following_it(self) -> None:
        target = touch(self.base / "shared-tmp/keep.txt", 90, now=self.now)
        link = self.root / "_diag/link"
        link.parent.mkdir(parents=True)
        link.symlink_to(target.parent)
        age(link, 10, now=self.now)
        self.clean()
        self.assertFalse(link.is_symlink())
        self.assertTrue(target.exists())

    def test_a_running_job_stops_the_clean(self) -> None:
        pid = self.noproc / "42"
        pid.mkdir(parents=True)
        (pid / "cmdline").write_bytes(b"Runner.Worker\0spawnclient")
        (pid / "cwd").symlink_to(self.root)
        old = touch(self.root / "_work/_temp/old.txt", 10, now=self.now)
        self.assertEqual(self.clean(), [])
        self.assertTrue(old.exists())


class RunnerRootTest(unittest.TestCase):
    def test_refuses_folders_that_are_not_a_runner(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            for value in ("/", "relative", temp):
                with self.assertRaises(ValueError, msg=value):
                    runner_cleanup.runner_root(value)
            Path(temp, ".runner").write_text("{}")
            self.assertEqual(runner_cleanup.runner_root(temp), Path(temp))

    def test_main_refuses_before_removing_anything(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            runner = Path(temp, "runner")
            Path(runner, ".runner").parent.mkdir()
            Path(runner, ".runner").write_text("{}")
            old = touch(runner / "_work/_temp/old.txt", 10, now=time.time())
            self.assertEqual(runner_cleanup.main([str(runner), "/"]), 2)
            self.assertTrue(old.exists())


if __name__ == "__main__":
    unittest.main()
