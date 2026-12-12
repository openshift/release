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
        # Set by publish(); declared here so the attribute always exists.
        self.completed = None

    def write_source(self, items, name="e2e-events_20250610-120000.json"):
        (self.junit / name).write_text(json.dumps({"items": items}), encoding="utf-8")

    def write_raw_source(self, text, name="e2e-events_20250610-120000.json"):
        """Write an intervals file verbatim, envelope and all."""
        (self.junit / name).write_text(text, encoding="utf-8")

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
        # Kept so a test can assert on the shell trace. The entry cap and the
        # size limit are both observable in the artifact itself, but the
        # normalized processing timeout is only ever visible as an argument to
        # the timeout binary, which the step traces.
        self.completed = completed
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
        # Invariants every projection owes its reader, asserted for each
        # fixture rather than restated case by case: the window is ordered,
        # and it contains every entry the artifact lists.
        start, end = document["window"]["start"], document["window"]["end"]
        if start is not None and end is not None:
            self.assertLessEqual(start, end)
        for entry in document["tests"]:
            self.assertLessEqual(entry["start"], entry["end"])
            self.assertLessEqual(start, entry["start"])
            self.assertLessEqual(entry["end"], end)
        # The temp file lands next to the artifact in ${ARTIFACT_DIR}; a
        # leftover would be published as a stray file of its own.
        self.assertEqual(list(self.artifact.parent.glob("*.tmp")), [])
        return document


