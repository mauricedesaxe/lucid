"""Lint and format checks for the Swift code under mac/, run by the Mac CI job.

    swift_checks.py tools            check that every tool is installed at its pinned version
    swift_checks.py lint --base SHA  run lazar-lint on mac/; new findings block, inherited ones advise
    swift_checks.py format --base SHA  check the layout of every Swift file the change adds or edits

Nothing here writes to the checkout. A missing or wrong tool fails the step like a finding does,
and its message says it is the tool, not the code.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import typing
from dataclasses import dataclass
from pathlib import Path

SWIFT_ROOT = "mac"
FORMAT_CONFIG = "mac/.swift-format"
LAZAR_LINT_VERSION = "lazar-lint 5a57554eb432a4ade6ec44f50bf560f6263a29a5"
SWIFTLINT_VERSION = "0.65.1"
SWIFT_SYNTAX_BANNER = "lazar-swift-syntax 0.1.0 (swift-syntax 600.0.1)"
SWIFT_FORMAT_VERSION = "6.2.3"
SHA = re.compile(r"[0-9a-f]{40}")
# swift-format reports each layout problem as path:line:column: warning|error: [Rule] message.
FORMAT_FINDING = re.compile(r"^.+:\d+:\d+: (?:warning|error): \[\w+\] ")
# It reports Swift it cannot parse the same way but without a [Rule].
SOURCE_ERROR = re.compile(r"^.+:\d+:\d+: error: (?!\[)")
# A problem of the tool itself names no file position: "<unknown>: error: ..." or a bare "error: ...".
TOOL_ERROR = re.compile(r"^(?:<unknown>: )?error: ")
# lazar-lint's exit codes: 0 clean, 2 blocking findings or failures, 1 could not run, 3 bad arguments.
LINT_EXITS = {
    0: "no new Swift findings",
    2: "new Swift findings or a tool failure block this change",
    1: "lazar-lint could not run",
    3: "lazar-lint rejected its arguments",
}


class ToolError(Exception):
    """A tool is missing, the wrong version or failed to run."""


@dataclass(frozen=True)
class Tools:
    lint: str
    swiftlint: str
    swift_syntax: str
    swift_format: tuple[str, ...]

    @staticmethod
    def from_environment() -> Tools:
        """The installed tools on the Mac runner; each can be pointed elsewhere for a test."""
        home = Path.home()
        swift_tools = home / ".local/opt/lazar-lint/tools/swift/bin"
        return Tools(
            lint=os.environ.get("LAZAR_LINT", str(home / ".local/opt/lazar-lint/bin/lazar-lint")),
            swiftlint=os.environ.get("LAZAR_SWIFTLINT", str(swift_tools / "swiftlint")),
            swift_syntax=os.environ.get("LAZAR_SWIFT_SYNTAX", str(swift_tools / "lazar-swift-syntax")),
            swift_format=(os.environ["SWIFT_FORMAT"],) if "SWIFT_FORMAT" in os.environ else ("xcrun", "swift-format"),
        )


def output_of(name: str, argv: list[str]) -> str:
    try:
        done = subprocess.run(argv, capture_output=True, text=True, check=False)  # noqa: S603 -- no shell
    except OSError as error:
        raise ToolError(f"{name} cannot run from {argv[0]}: {error}") from error
    if done.returncode != 0:
        raise ToolError(f"{name} ({' '.join(argv)}) exited {done.returncode}: {(done.stderr or done.stdout).strip()}")
    return done.stdout.strip()


def expect_version(name: str, argv: list[str], *, want: str) -> None:
    got = output_of(name, argv)
    if got != want:
        raise ToolError(f"{name} is {got!r}, want {want!r}")
    print(f"{name}: {got}")


def check_tools(tools: Tools) -> None:
    """lazar-lint checks the Swift tools only when a Swift file changed, so check them on every run."""
    expect_version("lazar-lint", [tools.lint, "--version"], want=LAZAR_LINT_VERSION)
    expect_version("SwiftLint", [tools.swiftlint, "version"], want=SWIFTLINT_VERSION)
    expect_version("lazar-swift-syntax", [tools.swift_syntax, "--version"], want=SWIFT_SYNTAX_BANNER)
    expect_version("swift-format", [*tools.swift_format, "--version"], want=SWIFT_FORMAT_VERSION)


def checked_base(base: str) -> str:
    if not SHA.fullmatch(base) or set(base) == {"0"}:
        raise ToolError(f"the base {base!r} is not a commit id, so there is nothing to compare against")
    return base


@dataclass(frozen=True)
class Finding:
    check: str
    rule: str
    severity: str
    message: str
    blocking: bool
    file: str = ""
    line: int = 0
    column: int = 0
    origin: str = ""
    reason: str = ""

    def describe(self) -> str:
        where = f"{self.file}:{self.line}:{self.column}" if self.file else "(no file)"
        why = ", ".join(part for part in (self.origin, self.reason) if part)
        return f"{where} {self.check}/{self.rule} {self.severity}: {self.message}" + (f" [{why}]" if why else "")


@dataclass(frozen=True)
class Failure:
    check: str
    message: str
    blocking: bool


Entry = typing.TypeVar("Entry", Finding, Failure)


def typed(kind: type[Entry], item: object) -> Entry:  # noqa: UP047 -- the Mac runner has Python 3.9, before type parameters
    """Build a report entry, refusing a missing field or a value of the wrong type."""
    if not isinstance(item, dict):
        raise TypeError(f"{kind.__name__} entry is {type(item).__name__}, not an object")
    fields = typing.get_type_hints(kind)
    values = {name: value for name, value in item.items() if name in fields}
    for name, value in values.items():
        if type(value) is not fields[name]:
            raise TypeError(f"{kind.__name__}.{name} is {type(value).__name__}, not {fields[name].__name__}")
    return kind(**values)


def entries(raw: object, name: str) -> list[object]:
    if not isinstance(raw, dict):
        raise TypeError(f"the report is {type(raw).__name__}, not an object")
    value = raw[name]
    if not isinstance(value, list):
        raise TypeError(f"{name} is {type(value).__name__}, not a list")
    return value


def read_report(text: str) -> tuple[list[Finding], list[Failure]]:
    """lazar-lint's JSON report; its text form does not say which findings block, so the log uses this."""
    try:
        raw = json.loads(text)
        findings = [typed(Finding, item) for item in entries(raw, "findings")]
        failures = [typed(Failure, item) for item in entries(raw, "failures")]
    except (ValueError, KeyError, TypeError) as error:
        raise ToolError(f"lazar-lint wrote a report this check cannot read: {error}") from error
    return findings, failures


