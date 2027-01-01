"""The Mac job's Swift checks fail on a missing or wrong tool and pass the formatter only the Swift files a change touched.

Stand-in tools replace lazar-lint, SwiftLint, lazar-swift-syntax and swift-format, so this runs on any
runner; the real tools are exercised by the Mac job itself.
"""

from __future__ import annotations

import contextlib
import io
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import swift_checks

GIT = shutil.which("git") or "git"
# The runner's own Git settings, such as commit signing, must not reach these throwaway repositories.
ISOLATED_GIT = {
    "GIT_CONFIG_GLOBAL": os.devnull,
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_AUTHOR_NAME": "Test",
    "GIT_AUTHOR_EMAIL": "test@example.com",
    "GIT_COMMITTER_NAME": "Test",
    "GIT_COMMITTER_EMAIL": "test@example.com",
}


def git(repo: Path, *args: str) -> str:
    env = {**os.environ, **ISOLATED_GIT}
    done = subprocess.run(  # noqa: S603 -- the test's own fixed arguments
        [GIT, "-C", str(repo), *args], capture_output=True, text=True, check=True, env=env
    )
    return done.stdout.strip()


class StandInTools(unittest.TestCase):
    def setUp(self) -> None:
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.dir = Path(scratch.name)
        self.bin = self.dir / "tool bin"  # a space, as in a macOS Application Support path
        self.bin.mkdir()
        self.env = {
            # The rollout's exact builds, written out here rather than read from the module under test.
            "LAZAR_LINT": self.stand_in("lazar-lint", 'echo "lazar-lint cdef64e3a680d282a2071a74e00d567c261c48b9"'),
            "LAZAR_SWIFTLINT": self.stand_in("swiftlint", 'echo "0.65.1"'),
            "LAZAR_SWIFT_SYNTAX": self.stand_in("swift-syntax", 'echo "lazar-swift-syntax 0.1.0 (swift-syntax 600.0.1)"'),
            "SWIFT_FORMAT": self.stand_in("swift-format", 'echo "6.2.3"'),
        }

    def stand_in(self, name: str, script: str) -> str:
        path = self.bin / name
        path.write_text(f"#!/bin/sh\n{script}\n")
        path.chmod(0o755)
        return str(path)

    def run_checks(self, *argv: str, **env: str) -> tuple[int, str]:
        out = io.StringIO()
        with mock.patch.dict(os.environ, {**self.env, **env}), contextlib.redirect_stdout(out), \
                contextlib.redirect_stderr(out):
            code = swift_checks.main(list(argv))
        return code, out.getvalue()


