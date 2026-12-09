#!/usr/bin/env python3
"""Unit tests for the devcontainer dependency report step.

The step's commands file lives in the step registry under a hyphenated name,
which is not an importable module name, and the registry loader forbids test
files beside it. The tests import the real file by path, so there is one source
of truth.

Network-free: version lookups are replaced with fixed tag lists.

Standard library only (unittest); run with:
    python3 -m unittest discover -s hack/devcontainer-dependency-report -p 'test_*.py' -v
"""

import copy
import importlib.util
import os
import re
import sys
import unittest

_HERE = os.path.dirname(os.path.abspath(__file__))
_REPO = os.path.abspath(os.path.join(_HERE, "..", ".."))
_MOD_PATH = os.path.join(
    _REPO,
    "ci-operator",
    "step-registry",
    "openshift",
    "devcontainer-dependency-report",
    "openshift-devcontainer-dependency-report-commands.py",
)


def _load_module():
    name = "devcontainer_dependency_report_commands"
    spec = importlib.util.spec_from_file_location(name, _MOD_PATH)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    # The registry loader rejects a __pycache__ beside the step script.
    previous, sys.dont_write_bytecode = sys.dont_write_bytecode, True
    try:
        spec.loader.exec_module(module)
    finally:
        sys.dont_write_bytecode = previous
    return module


report = _load_module()

REVISION = "0" * 40
GOLANGCI_TAGS = ["v2.13.0", "v2.14.0", "v2.15.0", "v2.16.0", "v2.17.0-rc.1"]


def devcontainer(version):
    return f"FROM x\nARG GOLANGCI_LINT_VERSION={version}\n".encode()


def buildroot(version):
    return f'FROM y\nARG GOLANGCI_LINT_VERSION="{version}"\n'.encode()


class PatchedTest(unittest.TestCase):
    """Restores the embedded policy and the version lookup after each test."""

    def setUp(self):
        self._dependencies = copy.deepcopy(report.DEPENDENCIES)
        self._source_versions = report.source_versions
        self.tags = list(GOLANGCI_TAGS)
        report.source_versions = lambda source, fetcher: list(self.tags)

    def tearDown(self):
        report.DEPENDENCIES.clear()
        report.DEPENDENCIES.update(self._dependencies)
        report.source_versions = self._source_versions


class CeilingProposalTest(PatchedTest):
    def row(self, files, dependency_id="golangci-lint"):
        patterns = report.validate_policy()
        dependency = report.DEPENDENCIES[dependency_id]
        (result,) = report.check(
            "openshift/sippy",
            [(dependency_id, dependency)],
            patterns,
            fetcher=None,
            captured_files=files,
            repository_revision=REVISION,
        )
        return result

    def buildroot_row(self, current, ceiling):
        return self.row(
            {
                ".devcontainer/Dockerfile": devcontainer(current),
                "Dockerfile.buildroot": buildroot(ceiling),
            }
        )

    def test_at_the_repository_pin_proposes_nothing(self):
        row = self.buildroot_row("2.15.0", "2.15.0")
        self.assertEqual(row["status"], "no_change")
        self.assertEqual(row["proposed"], "2.15.0")
        self.assertIsNone(row["error"])

    def test_behind_the_pin_proposes_the_pin_not_the_newest_release(self):
        row = self.buildroot_row("2.14.0", "2.15.0")
        self.assertEqual(row["status"], "update_available")
        self.assertEqual(row["proposed"], "2.15.0")
        self.assertIn("at or below the 2.15.0 pinned in Dockerfile.buildroot", row["rationale"])

    def test_past_the_pin_is_never_downgraded(self):
        row = self.buildroot_row("2.16.0", "2.15.0")
        self.assertEqual(row["status"], "no_change")
        self.assertEqual(row["proposed"], "2.16.0")

    def test_a_new_major_pin_needs_no_policy_change(self):
        self.tags += ["v3.0.0", "v3.1.0"]
        row = self.buildroot_row("2.15.0", "3.0.0")
        self.assertEqual(row["status"], "update_available")
        self.assertEqual(row["proposed"], "3.0.0")

    def test_a_pin_ahead_of_every_release_proposes_the_newest_release(self):
        row = self.buildroot_row("2.15.0", "3.4.0")
        self.assertEqual(row["proposed"], "2.16.0")

    def test_a_missing_ceiling_file_is_a_row_error(self):
        row = self.row(
            {
                ".devcontainer/Dockerfile": devcontainer("2.15.0"),
                "Dockerfile.buildroot": report.CheckError("could not read: missing"),
            }
        )
        self.assertEqual(row["status"], "error")
        self.assertIn("Dockerfile.buildroot", row["error"])
        self.assertIsNone(row["proposed"])

    def test_an_ambiguous_ceiling_is_a_row_error(self):
        row = self.row(
            {
                ".devcontainer/Dockerfile": devcontainer("2.15.0"),
                "Dockerfile.buildroot": buildroot("2.15.0") + buildroot("2.16.0"),
            }
        )
        self.assertEqual(row["status"], "error")
        self.assertIn("matched 2 times", row["error"])

    def test_a_ceiling_below_the_policy_minimum_is_a_row_error(self):
        row = self.buildroot_row("2.15.0", "1.64.0")
        self.assertEqual(row["status"], "error")
        self.assertIn("outside the explicit policy range", row["error"])

    def test_the_go_module_ceiling(self):
        go_mod = (
            b"module x\n\nrequire (\n"
            b"\tgithub.com/golangci/golangci-lint/v2 v2.15.0 // indirect\n)\n"
        )
        row = self.row(
            {
                ".devcontainer/Dockerfile": devcontainer("2.14.0"),
                "test/shared/go.mod": go_mod,
            },
            dependency_id="golangci-lint-tool-module",
        )
        self.assertEqual(row["status"], "update_available")
        self.assertEqual(row["proposed"], "2.15.0")

    def test_the_ceiling_file_is_captured_with_the_declarations(self):
        files = report.required_files(report.selected_dependencies("openshift/origin"))
        self.assertIn(".devcontainer/Dockerfile", files)
        self.assertIn("test/shared/go.mod", files)


