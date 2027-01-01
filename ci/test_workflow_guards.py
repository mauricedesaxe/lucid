"""Bounded check: no job in this repository's workflow files can run for anyone but the owner.

Rule: a job runs only when the owner's account (mauricedesaxe) started the run, whoever re-runs it,
and, whatever the event, never for a pull request whose branch lives in a fork.
This covers the workflow files as committed here. A fork's pull request runs the fork's own copy,
which can drop the guard; GitHub's approval hold for outside contributors is what stops those runs,
and approving one runs the fork's code on the owner's machines.
Every job's `if` is evaluated for every combination of event, actor, re-running actor, pull request
head repository, job outputs and status functions in the bound below.
"""

from __future__ import annotations

import itertools
import re
import unittest
from collections.abc import Callable, Iterator
from dataclasses import dataclass
from pathlib import Path

# The runners' Python carries PyYAML without its type stubs, and no package is installed for CI.
import yaml  # type: ignore[import-untyped]

OWNER = "mauricedesaxe"
REPO = "mauricedesaxe/lucid"
WORKFLOWS = sorted((Path(__file__).resolve().parent.parent / ".github" / "workflows").glob("*.y*ml"))
ALLOWED_EVENTS = {"pull_request", "push", "workflow_dispatch"}
ACTORS = (OWNER, "MauriceDeSaxe", "someone-else", "github-actions[bot]", "dependabot[bot]", "")
EVENTS = ("pull_request", "push", "workflow_dispatch", "pull_request_target", "schedule", "workflow_run")
HEADS = (REPO, "someone-else/lucid", "mauricedesaxe/lucid-fork", None)
STATUS = ("success", "always", "failure", "cancelled")
TOKEN = re.compile(r"\s*(?:(?P<str>'(?:[^']|'')*')|(?P<op>==|!=|&&|\|\||!|\(|\))|(?P<name>[A-Za-z_][\w.\-]*(?:\(\))?))")

Value = str | bool | None
Context = dict[str, Value]


def tokens(expr: str) -> list[tuple[str, str]]:
    out: list[tuple[str, str]] = []
    pos = 0
    expr = expr.strip()
    while pos < len(expr):
        match = TOKEN.match(expr, pos)
        if not match or match.lastgroup is None:
            raise ValueError(f"cannot read {expr[pos:]!r} in {expr!r}")
        out.append((match.lastgroup, match.group(match.lastgroup)))
        pos = match.end()
    return out


def fold(value: Value) -> Value:
    return value.lower() if isinstance(value, str) else value


class Evaluator:
    """GitHub expressions with the operators the workflows use; strings compare ignoring case."""

    def __init__(self, expr: str, context: Context) -> None:
        self.toks = tokens(expr)
        self.i = 0
        self.context = context

    def run(self) -> bool:
        value = self.either()
        if self.i != len(self.toks):
            raise ValueError(f"unread tokens {self.toks[self.i:]}")
        return bool(value)

    def peek(self) -> str | None:
        return self.toks[self.i][1] if self.i < len(self.toks) else None

    def take(self, expected: str | None = None) -> tuple[str, str]:
        tok = self.toks[self.i]
        if expected is not None and tok[1] != expected:
            raise ValueError(f"expected {expected}, got {tok}")
        self.i += 1
        return tok

    def chain(self, operator: str, operand: Callable[[], Value]) -> Value:
        # GitHub's && and || return one of their operands, as JavaScript's do.
        left = operand()
        while self.peek() == operator:
            self.take()
            right = operand()
            left = (right if left else left) if operator == "&&" else (left if left else right)
        return left

    def either(self) -> Value:
        return self.chain("||", self.both)

    def both(self) -> Value:
        return self.chain("&&", self.compare)

    def compare(self) -> Value:
        left = self.unary()
        while self.peek() in ("==", "!="):
            operator = self.take()[1]
            same = fold(left) == fold(self.unary())
            left = same if operator == "==" else not same
        return left

    def unary(self) -> Value:
        if self.peek() == "!":
            self.take()
            return not self.unary()
        if self.peek() == "(":
            self.take()
            value = self.either()
            self.take(")")
            return value
        kind, text = self.take()
        if kind == "str":
            return text[1:-1].replace("''", "'")
        if kind == "name":
            if text not in self.context:
                raise KeyError(f"the bound does not cover {text}")
            return self.context[text]
        raise ValueError(f"unexpected {text}")


@dataclass(frozen=True)
class Job:
    condition: str
    labels: tuple[str, ...]
    outputs: tuple[str, ...]


