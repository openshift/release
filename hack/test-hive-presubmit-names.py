#!/usr/bin/env python3
"""Exercise the Hive master presubmit command blocks without provisioning AWS resources."""

import os
from pathlib import Path
import subprocess
import unittest

import yaml


ROOT = Path(__file__).resolve().parents[1]
SINGLE_PR = {"JOB_TYPE": "presubmit", "PULL_NUMBER": "3034"}
BATCH = {
    "JOB_TYPE": "batch",
    "BUILD_ID": "1234567890123456789",
    "PULL_REFS": "master:" + "a" * 40 + ",3034:" + "b" * 40 + ",3044:" + "c" * 40,
}
SHELL_STUBS = r"""
cat() { printf '%s\n' fake-credential; }
date() { printf '%s\n' "$TEST_TIMESTAMP"; }
make() {
    # Read the exported name in a child shell and mirror Hive's pool argument expansion.
    bash -eu -c '
        target=$1
        REAL_POOL_NAME=$CLUSTER_NAME
        set -- $REAL_POOL_NAME
        printf "%s\n" "$target" "$#" "$@"
        exit "$TEST_MAKE_STATUS"
    ' bash "$1"
}
"""


class HivePresubmitNamesTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.commands = {}
        for org in ("openshift", "openshift-priv"):
            path = ROOT / f"ci-operator/config/{org}/hive/{org}-hive-master.yaml"
            config = yaml.safe_load(path.read_text(encoding="utf-8"))
            tests = {test["as"]: test for test in config["tests"]}
            for target in ("e2e", "e2e-pool"):
                step, = tests[target]["steps"]["test"]
                cls.commands[org, target] = step["commands"]

    def run_step(self, commands, identity, timestamp="1796318805", make_status="0"):
        # ci-operator prepends set -eu to inline multi-stage commands.
        return subprocess.run(
            ["bash", "-eu", "-c", SHELL_STUBS + commands],
            env={"PATH": os.defpath, "TEST_TIMESTAMP": timestamp, "TEST_MAKE_STATUS": make_status, **identity},
            capture_output=True,
            text=True,
            check=False,
        )

    def pool_name(self, result, target):
        self.assertEqual(result.returncode, 0, result.stderr)
        command, arg_count, *names = result.stdout.splitlines()
        self.assertEqual(command, f"test-{target}")
        self.assertEqual(arg_count, "1")
        self.assertEqual(len(names), 1)
        name, = names
        self.assertRegex(name, r"^hiveci-[0-9a-f]+(-[0-9a-f]+)?$")
        self.assertLessEqual(len(name), 21)
        return name

    def test_single_pr_keeps_legacy_name(self):
        for (org, target), commands in self.commands.items():
            with self.subTest(org=org, target=target):
                result = self.run_step(commands, SINGLE_PR)
                self.assertEqual(self.pool_name(result, target), "hiveci-6b11a655-bda")

    def test_batch_names_are_stable_and_differ_by_build_id(self):
        for (org, target), commands in self.commands.items():
            with self.subTest(org=org, target=target):
                original = self.pool_name(self.run_step(commands, BATCH), target)
                repeated = self.run_step(commands, {**BATCH, "PULL_NUMBER": ""}, timestamp="1796318806")
                self.assertEqual(self.pool_name(repeated, target), original)
                other_build = self.run_step(commands, {**BATCH, "BUILD_ID": "1234567890123456790"})
                self.assertNotEqual(self.pool_name(other_build, target), original)

    def test_missing_identity_fails_before_make(self):
        for (org, target), commands in self.commands.items():
            for missing in ("BUILD_ID", "PULL_REFS"):
                with self.subTest(org=org, target=target, missing=missing):
                    identity = {key: value for key, value in BATCH.items() if key != missing}
                    result = self.run_step(commands, identity)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(f"{missing} is required", result.stderr)
                    self.assertEqual(result.stdout, "")
            with self.subTest(org=org, target=target, missing="PULL_NUMBER"):
                result = self.run_step(commands, {**BATCH, "JOB_TYPE": "presubmit"})
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("PULL_NUMBER is required", result.stderr)
                self.assertEqual(result.stdout, "")

    def test_make_failure_still_fails_the_step(self):
        for (org, target), commands in self.commands.items():
            with self.subTest(org=org, target=target):
                result = self.run_step(commands, BATCH, make_status="42")
                self.assertEqual(result.returncode, 42, result.stderr)


if __name__ == "__main__":
    unittest.main()