class GoModCeilingPatternTest(unittest.TestCase):
    def setUp(self):
        pattern = report.DEPENDENCIES["golangci-lint-tool-module"]["ceiling"]["pattern"]
        self.pattern = re.compile(pattern, re.MULTILINE)

    def version(self, text):
        match = self.pattern.search(text)
        return match and match.group("version")

    def test_matches_major_version_paths_direct_and_indirect(self):
        cases = {
            "\tgithub.com/golangci/golangci-lint/v2 v2.15.0 // indirect": "2.15.0",
            "\tgithub.com/golangci/golangci-lint/v2 v2.15.0": "2.15.0",
            "\tgithub.com/golangci/golangci-lint/v3 v3.1.0 // indirect": "3.1.0",
            "require github.com/golangci/golangci-lint/v3 v3.1.0": "3.1.0",
        }
        for line, expected in cases.items():
            with self.subTest(line=line):
                self.assertEqual(self.version(line), expected)

    def test_rejects_command_paths_and_lookalike_modules(self):
        for line in (
            "tool github.com/golangci/golangci-lint/v2/cmd/golangci-lint",
            "\tgithub.com/golangci/golangci-lint-other/v2 v2.0.0",
            "\tgithub.com/golangci/golines v0.16.0",
            "\tgithub.com/golangci/golangci-lint/v2/cmd/golangci-lint v2.15.0",
        ):
            with self.subTest(line=line):
                self.assertIsNone(self.version(line))


class PolicyValidationTest(PatchedTest):
    def assert_rejected(self, dependency_id, policy):
        report.DEPENDENCIES[dependency_id]["policy"] = policy
        with self.assertRaises(report.CheckError):
            report.validate_policy()

    def test_the_embedded_policy_is_valid(self):
        report.validate_policy()

    def test_an_open_upper_bound_needs_a_ceiling(self):
        self.assert_rejected("uv", {"min_inclusive": "0.7.0"})

    def test_a_ceiling_entry_may_omit_the_upper_bound(self):
        self.assertNotIn("max_exclusive", report.DEPENDENCIES["golangci-lint"]["policy"])
        report.validate_policy()

    def test_malformed_bounds_are_rejected(self):
        self.assert_rejected("golangci-lint", {"min_inclusive": "2"})
        self.assert_rejected("golangci-lint", {"min_inclusive": "2.0.0", "max_exclusive": "3"})
        self.assert_rejected("uv", {"min_inclusive": "0.7", "max_exclusive": "0.8.0"})

    def test_an_empty_range_is_rejected(self):
        self.assert_rejected("golangci-lint", {"min_inclusive": "3.0.0", "max_exclusive": "2.0.0"})

    def test_unknown_policy_bounds_are_rejected(self):
        self.assert_rejected("golangci-lint", {"min_inclusive": "2.0.0", "max": "3.0.0"})

    def test_only_pinned_entries_may_have_a_ceiling(self):
        report.DEPENDENCIES["fedora-base"]["ceiling"] = {"file": "a", "pattern": "(?P<version>x)"}
        with self.assertRaises(report.CheckError):
            report.validate_policy()

    def test_a_ceiling_needs_a_version_group(self):
        report.DEPENDENCIES["golangci-lint"]["ceiling"]["pattern"] = r"^ARG X=(\S+)$"
        with self.assertRaises(report.CheckError):
            report.validate_policy()


if __name__ == "__main__":
    unittest.main()
