# Copyright 2026 Red Hat, Inc.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path


COMMANDS = (
    Path(__file__).resolve().parents[1]
    / "ci-operator/step-registry/aro-hcp/test/local/aro-hcp-test-local-commands.sh"
)
BEGIN_MARKER = "# BEGIN HYPERSHIFT_V2_JUNIT_VALIDATION"
END_MARKER = "# END HYPERSHIFT_V2_JUNIT_VALIDATION"
DEFAULT_LABEL_FILTER = "(hosted-cluster-health || hosted-cluster-security || hosted-cluster-node-communication || hosted-cluster-metrics || control-plane-workloads || azure-workload-identity) && !lifecycle"


def load_validator():
    commands = COMMANDS.read_text()
    start = commands.index(BEGIN_MARKER)
    end = commands.index(END_MARKER, start)
    block = commands[start:end]
    match = re.search(r"python3 - .*?<<'PY'\n(.*?)\nPY", block, re.DOTALL)
    if match is None:
        raise AssertionError("JUnit validator heredoc is missing")
    return match.group(1)


def junit_report(cases):
    root = ET.Element("testsuites")
    suite = ET.SubElement(root, "testsuite")
    for spec in cases:
        attrs = {"name": spec["name"]}
        if spec.get("lifecycle_attr"):
            attrs["lifecycle"] = spec["lifecycle_attr"]
        case = ET.SubElement(suite, "testcase", attrs)
        if spec.get("lifecycle_prop"):
            props = ET.SubElement(case, "properties")
            ET.SubElement(
                props,
                "property",
                {"name": "lifecycle", "value": spec["lifecycle_prop"]},
            )
        if spec.get("status"):
            ET.SubElement(case, spec["status"])
    return ET.tostring(root, encoding="unicode")


