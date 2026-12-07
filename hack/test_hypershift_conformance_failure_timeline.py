#!/usr/bin/env python3
"""Offline fixtures for the conformance failure-timeline projection.

Run with: python3 hack/test_hypershift_conformance_failure_timeline.py

The shell under test is the block delimited by the
"BEGIN/END conformance-failure-timeline" markers inside the inline commands of
ci-operator/step-registry/hypershift/conformance/hypershift-conformance-chain.yaml,
so these fixtures exercise the shipped code rather than a copy of it.

The projection reads the E2ETest intervals that openshift-tests writes to
${ARTIFACT_DIR}/junit/e2e-events_<stamp>.json and republishes an allowlisted
subset of them. Fixtures below cover full, partial, capped, missing and
unparseable inputs, assert that only allowlisted keys reach the artifact, and
assert that the helper always reports success so the suite exit code is
unchanged.
"""

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

import yaml


REPOSITORY = Path(__file__).resolve().parents[1]
CHAIN = REPOSITORY / "ci-operator/step-registry/hypershift/conformance/hypershift-conformance-chain.yaml"
WORKFLOW = REPOSITORY / "ci-operator/step-registry/rosa/aws/hcp/conformance/rosa-aws-hcp-conformance-workflow.yaml"
BEGIN = "# BEGIN conformance-failure-timeline"
END = "# END conformance-failure-timeline"

TOP_LEVEL_KEYS = {
    "schemaVersion", "coverage", "reason", "truncated", "maxEntries",
    "counts", "window", "tests",
}
ENTRY_KEYS = {"name", "outcome", "start", "end"}
COUNT_KEYS = {
    "e2eTestIntervalsScanned", "unparsableIntervals", "nonPassingObserved",
    "emitted", "droppedInvalid", "omittedByCap",
}

# Strings that must never reach the artifact: free-text message fields, node
# identities and anything credential shaped.
SENTINELS = [
    "FIXTURE_SECRET_DO_NOT_PRINT",
    "fixture-worker-node-a1b2c3",
    "e2e test finished As",
    "fixture free text cause",
]


def conformance_step():
    chain = yaml.safe_load(CHAIN.read_text(encoding="utf-8"))
    steps = chain["chain"]["steps"]
    matches = [step for step in steps if step.get("as") == "conformance-tests"]
    if len(matches) != 1:
        raise AssertionError("expected exactly one conformance-tests step in the chain")
    return matches[0]


def timeline_snippet():
    """Return the shell between the failure-timeline markers, verbatim."""
    commands = conformance_step()["commands"]
    begin = commands.index(BEGIN)
    end = commands.index(END)
    if begin > end:
        raise AssertionError("failure-timeline markers are out of order")
    return commands[begin:end + len(END)]


def call_site():
    """Return the chain's own guarded invocation, dedented to column zero."""
    lines = conformance_step()["commands"].splitlines()
    starts = [index for index, line in enumerate(lines)
              if line.strip().startswith('if [[ "${PUBLISH_FAILURE_TIMELINE')]
    if len(starts) != 1:
        raise AssertionError("expected exactly one failure-timeline invocation")
    begin = starts[0]
    end = next(index for index in range(begin, len(lines)) if lines[index].strip() == "fi")
    indent = len(lines[begin]) - len(lines[begin].lstrip())
    return "\n".join(line[indent:] for line in lines[begin:end + 1]) + "\n"


def interval(name, outcome, start, end, **overrides):
    """Build one serialized monitor interval in the openshift-tests shape."""
    item = {
        "level": "Error",
        "source": "E2ETest",
        "display": True,
        "locator": {
            "type": "E2ETest",
            "keys": {"e2e-test": name, "node": "fixture-worker-node-a1b2c3"},
        },
        "message": {
            "reason": "",
            "cause": "fixture free text cause",
            "humanMessage": f'e2e test finished As "{outcome}" FIXTURE_SECRET_DO_NOT_PRINT',
            "annotations": {"status": outcome, "duration": "1s"},
        },
        "from": start,
        "to": end,
    }
    item.update(overrides)
    return item


