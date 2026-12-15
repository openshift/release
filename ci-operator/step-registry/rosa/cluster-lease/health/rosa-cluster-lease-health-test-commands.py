#!/usr/bin/env python3
"""Offline recovery fixtures for rosa-cluster-lease-health-commands.sh.

Run from the repository root:

    python3 ci-operator/step-registry/rosa/cluster-lease/health/\
rosa-cluster-lease-health-test-commands.py

This harness is not a registry step. It lives beside the step it exercises so
that it stays inside the rosa OWNERS scope, and it carries the
`rosa-cluster-lease-health*-commands.py` name because the step-registry loader
rejects any other file name in a step directory.
"""

import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest


STEP = Path(__file__).resolve().parent / "rosa-cluster-lease-health-commands.sh"
PREFIX = "rosa-cluster-lease/"
SENSITIVE_OUTPUT = "fixture-sensitive-output"


def mock_command(command, arguments):
    base = Path(os.environ["FIXTURE_DIR"])
    settings = json.loads((base / "settings.json").read_text(encoding="utf-8"))
    with (base / "calls.jsonl").open("a", encoding="utf-8") as calls:
        calls.write(json.dumps([command, *arguments]) + "\n")
    if command == "ocm":
        return mock_ocm(arguments, settings)
    assert command == "oc"
    if arguments[0] == "--kubeconfig=" + str(base / "host-kubeconfig"):
        return mock_lease_oc(arguments, base)
    return mock_cluster_oc(arguments, base, settings)


def mock_ocm(arguments, settings):
    if arguments[0] == "login":
        return 0
    if arguments[0] == "get" and arguments[1].endswith("/credentials"):
        print(settings.get("credentials", json.dumps({"kubeconfig": SENSITIVE_OUTPUT})))
        print(SENSITIVE_OUTPUT, file=sys.stderr)
        return settings.get("credentials_exit", 0)
    if arguments[0] == "get":
        print(json.dumps({"status": {"state": settings.get("ocm_status", "ready")}}))
        return 0
    raise AssertionError(f"Unexpected mock OCM command: {arguments}")


def mock_lease_oc(arguments, base):
    if arguments[1:4] == ["get", "configmap", "rosa-cluster-lease-config"]:
        print("rbac-permissions-operator")
        return 0
    if arguments[1:3] == ["get", "configmap"]:
        print((base / "inventory.json").read_text(encoding="utf-8"))
        return 0
    if arguments[1:3] == ["patch", "configmap"]:
        patch = json.loads(arguments[arguments.index("-p") + 1])
        inventory = json.loads((base / "inventory.json").read_text(encoding="utf-8"))
        cluster = next(item for item in inventory["items"]
                       if item["metadata"]["name"] == arguments[3])
        for field, values in patch["metadata"].items():
            cluster["metadata"][field].update(values)
        (base / "inventory.json").write_text(json.dumps(inventory), encoding="utf-8")
        return 0
    raise AssertionError(f"Unexpected mock lease command: {arguments}")


def mock_cluster_oc(arguments, base, settings):
    kubeconfig = next(value.split("=", 1)[1] for value in arguments
                      if value.startswith("--kubeconfig="))
    assert Path(kubeconfig).read_text(encoding="utf-8").strip() == SENSITIVE_OUTPUT
    if arguments[1:3] == ["get", "clusterpackage"]:
        if settings.get("cp_unavailable"):
            return 1
        print(json.dumps({"items": [{"metadata": {"name": "rbac-permissions-operator"},
                                    "status": {"conditions": [{"type": "Available",
                                        "status": settings.get("cp_available", "True")}]
                                               }}]}))
        return 0
    if arguments[:5] == ["auth", "can-i", "create", "configmaps", "--as=dedicated-admin-check"]:
        assert "--as-group=dedicated-admins" in arguments
        assert arguments[arguments.index("-n") + 1] == "dedicated-admin"
        assert "--request-timeout=30s" in arguments
        results = settings.get("rbac_results", [settings.get("rbac_result", "yes")])
        calls = [json.loads(line) for line in (base / "calls.jsonl").read_text().splitlines()]
        probes = sum(call[0:3] == ["oc", "auth", "can-i"] for call in calls)
        print(results[min(probes - 1, len(results) - 1)])
        print(SENSITIVE_OUTPUT, file=sys.stderr)
        return settings.get("rbac_exit", 0)
    raise AssertionError(f"Unexpected mock cluster command: {arguments}")


