#!/usr/bin/env python3
"""Static contract checks for the assisted QE step registry.

The host-side behavior (timeouts, stopping, JUnit sanitizing, credentials)
lives in the KNI repo under ci/ and has its own unit tests there. These
checks only pin the launcher contract: shell syntax, step order, and that
every launcher talks to the host through the verified-pin ci tools.
"""
from pathlib import Path
import subprocess
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1] / "ci-operator/step-registry/assisted/qe"
PHASES = ("cleanup", "setup", "regression", "gather", "release")
PINNED_REF = "88fdcdc314607dd480fcdea80e6eaf030b830178"


def commands(phase):
    name = phase.replace("/", "-")
    return (ROOT / phase / f"assisted-qe-{name}-commands.sh").read_text()


def ref(phase):
    name = phase.replace("/", "-")
    return yaml.safe_load((ROOT / phase / f"assisted-qe-{name}-ref.yaml").read_text())


class LauncherContractTests(unittest.TestCase):
    def test_shell_syntax(self):
        for phase in PHASES:
            path = ROOT / phase / f"assisted-qe-{phase.replace('/', '-')}-commands.sh"
            result = subprocess.run(["bash", "-n", str(path)], capture_output=True, text=True, check=False)
            self.assertEqual(result.returncode, 0, f"{path}: {result.stderr}")

    def test_workflow_step_order(self):
        workflow = yaml.safe_load((ROOT / "regression" / "assisted-qe-regression-workflow.yaml").read_text())
        steps = workflow["workflow"]["steps"]
        self.assertEqual([s["ref"] for s in steps["pre"]],
                         ["assisted-qe-cleanup", "assisted-qe-setup", "assisted-qe-regression"])
        self.assertEqual([s["ref"] for s in steps["post"]],
                         ["assisted-qe-gather", "assisted-qe-release"])

    def test_every_step_ref_exists_and_is_a_ref(self):
        for phase in PHASES:
            self.assertEqual(ref(phase)["ref"]["from"], "dev-scripts")

    def test_launchers_use_pinned_ci_tools(self):
        # Cleanup and setup clone and verify the pinned ci tools themselves.
        for phase in ("cleanup", "setup"):
            text = commands(phase)
            self.assertIn(PINNED_REF, text)
            self.assertIn("rev-parse HEAD", text)
        # Regression, gather and release use the helper exported by setup.
        for phase in ("regression", "gather", "release"):
            text = commands(phase)
            self.assertIn("source \"${SHARED_DIR}/qe-ssh.sh\"", text)
            self.assertIn("qe_ci_dir", text)

    def test_public_output_has_no_internal_url(self):
        for phase in PHASES:
            self.assertNotIn("datahub.html", commands(phase))
            self.assertNotIn("datahub-url.txt", commands(phase))

    def test_gather_is_fail_closed_on_stop(self):
        text = commands("gather")
        self.assertIn("stop_run.py", text)
        self.assertIn("status=1", text)
        self.assertIn("results-status.txt", text)

    def test_release_and_gather_run_on_host(self):
        expected = {
            "gather": ("$ci_dir/ci/lib/stop_run.py", "$ci_dir/ci/lib/junit.py",
                       "$ci_dir/ci/steps/gather/datahub.py"),
            "release": ("$ci_dir/ci/steps/release/release.py",),
        }
        for phase, paths in expected.items():
            text = commands(phase)
            for path in paths:
                self.assertIn(path, text)


if __name__ == "__main__":
    unittest.main()