def started(name, stamp):
    """A point interval openshift-tests records when a test starts."""
    item = interval(name, "ignored", stamp, stamp)
    item["message"] = {
        "reason": "E2ETestStarted", "cause": "", "humanMessage": "started",
        "annotations": {"reason": "E2ETestStarted"},
    }
    return item


class TimelineFixture(unittest.TestCase):
    """Shared scratch directory, shipped-snippet runner and artifact assertions."""

    def setUp(self):
        self.directory = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.directory)
        self.junit = self.directory / "junit"
        self.junit.mkdir()
        self.artifact = self.directory / "conformance-failure-timeline.json"
        self.snippet = self.directory / "snippet.sh"
        self.snippet.write_text(timeline_snippet() + "\n", encoding="utf-8")

    def write_source(self, items, name="e2e-events_20250610-120000.json"):
        (self.junit / name).write_text(json.dumps({"items": items}), encoding="utf-8")

    def restricted_path(self, without):
        """A PATH holding only the tools the projection uses, minus one."""
        tools = ["dirname", "jq", "mkdir", "mv", "rm", "timeout", "wc"]
        self.assertIsNotNone(shutil.which(without), f"{without} is not on PATH to begin with")
        directory = self.directory / f"bin-without-{without}"
        directory.mkdir()
        for tool in tools:
            located = shutil.which(tool)
            if tool == without or located is None:
                continue
            (directory / tool).symlink_to(located)
        return str(directory)

    def run_snippet(self, body, path=None, **environment):
        """Run shell against the shipped snippet, under tracing as the step does."""
        script = f'set -x\nsource "{self.snippet}"\n{body}'
        if path is not None:
            script = f'export PATH="{path}"\n' + script
        completed = subprocess.run(
            ["bash", "-c", script], check=False, capture_output=True, text=True,
            env={**os.environ, **environment})
        return completed

    def publish(self, path=None, **environment):
        body = f'publish_failure_timeline "{self.junit}" "{self.artifact}"\n'
        completed = self.run_snippet(body, path=path, **environment)
        # The projection is diagnostic: it must never report failure, because
        # the caller reuses the suite exit code immediately afterwards.
        self.assertEqual(completed.returncode, 0, completed.stderr)
        raw = self.artifact.read_text(encoding="utf-8")
        # The step runs with tracing on, so neither the artifact nor the build
        # log may carry free text from the intervals file.
        for sentinel in SENTINELS:
            self.assertNotIn(sentinel, raw)
            self.assertNotIn(sentinel, completed.stdout)
            self.assertNotIn(sentinel, completed.stderr)
        document = json.loads(raw)
        self.assertEqual(document["schemaVersion"], 1)
        self.assertEqual(set(document), TOP_LEVEL_KEYS)
        self.assertEqual(set(document["counts"]), COUNT_KEYS)
        self.assertEqual(set(document["window"]), {"start", "end"})
        for entry in document["tests"]:
            self.assertEqual(set(entry), ENTRY_KEYS)
        return document