def print_report(findings: list[Finding], failures: list[Failure]) -> bool:
    """Print blocking problems first, then advice; say whether anything blocks."""
    blocking = [finding for finding in findings if finding.blocking]
    advice = [finding for finding in findings if not finding.blocking]
    for failure in failures:
        print(f"{'BLOCKS' if failure.blocking else 'advice'}  tool failure in {failure.check}: {failure.message}")
    for finding in blocking:
        print(f"BLOCKS  {finding.describe()}")
    for finding in advice:
        print(f"advice  {finding.describe()}")
    print(f"{len(blocking)} blocking and {len(advice)} advisory finding(s), {len(failures)} tool failure(s).")
    return bool(blocking) or any(failure.blocking for failure in failures)


def lint(tools: Tools, base: str) -> int:
    argv = [
        tools.lint, "--repo", ".", "--base", checked_base(base), "--swift-root", SWIFT_ROOT,
        "--swiftlint", tools.swiftlint, "--swift-syntax", tools.swift_syntax, "--format", "json",
    ]
    try:
        done = subprocess.run(argv, stdout=subprocess.PIPE, text=True, check=False)  # noqa: S603 -- no shell
    except OSError as error:
        raise ToolError(f"lazar-lint cannot run from {tools.lint}: {error}") from error
    code = done.returncode
    if code in (0, 2):
        blocks = print_report(*read_report(done.stdout))
        if (code == 2) != blocks:
            raise ToolError(f"lazar-lint exited {code}, which its report does not explain")
    elif done.stdout:
        print(done.stdout)
    print(f"lazar-lint exited {code}: {LINT_EXITS.get(code, 'unexpected exit code')}")
    return code