class SwiftChecksTest(StandInTools):
    def test_pinned_tools_pass(self) -> None:
        self.assertEqual(self.run_checks("tools")[0], 0)

    def test_a_missing_or_wrong_tool_fails(self) -> None:
        cases = {
            "missing SwiftLint": ("SwiftLint", {"LAZAR_SWIFTLINT": str(self.bin / "absent")}),
            "wrong SwiftLint": ("SwiftLint", {"LAZAR_SWIFTLINT": self.stand_in("old-swiftlint", "echo 0.57.0")}),
            "missing companion": ("lazar-swift-syntax", {"LAZAR_SWIFT_SYNTAX": str(self.bin / "absent")}),
            "broken companion": ("lazar-swift-syntax", {"LAZAR_SWIFT_SYNTAX": self.stand_in("crash", "exit 6")}),
            "missing lazar-lint": ("lazar-lint", {"LAZAR_LINT": str(self.bin / "absent")}),
            "other lazar-lint build": ("lazar-lint", {"LAZAR_LINT": self.stand_in("old-lint", 'echo "lazar-lint abd2e1d"')}),
            "missing swift-format": ("swift-format", {"SWIFT_FORMAT": str(self.bin / "absent")}),
            "wrong swift-format": ("swift-format", {"SWIFT_FORMAT": self.stand_in("old-format", "echo 5.10")}),
        }
        for case, (tool, env) in cases.items():
            with self.subTest(case):
                code, out = self.run_checks("tools", **env)
                self.assertEqual(code, 1)
                self.assertIn(f"Tool failure, not a finding in the code: {tool} ", out)

    def lint_reporting(self, name: str, report: str, *, exit_code: int) -> str:
        (self.dir / f"{name}.json").write_text(report)
        return self.stand_in(name, f'cat "{self.dir}/{name}.json"; exit {exit_code}')

    def test_lint_passes_on_lazar_lints_exit_code(self) -> None:
        clean = '{"findings": [], "failures": []}'
        blocked = '{"findings": [], "failures": [{"check": "swiftlint", "message": "missing", "blocking": true}]}'
        for exit_code, report in ((0, clean), (2, blocked), (1, ""), (3, "")):
            with self.subTest(exit_code):
                lint = self.lint_reporting(f"lint-{exit_code}", report, exit_code=exit_code)
                code, out = self.run_checks("lint", "--base", "a" * 40, LAZAR_LINT=lint)
                self.assertEqual(code, exit_code)
                self.assertIn(f"lazar-lint exited {exit_code}", out)

    def test_lint_marks_only_new_findings_as_blocking(self) -> None:
        finding = (
            '{{"check": "swiftlint", "rule": "force_cast", "file": "mac/A.swift", "line": {line}, "column": 5, '
            '"severity": "error", "origin": "{origin}", "message": "Force casts should be avoided", "blocking": {blocks}}}'
        )
        inherited = finding.format(line=3, origin="pre-existing", blocks="false")
        introduced = finding.format(line=9, origin="introduced", blocks="true")
        report = f'{{"findings": [{inherited}, {introduced}], "failures": []}}'
        code, out = self.run_checks("lint", "--base", "a" * 40, LAZAR_LINT=self.lint_reporting("lint", report, exit_code=2))
        self.assertEqual(code, 2)
        self.assertIn("BLOCKS  mac/A.swift:9:5 swiftlint/force_cast error", out)
        self.assertIn("advice  mac/A.swift:3:5 swiftlint/force_cast error", out)

    def test_an_unreadable_or_unexplained_report_is_a_tool_failure(self) -> None:
        ok = '"check": "swiftlint", "rule": "force_cast", "severity": "error", "message": "m"'
        cases = {
            "not JSON": ("findings: none", 0),
            "clean report but exit 2": ('{"findings": [], "failures": []}', 2),
            "report is a list": ("[]", 0),
            "findings is an object": ('{"findings": {}, "failures": []}', 0),
            "failures is an object": ('{"findings": [], "failures": {}}', 0),
            "finding is not an object": ('{"findings": [1], "failures": []}', 0),
            "blocking is a string": ('{"findings": [{' + ok + ', "blocking": "true"}], "failures": []}', 2),
            "finding lacks blocking": ('{"findings": [{' + ok + '}], "failures": []}', 0),
            "line is a string": ('{"findings": [{' + ok + ', "blocking": false, "line": "3"}], "failures": []}', 0),
        }
        for case, (report, exit_code) in cases.items():
            with self.subTest(case):
                lint = self.lint_reporting("odd-lint", report, exit_code=exit_code)
                code, out = self.run_checks("lint", "--base", "a" * 40, LAZAR_LINT=lint)
                self.assertEqual(code, 1)
                self.assertIn("Tool failure", out)

    def test_lint_runs_only_the_swift_checks_on_mac(self) -> None:
        lint = self.stand_in("lint-args", f'printf "%s\\n" "$@" > "{self.dir}/args"; echo \'{{"findings": [], "failures": []}}\'')
        self.run_checks("lint", "--base", "b" * 40, LAZAR_LINT=lint)
        args = (self.dir / "args").read_text().splitlines()
        self.assertEqual(args[args.index("--swift-root") + 1], "mac")
        self.assertEqual(args[args.index("--base") + 1], "b" * 40)

    def test_lint_without_a_base_commit_fails(self) -> None:
        clean = self.lint_reporting("clean-lint", '{"findings": [], "failures": []}', exit_code=0)
        for base in ("", "0" * 40, "main"):
            with self.subTest(base=base):
                code, out = self.run_checks("lint", "--base", base, LAZAR_LINT=clean)
                self.assertEqual(code, 1)
                self.assertIn("is not a commit id", out)