class FailureTimelineProjectionTests(TimelineFixture):
    """What the projection writes for full, partial, capped and broken inputs."""

    def test_full_input_projects_every_non_passing_case(self):
        self.write_source([
            # Start markers carry no status and must not widen the window.
            started("[sig-arch] alpha", "2025-06-10T11:59:00Z"),
            interval("[sig-arch] alpha", "Passed", "2025-06-10T12:00:00Z", "2025-06-10T12:00:30Z"),
            interval("[sig-network] bravo", "Failed", "2025-06-10T12:01:00Z", "2025-06-10T12:02:00Z"),
            interval("[sig-storage] charlie", "Flaked", "2025-06-10T12:03:00Z", "2025-06-10T12:03:10Z"),
            interval("[sig-node] delta", "DidNotFinish", "2025-06-10T12:04:00Z", "2025-06-10T12:40:00Z"),
            interval("[sig-apps] echo", "Skipped", "2025-06-10T12:05:00Z", "2025-06-10T12:05:01Z"),
        ])
        document = self.publish()
        self.assertEqual(document["coverage"], "full")
        self.assertEqual(document["reason"], "complete")
        self.assertFalse(document["truncated"])
        self.assertEqual(document["maxEntries"], 200)
        self.assertEqual(document["counts"]["e2eTestIntervalsScanned"], 6)
        self.assertEqual(document["counts"]["unparsableIntervals"], 0)
        self.assertEqual(document["counts"]["nonPassingObserved"], 3)
        self.assertEqual(document["counts"]["emitted"], 3)
        self.assertEqual(document["counts"]["droppedInvalid"], 0)
        self.assertEqual(document["counts"]["omittedByCap"], 0)
        self.assertEqual(
            [entry["name"] for entry in document["tests"]],
            ["[sig-network] bravo", "[sig-storage] charlie", "[sig-node] delta"])
        self.assertEqual(
            [entry["outcome"] for entry in document["tests"]],
            ["Failed", "Flaked", "DidNotFinish"])
        self.assertEqual(document["tests"][0]["start"], "2025-06-10T12:01:00Z")
        self.assertEqual(document["tests"][0]["end"], "2025-06-10T12:02:00Z")
        # The window spans every finished case, so the failures can be placed
        # against the node timeline even when the suite itself is truncated.
        self.assertEqual(document["window"]["start"], "2025-06-10T12:00:00Z")
        self.assertEqual(document["window"]["end"], "2025-06-10T12:40:00Z")

    def test_partial_input_drops_unusable_entries_and_says_so(self):
        broken = [
            interval("[sig-network] bravo", "Failed", "2025-06-10T12:01:00Z", "2025-06-10T12:02:00Z"),
            # Zero timestamps serialize as null.
            interval("[sig-node] no-end", "Failed", "2025-06-10T12:06:00Z", None),
            # Non-RFC3339 local time.
            interval("[sig-node] local-time", "Failed", "2025-06-10 12:07:00", "2025-06-10 12:08:00"),
            # End before start.
            interval("[sig-node] reversed", "Failed", "2025-06-10T12:10:00Z", "2025-06-10T12:09:00Z"),
            # Missing test name.
            interval("", "Failed", "2025-06-10T12:11:00Z", "2025-06-10T12:12:00Z"),
            # Fractional seconds: the producer never emits them, and they
            # cannot be ordered lexically against whole seconds.
            interval("[sig-node] fractional", "Failed", "2025-06-10T12:17:00.250Z",
                     "2025-06-10T12:18:00Z"),
            # Intervals from other producers are ignored entirely.
            interval("[sig-node] other-source", "Failed", "2025-06-10T12:15:00Z",
                     "2025-06-10T12:16:00Z", source="KubeEvent"),
        ]
        self.write_source(broken)
        document = self.publish()
        self.assertEqual(document["coverage"], "partial")
        self.assertEqual(document["reason"], "entries-dropped")
        self.assertFalse(document["truncated"])
        self.assertEqual(document["counts"]["nonPassingObserved"], 6)
        self.assertEqual(document["counts"]["emitted"], 1)
        self.assertEqual(document["counts"]["droppedInvalid"], 5)
        self.assertEqual(document["counts"]["unparsableIntervals"], 0)
        self.assertEqual([entry["name"] for entry in document["tests"]], ["[sig-network] bravo"])

    def test_unprojectable_interval_is_counted_not_silently_dropped(self):
        self.write_source([
            interval("[sig-network] bravo", "Failed", "2025-06-10T12:01:00Z", "2025-06-10T12:02:00Z"),
            # A locator shape the projection cannot read at all.
            interval("[sig-node] odd-locator", "Failed", "2025-06-10T12:13:00Z",
                     "2025-06-10T12:14:00Z", locator="FIXTURE_SECRET_DO_NOT_PRINT"),
            interval("[sig-node] odd-message", "Failed", "2025-06-10T12:15:00Z",
                     "2025-06-10T12:16:00Z", message="FIXTURE_SECRET_DO_NOT_PRINT"),
        ])
        document = self.publish()
        self.assertEqual(document["coverage"], "partial")
        self.assertEqual(document["reason"], "intervals-unparsable")
        self.assertEqual(document["counts"]["e2eTestIntervalsScanned"], 3)
        self.assertEqual(document["counts"]["unparsableIntervals"], 2)
        self.assertEqual(document["counts"]["emitted"], 1)

    def test_every_interval_unprojectable_is_not_reported_as_full_coverage(self):
        self.write_source([
            interval("[sig-node] odd-locator", "Failed", "2025-06-10T12:13:00Z",
                     "2025-06-10T12:14:00Z", locator="FIXTURE_SECRET_DO_NOT_PRINT"),
        ])
        document = self.publish()
        self.assertEqual(document["coverage"], "partial")
        self.assertEqual(document["reason"], "intervals-unparsable")
        self.assertEqual(document["counts"]["unparsableIntervals"], 1)
        self.assertEqual(document["tests"], [])

    def test_concatenated_documents_yield_exactly_one_artifact_document(self):
        payload = json.dumps({"items": [
            interval("[sig-network] bravo", "Failed", "2025-06-10T12:01:00Z", "2025-06-10T12:02:00Z"),
        ]})
        (self.junit / "e2e-events_20250610-120000.json").write_text(
            payload + "\n" + payload, encoding="utf-8")
        # publish() json.loads the whole artifact, so a second document fails here.
        document = self.publish()
        self.assertEqual([entry["name"] for entry in document["tests"]], ["[sig-network] bravo"])

    def test_cap_truncates_and_marks_the_artifact(self):
        self.write_source([
            interval(f"[sig-node] case-{index:02d}", "Failed",
                     f"2025-06-10T12:{index:02d}:00Z", f"2025-06-10T12:{index:02d}:30Z")
            for index in range(10)
        ])
        document = self.publish(FAILURE_TIMELINE_MAX_ENTRIES="3")
        self.assertEqual(document["coverage"], "partial")
        self.assertEqual(document["reason"], "entries-capped")
        self.assertTrue(document["truncated"])
        self.assertEqual(document["maxEntries"], 3)
        self.assertEqual(document["counts"]["nonPassingObserved"], 10)
        self.assertEqual(document["counts"]["emitted"], 3)
        self.assertEqual(document["counts"]["omittedByCap"], 7)
        # The cap keeps the earliest failures, which anchor the correlation.
        self.assertEqual(
            [entry["name"] for entry in document["tests"]],
            ["[sig-node] case-00", "[sig-node] case-01", "[sig-node] case-02"])

    def test_non_numeric_cap_falls_back_to_the_default(self):
        self.write_source([
            interval("[sig-network] bravo", "Failed", "2025-06-10T12:01:00Z", "2025-06-10T12:02:00Z"),
        ])
        document = self.publish(FAILURE_TIMELINE_MAX_ENTRIES="not-a-number")
        self.assertEqual(document["maxEntries"], 200)
        self.assertEqual(document["counts"]["emitted"], 1)

    def test_over_long_test_name_is_dropped_rather_than_truncated(self):
        self.write_source([
            interval("[sig-network] bravo", "Failed", "2025-06-10T12:01:00Z", "2025-06-10T12:02:00Z"),
            interval("[sig-node] " + "x" * 1024, "Failed", "2025-06-10T12:03:00Z", "2025-06-10T12:04:00Z"),
        ])
        document = self.publish()
        self.assertEqual(document["coverage"], "partial")
        self.assertEqual(document["reason"], "entries-dropped")
        self.assertEqual(document["counts"]["droppedInvalid"], 1)
        self.assertEqual([entry["name"] for entry in document["tests"]], ["[sig-network] bravo"])

    def test_non_numeric_source_cap_falls_back_to_the_default(self):
        self.write_source([
            interval("[sig-network] bravo", "Failed", "2025-06-10T12:01:00Z", "2025-06-10T12:02:00Z"),
        ])
        document = self.publish(FAILURE_TIMELINE_MAX_SOURCE_BYTES="not-a-number")
        self.assertEqual(document["coverage"], "full")
        self.assertEqual(document["counts"]["emitted"], 1)

    def test_unreadable_source_is_reported_without_parsing(self):
        # A directory in the intervals file's place: present and non-empty to
        # the file tests, but its size cannot be read.
        (self.junit / "e2e-events_20250610-120000.json").mkdir()
        document = self.publish()
        self.assertEqual(document["coverage"], "missing")
        self.assertEqual(document["reason"], "source-unreadable")

    def test_unusable_newest_file_falls_back_to_an_older_one(self):
        self.write_source([
            interval("[sig-node] usable", "Failed", "2025-06-10T12:01:00Z", "2025-06-10T12:02:00Z"),
        ], name="e2e-events_20250610-120000.json")
        (self.junit / "e2e-events_20250610-130000.json").write_text("", encoding="utf-8")
        document = self.publish()
        self.assertEqual(document["coverage"], "full")
        self.assertEqual([entry["name"] for entry in document["tests"]], ["[sig-node] usable"])

    def test_missing_source_is_reported_as_missing_coverage(self):
        document = self.publish()
        self.assertEqual(document["coverage"], "missing")
        self.assertEqual(document["reason"], "source-missing")
        self.assertEqual(document["tests"], [])
        self.assertIsNone(document["window"]["start"])
        self.assertIsNone(document["maxEntries"])
        self.assertEqual(document["counts"]["unparsableIntervals"], 0)

    def test_empty_source_is_reported_as_missing_coverage(self):
        (self.junit / "e2e-events_20250610-120000.json").write_text("", encoding="utf-8")
        document = self.publish()
        self.assertEqual(document["reason"], "source-missing")

    def test_oversized_source_is_skipped_rather_than_parsed(self):
        self.write_source([
            interval("[sig-network] bravo", "Failed", "2025-06-10T12:01:00Z", "2025-06-10T12:02:00Z"),
        ])
        document = self.publish(FAILURE_TIMELINE_MAX_SOURCE_BYTES="16")
        self.assertEqual(document["coverage"], "missing")
        self.assertEqual(document["reason"], "source-too-large")
        self.assertEqual(document["tests"], [])

    def test_projection_runs_without_a_timeout_binary(self):
        self.write_source([
            interval("[sig-network] bravo", "Failed", "2025-06-10T12:01:00Z", "2025-06-10T12:02:00Z"),
        ])
        document = self.publish(path=self.restricted_path("timeout"))
        self.assertEqual(document["coverage"], "full")
        self.assertEqual([entry["name"] for entry in document["tests"]], ["[sig-network] bravo"])

    def test_shell_options_are_left_as_they_were_found(self):
        self.write_source([
            interval("[sig-network] bravo", "Failed", "2025-06-10T12:01:00Z", "2025-06-10T12:02:00Z"),
        ])
        for setting, expected in (("-u", "off"), ("-s", "on")):
            with self.subTest(nullglob=expected):
                body = (f"shopt {setting} nullglob\n"
                        f'publish_failure_timeline "{self.junit}" "{self.artifact}"\n'
                        "shopt -q nullglob && echo NULLGLOB=on || echo NULLGLOB=off\n")
                completed = self.run_snippet(body)
                self.assertEqual(completed.returncode, 0, completed.stderr)
                self.assertIn(f"NULLGLOB={expected}", completed.stdout)

    def test_missing_jq_fails_open(self):
        self.write_source([
            interval("[sig-network] bravo", "Failed", "2025-06-10T12:01:00Z", "2025-06-10T12:02:00Z"),
        ])
        document = self.publish(path=self.restricted_path("jq"))
        self.assertEqual(document["coverage"], "missing")
        self.assertEqual(document["reason"], "jq-unavailable")
        self.assertEqual(document["tests"], [])

    def test_unparseable_source_fails_open(self):
        (self.junit / "e2e-events_20250610-120000.json").write_text(
            '{"items": [ FIXTURE_SECRET_DO_NOT_PRINT', encoding="utf-8")
        document = self.publish()
        self.assertEqual(document["coverage"], "missing")
        self.assertEqual(document["reason"], "projection-failed")

    def test_newest_intervals_file_wins(self):
        self.write_source([
            interval("[sig-node] stale", "Failed", "2025-06-10T11:01:00Z", "2025-06-10T11:02:00Z"),
        ], name="e2e-events_20250610-110000.json")
        self.write_source([
            interval("[sig-node] current", "Failed", "2025-06-10T12:01:00Z", "2025-06-10T12:02:00Z"),
        ], name="e2e-events_20250610-120000.json")
        document = self.publish()
        self.assertEqual([entry["name"] for entry in document["tests"]], ["[sig-node] current"])


