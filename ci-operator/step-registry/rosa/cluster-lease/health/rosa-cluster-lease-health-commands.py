#!/usr/bin/env python3
"""Offline recovery fixtures for rosa-cluster-lease-health-commands.sh.

Run from the repository root:

    python3 ci-operator/step-registry/rosa/cluster-lease/health/\
rosa-cluster-lease-health-commands.py

This harness is not a registry step. It lives beside the step it exercises so
that it stays inside the rosa OWNERS scope, which constrains its file name
twice over:

* `load.Registry` walks every file under the registry and fails with "invalid
  file name" on anything other than `OWNERS`, Markdown, the registry
  YAML/metadata files, and `<dir-prefix>-commands.<ext>`. Only that last slot
  fits a helper script, so the name must keep the `-commands.py` suffix.
* `config.GetChangedRegistrySteps` turns a changed `*-commands.<ext>` file into
  the ref named by the part before `-commands`, and fails pj-rehearse outright
  when no such ref exists. The prefix must therefore be exactly
  `rosa-cluster-lease-health`, naming the real ref this harness exercises,
  rather than a `-test` variant that resolves to nothing.

ci-operator ignores this file: the ref's `commands` field points at
`rosa-cluster-lease-health-commands.sh`. Pairing an auxiliary `-commands.py`
with the step's `-commands.sh` follows existing registry practice, for example
`ipi/conf/vsphere/dns`.
"""

import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest


STEP = Path(__file__).resolve().parent / "rosa-cluster-lease-health-commands.sh"
PREFIX = "rosa-cluster-lease/"
SENSITIVE_OUTPUT = "fixture-sensitive-output"
DEFAULT_PACKAGE = "rbac-permissions-operator"
CONDITIONS_ARTIFACT = "lease-clusterpackage-conditions.jsonl"
def conditions_report_line(lease_index=0):
    """The report line pointing at a lease's record, joined by position."""
    return f"  ClusterPackage conditions: {CONDITIONS_ARTIFACT} (leaseIndex {lease_index})\n"


CONDITIONS_REPORT_LINE = conditions_report_line()
CONDITIONS_FAILED_REPORT_LINE = "  ClusterPackage conditions: not recorded\n"
SCAN_INCOMPLETE_REPORT_LINE = "  ClusterPackage scan incomplete: issues may be unreported\n"
# Caps the step applies to the diagnostic artifact. Mirrored here so the
# fixtures assert the documented bound rather than whatever the step emits.
MAX_PACKAGES = 20
MAX_CONDITIONS = 8
MAX_INPUT_CHARS = 1000000
MAX_RECORD_CHARS = 65536
SAFE_TIMESTAMP = re.compile(
    r"\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]{1,9})?Z\Z")
UNRECOGNIZED = "?unrecognized"
PROJECTIONS = ("list", "skipped-oversized")


def _shell_vocabularies():
    """The closed vocabularies the step may print, read from the step itself.

    Read rather than restated so the two cannot drift, and so a vocabulary
    widened in the step is covered by these fixtures on the next run. What the
    fixtures pin is the *closure* property -- that no value outside these
    lists can reach the artifact -- plus, in the behavioural tests below,
    specific literals the projection must preserve exactly.
    """
    script = STEP.read_text(encoding="utf-8")
    packages = re.search(r'^CP_KNOWN_PACKAGES="([^"]*)"', script, re.M).group(1).split()
    vocabularies = {"packages": packages}
    for name in ("known_types", "known_statuses", "known_reasons"):
        body = re.search(rf"^def {name}:\s*\[(.*?)\];", script, re.M | re.S).group(1)
        vocabularies[name] = re.findall(r'"([^"]*)"', body)
        assert vocabularies[name], name
    return vocabularies


VOCABULARIES = _shell_vocabularies()
KNOWN_PACKAGES = VOCABULARIES["packages"]
# Every string a record is allowed to contain, besides a valid timestamp.
ALLOWED_STRINGS = frozenset(
    [UNRECOGNIZED, *PROJECTIONS, *KNOWN_PACKAGES, *VOCABULARIES["known_types"],
     *VOCABULARIES["known_statuses"], *VOCABULARIES["known_reasons"]])
# Strings a projected record must never contain, whatever the cluster returns.
FORBIDDEN_IN_ARTIFACT = (SENSITIVE_OUTPUT, "fixture-id-", "condition-message",
                         "fixture-label", "fixture-image", "fixture-phase")