class FormatTest(StandInTools):
    """A repository where main has a dirty file and the change adds, edits, renames, retypes and deletes others."""

    def setUp(self) -> None:
        super().setUp()
        repo = self.dir / "repo"
        (repo / "mac" / "App Folder").mkdir(parents=True)
        (repo / "worker").mkdir()
        git(repo.parent, "init", "-q", str(repo))
        for name in ("untouched dirty.swift", "edited.swift", "moved.swift", "deleted.swift"):
            (repo / "mac" / name).write_text(f"// {name}\n")
        (repo / "mac" / "link.swift").symlink_to("edited.swift")
        git(repo, "add", ".")
        git(repo, "commit", "-qm", "base")
        self.base = git(repo, "rev-parse", "HEAD")
        (repo / "mac" / "edited.swift").write_text("let x = 1\n")
        (repo / "mac" / "App Folder" / "added file.swift").write_text("let y = 2\n")
        (repo / "mac" / "\u00c9cran.swift").write_text("let z = 3\n")
        (repo / "mac" / "car\rriage.swift").write_text("let v = 5\n")
        (repo / "mac" / "link.swift").unlink()
        (repo / "mac" / "link.swift").write_text("let w = 4\n")
        (repo / "worker" / "index.ts").write_text("export {}\n")
        git(repo, "mv", "mac/moved.swift", "mac/renamed.swift")
        git(repo, "rm", "-q", "mac/deleted.swift")
        git(repo, "add", ".")
        git(repo, "commit", "-qm", "change")
        self.repo = repo
        self.args = self.dir / "format-args"

    def run_format(self, files: str, *, config: str = "exit 0", base: str = "") -> tuple[int, str]:
        """files is the stand-in formatter's script for the changed files, config for the configuration check."""
        script = f'case "$*" in *" -") {config} ;; *) printf "%s\\0" "$@" > "{self.args}"; {files} ;; esac'
        cwd = Path.cwd()
        os.chdir(self.repo)
        try:
            return self.run_checks("format", "--base", base or self.base, SWIFT_FORMAT=self.stand_in("fmt", script))
        finally:
            os.chdir(cwd)

    def test_passes_exactly_the_changed_swift_files(self) -> None:
        code, _ = self.run_format("exit 0")
        self.assertEqual(code, 0)
        args = os.fsdecode(self.args.read_bytes()).split("\0")[:-1]
        self.assertEqual(args[:4], ["lint", "--strict", "--configuration", "mac/.swift-format"])
        files = args[args.index("--") + 1:]
        self.assertEqual(files, [
            "mac/App Folder/added file.swift", "mac/car\rriage.swift", "mac/edited.swift", "mac/link.swift",
            "mac/renamed.swift", "mac/\u00c9cran.swift",
        ])

    def test_a_layout_finding_fails_with_its_line(self) -> None:
        code, out = self.run_format('echo "mac/edited.swift:1:1: warning: [Indentation] indent by 4 spaces" >&2; exit 1')
        self.assertEqual(code, 1)
        self.assertIn("mac/edited.swift:1:1", out)
        self.assertIn("layout finding", out)
        self.assertNotIn("Tool failure", out)

    def test_swift_it_cannot_parse_fails_as_a_problem_in_the_code(self) -> None:
        code, out = self.run_format('echo "/abs/mac/edited.swift:1:8: error: expected \\")\\" to end parameter clause" >&2; exit 1')
        self.assertEqual(code, 1)
        self.assertIn("mac/edited.swift:1:8", out)
        self.assertIn("cannot parse the Swift", out)
        self.assertNotIn("Tool failure", out)

    def test_a_diagnostic_naming_an_unusual_file_stays_red_without_blaming_the_tool(self) -> None:
        cases = {
            "carriage return, still a layout finding": ("mac/car\rriage.swift:1:1: warning: [Indentation] x", "layout finding"),
            "newline, cannot be sorted": ("mac/new\nline.swift:1:1: warning: [Indentation] x", "cannot sort"),
        }
        for case, (line, verdict) in cases.items():
            with self.subTest(case):
                code, out = self.run_format(f"printf '%s\\n' '{line}' >&2; exit 1")
                self.assertEqual(code, 1)
                self.assertIn(verdict, out)
                self.assertNotIn("Tool failure", out)

    def test_a_formatter_failure_is_a_tool_failure(self) -> None:
        cases = {
            "error without findings": 'echo "error: cannot read" >&2; exit 1',
            "error beside a finding": (
                'echo "mac/edited.swift:1:1: warning: [Indentation] indent by 4 spaces" >&2; '
                'echo "<unknown>: error: Unable to open mac/link.swift: file is not readable" >&2; exit 1'
            ),
            "error beside a parse error": (
                'echo "mac/edited.swift:1:8: error: expected value" >&2; '
                'echo "<unknown>: error: Unable to open mac/link.swift: file is not readable" >&2; exit 1'
            ),
            "crash": "kill -9 $$",
        }
        for case, script in cases.items():
            with self.subTest(case):
                code, out = self.run_format(script)
                self.assertEqual(code, 1)
                self.assertIn("Tool failure", out)

    def test_a_broken_configuration_fails_even_without_a_swift_change(self) -> None:
        head = git(self.repo, "rev-parse", "HEAD")
        broken = 'echo "error: Unable to read configuration" >&2; exit 1'
        for base in (self.base, head):
            with self.subTest(changed_files=base == self.base):
                code, out = self.run_format("exit 0", config=broken, base=base)
                self.assertEqual(code, 1)
                self.assertIn("cannot use mac/.swift-format", out)
        self.assertEqual(self.run_format("exit 0", base=head)[0], 0)


if __name__ == "__main__":
    unittest.main()
