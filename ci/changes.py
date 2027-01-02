"""Print which Lucid CI jobs a change touches, as name=true|false lines for GITHUB_OUTPUT."""

from __future__ import annotations

import argparse
import fnmatch
import os
import re
import shutil
import subprocess
import sys

# Each job and the paths that reach it. A path matching nothing reaches no job.
JOBS: dict[str, tuple[str, ...]] = {
    "ci": (".github/*", "ci/*"),
    "docs": ("docs/*", "LICENSE", "*.md"),
    # LucidKit's tests decode the example in the annotations format document; the job runs swift_checks.py first.
    "mac": ("mac/*", "docs/annotations.md", "ci/swift_checks.py", "ci/quiet_mac.py"),
    "worker": ("worker/*",),
}
# A change to what chooses or defines the jobs can break any of them, so it runs them all.
RUNS_ALL = (".github/workflows/ci.yml", "ci/changes.py")
SHA = re.compile(r"[0-9a-f]{40}")


def touched(paths: list[str]) -> dict[str, bool]:
    if any(path in RUNS_ALL for path in paths):
        return dict.fromkeys(JOBS, True)
    return {
        job: any(fnmatch.fnmatchcase(path, pattern) for path in paths for pattern in patterns)
        for job, patterns in JOBS.items()
    }


def changed_paths(base: str, head: str) -> list[str] | None:
    """The paths changed between base and head, or None when the range cannot be read."""
    git = shutil.which("git")
    if git is None or not SHA.fullmatch(base) or set(base) == {"0"} or not SHA.fullmatch(head):
        return None
    result = subprocess.run(  # noqa: S603 -- both commits are checked as 40-digit ids above
        # -z prints each path raw; without it Git quotes a name such as mac/Écran.swift, which no pattern matches.
        [git, "diff", "--name-only", "-z", f"{base}...{head}"],
        capture_output=True,
        check=False,
    )
    if result.returncode != 0:
        return None
    # Split the raw bytes before decoding: a name need not be UTF-8, and text mode would turn a \r into \n.
    return [os.fsdecode(path) for path in result.stdout.split(b"\0") if path]


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", default="")
    parser.add_argument("--head", required=True)
    args = parser.parse_args(argv)
    paths = changed_paths(args.base, args.head)
    # An unreadable range, such as a new branch's first push, runs every job rather than none.
    jobs = dict.fromkeys(JOBS, True) if paths is None else touched(paths)
    for job, runs in jobs.items():
        print(f"{job}={'true' if runs else 'false'}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