def touched_swift_files(base: str) -> list[str]:
    """Swift files under mac/ that the change adds, edits, renames or turns into a regular file, against the merge base."""
    argv = [
        "git", "diff", "--name-only", "-z", "--diff-filter=ACMRT", f"{checked_base(base)}...HEAD", "--", f"{SWIFT_ROOT}/",
    ]
    done = subprocess.run(argv, capture_output=True, check=False)  # noqa: S603 -- no shell
    if done.returncode != 0:
        raise ToolError(f"git diff exited {done.returncode}: {os.fsdecode(done.stderr).strip()}")
    # Split the raw bytes before decoding: a name need not be UTF-8, and text mode would turn a \r into \n.
    names = (os.fsdecode(name) for name in done.stdout.split(b"\0") if name)
    return sorted(name for name in names if name.endswith(".swift"))


def run_formatter(argv: list[str], stdin: str | None = None) -> subprocess.CompletedProcess[str]:
    try:
        done = subprocess.run(argv, input=os.fsencode(stdin or ""), capture_output=True, check=False)  # noqa: S603 -- no shell
    except OSError as error:
        raise ToolError(f"swift-format cannot run from {argv[0]}: {error}") from error
    # Decode without text mode, whose newline translation would turn a \r in a file name into \n.
    return subprocess.CompletedProcess(argv, done.returncode, os.fsdecode(done.stdout), os.fsdecode(done.stderr))


def check_format_config(tools: Tools) -> None:
    """Load the configuration on an empty input, so a broken one fails even when no Swift file changed."""
    done = run_formatter([*tools.swift_format, "lint", "--strict", "--configuration", FORMAT_CONFIG, "-"], stdin="")
    if done.returncode != 0:
        raise ToolError(f"swift-format cannot use {FORMAT_CONFIG}: {(done.stderr or done.stdout).strip()}")


def check_format(tools: Tools, base: str) -> int:
    check_format_config(tools)
    files = touched_swift_files(base)
    if not files:
        print(f"{FORMAT_CONFIG} loads, and no Swift file under mac/ changed; nothing to format-check.")
        return 0
    print(f"Checking the layout of {len(files)} changed Swift file(s) with {FORMAT_CONFIG}:")
    done = run_formatter([*tools.swift_format, "lint", "--strict", "--configuration", FORMAT_CONFIG, "--", *files])
    return layout_verdict(done)


def layout_verdict(done: subprocess.CompletedProcess[str]) -> int:
    """0 when formatted; 1 for layout, parse or unsorted diagnostics; a tool failure when the tool itself failed."""
    report = (done.stdout + done.stderr).strip()
    if report:
        print(report)
    if done.returncode == 0:
        print("Every changed Swift file is formatted.")
        return 0
    # Only \n ends a diagnostic: str.splitlines would also split a file name holding \r.
    lines = [line for line in report.split("\n") if line.strip()]
    if not lines or done.returncode < 0 or any(TOOL_ERROR.match(line) for line in lines):
        raise ToolError(f"swift-format exited {done.returncode} with an error of its own")
    explain_diagnostics(lines)
    return 1


def explain_diagnostics(lines: list[str]) -> None:
    """Say what to do about a failed run's diagnostics about Swift files."""
    layout = [line for line in lines if FORMAT_FINDING.match(line)]
    source = [line for line in lines if SOURCE_ERROR.match(line)]
    if len(layout) + len(source) < len(lines):
        print("swift-format failed with output this check cannot sort; read its diagnostics above.")
        return
    if source:
        print(f"{len(source)} place(s) where swift-format cannot parse the Swift; fix the code there first.")
    if layout:
        print(
            f"{len(layout)} layout finding(s). Format the changed files with "
            f"`xcrun swift-format format --in-place --configuration {FORMAT_CONFIG} <file>` and commit the result."
        )


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("tools")
    for name in ("lint", "format"):
        commands.add_parser(name).add_argument("--base", required=True)
    args = parser.parse_args(argv)
    tools = Tools.from_environment()
    try:
        if args.command == "tools":
            check_tools(tools)
            return 0
        if args.command == "lint":
            return lint(tools, args.base)
        return check_format(tools, args.base)
    except ToolError as error:
        sys.stdout.flush()
        print(f"Tool failure, not a finding in the code: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