class FailureTimelineInvocationTests(TimelineFixture):
    """How the conformance step wires the projection into its failure path."""

    def run_call_site(self, exit_code, publish):
        """Execute the chain's own guarded invocation with a preset exit code."""
        self.write_source([
            interval("[sig-network] bravo", "Failed", "2025-06-10T12:01:00Z", "2025-06-10T12:02:00Z"),
        ])
        body = f"exit_code={exit_code}\n{call_site()}echo RESULT=${{exit_code}}\n"
        completed = self.run_snippet(
            body, ARTIFACT_DIR=str(self.directory), PUBLISH_FAILURE_TIMELINE=publish)
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertIn(f"RESULT={exit_code}", completed.stdout)

    def test_invocation_leaves_the_suite_exit_code_untouched(self):
        self.run_call_site(1, "true")
        self.assertTrue(self.artifact.exists())
        self.run_call_site(7, "true")

    def test_invocation_is_skipped_when_not_opted_in_or_suite_passed(self):
        self.run_call_site(1, "false")
        self.assertFalse(self.artifact.exists())
        self.run_call_site(0, "true")
        self.assertFalse(self.artifact.exists())

    def test_step_keeps_its_exit_code_and_monitor_override(self):
        commands = conformance_step()["commands"]
        self.assertIn("exit_code=${PIPESTATUS[0]}", commands)
        self.assertIn('echo "overriding Monitor Test Failure"', commands)
        self.assertIn("exit ${exit_code}", commands)
        call = ('if [[ "${PUBLISH_FAILURE_TIMELINE:-false}" == "true" ]] && '
                "[[ ${exit_code} -ne 0 ]]; then")
        self.assertIn(call, commands)
        # The projection runs after the override and before the step exits, and
        # nothing between them touches exit_code.
        tail = commands[commands.index(call):]
        self.assertNotIn("exit_code=", tail.replace("${exit_code}", ""))
        self.assertLess(commands.index("overriding Monitor Test Failure"), commands.index(call))
        self.assertLess(commands.index(call), commands.index("exit ${exit_code}"))

    def test_projection_is_opt_in_and_enabled_for_rosa_hcp(self):
        parameters = {entry["name"]: entry for entry in conformance_step()["env"]}
        self.assertEqual(parameters["PUBLISH_FAILURE_TIMELINE"]["default"], "false")
        workflow = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        self.assertEqual(
            workflow["workflow"]["steps"]["env"]["PUBLISH_FAILURE_TIMELINE"], "true")


if __name__ == "__main__":
    unittest.main()
