"""Delete old files from the Lucid Linux runners' own work and temp folders, and from nothing else.

Each runner folder is named explicitly and must hold the runner's `.runner` file. Only these
folders inside it are cleaned: `_work/_temp` and `_diag`. The
shared `/tmp` is never touched. Symlinks are removed as links and never followed.
"""

from __future__ import annotations

import argparse
import os
import shutil
import sys
import time
from pathlib import Path

CLEANED = ("_work/_temp", "_diag")
DEFAULT_MAX_AGE_DAYS = 3.0


def runner_root(value: str) -> Path:
    """The runner folder, refused unless it is an absolute folder holding a runner's `.runner` file."""
    path = Path(value)
    if not path.is_absolute() or path.is_symlink() or not (path / ".runner").is_file():
        raise ValueError(f"{value} is not a runner folder (no absolute path with a .runner file)")
    return path


def newest_mtime(path: Path) -> float:
    newest = path.lstat().st_mtime
    if path.is_dir() and not path.is_symlink():
        for dirpath, dirnames, filenames in os.walk(path):
            for name in (*dirnames, *filenames):
                newest = max(newest, os.lstat(os.path.join(dirpath, name)).st_mtime)
    return newest


def job_running(root: Path, proc: Path = Path("/proc")) -> bool:
    """True while a runner worker process of this runner folder is alive."""
    for entry in proc.glob("[0-9]*"):
        try:
            cmdline = (entry / "cmdline").read_bytes().decode(errors="replace")
            cwd = os.readlink(entry / "cwd")
        except OSError:
            continue
        if "Runner.Worker" in cmdline and Path(cwd).is_relative_to(root):
            return True
    return False


def remove(entry: Path) -> bool:
    try:
        if entry.is_dir() and not entry.is_symlink():
            shutil.rmtree(entry)
        else:
            entry.unlink()
    except OSError as error:
        print(f"could not remove {entry}: {error}", file=sys.stderr)
        return False
    return True


def clean(root: Path, max_age_days: float, *, now: float, proc: Path = Path("/proc")) -> list[Path]:
    """Remove top-level entries of the cleaned folders whose whole tree is older than the limit."""
    if job_running(root, proc):
        return []
    cutoff = now - max_age_days * 86400
    removed: list[Path] = []
    for relative in CLEANED:
        folder = root / relative
        if folder.is_symlink() or not folder.is_dir():
            continue
        for entry in folder.iterdir():
            try:
                if newest_mtime(entry) >= cutoff:
                    continue
            except OSError:
                continue
            if not remove(entry):
                continue
            removed.append(entry)
    return removed


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runners", nargs="+", help="runner folders, each holding a .runner file")
    parser.add_argument("--max-age-days", type=float, default=DEFAULT_MAX_AGE_DAYS)
    args = parser.parse_args(argv)
    try:
        roots = [runner_root(value) for value in args.runners]
    except ValueError as error:
        print(error, file=sys.stderr)
        return 2
    for root in roots:
        for path in clean(root, args.max_age_days, now=time.time()):
            print(f"removed {path}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