def clusterpackage(name, conditions=None, labels=None, **extra):
    """A ClusterPackage list entry carrying fields the artifact must drop.

    Shaped like a real package-operator ClusterPackage: the metadata, spec and
    the status fields outside `conditions` all exist on the real object, so a
    projection that reached past the four condition fields would show up here.
    """
    package = {"metadata": {"name": name,
                            "uid": "fixture-id-uid",
                            "labels": {"fixture-label": "fixture-label-value"},
                            "annotations": {"fixture-label": "fixture-label-value"}},
               "spec": {"image": "fixture-image:latest"},
               "status": {"phase": "fixture-phase", "revision": 7}}
    if labels is not None:
        package["metadata"]["labels"] = labels
    if conditions is not None:
        package["status"]["conditions"] = conditions
    package.update(extra)
    return package


def condition(condition_type, status, **extra):
    """A condition whose message must never reach the artifact."""
    return {"type": condition_type, "status": status, "observedGeneration": 3,
            "message": f"condition-message for {condition_type}", **extra}


def mock_command(command, arguments):
    base = Path(os.environ["FIXTURE_DIR"])
    settings = json.loads((base / "settings.json").read_text(encoding="utf-8"))
    with (base / "calls.jsonl").open("a", encoding="utf-8") as calls:
        calls.write(json.dumps([command, *arguments]) + "\n")
    if command == "ocm":
        return mock_ocm(arguments, settings)
    assert command == "oc"
    if arguments[0] == "--kubeconfig=" + str(base / "host-kubeconfig"):
        return mock_lease_oc(arguments, base, settings)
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


