"""Bounded check: every wrangler command in this repository's workflow files names its environment.

Rule: the production deploy's wrangler commands target the top-level (production) environment and
the preview workflow's target env.preview, whatever CLOUDFLARE_ENV the runner carries.
Wrangler takes an explicit --env over CLOUDFLARE_ENV, and --env="" names the top-level environment,
so a command that names its environment cannot be redirected. The bound is every wrangler command
in every workflow file as committed here.
"""

from __future__ import annotations

import re
import shlex
import unittest
from collections.abc import Iterator
from pathlib import Path

# The runners' Python carries PyYAML without its type stubs, and no package is installed for CI.
import yaml  # type: ignore[import-untyped]

WORKFLOWS = sorted((Path(__file__).resolve().parent.parent / ".github" / "workflows").glob("*.y*ml"))
# The environment each workflow's wrangler commands must name; "" is the top-level one.
EXPECTED = {"deploy.yml": "", "preview.yml": "preview"}
WRANGLER = re.compile(r"\bwrangler\s+([^|;&)\n]*)")


def environment(args: list[str]) -> str | None:
    """The environment a wrangler argument list names, or None when it names none."""
    for i, arg in enumerate(args):
        for flag in ("--env", "-e"):
            if arg == flag and i + 1 < len(args):
                return args[i + 1]
            if arg.startswith(flag + "="):
                return arg[len(flag) + 1 :]
    return None


def commands() -> Iterator[tuple[str, str, list[str]]]:
    """Each wrangler command in each workflow step, as the shell would split its arguments."""
    for path in WORKFLOWS:
        jobs = (yaml.safe_load(path.read_text()) or {}).get("jobs") or {}
        for job in jobs.values():
            for step in job.get("steps") or []:
                for match in WRANGLER.finditer(str(step.get("run", ""))):
                    yield path.name, match.group(0).strip(), shlex.split(match.group(1))


class WranglerEnvironmentTest(unittest.TestCase):
    def test_the_deploy_and_preview_workflows_run_wrangler(self) -> None:
        self.assertEqual({name for name, _, _ in commands()}, set(EXPECTED))

    def test_every_wrangler_command_names_its_workflows_environment(self) -> None:
        for name, command, args in commands():
            with self.subTest(f"{name}: {command}"):
                self.assertEqual(environment(args), EXPECTED.get(name))


if __name__ == "__main__":
    unittest.main()