class HyperShiftV2JUnitValidatorTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        source = load_validator()
        cls.temp_dir = tempfile.TemporaryDirectory()
        cls.script = Path(cls.temp_dir.name) / "validator.py"
        cls.script.write_text(source)

    @classmethod
    def tearDownClass(cls):
        cls.temp_dir.cleanup()

    def setUp(self):
        self.temp_dir = tempfile.TemporaryDirectory()
        self.root = Path(self.temp_dir.name)
        self.marker = self.root / "run-started"
        self.marker.touch()
        os.utime(self.marker, ns=(1, 1))

    def tearDown(self):
        self.temp_dir.cleanup()

    def write_invocation(
        self,
        subdir="run-1",
        cases=None,
        contents=None,
        label_filter=DEFAULT_LABEL_FILTER,
        write_target=True,
        target_contents=None,
        stale=False,
    ):
        run_dir = self.root / "hypershift-v2" / subdir
        run_dir.mkdir(parents=True, exist_ok=True)
        report = run_dir / "junit_hypershift_v2.xml"
        body = contents if contents is not None else junit_report(cases or [])
        report.write_text(body)
        if stale:
            os.utime(report, ns=(1, 1))
        if write_target:
            target = run_dir / "target.json"
            if target_contents is not None:
                target.write_text(target_contents)
            else:
                meta = {"resourceID": "/subscriptions/s/resourceGroups/rg/providers/Microsoft.RedHatOpenShift/hcpOpenShiftClusters/c"}
                if label_filter is not None:
                    meta["labelFilter"] = label_filter
                target.write_text(json.dumps(meta))
        return report

    def run_validator(self, label_filter=DEFAULT_LABEL_FILTER):
        command = [sys.executable, str(self.script), str(self.root), str(self.marker)]
        if label_filter is not None:
            command.append(label_filter)
        return subprocess.run(command, check=False, capture_output=True, text=True)

    def assert_rejected(self, result, message):
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(message, result.stderr)

    def test_shell_wires_optional_label_filter_and_provenance(self):
        commands = COMMANDS.read_text()
        self.assertIn(
            'export HYPERSHIFT_V2_LABEL_FILTER="${HYPERSHIFT_V2_LABEL_FILTER:-}"',
            commands,
        )
        self.assertIn(
            '--arg label_filter "${HYPERSHIFT_V2_LABEL_FILTER}"',
            commands,
        )
        self.assertIn(
            '"${ARTIFACT_DIR}" "${v2_run_marker}" "${HYPERSHIFT_V2_LABEL_FILTER}"',
            commands,
        )

    def test_passes_with_scenario_label_filter_when_override_unset_or_blank(self):
        self.write_invocation(
            cases=[{"name": "HostedCluster conditions should pass"}],
            label_filter=DEFAULT_LABEL_FILTER,
        )
        for filter_arg in (None, "", "   "):
            with self.subTest(filter_arg=filter_arg):
                result = self.run_validator(filter_arg)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(f"labelFilter={DEFAULT_LABEL_FILTER}", result.stdout)

    def test_passes_with_passing_skipped_and_informing_failures(self):
        self.write_invocation(
            cases=[
                {"name": "blocking check 1"},
                {"name": "platform skipped check", "status": "skipped"},
                {
                    "name": "informing check via attr",
                    "lifecycle_attr": "informing",
                    "status": "failure",
                },
                {
                    "name": "informing check via prop",
                    "lifecycle_prop": "informing",
                    "status": "error",
                },
            ],
            label_filter=DEFAULT_LABEL_FILTER,
        )
        result = self.run_validator("")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("passed=1, skipped=1, informing_failed=2", result.stdout)

    def test_passes_with_multiple_clusters_using_distinct_scenario_filters(self):
        self.write_invocation(
            subdir="run-1",
            cases=[{"name": "standard cluster check"}],
            label_filter=DEFAULT_LABEL_FILTER,
        )
        self.write_invocation(
            subdir="run-2",
            cases=[{"name": "autoscaling cluster check"}],
            label_filter="nodepool-autoscaling",
        )
        result = self.run_validator("")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.count("Verified HyperShift v2 JUnit report"), 2)
        self.assertIn(f"labelFilter={DEFAULT_LABEL_FILTER}", result.stdout)
        self.assertIn("labelFilter=nodepool-autoscaling", result.stdout)

    def test_rejects_blocking_failure_and_error(self):
        for status in ("failure", "error"):
            with self.subTest(status=status):
                self.write_invocation(
                    cases=[
                        {"name": "passing check"},
                        {"name": "failing blocking check", "status": status},
                    ],
                    label_filter=DEFAULT_LABEL_FILTER,
                )
                result = self.run_validator("")
                self.assert_rejected(result, "Blocking HyperShift v2 testcase")

    def test_rejects_missing_or_stale_report(self):
        result = self.run_validator("")
        self.assert_rejected(result, "Expected at least one fresh HyperShift v2 JUnit report")

        self.write_invocation(
            cases=[{"name": "stale check"}],
            label_filter=DEFAULT_LABEL_FILTER,
            stale=True,
        )
        result = self.run_validator("")
        self.assert_rejected(result, "Expected at least one fresh HyperShift v2 JUnit report")

    def test_rejects_missing_legacy_empty_or_mismatched_target_metadata(self):
        self.write_invocation(
            cases=[{"name": "check"}],
            write_target=False,
        )
        self.assert_rejected(self.run_validator(""), "Missing or malformed target.json")

        self.write_invocation(
            cases=[{"name": "check"}],
            target_contents="{not-json",
        )
        self.assert_rejected(self.run_validator(""), "Missing or malformed target.json")

        # Older promoted runner images wrote "label" without "labelFilter":
        # accept during transition when override is unset or matches, but still
        # reject when an explicit override requests a different filter.
        self.write_invocation(
            cases=[{"name": "check"}],
            target_contents=json.dumps({"resourceID": "/subscriptions/s", "label": "hosted-cluster-conditions"}),
        )
        result = self.run_validator("")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("labelFilter=hosted-cluster-conditions", result.stdout)
        result = self.run_validator("hosted-cluster-conditions")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_rejected(
            self.run_validator(DEFAULT_LABEL_FILTER),
            f"Expected target.json labelFilter {DEFAULT_LABEL_FILTER!r}",
        )

        self.write_invocation(
            cases=[{"name": "check"}],
            target_contents=json.dumps({"resourceID": "/subscriptions/s"}),
        )
        self.assert_rejected(
            self.run_validator(""),
            "Missing or empty target.json labelFilter",
        )

        self.write_invocation(
            cases=[{"name": "check"}],
            label_filter="   ",
        )
        self.assert_rejected(
            self.run_validator(""),
            "Missing or empty target.json labelFilter",
        )

        self.write_invocation(
            cases=[{"name": "check"}],
            label_filter="hosted-cluster-conditions",
        )
        self.assert_rejected(
            self.run_validator(DEFAULT_LABEL_FILTER),
            f"Expected target.json labelFilter {DEFAULT_LABEL_FILTER!r}",
        )

    def test_rejects_empty_all_skipped_all_informing_and_malformed_reports(self):
        cases = [
            ("empty testsuite", "<testsuites><testsuite/></testsuites>", "Empty HyperShift v2 JUnit report"),
            ("no testsuite element", "<testsuites/>", "no testsuite elements"),
            ("testcase outside testsuite", "<testsuites><testcase name='outside'/><testsuite><testcase name='inside'/></testsuite></testsuites>", "testcase outside testsuite"),
            ("extra root testcase", "<testsuite/><testcase name='outside'/>", "Malformed HyperShift v2 JUnit report"),
            ("wrong root", "<report><testcase name='x'/></report>", "unexpected root element"),
            ("malformed xml", "<testsuite><testcase", "Malformed HyperShift v2 JUnit report"),
            ("unnamed testcase", "<testsuite><testcase name='  '/></testsuite>", "without a name"),
            ("all skipped", junit_report([{"name": "only skipped", "status": "skipped"}]), "No passing HyperShift v2 testcases"),
            (
                "all informing failed",
                junit_report([{"name": "only informing", "lifecycle_attr": "informing", "status": "failure"}]),
                "No passing HyperShift v2 testcases",
            ),
        ]
        for desc, contents, want_err in cases:
            with self.subTest(desc=desc):
                self.write_invocation(contents=contents, label_filter=DEFAULT_LABEL_FILTER)
                result = self.run_validator(DEFAULT_LABEL_FILTER)
                self.assert_rejected(result, want_err)

    def test_rejects_missing_marker(self):
        self.marker.unlink()
        result = self.run_validator(DEFAULT_LABEL_FILTER)
        self.assert_rejected(result, "Missing HyperShift v2 run marker")


if __name__ == "__main__":
    unittest.main()