def mock_lease_oc(arguments, base, settings):
    if arguments[1:4] == ["get", "configmap", "rosa-cluster-lease-config"]:
        print(settings.get("expected_cps", DEFAULT_PACKAGE))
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
        assert "-l" in arguments
        assert arguments[arguments.index("-l") + 1] == "hive.openshift.io/managed=true"
        assert "--request-timeout=15s" in arguments
        if settings.get("cp_unavailable"):
            return 1
        print(settings.get("cp_items") or json.dumps(
            {"items": [{"metadata": {"name": DEFAULT_PACKAGE},
                        "status": {"conditions": [
                            {"type": "Available",
                             "status": settings.get("cp_available", "True")}]}}]}))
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
        self.conditions_text = None
        self.conditions = None
        self.stdout = ""
        self.stderr = ""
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
        # Start every run from a clean slate so a test that runs the step more
        # than once reads this run's calls and artifacts, not their union.
        shutil.rmtree(self.base / "artifacts")
        (self.base / "artifacts").mkdir()
        (self.base / "calls.jsonl").unlink(missing_ok=True)
        environment = {**os.environ, "PATH": str(self.base / "bin") + ":" + os.environ["PATH"],
                       "FIXTURE_DIR": str(self.base), "CLUSTER_PROFILE_DIR": str(self.base / "profile"),
                       "ARTIFACT_DIR": str(self.base / "artifacts"),
                       "TMPDIR": str(self.base / "tmp"), "STALE_LEASE_HOURS": "4",
                       "OCM_LOGIN_ENV": "staging"}
        result = subprocess.run(["bash", str(self.base / "health.sh")], env=environment,
                                capture_output=True, text=True, check=False, timeout=30)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn(SENSITIVE_OUTPUT, result.stdout + result.stderr)
        self.stdout, self.stderr = result.stdout, result.stderr
        self.assertEqual(list((self.base / "tmp").iterdir()), [])
        self.calls = [json.loads(line) for line in
                      (self.base / "calls.jsonl").read_text(encoding="utf-8").splitlines()]
        self.before = inventory
        self.after = json.loads((self.base / "inventory.json").read_text(encoding="utf-8"))
        self.report = (self.base / "artifacts/lease-health-report.txt").read_text(encoding="utf-8")
        artifact = self.base / "artifacts" / CONDITIONS_ARTIFACT
        # None means the step wrote no artifact at all, which several fixtures
        # assert; an empty list would hide that from them.
        self.conditions_text = artifact.read_text(encoding="utf-8") if artifact.exists() else None
        if self.conditions_text is not None:
            for forbidden in FORBIDDEN_IN_ARTIFACT:
                self.assertNotIn(forbidden, self.conditions_text)
            for line in self.conditions_text.splitlines():
                self.assertLessEqual(len(line), MAX_RECORD_CHARS)
            self.conditions = [json.loads(line)
                               for line in self.conditions_text.splitlines()]
            # The central guarantee applies to every record the step writes,
            # so it is checked here rather than only where a fixture asks for
            # a record. A fixture cannot opt out of it by not looking.
            for record in self.conditions:
                self._assert_closed_vocabulary(record)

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

    def _assert_vocabulary(self, value):
        """A projected identifier is absent, or a literal from the vocabulary.

        Character filtering and clipping are not sanitization here: the
        artifact is published, and a private DNS name or a leaked token
        survives both unchanged. The projection must emit a literal it
        matched, never bytes it read, so the only values allowed through are
        the vocabulary's own and the categorical fallback.
        """
        if value is None:
            return
        self.assertIsInstance(value, str)
        self.assertIn(value, ALLOWED_STRINGS)

    def _assert_closed_vocabulary(self, node):
        """No string anywhere in a record falls outside the closed vocabulary.

        Walks the whole record rather than the fields the schema names, so a
        future field that forwards an input value is caught even though no
        fixture asserts on it directly.
        """
        if isinstance(node, dict):
            for value in node.values():
                self._assert_closed_vocabulary(value)
        elif isinstance(node, list):
            for value in node:
                self._assert_closed_vocabulary(value)
        elif isinstance(node, str):
            if not SAFE_TIMESTAMP.match(node):
                self.assertIn(node, ALLOWED_STRINGS)

    def _assert_timestamp(self, value):
        """A projected transition time is absent, or a bounded RFC3339 UTC instant.

        The length bound matters as much as the shape: an RFC3339 prefix is no
        licence for an unbounded string to ride into the artifact.
        """
        if value is None:
            return
        self.assertIsInstance(value, str)
        self.assertRegex(value, SAFE_TIMESTAMP)

    def _conditions_record(self, lease=0):
        """The single bounded record the step wrote for one lease.

        Every record is checked against the documented projection and caps
        here, so each fixture only has to assert the behaviour it is about.
        """
        self.assertIsNotNone(self.conditions_text, "no ClusterPackage conditions artifact")
        matches = [record for record in self.conditions if record["leaseIndex"] == lease]
        self.assertEqual(len(matches), 1, self.conditions_text)
        record = matches[0]
        self.assertEqual(set(record), {"leaseIndex", "detectedAt", "projection",
                                       "caps", "degraded", "missing"})
        self.assertEqual(record["caps"], {"packages": MAX_PACKAGES,
                                          "conditionsPerPackage": MAX_CONDITIONS,
                                          "inputChars": MAX_INPUT_CHARS,
                                          "recordChars": MAX_RECORD_CHARS})
        self.assertIn(record["projection"], PROJECTIONS)
        self.assertIsInstance(record["leaseIndex"], int)
        self._assert_closed_vocabulary(record)
        self.assertIsNotNone(record["detectedAt"])
        self._assert_timestamp(record["detectedAt"])
        for group in ("degraded", "missing"):
            packages = record[group]["packages"]
            self.assertLessEqual(len(packages), MAX_PACKAGES)
            self.assertEqual(record[group]["recorded"], len(packages))
            self.assertLessEqual(record[group]["recorded"], record[group]["total"])
            self.assertIsInstance(record[group]["scanComplete"], bool)
        for name in record["missing"]["packages"]:
            self._assert_vocabulary(name)
        for package in record["degraded"]["packages"]:
            self.assertEqual(set(package), {"name", "inListResponse", "availablePresent",
                                            "availableStatus", "conditionsTotal",
                                            "conditions"})
            self._assert_vocabulary(package["name"])
            self._assert_vocabulary(package["availableStatus"])
            self.assertLessEqual(len(package["conditions"]), MAX_CONDITIONS)
            self.assertLessEqual(len(package["conditions"]), package["conditionsTotal"])
            if not package["availablePresent"]:
                self.assertIsNone(package["availableStatus"])
            for entry in package["conditions"]:
                self.assertEqual(set(entry),
                                 {"type", "status", "reason", "lastTransitionTime"})
                for field in ("type", "status", "reason"):
                    self._assert_vocabulary(entry[field])
                self._assert_timestamp(entry["lastTransitionTime"])
        return record

    def _clusterpackage_warnings(self):
        """The ClusterPackage warnings this change adds, from the step's log.

        Returned separately from the rest of the log because the step's
        pre-existing lines do name the lease, deliberately, and only these
        new ones are held to the artifact's correlation scheme.
        """
        return [line for line in self.stderr.splitlines()
                if "WARNING:" in line and "ClusterPackage" in line]

    def _assert_warnings_name_no_lease(self, *expected):
        """Each new warning cites the lease by index, never by name."""
        warnings = self._clusterpackage_warnings()
        self.assertEqual(len(warnings), len(expected), warnings)
        for warning, text in zip(warnings, expected):
            self.assertIn(text, warning)
            for item in self.before["items"]:
                self.assertNotIn(item["metadata"]["name"], warning)
                self.assertNotIn(item["data"]["cluster-id"], warning)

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

    def test_degraded_clusterpackage_conditions_are_recorded(self):
        """The degraded package's conditions are projected, nothing else is.

        The fixture package carries a message, labels, annotations, a uid and
        a spec image alongside its conditions, and the list holds a healthy
        package too. Only the flagged package's condition type, status, reason
        and transition time may survive the projection.
        """
        self._run_step(cp_items=json.dumps({"items": [
            clusterpackage(DEFAULT_PACKAGE, [
                condition("Available", "False", reason="ProbeFailure",
                          lastTransitionTime="2026-12-14T10:11:12Z"),
                condition("Progressing", "True",
                          reason="LatestRevisionPendingSuccess")]),
            clusterpackage("osd-metrics-exporter", [condition("Available", "True")])]}))
        record = self._conditions_record()
        self.assertEqual(record["projection"], "list")
        self.assertEqual(record["missing"],
                         {"total": 0, "recorded": 0, "scanComplete": True, "packages": []})
        self.assertEqual(record["degraded"]["total"], 1)
        self.assertTrue(record["degraded"]["scanComplete"])
        self.assertEqual(record["degraded"]["packages"], [{
            "name": DEFAULT_PACKAGE,
            "inListResponse": True,
            "availablePresent": True,
            "availableStatus": "False",
            "conditionsTotal": 2,
            "conditions": [
                {"type": "Available", "status": "False", "reason": "ProbeFailure",
                 "lastTransitionTime": "2026-12-14T10:11:12Z"},
                {"type": "Progressing", "status": "True",
                 "reason": "LatestRevisionPendingSuccess",
                 "lastTransitionTime": None}]}])
        self.assertNotIn("osd-metrics-exporter", self.conditions_text)
        self.assertIn(f"  ClusterPackage issues: degraded:{DEFAULT_PACKAGE}\n", self.report)
        self.assertIn(CONDITIONS_REPORT_LINE, self.report)
        self._assert_retained()

    def test_absent_available_is_distinguished_from_non_true_available(self):
        """Both shapes are degraded, and the record says which one it saw.

        A package with no Available condition and a package reporting
        Available=False are the same decision but different problems, so the
        artifact has to keep them apart rather than flattening both to "not
        available".
        """
        cases = [
            ([condition("Progressing", "True")], False, None, 1),
            ([], False, None, 0),
            ([condition("Available", "False")], True, "False", 1),
            ([condition("Available", "Unknown")], True, "Unknown", 1),
        ]
        for conditions, present, status, total in cases:
            with self.subTest(conditions=conditions):
                self._run_step(cp_items=json.dumps(
                    {"items": [clusterpackage(DEFAULT_PACKAGE, conditions)]}))
                package = self._conditions_record()["degraded"]["packages"][0]
                self.assertTrue(package["inListResponse"])
                self.assertEqual(package["availablePresent"], present)
                self.assertEqual(package["availableStatus"], status)
                self.assertEqual(package["conditionsTotal"], total)
                self.assertIn(f"  ClusterPackage issues: degraded:{DEFAULT_PACKAGE}\n",
                              self.report)

    def test_healthy_cluster_writes_no_conditions_artifact(self):
        """Nothing is flagged, so there is nothing to explain."""
        self._run_step()
        self.assertIsNone(self.conditions_text)
        self.assertNotIn("ClusterPackage issues", self.report)
        self.assertNotIn(CONDITIONS_REPORT_LINE, self.report)
        self.assertIn("RESTORED to available", self.report)

    def test_missing_package_is_recorded_without_inventing_conditions(self):
        """A package that is not in the list has no conditions to report.

        Recording it under `missing` keeps the classification visible without
        presenting an absent package as one whose conditions happened to be
        empty.
        """
        self._run_step(expected_cps=f"{DEFAULT_PACKAGE} ocm-agent-operator",
                       cp_items=json.dumps({"items": [
                           clusterpackage(DEFAULT_PACKAGE, [condition("Available", "True")])]}))
        record = self._conditions_record()
        self.assertEqual(record["degraded"],
                         {"total": 0, "recorded": 0, "scanComplete": True, "packages": []})
        self.assertEqual(record["missing"], {"total": 1, "recorded": 1, "scanComplete": True,
                                             "packages": ["ocm-agent-operator"]})
        self.assertIn("  ClusterPackage issues: missing:ocm-agent-operator\n", self.report)
        self.assertIn(CONDITIONS_REPORT_LINE, self.report)

    def test_hostile_clusterpackage_payload_is_bounded_and_sanitized(self):
        """Ill-typed and unfamiliar values become the fallback, never bytes.

        `_conditions_record` walks every record against the closed vocabulary,
        so this fixture feeds the projection the worst input a cluster could
        return and pins the specific values it must produce for it.
        """
        conditions = [condition("A" * 300, "True\n\u0007 injected",
                                reason="rm -rf / ; echo $(id)",
                                lastTransitionTime="2026-12-14T10:11:12.345Z"),
                      condition("Available", {"nested": "object"},
                                reason=1234, lastTransitionTime=99)]
        conditions += [condition(f"Filler{index}", "True") for index in range(30)]
        self._run_step(expected_cps=DEFAULT_PACKAGE, cp_items=json.dumps({"items": [
            clusterpackage("../../etc/passwd", conditions),
            clusterpackage("no-metadata-name", [condition("Available", "False")],
                           metadata="not-an-object"),
            clusterpackage(DEFAULT_PACKAGE, [condition("Available", "True")])]}))
        record = self._conditions_record()
        self.assertEqual(record["degraded"]["total"], 1)
        package = record["degraded"]["packages"][0]
        self.assertEqual(package["name"], UNRECOGNIZED)
        self.assertEqual(package["conditionsTotal"], 32)
        self.assertEqual(package["availableStatus"], None)
        self.assertTrue(package["availablePresent"])
        # An unfamiliar string becomes the fallback; a non-string becomes null.
        # Neither carries any part of the value it replaced.
        self.assertEqual(package["conditions"][0],
                         {"type": UNRECOGNIZED, "status": UNRECOGNIZED,
                          "reason": UNRECOGNIZED,
                          "lastTransitionTime": "2026-12-14T10:11:12.345Z"})
        self.assertEqual(package["conditions"][1],
                         {"type": "Available", "status": None, "reason": None,
                          "lastTransitionTime": None})

    def test_fallback_is_distinguishable_from_every_approved_value(self):
        """The fallback must not be a value the vocabulary can also match.

        These fixtures read the vocabularies from the step, so a vocabulary
        that contained the fallback would quietly approve it and make an
        unrecognized value indistinguishable from a reported one.
        """
        for name, vocabulary in VOCABULARIES.items():
            with self.subTest(vocabulary=name):
                self.assertNotIn(UNRECOGNIZED, vocabulary)
                self.assertTrue(all(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*", value)
                                    for value in vocabulary), vocabulary)

    def test_unapproved_tokens_cannot_reach_the_artifact(self):
        """A recognizable token survives filtering and clipping; not matching.

        Every planted value is the shape a leak really takes -- a private DNS
        name, an internal API hostname, an access key, a bearer token -- and
        every one of them passes a `[A-Za-z0-9_.-]` filter and a 64-character
        clip untouched. They must not appear anywhere in the artifact, and
        the lines this change adds to the report must not carry them either.

        The step's pre-existing `ClusterPackage issues:` line and the
        error-reason annotation it shares still name packages as the cluster
        reports them. That is deliberately left alone: the report is a human
        diagnostic where the real names are the point, and the annotation is
        written to the lease host rather than published. The lease controller
        reads that annotation too, though it matches only the
        "ClusterPackage:" prefix, so the names themselves are not contractual.
        """
        # Reserved-for-documentation values only (RFC 5737 TEST-NET-1 and
        # RFC 2606 .invalid), and credential shapes that are plainly fake.
        # Each is still made entirely of characters a `[A-Za-z0-9_.-]` filter
        # keeps and is short enough to survive a clip, which is the point.
        planted = {"dns": "ip-192-0-2-7.example.invalid",
                   "api": "api.example-cluster.example.invalid",
                   "key": "EXAMPLEKEYIDNOTREAL0",
                   "token": "sha256-EXAMPLEDIGESTNOTREAL"}
        self._run_step(expected_cps=f"{DEFAULT_PACKAGE} {planted['api']}",
                       cp_items=json.dumps({"items": [
                           clusterpackage(planted["dns"], [
                               condition(planted["key"], planted["token"],
                                         reason=planted["dns"],
                                         lastTransitionTime=planted["api"])],
                               labels={planted["key"]: planted["token"]})]}))
        record = self._conditions_record()
        for value in planted.values():
            self.assertNotIn(value, self.conditions_text)
        self.assertEqual(record["degraded"]["packages"], [{
            "name": UNRECOGNIZED, "inListResponse": True, "availablePresent": False,
            "availableStatus": None, "conditionsTotal": 1,
            "conditions": [{"type": UNRECOGNIZED, "status": UNRECOGNIZED,
                            "reason": UNRECOGNIZED, "lastTransitionTime": None}]}])
        # Both expected packages are absent: the known one is still named,
        # the planted hostname is not.
        self.assertEqual(record["missing"]["packages"], [DEFAULT_PACKAGE, UNRECOGNIZED])
        # Condition-derived values never reach the logs either; only the
        # package name does, through the pre-existing line described above.
        logs = self.report + self.stdout + self.stderr
        for name in ("key", "token"):
            self.assertNotIn(planted[name], logs)
        self.assertNotIn(planted["dns"], conditions_report_line())
        self.assertNotIn(planted["dns"], SCAN_INCOMPLETE_REPORT_LINE)

    def test_oversized_clusterpackage_payload_is_not_projected(self):
        """Past the input cap the names are still recorded, unobserved.

        The artifact stays small and says why it is thin, instead of either
        growing with the response or silently dropping the cluster.
        """
        filler = {"type": "Filler", "status": "True", "message": "m" * 1100}
        self._run_step(cp_items=json.dumps({"items": [
            clusterpackage(DEFAULT_PACKAGE,
                           [condition("Available", "False", reason="ProbeFailure")]),
            clusterpackage("unlisted-bulk-package",
                           [dict(filler) for _ in range(1000)])]}))
        record = self._conditions_record()
        self.assertEqual(record["projection"], "skipped-oversized")
        self.assertEqual([package["name"] for package in record["degraded"]["packages"]],
                         [DEFAULT_PACKAGE, UNRECOGNIZED])
        for package in record["degraded"]["packages"]:
            self.assertFalse(package["inListResponse"])
            self.assertFalse(package["availablePresent"])
            self.assertEqual(package["conditionsTotal"], 0)
            self.assertEqual(package["conditions"], [])

    def test_unparseable_package_marks_the_degraded_list_incomplete(self):
        """A malformed entry truncates the degraded scan the step already ran.

        The scan is unchanged, so the recovery decision is unchanged too; the
        record reports that the list behind it is partial rather than letting
        a short list read as a clean one.
        """
        self._run_step(expected_cps=f"{DEFAULT_PACKAGE} ocm-agent-operator",
                       cp_items=json.dumps({"items": [
                           clusterpackage(DEFAULT_PACKAGE, status="not-an-object")]}))
        record = self._conditions_record()
        self.assertFalse(record["degraded"]["scanComplete"])
        self.assertTrue(record["missing"]["scanComplete"])
        self.assertEqual(record["degraded"]["packages"], [])
        self.assertEqual(record["missing"]["packages"], ["ocm-agent-operator"])
        self.assertIn(SCAN_INCOMPLETE_REPORT_LINE, self.report)

    def test_rfc3339_shaped_timestamp_is_still_length_bounded(self):
        """An RFC3339 prefix must not smuggle an unbounded string through.

        A 2000-digit fractional second satisfies the timestamp shape, and a
        projection that only checked the shape would emit it verbatim and blow
        the record past its cap, costing the cluster its whole record.
        """
        self._run_step(cp_items=json.dumps({"items": [clusterpackage(DEFAULT_PACKAGE, [
            condition("Available", "False",
                      lastTransitionTime="2026-12-14T10:11:12." + "9" * 2000 + "Z"),
            condition("Progressing", "True",
                      lastTransitionTime="2026-12-14T10:11:12+01:00")])]}))
        conditions = self._conditions_record()["degraded"]["packages"][0]["conditions"]
        self.assertEqual([entry["lastTransitionTime"] for entry in conditions], [None, None])

    def test_timestamp_with_trailing_newline_is_dropped(self):
        """`$` is not end-of-string in jq's regex engine, `\\z` is.

        Oniguruma lets `$` match before a final newline, so a timestamp with
        one appended satisfies a `^...$` check and is emitted verbatim --
        a value the projection promises never to pass through unexamined.
        """
        self._run_step(cp_items=json.dumps({"items": [clusterpackage(DEFAULT_PACKAGE, [
            condition("Available", "False", lastTransitionTime="2026-12-14T10:11:12Z\n"),
            condition("Unpacked", "True",
                      lastTransitionTime="\n2026-12-14T10:11:12Z")])]}))
        conditions = self._conditions_record()["degraded"]["packages"][0]["conditions"]
        self.assertEqual([entry["lastTransitionTime"] for entry in conditions], [None, None])
        self.assertNotIn("\\n", self.conditions_text)

    def test_record_stays_under_its_cap_at_maximum_projected_size(self):
        """The caps have to bound the record, not merely describe it.

        Every cap is held at its limit at once — more packages than fit, each
        with more conditions than fit, each field a token longer than fits —
        so the largest record the projection can emit is measured rather than
        assumed to be small.
        """
        conditions = [condition("T" * 200 + str(index), "S" * 200,
                                reason="R" * 200,
                                lastTransitionTime="2026-12-14T10:11:12.123456789Z")
                      for index in range(MAX_CONDITIONS + 4)]
        packages = [clusterpackage(f"pkg-{index:02d}-{'n' * 200}", list(conditions))
                    for index in range(MAX_PACKAGES + 5)]
        self._run_step(expected_cps=" ".join(f"absent-{'m' * 200}-{index}"
                                             for index in range(MAX_PACKAGES + 5)),
                       cp_items=json.dumps({"items": packages}))
        record = self._conditions_record()
        self.assertEqual(record["degraded"]["total"], MAX_PACKAGES + 5)
        self.assertEqual(record["degraded"]["recorded"], MAX_PACKAGES)
        self.assertEqual(record["missing"]["total"], MAX_PACKAGES + 5)
        self.assertEqual(record["missing"]["recorded"], MAX_PACKAGES)
        for package in record["degraded"]["packages"]:
            self.assertEqual(package["conditionsTotal"], MAX_CONDITIONS + 4)
            self.assertEqual(len(package["conditions"]), MAX_CONDITIONS)
        self.assertLess(len(self.conditions_text), MAX_RECORD_CHARS)

    def test_flagged_packages_past_the_cap_are_counted_not_recorded(self):
        """Truncation keeps the true total and the first packages, in order.

        The known packages lead the list so the cap is seen to preserve each
        name it keeps, rather than passing only because every entry already
        collapsed to the fallback.
        """
        names = KNOWN_PACKAGES + [f"unlisted-{index:02d}"
                                  for index in range(MAX_PACKAGES + 5 - len(KNOWN_PACKAGES))]
        packages = [clusterpackage(name, [condition("Available", "False")])
                    for name in names]
        self._run_step(cp_items=json.dumps({"items": packages}))
        record = self._conditions_record()
        self.assertEqual(record["degraded"]["total"], MAX_PACKAGES + 5)
        self.assertEqual([package["name"] for package in record["degraded"]["packages"]],
                         KNOWN_PACKAGES
                         + [UNRECOGNIZED] * (MAX_PACKAGES - len(KNOWN_PACKAGES)))

    def test_both_missing_and_degraded_packages_are_recorded_together(self):
        """The two classifications are independent and must both survive."""
        self._run_step(
            expected_cps=f"{DEFAULT_PACKAGE} ocm-agent-operator route-monitor-operator",
            cp_items=json.dumps({"items": [
                clusterpackage(DEFAULT_PACKAGE, [condition("Available", "False")]),
                clusterpackage("ocm-agent-operator", [condition("Available", "True")])]}))
        record = self._conditions_record()
        self.assertEqual([package["name"] for package in record["degraded"]["packages"]],
                         [DEFAULT_PACKAGE])
        self.assertEqual(record["missing"]["packages"], ["route-monitor-operator"])
        self.assertIn("  ClusterPackage issues: missing:route-monitor-operator "
                      f"degraded:{DEFAULT_PACKAGE}\n", self.report)

    def test_unparseable_list_response_records_nothing(self):
        """A response that is not JSON leaves no record, and no decision changed.

        Everything expected then reads as missing, which is the step's existing
        behaviour; the point here is that the projection fails quietly and says
        so rather than emitting a record built from nothing.
        """
        self._run_step(cp_items="warning: the server is throttling\n{not json")
        self.assertIsNone(self.conditions_text)
        self.assertNotIn(CONDITIONS_REPORT_LINE, self.report)
        self.assertIn(CONDITIONS_FAILED_REPORT_LINE, self.report)
        self.assertIn(f"  ClusterPackage issues: missing:{DEFAULT_PACKAGE}\n", self.report)
        # A response that is not JSON defeats both scans and the projection,
        # so the step reports each of those facts once.
        self._assert_warnings_name_no_lease(
            "WARNING: leaseIndex 0 ClusterPackage scan incomplete, issues may be unreported",
            "WARNING: leaseIndex 0 ClusterPackage conditions not recorded")
        self.assertIn(SCAN_INCOMPLETE_REPORT_LINE, self.report)
        self._assert_retained()

    def test_incomplete_scan_is_reported_even_when_nothing_is_flagged(self):
        """An aborted scan is recorded although the cluster looks clean.

        The scan stops at the malformed entry, so the genuinely degraded
        package behind it is never seen and the lease is restored. The step
        must not let that run read as a clean bill of health. The restore
        itself is the pre-existing policy and is deliberately left alone.
        """
        self._run_step(cp_items=json.dumps({"items": [
            clusterpackage(DEFAULT_PACKAGE, status="not-an-object"),
            clusterpackage("really-degraded", [condition("Available", "False")])]}))
        record = self._conditions_record()
        self.assertFalse(record["degraded"]["scanComplete"])
        self.assertEqual(record["degraded"]["total"], 0)
        self.assertIn(SCAN_INCOMPLETE_REPORT_LINE, self.report)
        self.assertIn(CONDITIONS_REPORT_LINE, self.report)
        self.assertNotIn("ClusterPackage issues", self.report)
        self.assertIn("RESTORED to available", self.report)
        self._assert_warnings_name_no_lease(
            "WARNING: leaseIndex 0 ClusterPackage scan incomplete, "
            "issues may be unreported")

    def test_new_warnings_cite_the_lease_by_index_not_by_name(self):
        """The warnings this change adds correlate the way the artifact does.

        They are published alongside the record, so they carry the inventory
        index rather than the lease ConfigMap name, and the second lease has
        to report its own index rather than a hardcoded one.
        """
        self._run_step(statuses=("error", "error"),
                       cp_items=json.dumps({"items": [
                           clusterpackage(DEFAULT_PACKAGE, status="not-an-object")]}))
        self._assert_warnings_name_no_lease(
            "WARNING: leaseIndex 0 ClusterPackage scan incomplete, issues may be unreported",
            "WARNING: leaseIndex 1 ClusterPackage scan incomplete, issues may be unreported")
        self.assertEqual([record["leaseIndex"] for record in self.conditions], [0, 1])

    def test_incomplete_name_scan_is_reported_beside_its_missing_packages(self):
        """A truncated name scan is what makes a present package look missing.

        `missing` is derived from that scan, so the record has to carry its
        completeness next to it rather than vouching for it with the degraded
        scan's flag.
        """
        self._run_step(cp_items=json.dumps({"items": [
            {"metadata": "not-an-object"},
            clusterpackage(DEFAULT_PACKAGE, [condition("Available", "True")])]}))
        record = self._conditions_record()
        self.assertFalse(record["missing"]["scanComplete"])
        self.assertEqual(record["missing"]["packages"], [DEFAULT_PACKAGE])
        self.assertIn(SCAN_INCOMPLETE_REPORT_LINE, self.report)
        self.assertIn(f"  ClusterPackage issues: missing:{DEFAULT_PACKAGE}\n", self.report)

    def test_conditions_are_recorded_per_lease(self):
        """Each flagged lease gets its own record, joined by inventory position.

        The record names no lease, so the report has to carry the index that
        joins a cluster's section to its record; without that line the
        artifact could not be attributed to a cluster at all.
        """
        self._run_step(statuses=("error", "error"),
                       cp_items=json.dumps({"items": [
                           clusterpackage(DEFAULT_PACKAGE, [condition("Available", "False")])]}))
        self.assertEqual([record["leaseIndex"] for record in self.conditions], [0, 1])
        for lease_index in (0, 1):
            self.assertEqual(self._conditions_record(lease_index)["degraded"]["total"], 1)
            self.assertIn(conditions_report_line(lease_index), self.report)
        for record in self.conditions:
            self.assertNotIn("fixture-", json.dumps(record))
        self._assert_summary(healthy=0, provisioning=0, unhealthy=2)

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