class FailureTimelineProjectionTests(TimelineFixture):  # pylint: disable=too-many-public-methods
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
        # Only the two intervals with ordered, non-null pairs reach the window:
        # bravo and the unnamed 12:11-12:12 case. The reversed 12:10-12:09 pair
        # is excluded, so the window cannot start later than it ends.
        self.assertEqual(document["window"]["start"], "2025-06-10T12:01:00Z")
        self.assertEqual(document["window"]["end"], "2025-06-10T12:12:00Z")
        self.assertLessEqual(document["window"]["start"], document["window"]["end"])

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

    def test_unusable_envelope_is_not_reported_as_full_coverage(self):
        # An absent or non-array items collection is a broken source, not a
        # suite that ran zero tests, and must not be reported as complete.
        for raw in ('{}', '{"items":null}', '{"items":"nope"}', '{"items":{}}',
                    '[1,2]', '"just a string"', 'null'):
            with self.subTest(source=raw):
                self.write_raw_source(raw)
                document = self.publish()
                self.assertEqual(document["coverage"], "missing")
                self.assertEqual(document["reason"], "source-invalid")
                self.assertEqual(document["tests"], [])
                self.assertIsNone(document["window"]["start"])
                self.assertIsNone(document["window"]["end"])

    def test_empty_items_collection_is_a_valid_complete_projection(self):
        # The counterpart to the case above: an empty array really is an empty
        # suite, and must keep reporting full coverage.
        self.write_raw_source('{"items":[]}')
        document = self.publish()
        self.assertEqual(document["coverage"], "full")
        self.assertEqual(document["reason"], "complete")
        self.assertEqual(document["tests"], [])
        self.assertEqual(document["counts"]["e2eTestIntervalsScanned"], 0)
        self.assertEqual(document["counts"]["emitted"], 0)
        self.assertIsNone(document["window"]["start"])
        self.assertIsNone(document["window"]["end"])

    def test_window_ignores_intervals_without_an_ordered_timestamp_pair(self):
        # A reversed range is dropped from the entries, so it must not survive
        # in the window either and invert it.
        self.write_source([
            interval("[sig-node] reversed", "Failed",
                     "2025-06-10T12:10:00Z", "2025-06-10T12:09:00Z"),
        ])
        document = self.publish()
        self.assertEqual(document["counts"]["emitted"], 0)
        self.assertIsNone(document["window"]["start"])
        self.assertIsNone(document["window"]["end"])

    def test_window_uses_only_valid_pairs_including_passing_tests(self):
        self.write_source([
            # A valid passing case bounds the suite just as a failure does.
            interval("[sig-arch] alpha", "Passed",
                     "2025-06-10T12:00:00Z", "2025-06-10T12:05:00Z"),
            # Reversed: neither bound may be taken from it.
            interval("[sig-node] reversed", "Failed",
                     "2025-06-10T23:00:00Z", "2025-06-10T01:00:00Z"),
            # Half-null: contributes no bound at all.
            interval("[sig-node] no-end", "Failed", "2025-06-10T00:30:00Z", None),
            interval("[sig-network] bravo", "Failed",
                     "2025-06-10T12:30:00Z", "2025-06-10T12:40:00Z"),
        ])
        document = self.publish()
        self.assertEqual(document["window"]["start"], "2025-06-10T12:00:00Z")
        self.assertEqual(document["window"]["end"], "2025-06-10T12:40:00Z")
        self.assertEqual([entry["name"] for entry in document["tests"]],
                         ["[sig-network] bravo"])

    def test_impossible_calendar_dates_are_dropped_not_projected(self):
        # Each of these has the digit shape of an RFC3339 UTC timestamp and an
        # ordered pair, so a shape-only check would emit every one of them and
        # would also take the suite window from them: month 13 sorts after
        # every real timestamp of its year, and would push the window end past
        # the end of the run.
        self.write_source([
            interval("[sig-network] bravo", "Failed",
                     "2025-06-10T12:01:00Z", "2025-06-10T12:02:00Z"),
            # There is no thirteenth month, and no zeroth month or day.
            interval("[sig-node] month-13", "Failed",
                     "2025-13-01T12:00:00Z", "2025-13-01T12:01:00Z"),
            interval("[sig-node] month-00", "Failed",
                     "2025-00-10T12:00:00Z", "2025-00-10T12:01:00Z"),
            interval("[sig-node] day-00", "Failed",
                     "2025-06-00T12:00:00Z", "2025-06-00T12:01:00Z"),
            # April is a thirty-day month.
            interval("[sig-node] april-31", "Failed",
                     "2025-04-31T12:00:00Z", "2025-04-31T12:01:00Z"),
            # 2025 is not a leap year.
            interval("[sig-node] non-leap", "Failed",
                     "2025-02-29T12:00:00Z", "2025-02-29T12:01:00Z"),
            # 1900 is divisible by four but not by four hundred, so it is a
            # common year: the century rule has to be applied, not skipped.
            interval("[sig-node] non-leap-century", "Failed",
                     "1900-02-29T12:00:00Z", "1900-02-29T12:01:00Z"),
            # Both endpoints are checked, not just the one the entry sorts on.
            interval("[sig-node] impossible-end", "Failed",
                     "2025-06-10T12:20:00Z", "2025-13-10T12:21:00Z"),
        ])
        document = self.publish()
        self.assertEqual(document["coverage"], "partial")
        self.assertEqual(document["reason"], "entries-dropped")
        self.assertEqual(document["counts"]["nonPassingObserved"], 8)
        self.assertEqual(document["counts"]["droppedInvalid"], 7)
        self.assertEqual(document["counts"]["emitted"], 1)
        self.assertEqual(document["counts"]["unparsableIntervals"], 0)
        self.assertEqual([entry["name"] for entry in document["tests"]],
                         ["[sig-network] bravo"])
        # Only the one real interval bounds the suite.
        self.assertEqual(document["window"]["start"], "2025-06-10T12:01:00Z")
        self.assertEqual(document["window"]["end"], "2025-06-10T12:02:00Z")

    def test_impossible_clock_fields_are_dropped_not_projected(self):
        # The same holds for the time of day. Hour 24 and minute or second 60
        # pass a digit-shape check and sort after every real time of their day.
        self.write_source([
            interval("[sig-network] bravo", "Failed",
                     "2025-06-10T12:01:00Z", "2025-06-10T12:02:00Z"),
            interval("[sig-node] hour-24", "Failed",
                     "2025-06-10T24:00:00Z", "2025-06-10T24:00:01Z"),
            interval("[sig-node] minute-60", "Failed",
                     "2025-06-10T12:60:00Z", "2025-06-10T12:60:01Z"),
            # A positive leap second is representable in RFC3339, but the
            # producer serializes metav1.Time, which never emits one.
            interval("[sig-node] second-60", "Failed",
                     "2025-06-10T12:59:60Z", "2025-06-10T13:00:00Z"),
        ])
        document = self.publish()
        self.assertEqual(document["coverage"], "partial")
        self.assertEqual(document["reason"], "entries-dropped")
        self.assertEqual(document["counts"]["nonPassingObserved"], 4)
        self.assertEqual(document["counts"]["droppedInvalid"], 3)
        self.assertEqual(document["counts"]["emitted"], 1)
        # A rejected field has to come back as a dropped entry, never as an
        # error inside the projection, which would be counted here instead.
        self.assertEqual(document["counts"]["unparsableIntervals"], 0)
        self.assertEqual([entry["name"] for entry in document["tests"]],
                         ["[sig-network] bravo"])
        self.assertEqual(document["window"]["start"], "2025-06-10T12:01:00Z")
        self.assertEqual(document["window"]["end"], "2025-06-10T12:02:00Z")

    def test_real_leap_days_and_equal_endpoints_stay_projected(self):
        # The counterpart to the two cases above: calendar validation must not
        # cost a single real timestamp. Both leap-year branches are exercised,
        # and an instantaneous case keeps its equal endpoints.
        self.write_source([
            # Divisible by four: a leap year.
            interval("[sig-node] leap-day", "Failed",
                     "2024-02-29T23:59:59Z", "2024-02-29T23:59:59Z"),
            # Divisible by four hundred: a leap year despite the century rule.
            interval("[sig-node] leap-century", "Failed",
                     "2000-02-29T00:00:00Z", "2000-02-29T00:00:01Z"),
            # The last day of a common February, which pins the other side of
            # the same rule: a shorter month would drop this one.
            interval("[sig-node] common-february", "Failed",
                     "2025-02-28T12:00:00Z", "2025-02-28T12:00:01Z"),
            # The last second of a year, and the first of the next.
            interval("[sig-node] year-end", "Flaked",
                     "2025-12-31T23:59:59Z", "2026-01-01T00:00:00Z"),
        ])
        document = self.publish()
        self.assertEqual(document["coverage"], "full")
        self.assertEqual(document["reason"], "complete")
        self.assertEqual(document["counts"]["droppedInvalid"], 0)
        self.assertEqual(document["counts"]["emitted"], 4)
        self.assertEqual([entry["name"] for entry in document["tests"]],
                         ["[sig-node] leap-century", "[sig-node] leap-day",
                          "[sig-node] common-february", "[sig-node] year-end"])
        # An equal-endpoint interval is a real instant, not a dropped pair.
        self.assertEqual(document["tests"][1]["start"], "2024-02-29T23:59:59Z")
        self.assertEqual(document["tests"][1]["end"], "2024-02-29T23:59:59Z")
        self.assertEqual(document["window"]["start"], "2000-02-29T00:00:00Z")
        self.assertEqual(document["window"]["end"], "2026-01-01T00:00:00Z")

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

    def test_invalid_octal_source_cap_still_rejects_an_oversized_source(self):
        # "08" is a digit string but not a valid octal literal. Left
        # unnormalized it makes the size comparison error out, and the guard
        # then waves an arbitrarily large source straight through to jq.
        self.write_source([
            interval("[sig-network] bravo", "Failed", "2025-06-10T12:01:00Z", "2025-06-10T12:02:00Z"),
        ])
        document = self.publish(FAILURE_TIMELINE_MAX_SOURCE_BYTES="08")
        self.assertEqual(document["coverage"], "missing")
        self.assertEqual(document["reason"], "source-too-large")
        self.assertEqual(document["tests"], [])

    def test_leading_zero_source_cap_is_read_as_decimal_not_octal(self):
        # A source of 120 bytes against a cap of "0144": 144 decimal admits it,
        # 144 octal is 100 and would reject it. The digits are all valid octal,
        # so only the base decides the outcome.
        padded = '{"items":[]}'.ljust(120)
        self.assertEqual(len(padded.encode("utf-8")), 120)
        self.write_raw_source(padded)
        document = self.publish(FAILURE_TIMELINE_MAX_SOURCE_BYTES="0144")
        self.assertEqual(document["coverage"], "full")
        self.assertEqual(document["reason"], "complete")

    def test_leading_zero_entry_cap_is_read_as_decimal(self):
        # A contract check rather than a regression: the entry cap reaches jq
        # through --argjson, whose parser already reads "009" as 9, so this
        # holds either side of the normalization. It is pinned because the cap
        # is user-facing and the two paths must not drift apart.
        self.write_source([
            interval(f"[sig-node] case-{index:02d}", "Failed",
                     f"2025-06-10T12:{index:02d}:00Z", f"2025-06-10T12:{index:02d}:30Z")
            for index in range(10)
        ])
        document = self.publish(FAILURE_TIMELINE_MAX_ENTRIES="009")
        self.assertEqual(document["maxEntries"], 9)
        self.assertEqual(document["counts"]["emitted"], 9)
        self.assertEqual(document["counts"]["omittedByCap"], 1)

    def test_zero_source_cap_rejects_a_nonempty_source(self):
        # Zero stays a meaningful limit; only an empty source could satisfy it,
        # and an empty source is already reported as missing beforehand.
        self.write_source([
            interval("[sig-network] bravo", "Failed", "2025-06-10T12:01:00Z", "2025-06-10T12:02:00Z"),
        ])
        document = self.publish(FAILURE_TIMELINE_MAX_SOURCE_BYTES="0")
        self.assertEqual(document["coverage"], "missing")
        self.assertEqual(document["reason"], "source-too-large")

    def test_digit_length_bounds_are_applied_at_the_documented_boundary(self):
        # The documented widths are 6 digits for the entry cap and 15 for the
        # size limit. One digit either side of each must land on the right
        # side of the guard, or the bound is off by one.
        self.write_source([
            interval("[sig-network] bravo", "Failed", "2025-06-10T12:01:00Z", "2025-06-10T12:02:00Z"),
        ])
        self.assertEqual(self.publish(FAILURE_TIMELINE_MAX_ENTRIES="999999")["maxEntries"], 999999)
        self.assertEqual(self.publish(FAILURE_TIMELINE_MAX_ENTRIES="1000000")["maxEntries"], 200)
        # Both of these spell the value 8, padded to 15 and 16 digits. At 15
        # the limit is accepted and rejects the source; at 16 it is discarded
        # for the 256 MiB default, which admits it. The outcome therefore
        # changes on the digit count alone.
        self.assertEqual(
            self.publish(FAILURE_TIMELINE_MAX_SOURCE_BYTES="0" * 14 + "8")["reason"],
            "source-too-large")
        self.assertEqual(
            self.publish(FAILURE_TIMELINE_MAX_SOURCE_BYTES="0" * 15 + "8")["coverage"],
            "full")

    def test_unbounded_digit_settings_fall_back_to_their_defaults(self):
        # A digit string long enough to overflow shell arithmetic is rejected
        # outright rather than silently wrapping into a nonsense limit.
        self.write_source([
            interval("[sig-network] bravo", "Failed", "2025-06-10T12:01:00Z", "2025-06-10T12:02:00Z"),
        ])
        document = self.publish(FAILURE_TIMELINE_MAX_SOURCE_BYTES="9" * 25,
                                FAILURE_TIMELINE_MAX_ENTRIES="9" * 25)
        self.assertEqual(document["coverage"], "full")
        self.assertEqual(document["maxEntries"], 200)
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

    def test_missing_timeout_binary_skips_the_projection_not_the_ceiling(self):
        # The processing ceiling is part of the contract, so losing the binary
        # that enforces it has to cost coverage rather than the bound. The step
        # still exits normally; only the projection is given up.
        self.write_source([
            interval("[sig-network] bravo", "Failed", "2025-06-10T12:01:00Z", "2025-06-10T12:02:00Z"),
        ])
        document = self.publish(path=self.restricted_path("timeout"))
        self.assertEqual(document["coverage"], "missing")
        self.assertEqual(document["reason"], "timeout-unavailable")
        self.assertEqual(document["tests"], [])

    def test_zero_timeout_falls_back_to_the_default_ceiling(self):
        # "timeout 0" means "no timeout", so a zero setting must not reach it.
        self.write_source([
            interval("[sig-network] bravo", "Failed", "2025-06-10T12:01:00Z", "2025-06-10T12:02:00Z"),
        ])
        document = self.publish(FAILURE_TIMELINE_TIMEOUT_SECONDS="0")
        self.assertEqual(document["coverage"], "full")
        self.assertIn("timeout 120 jq", self.completed.stderr)
        self.assertNotIn("timeout 0 jq", self.completed.stderr)

    def test_timeout_setting_is_normalized_rather_than_passed_through(self):
        self.write_source([
            interval("[sig-network] bravo", "Failed", "2025-06-10T12:01:00Z", "2025-06-10T12:02:00Z"),
        ])
        for setting, expected in (("030", "timeout 30 jq"), ("00", "timeout 120 jq"),
                                  ("9" * 7, "timeout 120 jq"), ("-5", "timeout 120 jq")):
            with self.subTest(timeout=setting):
                document = self.publish(FAILURE_TIMELINE_TIMEOUT_SECONDS=setting)
                self.assertEqual(document["coverage"], "full")
                self.assertIn(expected, self.completed.stderr)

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

    def test_empty_projection_output_means_a_bad_envelope_and_nothing_else(self):
        # The projection signals an unusable envelope by emitting no document
        # at all, which the shell reads off the empty temp file. That
        # inference is only sound while no other input reaches the same state,
        # so pin the neighbouring failures to their own distinct reason.
        for raw in ('   \n\t  ', '{"items": [', '{"items": [}', 'not json at all'):
            with self.subTest(source=raw):
                self.write_raw_source(raw)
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