class LeaseHealthRecoveryTests(unittest.TestCase):
    def setUp(self):
        self.base = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.base)
        self.calls = []
        self.before = {}
        self.after = {}
        self.report = ""
        for name in ("bin", "profile", "artifacts", "tmp"):
            (self.base / name).mkdir()
        (self.base / "host-kubeconfig").touch()
        (self.base / "profile/ocm-token").write_text("fixture-token", encoding="utf-8")
        for command in ("oc", "ocm"):
            executable = self.base / "bin" / command
            executable.write_text(
                "#!/bin/bash\nexec " + shlex.quote(sys.executable) + " "
                + shlex.quote(str(Path(__file__).resolve())) + " --mock " + command + ' "$@"\n',
                encoding="utf-8")
            executable.chmod(0o755)
        script = STEP.read_text(encoding="utf-8")
        host_path = "/etc/rosa-cluster-lease-manager/kubeconfig"
        self.assertEqual(script.count(host_path), 1)
        (self.base / "health.sh").write_text(
            script.replace(host_path, str(self.base / "host-kubeconfig")), encoding="utf-8")

    def _run_step(self, statuses=("error",), **settings):
        inventory = {"items": [
            {"metadata": {"name": f"fixture-{index}", "labels": {PREFIX + "status": status},
                          "annotations": {PREFIX + "error-reason": "previous error",
                                          PREFIX + "error-at": "previous timestamp"}},
             "data": {"cluster-id": f"fixture-id-{index}"}}
            for index, status in enumerate(statuses)]}
        (self.base / "inventory.json").write_text(json.dumps(inventory), encoding="utf-8")
        (self.base / "settings.json").write_text(json.dumps(settings), encoding="utf-8")
        environment = {**os.environ, "PATH": str(self.base / "bin") + ":" + os.environ["PATH"],
                       "FIXTURE_DIR": str(self.base), "CLUSTER_PROFILE_DIR": str(self.base / "profile"),
                       "ARTIFACT_DIR": str(self.base / "artifacts"),
                       "TMPDIR": str(self.base / "tmp"), "STALE_LEASE_HOURS": "4",
                       "OCM_LOGIN_ENV": "staging"}
        result = subprocess.run(["bash", str(self.base / "health.sh")], env=environment,
                                capture_output=True, text=True, check=False, timeout=30)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn(SENSITIVE_OUTPUT, result.stdout + result.stderr)
        self.assertEqual(list((self.base / "tmp").iterdir()), [])
        self.calls = [json.loads(line) for line in
                      (self.base / "calls.jsonl").read_text(encoding="utf-8").splitlines()]
        self.before = inventory
        self.after = json.loads((self.base / "inventory.json").read_text(encoding="utf-8"))
        self.report = (self.base / "artifacts/lease-health-report.txt").read_text(encoding="utf-8")

    def _assert_summary(self, healthy, provisioning, unhealthy, recovered=0):
        """Assert the whole summary line, so every bucket is pinned explicitly.

        The step reports provisioning leases in their own bucket rather than
        counting them as healthy, so an assertion that only named healthy and
        unhealthy would silently tolerate a lease landing in the wrong one.
        """
        self.assertIn(f"Summary: {healthy} healthy, {provisioning} provisioning, "
                      f"{unhealthy} unhealthy, {recovered} recovered\n", self.report)

    def _assert_retained(self, rbac_reason=None):
        """Assert the single fixture lease kept its error status and diagnostics.

        rbac_reason names the retain reason the RBAC gate must have reported, so
        a probe that fails closed for the wrong reason is still a failure. Pass
        None for the checks that short-circuit before the gate runs; the gate's
        report line must then be absent entirely.
        """
        self.assertEqual(self.after, self.before)
        self.assertFalse(any("patch" in call for call in self.calls))
        self.assertNotIn("RESTORED", self.report)
        self._assert_summary(healthy=0, provisioning=0, unhealthy=1)
        if rbac_reason is None:
            self.assertNotIn("  RBAC:", self.report)
        else:
            self.assertIn("  RBAC: dedicated-admins permissions not verified: "
                          f"{rbac_reason} (error retained)\n", self.report)

    def _assert_credentials_skipped(self):
        self._assert_retained("cluster kubeconfig unavailable, probe skipped")
        host_argument = "--kubeconfig=" + str(self.base / "host-kubeconfig")
        self.assertFalse(any(call[0] == "oc" and call[1] != host_argument for call in self.calls))

    def test_verified_rbac_restores_error(self):
        self._run_step()
        metadata = self.after["items"][0]["metadata"]
        self.assertEqual(metadata["labels"][PREFIX + "status"], "available")
        self.assertEqual(metadata["annotations"][PREFIX + "error-reason"], "")
        self.assertEqual(metadata["annotations"][PREFIX + "error-at"], "")
        self.assertIn("RESTORED to available", self.report)
        self._assert_summary(healthy=1, provisioning=0, unhealthy=0)
        probes = [call for call in self.calls if call[:3] == ["oc", "auth", "can-i"]]
        packages = [call for call in self.calls if call[2:4] == ["get", "clusterpackage"]]
        self.assertEqual(len(probes), 1)
        self.assertEqual(len(packages), 1)
        self.assertIn(packages[0][1], probes[0])
        self.assertEqual(sum(call[0] == "ocm" and call[-1].endswith("/credentials")
                             for call in self.calls), 1)

    def test_denial_retains_error(self):
        """`oc auth can-i` prints "no" and exits non-zero when it denies.

        That non-zero exit is the documented denial signal, not an error, so a
        denial has to be recognised by its output whatever the exit status.
        This is the shape the lease controller reports when dedicated-admins
        lose their permissions, and mislabelling it as a failed probe would
        point whoever reads the report at the wrong problem.
        """
        for exit_code in (1, 0):
            with self.subTest(exit_code=exit_code):
                self._run_step(rbac_result="no", rbac_exit=exit_code)
                self._assert_retained("probe denied")

    def test_inconclusive_probe_retains_error(self):
        """A probe that succeeded without answering exactly "yes" or "no"."""
        for output in ("", "unknown", "YES", "yes\nwarning", " yes", "yes "):
            with self.subTest(output=output):
                self._run_step(rbac_result=output)
                self._assert_retained("probe inconclusive")

    def test_failed_probe_retains_error(self):
        """A probe that exited non-zero without printing a denial."""
        for output in ("", "unknown", "yes"):
            with self.subTest(output=output):
                self._run_step(rbac_result=output, rbac_exit=1)
                self._assert_retained("probe failed")

    def test_credentials_failure_retains_error(self):
        self._run_step(credentials_exit=1)
        self._assert_credentials_skipped()

    def test_missing_credentials_retains_error(self):
        self._run_step(credentials="{}")
        self._assert_credentials_skipped()

    def test_null_credentials_retains_error(self):
        self._run_step(credentials='{"kubeconfig": null}')
        self._assert_credentials_skipped()

    def test_empty_credentials_retains_error(self):
        self._run_step(credentials='{"kubeconfig": ""}')
        self._assert_credentials_skipped()

    def test_malformed_credentials_retains_error(self):
        self._run_step(credentials="not json")
        self._assert_credentials_skipped()

    def test_clusterpackage_failure_retains_error(self):
        self._run_step(cp_available="False")
        self._assert_retained()
        self.assertFalse(any(call[:3] == ["oc", "auth", "can-i"] for call in self.calls))

    def test_ocm_not_ready_retains_error(self):
        self._run_step(ocm_status="installing")
        self._assert_retained()
        self.assertFalse(any(call[:3] == ["oc", "auth", "can-i"] for call in self.calls))

    def test_clusterpackage_list_failure_preserves_existing_recovery_policy(self):
        self._run_step(cp_unavailable=True)
        self.assertEqual(self.after["items"][0]["metadata"]["labels"][PREFIX + "status"],
                         "available")
        self.assertIn("RESTORED to available", self.report)

    def test_non_error_leases_preserve_existing_behavior(self):
        self._run_step(statuses=("available", "in-use", "provisioning"), rbac_result="no")
        self.assertEqual(self.after, self.before)
        self.assertFalse(any(call[:3] == ["oc", "auth", "can-i"] for call in self.calls))
        self._assert_summary(healthy=2, provisioning=1, unhealthy=0)

    def test_rbac_result_does_not_leak_between_clusters(self):
        self._run_step(statuses=("error", "error", "error"), rbac_results=["yes", "no", ""])
        self.assertEqual(self.after["items"][0]["metadata"]["labels"][PREFIX + "status"],
                         "available")
        self.assertEqual(self.after["items"][1:], self.before["items"][1:])
        self.assertEqual(self.report.count("RESTORED to available"), 1)
        self._assert_summary(healthy=1, provisioning=0, unhealthy=2)


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "--mock":
        sys.exit(mock_command(sys.argv[2], sys.argv[3:]))
    unittest.main()
