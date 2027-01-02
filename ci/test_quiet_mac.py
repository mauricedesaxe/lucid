import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import quiet_mac

REAL: quiet_mac.Display = {"vendor": 1552, "x": 0, "y": 0, "w": 1000, "h": 800}
VIRTUAL: quiet_mac.Display = {"vendor": quiet_mac.VIRTUAL_VENDOR, "x": -1600, "y": 0, "w": 1600, "h": 1000}


def window(pid: int, x: float) -> quiet_mac.Window:
    return {"pid": pid, "owner": "a", "name": "", "x": x, "y": 10, "w": 100, "h": 100}


class WatchTests(unittest.TestCase):
    def test_descendants_follow_parents_at_any_depth(self) -> None:
        self.assertEqual(quiet_mac.descendants(10, {10: 1, 11: 10, 12: 11, 20: 1}), {10, 11, 12})

    def test_only_windows_of_the_command_on_a_physical_display_count(self) -> None:
        snap = quiet_mac.Snapshot(windows=[window(11, 50), window(11, -900), window(20, 50)], displays=[REAL, VIRTUAL], blind=False)
        self.assertEqual(quiet_mac.offending(snap, {10, 11}), [snap["windows"][0]])

    def test_a_window_off_every_display_is_not_on_a_physical_one(self) -> None:
        self.assertFalse(quiet_mac.on_physical_display(window(1, 5000), [REAL]))


class SharedMuteTests(unittest.TestCase):
    def test_the_last_run_restores_the_saved_mute_and_dead_holders_do_not_count(self) -> None:
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(quiet_mac, "set_muted") as set_muted:
            mute = quiet_mac.SharedMute(Path(tmp))
            with mock.patch.object(quiet_mac, "is_muted", return_value=False):
                mute.enter()
            dead = 2**22 + 1
            # Another live run (the parent process stands in) and a killed one join.
            mute.state.write_text(json.dumps({"original_muted": False, "holders": [os.getpid(), os.getppid(), dead]}))
            with mock.patch.object(quiet_mac, "is_muted", return_value=True):
                self.assertFalse(mute.enter())  # the saved original, not the mute a run set
            mute.leave()  # the other live run still holds it
            self.assertEqual(set_muted.call_args_list[-1], mock.call(muted=True))
            mute.state.write_text(json.dumps({"original_muted": False, "holders": [os.getpid(), dead]}))
            mute.leave()
            self.assertEqual(set_muted.call_args_list[-1], mock.call(muted=False))
            self.assertFalse(mute.state.exists())


if __name__ == "__main__":
    unittest.main()
