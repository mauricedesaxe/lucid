"""Run a command on a Mac with the speakers muted, and fail if it put a window on a physical display.

    python3 -B ci/quiet_mac.py -- swift test --package-path mac/LucidKit

The output mute is saved by the first wrapped run and put back by the last one, so runs that
overlap cannot leave the Mac muted. A run killed with SIGKILL leaves it muted until the next wrapped run,
which drops its dead entry and restores. While the command runs, the on-screen windows of the command and every process it started are watched. A window that is visible and
larger than a pixel on a physical display makes the run fail; a display created with vendor
number VIRTUAL_VENDOR (a proof's virtual display) is not one. A program started with `open`
is not a child of the command and escapes this. A session with no window server access (the
runner's own launchd session) is reported as such, since its commands cannot draw a window, and
the run exits with the command's own code. Exit codes: the command's own, 1 when the watch or
the mute could not work, 3 when a window showed.
"""

from __future__ import annotations

import argparse
import fcntl
import json
import os
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import TypedDict

OSASCRIPT = "/usr/bin/osascript"
WATCH_EVERY = 0.2
VIRTUAL_VENDOR = 0x4C55  # "LU": what a Lucid proof gives the virtual display it makes
# A fixed place that ignores TMPDIR, so a CI step and a shell share one state.
STATE_DIR = Path.home() / "Library" / "Caches" / "lucid-quiet-mac"

class Window(TypedDict):
    pid: int
    owner: str
    name: str
    x: float
    y: float
    w: float
    h: float


class Display(TypedDict):
    vendor: int
    x: float
    y: float
    w: float
    h: float


class Snapshot(TypedDict):
    windows: list[Window]
    displays: list[Display]
    blind: bool


class MuteState(TypedDict):
    original_muted: bool
    holders: list[int]


WATCH_JS = """
ObjC.import('CoreGraphics'); ObjC.import('AppKit');
const screens = $.NSScreen.screens;
let unwrapped;
try { unwrapped = ObjC.deepUnwrap(ObjC.castRefToObject($.CGWindowListCopyWindowInfo($.kCGWindowListOptionOnScreenOnly, 0))); }
catch (e) { throw new Error('the window list could not be read: ' + e); }
// A session with no window server access (the runner's own session) returns no list and no session record
// without failing; only then is it blind. Any other odd reading is an error.
let session;
try { session = ObjC.deepUnwrap(ObjC.castRefToObject($.CGSessionCopyCurrentDictionary())); } catch (e) { session = undefined; }
const blind = unwrapped === undefined && session === undefined;
if (!blind && !Array.isArray(unwrapped)) throw new Error('the window list was not a list');
const list = blind ? [] : unwrapped;
const windows = list.filter(w => w.kCGWindowBounds.Width > 1 && w.kCGWindowBounds.Height > 1 && w.kCGWindowAlpha > 0)
  .map(w => ({pid: w.kCGWindowOwnerPID, owner: w.kCGWindowOwnerName, name: w.kCGWindowName || '',
    x: w.kCGWindowBounds.X, y: w.kCGWindowBounds.Y, w: w.kCGWindowBounds.Width, h: w.kCGWindowBounds.Height}));
const displays = [];
for (let i = 0; i < screens.count; i++) {
  const id = ObjC.unwrap(screens.objectAtIndex(i).deviceDescription.objectForKey('NSScreenNumber'));
  const b = $.CGDisplayBounds(id);
  displays.push({vendor: $.CGDisplayVendorNumber(id), x: b.origin.x, y: b.origin.y, w: b.size.width, h: b.size.height});
}
JSON.stringify({windows, displays, blind});
"""


def descendants(root: int, table: dict[int, int]) -> set[int]:
    """root and every process below it, given a map of pid to parent pid."""
    found = {root}
    grew = True
    while grew:
        grew = False
        for pid, parent in table.items():
            if parent in found and pid not in found:
                found.add(pid)
                grew = True
    return found


def on_physical_display(window: Window, displays: list[Display]) -> bool:
    for d in displays:
        if d["vendor"] == VIRTUAL_VENDOR:
            continue
        if (
            window["x"] < d["x"] + d["w"]
            and window["x"] + window["w"] > d["x"]
            and window["y"] < d["y"] + d["h"]
            and window["y"] + window["h"] > d["y"]
        ):
            return True
    return False


def offending(snap: Snapshot, pids: set[int]) -> list[Window]:
    """The windows of these processes that meet a physical display."""
    return [w for w in snap["windows"] if w["pid"] in pids and on_physical_display(w, snap["displays"])]


def run_tool(args: list[str]) -> str:
    """Run a fixed system tool and return its output; a failure names what it printed."""
    done = subprocess.run(args, capture_output=True, text=True, check=False)  # noqa: S603 -- callers pass fixed commands
    if done.returncode != 0:
        message = f"{args[0]} failed: {done.stderr.strip()}"
        raise RuntimeError(message)
    return done.stdout.strip()


def process_table() -> dict[int, int]:
    out = run_tool(["/bin/ps", "-A", "-o", "pid=,ppid="])
    return {int(a): int(b) for a, b in (line.split() for line in out.splitlines() if line.strip())}