@dataclass(frozen=True)
class Workflow:
    triggers: frozenset[str]
    jobs: dict[str, Job]

    def output_names(self) -> list[str]:
        return [f"needs.{job_id}.outputs.{name}" for job_id, job in self.jobs.items() for name in job.outputs]


def keys(value: object) -> tuple[str, ...]:
    if isinstance(value, dict):
        return tuple(str(key) for key in value)
    if isinstance(value, list):
        return tuple(str(item) for item in value)
    return (str(value),) if value else ()


def parse_job(raw: object) -> Job:
    fields = raw if isinstance(raw, dict) else {}
    cond = str(fields.get("if", "true")).strip()
    if cond.startswith("${{") and cond.endswith("}}"):
        cond = cond[3:-2]
    runs_on = fields.get("runs-on")
    # A label list keeps its order; a bare string becomes no list, which the runner test rejects.
    labels = tuple(str(label) for label in runs_on) if isinstance(runs_on, list) else ()
    return Job(cond, labels, keys(fields.get("outputs")))


def parse_workflow(text: str) -> Workflow:
    raw = yaml.safe_load(text)
    fields = raw if isinstance(raw, dict) else {}
    # YAML 1.1 reads a bare `on` key as True.
    on = fields["on"] if "on" in fields else fields.get(True)
    jobs = fields.get("jobs")
    return Workflow(
        frozenset(keys(on)),
        {str(job_id): parse_job(job) for job_id, job in (jobs.items() if isinstance(jobs, dict) else ())},
    )


def contexts(workflow: Workflow) -> Iterator[Context]:
    outputs = workflow.output_names()
    for event, actor, rerunner, head in itertools.product(EVENTS, ACTORS, ACTORS, HEADS):
        for outs in itertools.product(("true", "false", ""), repeat=len(outputs)):
            for status in STATUS:
                context: Context = {
                    "github.event_name": event,
                    "github.actor": actor,
                    "github.triggering_actor": rerunner,
                    "github.repository": REPO,
                    "github.event.pull_request.head.repo.full_name": head,
                    "true": True,
                }
                context.update({f"{name}()": name in (status, "always") for name in STATUS})
                context.update(zip(outputs, outs, strict=True))
                yield context


def owner_started(context: Context) -> bool:
    """The rule, written from the owner's words rather than from the workflows."""
    return (
        str(context["github.actor"]).lower() == OWNER
        and str(context["github.triggering_actor"]).lower() == OWNER
        and context["github.event.pull_request.head.repo.full_name"] in (None, REPO)
    )


def workflows() -> Iterator[tuple[str, Workflow]]:
    for path in WORKFLOWS:
        yield path.name, parse_workflow(path.read_text())


class WorkflowGuardTest(unittest.TestCase):
    def test_there_are_workflows_to_check(self) -> None:
        self.assertTrue(WORKFLOWS)

    def test_no_workflow_listens_to_events_that_run_outside_code(self) -> None:
        for name, workflow in workflows():
            with self.subTest(name):
                self.assertLessEqual(workflow.triggers, ALLOWED_EVENTS)

    def test_every_job_runs_on_a_lucid_self_hosted_runner(self) -> None:
        for name, workflow in workflows():
            for job_id, job in workflow.jobs.items():
                with self.subTest(f"{name}:{job_id}"):
                    self.assertEqual(job.labels[:1], ("self-hosted",))
                    self.assertTrue({"lucid-linux", "lucid-macos"} & set(job.labels))

    def test_no_job_runs_for_anyone_but_the_owner(self) -> None:
        """Every case in the bound; a job that runs must be one the owner started."""
        for name, workflow in workflows():
            for job_id, job in workflow.jobs.items():
                ran = [c for c in contexts(workflow) if Evaluator(job.condition, c).run()]
                with self.subTest(f"{name}:{job_id}"):
                    intruders = [c for c in ran if not owner_started(c)]
                    self.assertEqual(intruders[:1], [], f"{name}:{job_id} runs for someone else")
                    self.assertTrue(ran, "the guard never lets the owner run this job")

    def test_the_owner_can_start_each_workflow(self) -> None:
        for name, workflow in workflows():
            first = next(iter(workflow.jobs.values())).condition
            for event in workflow.triggers:
                head = REPO if event == "pull_request" else None
                runs = [
                    Evaluator(first, c).run() for c in contexts(workflow)
                    if (c["github.event_name"], c["github.actor"], c["github.triggering_actor"],
                        c["github.event.pull_request.head.repo.full_name"]) == (event, OWNER, OWNER, head)
                ]
                with self.subTest(f"{name}:{event}"):
                    self.assertTrue(any(runs))


if __name__ == "__main__":
    unittest.main()