def snapshot() -> Snapshot:
    raw = json.loads(run_tool([OSASCRIPT, "-l", "JavaScript", "-e", WATCH_JS]))
    return Snapshot(
        windows=[
            Window(pid=int(w["pid"]), owner=str(w["owner"]), name=str(w["name"]),
                   x=float(w["x"]), y=float(w["y"]), w=float(w["w"]), h=float(w["h"]))
            for w in raw["windows"]
        ],
        displays=[
            Display(vendor=int(d["vendor"]), x=float(d["x"]), y=float(d["y"]), w=float(d["w"]), h=float(d["h"]))
            for d in raw["displays"]
        ],
        blind=bool(raw["blind"]),
    )


def is_muted() -> bool:
    return run_tool([OSASCRIPT, "-e", "output muted of (get volume settings)"]) == "true"


def set_muted(*, muted: bool) -> None:
    run_tool([OSASCRIPT, "-e", f"set volume output muted {'true' if muted else 'false'}"])
    if is_muted() != muted:
        message = "the output mute did not change"
        raise RuntimeError(message)


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


class SharedMute:
    """Mutes on the first wrapped run and restores on the last; a dead holder's entry is dropped."""

    def __init__(self, directory: Path = STATE_DIR) -> None:
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.state = directory / "state.json"
        self.lock = directory / "lock"

    def _locked(self) -> int:
        fd = os.open(self.lock, os.O_CREAT | os.O_RDWR, 0o600)
        fcntl.flock(fd, fcntl.LOCK_EX)
        return fd

    def _read(self) -> MuteState | None:
        try:
            raw = json.loads(self.state.read_text())
            return MuteState(original_muted=bool(raw["original_muted"]), holders=[int(p) for p in raw["holders"]])
        except (OSError, ValueError, KeyError, TypeError):
            return None

    def enter(self) -> bool:
        """Mute and register this process; returns whether the mute was already on before any run."""
        fd = self._locked()
        try:
            state = self._read()
            original = state["original_muted"] if state else is_muted()
            holders = [p for p in (state["holders"] if state else []) if alive(p)]
            holders.append(os.getpid())
            self.state.write_text(json.dumps({"original_muted": original, "holders": holders}))
            set_muted(muted=True)
            return bool(original)
        finally:
            os.close(fd)

    def leave(self) -> None:
        fd = self._locked()
        try:
            state = self._read()
            if state is None:
                return
            holders = [p for p in state["holders"] if p != os.getpid() and alive(p)]
            if holders:
                self.state.write_text(json.dumps({"original_muted": state["original_muted"], "holders": holders}))
                return
            set_muted(muted=bool(state["original_muted"]))
            self.state.unlink(missing_ok=True)
        finally:
            os.close(fd)


class Watch:
    """Polls for windows of a command and its children while it runs."""

    def __init__(self) -> None:
        self.seen: dict[tuple[int, str, str], Window] = {}
        self.readings = 0
        self.blind = False
        self.child: subprocess.Popen[bytes] | None = None
        self.stop = threading.Event()
        self.started = time.monotonic()

    def run(self) -> None:
        while not self.stop.is_set():
            if self.child is not None:
                try:
                    pids = descendants(self.child.pid, process_table())
                    snap = snapshot()
                    self.blind = snap["blind"]
                    for w in offending(snap, pids):
                        self.seen[(w["pid"], w["owner"], w["name"])] = w
                    self.readings += 1
                except (RuntimeError, OSError, ValueError, KeyError):
                    pass
            self.stop.wait(WATCH_EVERY)


def report(watch: Watch, code: int) -> int:
    seconds = time.monotonic() - watch.started
    if watch.seen:
        for w in watch.seen.values():
            print(f"quiet_mac: window on a physical display from pid {w['pid']} ({w['owner']}) {w['name']!r}", file=sys.stderr)
        return code or 3
    if watch.readings == 0 and seconds > 2:
        print("quiet_mac: the window watch never got a reading, so nothing is known about windows", file=sys.stderr)
        return code or 1
    if watch.blind:
        print("quiet_mac: this session has no window server access, so its commands cannot show a window", file=sys.stderr)
    else:
        print("quiet_mac: no window on a physical display from the command or its children", file=sys.stderr)
    return code


def run_watched(command: list[str], mute: SharedMute) -> int:
    watch = Watch()
    thread = threading.Thread(target=watch.run, daemon=True)
    code = 1
    try:
        watch.child = subprocess.Popen(command, stdin=subprocess.DEVNULL, env={**os.environ, "LUCID_QUIET": "1"})  # noqa: S603 -- the caller's own command, run without a shell
        child = watch.child
        signal.signal(signal.SIGTERM, lambda *_: child.terminate())
        thread.start()
        code = child.wait()
    finally:
        watch.stop.set()
        mute.leave()
        print("quiet_mac: output mute put back unless another wrapped run still holds it", file=sys.stderr)
    return report(watch, code)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not command:
        parser.error("give the command after --")
    try:
        snapshot()
    except (RuntimeError, OSError, ValueError, KeyError) as error:
        print(f"quiet_mac: the window watch does not work here ({error}); not running", file=sys.stderr)
        return 1
    mute = SharedMute()
    try:
        was_muted = mute.enter()
    except (RuntimeError, OSError) as error:
        print(f"quiet_mac: could not mute the output ({error}); not running", file=sys.stderr)
        return 1
    print(f"quiet_mac: output muted (was {'muted' if was_muted else 'not muted'})", file=sys.stderr)
    return run_watched(command, mute)


if __name__ == "__main__":
    sys.exit(main())
