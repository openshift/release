#!/usr/bin/env python3
"""Synthetic tests for the Secrets Store CSI Azure API diagnostic rehearsal.

The step scripts run against fake az, curl, openssl, oc, git and sleep
binaries. The fixtures feed inert sentinel strings (never credential values)
through every sensitive input path: the service principal file, installer
metadata, kubeconfig, kubeadmin-password file, Azure CLI responses and error
text, and serial console text. The tests assert that none of the sentinels,
identifiers, addresses or hostnames reach public output (the artifact
directory, stdout or stderr) while collection continues through a simulated
API outage.
"""

import json
import os
import re
import shutil
import signal
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

import yaml

from azure_api_diag_fakes import FAKE_AZ, FAKE_CURL, FAKE_OC_HEALTHY, FAKE_OPENSSL, FAKE_SLEEP


ROOT = Path(__file__).resolve().parents[1]
DIAG = ROOT / "ci-operator/step-registry/openshift/e2e/azure/csi/secrets-store/api-diag"
OBSERVER = DIAG / "observer/openshift-e2e-azure-csi-secrets-store-api-diag-observer-commands.sh"
PRE_ROLLOUT = DIAG / "pre-rollout/openshift-e2e-azure-csi-secrets-store-api-diag-pre-rollout-commands.sh"
GUARD = DIAG / "revision-guard/openshift-e2e-azure-csi-secrets-store-api-diag-revision-guard-commands.sh"
CONFIG_DIR = ROOT / "ci-operator/config/openshift/secrets-store-csi-driver-operator"
MAIN_CONFIG = CONFIG_DIR / "openshift-secrets-store-csi-driver-operator-main.yaml"
VARIANT_CONFIG = CONFIG_DIR / "openshift-secrets-store-csi-driver-operator-main__azure-api-diag.yaml"
WORKFLOW = (ROOT / "ci-operator/step-registry/openshift/e2e/azure/csi/secrets-store/"
            "openshift-e2e-azure-csi-secrets-store-workflow.yaml")
TARGET_REVISION = "e1bdf0d5a6a617638c0c47b4440ac1543c4b034f"
# The failed retry assembled its payload from 5.1 CI inputs; the variant keeps
# that stream even after main moves on to the next release.
FAILED_RUN_STREAM = "5.1"
# ci-operator runs step and observer commands as `/bin/bash -c PREFIX+commands`
# (ci-tools pkg/steps/multi_stage: CommandPrefix), so tests do the same.
CI_OPERATOR_COMMAND_PREFIX = "#!/bin/bash\nset -eu\n"

# Inert test data only. Identifiers use patterned placeholder GUIDs, example
# domains, and RFC 1918 or documentation (RFC 5737) addresses. Values for
# sensitive input fields are plain sentinel words that only mark where data
# came from, so the assertions can detect them in public output.
CLIENT_ID = "11111111-2222-3333-4444-555555555555"
SP_FIELD_SENTINEL = "inert-sentinel-service-principal-field"
TENANT_ID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
SUBSCRIPTION_ID = "99999999-8888-7777-6666-555555555555"
INFRA_ID = "ci-op-fixture-abcde-x7k2q"
CLUSTER_NAME = "ci-op-fixture-abcde"
API_HOST = "api.ci-op-fixture-abcde.fixture.example.com"
PUBLIC_IP = "203.0.113.10"
MASTER_IPS = ["10.0.0.5", "10.0.0.6", "10.0.0.7"]
WORKER_IP = "10.0.128.4"
WORKER2_IP = "10.0.128.5"
UNMAPPED_IPS = ["10.0.0.250", "10.0.0.251"]
SERIAL_TEXT_SENTINEL = "inert-sentinel-serial-console-text"
URL_MARKER_SENTINEL = "inert-sentinel-url-marker"
KUBECONFIG_USER_SENTINEL = "inert-sentinel-kubeconfig-user"
KUBEADMIN_FILE_SENTINEL = "inert-sentinel-kubeadmin-file"

FIXTURE_SENTINELS = [CLIENT_ID, SP_FIELD_SENTINEL, TENANT_ID, SUBSCRIPTION_ID, INFRA_ID, CLUSTER_NAME,
                     API_HOST, PUBLIC_IP, WORKER_IP, SERIAL_TEXT_SENTINEL, URL_MARKER_SENTINEL,
                     KUBECONFIG_USER_SENTINEL, KUBEADMIN_FILE_SENTINEL, "inert-sentinel", "fixture.example.com",
                     "example.invalid", "/subscriptions/", WORKER2_IP] + MASTER_IPS + UNMAPPED_IPS
GENERIC_LEAK = re.compile(r"([0-9]{1,3}\.){3}[0-9]{1,3}|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
                          r"|https?://|eyJ[A-Za-z0-9_-]{10,}")


class Harness(unittest.TestCase):
    """Shared fake-binary environment."""

    def setUp(self):
        self.directory = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.directory, ignore_errors=True)
        self.state = self.directory / "state"
        self.shared = self.directory / "shared"
        self.artifacts = self.directory / "artifacts"
        self.tmp = self.directory / "tmp"
        for path in (self.directory / "bin", self.state, self.shared, self.artifacts, self.directory / "profile",
                     self.tmp):
            path.mkdir()
        fixture = {"subscription": SUBSCRIPTION_ID, "infra": INFRA_ID, "client": CLIENT_ID,
                   "sp_field": SP_FIELD_SENTINEL, "tenant": TENANT_ID, "host": API_HOST, "public_ip": PUBLIC_IP,
                   "master_ips": MASTER_IPS, "worker_ip": WORKER_IP, "worker2_ip": WORKER2_IP,
                   "unmapped_ips": UNMAPPED_IPS, "url_marker": URL_MARKER_SENTINEL,
                   "serial_text": SERIAL_TEXT_SENTINEL}
        self.env = {
            "PATH": f"{self.directory / 'bin'}:{os.environ['PATH']}",
            "HOME": str(self.directory),
            "TMPDIR": str(self.tmp),
            "SHARED_DIR": str(self.shared),
            "ARTIFACT_DIR": str(self.artifacts),
            "CLUSTER_PROFILE_DIR": str(self.directory / "profile"),
            "AZURE_API_DIAG_SHARED_MOUNT": str(self.directory / "no-mount"),
            "FAKE_STATE": str(self.state),
            "FAKE_FIXTURE": json.dumps(fixture),
            "FAKE_HOST": API_HOST,
            "FAKE_PUBLIC_IP": PUBLIC_IP,
            "AZURE_API_DIAG_SAMPLE_INTERVAL": "1",
            "AZURE_API_DIAG_BOOTLOG_EVERY": "3",
        }
        self.write_executable("az", FAKE_AZ)
        self.write_executable("curl", FAKE_CURL)
        self.write_executable("openssl", FAKE_OPENSSL)
        self.write_executable("sleep", FAKE_SLEEP)

    def write_executable(self, name, content):
        path = self.directory / "bin" / name
        path.write_text(content, encoding="utf-8")
        path.chmod(0o755)

    def write_identity(self):
        (self.directory / "profile" / "osServicePrincipal.json").write_text(json.dumps(
            {"clientId": CLIENT_ID, "clientSecret": SP_FIELD_SENTINEL, "tenantId": TENANT_ID,
             "subscriptionId": SUBSCRIPTION_ID}), encoding="utf-8")

    def write_cluster(self):
        (self.shared / "metadata.json").write_text(json.dumps(
            {"clusterName": CLUSTER_NAME, "clusterID": "12345678-1234-1234-1234-123456789abc",
             "infraID": INFRA_ID, "azure": {"region": "centralus", "resourceGroupName": ""}}), encoding="utf-8")
        (self.shared / "kubeconfig").write_text(
            f"apiVersion: v1\nclusters:\n- cluster:\n    server: https://{API_HOST}:6443\n  name: x\n"
            f"users:\n- name: admin\n  user:\n    username: {KUBECONFIG_USER_SENTINEL}\n", encoding="utf-8")
        (self.shared / "kubeadmin-password").write_text(KUBEADMIN_FILE_SENTINEL, encoding="utf-8")

    @staticmethod
    def command(script):
        return ["/bin/bash", "-c", CI_OPERATOR_COMMAND_PREFIX + script.read_text(encoding="utf-8")]

    def run_script(self, script, extra=None, timeout=120):
        env = {**self.env, **(extra or {})}
        return subprocess.run(self.command(script), env=env, capture_output=True, text=True,
                              timeout=timeout, check=False)

    def az_calls(self):
        path = self.state / "az-calls"
        if not path.exists():
            return []
        return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()]

    def public_text(self, *streams):
        texts = list(streams)
        for path in self.artifacts.rglob("*"):
            if path.is_file():
                texts.append(path.read_text(encoding="utf-8", errors="replace"))
        return "\n".join(texts)

    def assert_no_leak(self, *streams):
        text = self.public_text(*streams)
        for sentinel in FIXTURE_SENTINELS:
            self.assertNotIn(sentinel, text, f"fixture sentinel {sentinel!r} reached public output")
        match = GENERIC_LEAK.search(text)
        self.assertIsNone(match, f"identifier-like value {match.group(0) if match else ''!r} reached public output")

    def summary(self):
        return json.loads((self.artifacts / "azure-api-diag/summary.json").read_text(encoding="utf-8"))

    def samples(self):
        path = self.artifacts / "azure-api-diag/samples.jsonl"
        return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()]

    def backfill_record(self):
        return [r for r in self.samples() if r["kind"] == "backfill"][-1]

    def assert_workdir_removed(self):
        self.assertEqual([p.name for p in self.tmp.iterdir() if p.name.startswith("azure-api-diag")], [])


class ObserverTests(Harness):
    """Observer behaviour with fake Azure, TLS and HTTP clients."""

    READ_ONLY_AZ = [["login"], ["logout"], ["network", "lb", "list"], ["network", "nic", "list"], ["vm", "list"],
                    ["vm", "get-instance-view"], ["monitor", "metrics", "list"],
                    ["vm", "boot-diagnostics", "get-boot-log"]]

    def test_collection_continues_through_api_outage(self):
        self.write_identity()
        self.write_cluster()
        result = self.run_script(OBSERVER, {"AZURE_API_DIAG_MAX_SAMPLES": "6", "FAKE_OUTAGE_AFTER": "2"})
        self.assertEqual(result.returncode, 0, result.stderr)
        summary = self.summary()
        self.assertEqual(summary["termination_reason"], "max_samples")
        self.assertEqual(summary["samples_taken"], 6)
        self.assertEqual(summary["api_probe"]["readyz"], {"http_200": 2, "timeout": 4})
        self.assertEqual(summary["api_probe"]["tls_classical"], {"handshake_ok": 2, "tcp_failed": 4})
        self.assertEqual([t["value"] for t in summary["api_probe"]["readyz_transitions"]], ["http_200", "timeout"])
        self.assertEqual(summary["lb_health_source"], "backfill")
        api = [s for s in summary["lb_health"] if s["metric"] == "DipAvailability" and s["port"] == 6443]
        self.assertEqual({(s["role"], s["idx"]) for s in api}, {("public", 0), ("internal", 0)})
        for series in api:
            self.assertEqual([b["backend"] for b in series["backends"]], ["master-0", "master-1", "master-2"])
            self.assertEqual(series["source"], "backfill")
            self.assertEqual(series["minutes_all_up"], 2)
            self.assertGreater(series["minutes_all_down"], 0)
            minutes = sorted({p["minute"] for b in self.backfill_record()["lb"] for p in b["points"]})
            self.assertEqual(series["first_all_down"], minutes[2])
            self.assertEqual(series["last_all_up"], minutes[1])
        self.assertFalse([s for s in summary["lb_health"] if s["port"] == 80], "non-API ports must be excluded")
        samples = [r for r in self.samples() if r["kind"] == "sample"]
        down = [lb for lb in samples[-1]["lb"] if lb["metric"] == "DipAvailability"]
        self.assertTrue(down and all(lb["avg"] == 0 for lb in down))
        self.assertEqual(samples[-1]["vms"]["master-1"], {"power": "running", "provisioning": "succeeded"})
        serial = summary["serial_console_last"]["vms"]["master-0"]
        self.assertEqual((serial["boot_banner"], serial["systemd_unit_failed"], serial["reboot"]), (1, 1, 1))
        inventory = {lb["role"]: lb for lb in summary["lb_inventory"]}
        self.assertEqual(inventory["internal"]["probes"][0],
                         {"idx": 0, "protocol": "Https", "port": 6443, "request_path": "/readyz", "interval": 5,
                          "count": 2, "threshold": 2})
        self.assertEqual(inventory["internal"]["probes"][1]["request_path"], "other")
        self.assertEqual(summary["errors"], {})
        self.assertIn("sample 6: api readyz=timeout tls_classical=tcp_failed", result.stdout)
        self.assert_no_leak(result.stdout, result.stderr)
        self.assert_workdir_removed()

    def test_only_read_only_azure_operations(self):
        self.write_identity()
        self.write_cluster()
        result = self.run_script(OBSERVER, {"AZURE_API_DIAG_MAX_SAMPLES": "3"})
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.az_calls()
        self.assertTrue(calls)
        for call in calls:
            self.assertTrue(any(call[:len(p)] == p for p in self.READ_ONLY_AZ), call)
            if call[0] not in ("login", "logout"):
                self.assertIn(SUBSCRIPTION_ID, call)
            if "--resource-group" in call:
                self.assertEqual(call[call.index("--resource-group") + 1], f"{INFRA_ID}-rg")
        self.assertIn(["logout"], calls)

    def test_errors_are_visible_without_leaking(self):
        self.write_identity()
        self.write_cluster()
        result = self.run_script(OBSERVER, {"AZURE_API_DIAG_MAX_SAMPLES": "3", "FAKE_AZ_FAIL_METRICS": "1",
                                            "FAKE_OPENSSL_NO_PQC": "1", "FAKE_AZ_ODD_STATE": "1"})
        self.assertEqual(result.returncode, 0, result.stderr)
        summary = self.summary()
        self.assertEqual(summary["samples_taken"], 3)
        self.assertGreaterEqual(summary["errors"]["metric_DipAvailability"]["permission_denied"], 3)
        self.assertEqual(summary["api_probe"]["tls_pqc"], {"client_unsupported": 3})
        self.assertEqual(summary["api_probe"]["readyz"], {"http_200": 3})
        last = [r for r in self.samples() if r["kind"] == "sample"][-1]
        self.assertEqual(last["vms"]["master-0"], {"power": "other", "provisioning": "other"})
        self.assert_no_leak(result.stdout, result.stderr)

    def test_login_failure_still_probes_api(self):
        self.write_identity()
        self.write_cluster()
        result = self.run_script(OBSERVER, {"AZURE_API_DIAG_MAX_SAMPLES": "5", "FAKE_AZ_LOGIN_FAIL": "1"})
        self.assertEqual(result.returncode, 0, result.stderr)
        summary = self.summary()
        self.assertFalse(summary["azure_login"])
        self.assertEqual(summary["errors"]["az_login"], {"auth_failed": 2})
        self.assertEqual(summary["api_probe"]["readyz"], {"http_200": 5})
        self.assert_no_leak(result.stdout, result.stderr)

    def test_missing_identity_and_target(self):
        result = self.run_script(OBSERVER, {"AZURE_API_DIAG_TARGET_WAIT": "0"})
        self.assertEqual(result.returncode, 0, result.stderr)
        summary = self.summary()
        self.assertEqual(summary["termination_reason"], "target_unresolved")
        self.assertFalse(summary["identity_loaded"])
        self.assertEqual(summary["errors"]["identity"], {"unavailable": 1})
        self.assertEqual(self.az_calls(), [])
        self.assert_workdir_removed()

    def test_sigterm_runs_final_collection_and_cleanup(self):
        self.write_identity()
        self.write_cluster()
        env = {**self.env, "AZURE_API_DIAG_MAX_SAMPLES": "1000", "FAKE_SLEEP_SECONDS": "30", "FAKE_OUTAGE_AFTER": "1"}
        with subprocess.Popen(self.command(OBSERVER), env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              text=True) as process:
            deadline = time.time() + 60
            summary_path = self.artifacts / "azure-api-diag/summary.json"
            while time.time() < deadline and not summary_path.exists():
                time.sleep(0.2)
            self.assertTrue(summary_path.exists(), "observer never published a summary")
            started = time.time()
            process.send_signal(signal.SIGTERM)
            stdout, stderr = process.communicate(timeout=60)
            self.assertLess(time.time() - started, 20, "SIGTERM must interrupt the sampling sleep")
        self.assertEqual(process.returncode, 0, stderr)
        summary = self.summary()
        self.assertEqual(summary["termination_reason"], "sigterm")
        self.assertEqual(summary["lb_health_source"], "backfill")
        self.assertTrue(any(r["kind"] == "backfill" for r in self.samples()))
        self.assert_no_leak(stdout, stderr)
        self.assert_workdir_removed()

    def test_sigterm_during_azure_call_stops_at_next_boundary(self):
        self.write_identity()
        self.write_cluster()
        env = {**self.env, "AZURE_API_DIAG_MAX_SAMPLES": "1000", "FAKE_AZ_SLOW": "3",
               "AZURE_API_DIAG_FINAL_BUDGET": "30"}
        with subprocess.Popen(self.command(OBSERVER), env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              text=True) as process:
            deadline = time.time() + 60
            calls = self.state / "az-calls"
            while time.time() < deadline and not (calls.exists() and "DipAvailability" in calls.read_text()):
                time.sleep(0.1)
            process.send_signal(signal.SIGTERM)
            started = time.time()
            stdout, stderr = process.communicate(timeout=90)
            self.assertLess(time.time() - started, 45, "in-flight sampling must stop at the next call boundary")
        self.assertEqual(process.returncode, 0, stderr)
        self.assertEqual(self.summary()["termination_reason"], "sigterm")
        self.assert_no_leak(stdout, stderr)
        self.assert_workdir_removed()

    def test_serial_console_failure_does_not_stop_collection(self):
        self.write_identity()
        self.write_cluster()
        result = self.run_script(OBSERVER, {"AZURE_API_DIAG_MAX_SAMPLES": "4", "AZURE_API_DIAG_BOOTLOG_EVERY": "1",
                                            "FAKE_AZ_FAIL_BOOTLOG": "1"})
        self.assertEqual(result.returncode, 0, result.stderr)
        summary = self.summary()
        self.assertEqual((summary["termination_reason"], summary["samples_taken"]), ("max_samples", 4))
        self.assertEqual(summary["lb_health_source"], "backfill")
        # 3 control-plane VMs x (4 samples + final collection)
        self.assertEqual(summary["errors"]["serial_console"], {"permission_denied": 15})
        self.assert_no_leak(result.stdout, result.stderr)

    def test_serial_console_every_sample_and_json_string_output(self):
        self.write_identity()
        self.write_cluster()
        result = self.run_script(OBSERVER, {"AZURE_API_DIAG_MAX_SAMPLES": "2", "AZURE_API_DIAG_BOOTLOG_EVERY": "1",
                                            "FAKE_AZ_BOOTLOG_JSON": "1"})
        self.assertEqual(result.returncode, 0, result.stderr)
        serial = [r for r in self.samples() if r["kind"] == "serial_console"]
        self.assertEqual(len(serial), 3)
        counts = serial[-1]["vms"]["master-2"]
        self.assertEqual((counts["lines"], counts["boot_banner"], counts["reboot"]), (5, 1, 1))
        self.assert_no_leak(result.stdout, result.stderr)

    def test_user_managed_boot_diagnostics_are_not_read(self):
        self.write_identity()
        self.write_cluster()
        result = self.run_script(OBSERVER, {"AZURE_API_DIAG_MAX_SAMPLES": "2", "FAKE_AZ_USER_MANAGED": "1"})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse([c for c in self.az_calls() if c[:2] == ["vm", "boot-diagnostics"]])
        self.assertEqual(self.summary()["errors"]["serial_console"], {"skipped_not_managed_boot_diagnostics": 1})

    def test_single_backend_down_is_counted(self):
        self.write_identity()
        self.write_cluster()
        result = self.run_script(OBSERVER, {"AZURE_API_DIAG_MAX_SAMPLES": "4", "FAKE_MIXED": "1"})
        self.assertEqual(result.returncode, 0, result.stderr)
        series = [s for s in self.summary()["lb_health"] if s["metric"] == "DipAvailability" and s["port"] == 6443]
        for stats in series:
            self.assertEqual((stats["minutes_all_up"], stats["minutes_all_down"]), (1, 0))
            self.assertEqual((stats["minutes_mixed"], stats["minutes_any_down"]), (3, 3))
            minutes = sorted({p["minute"] for b in self.backfill_record()["lb"] for p in b["points"]})
            self.assertEqual(stats["first_any_down"], minutes[1])

    def test_live_shared_mount_is_followed(self):
        # In CI the observer's SHARED_DIR is a snapshot taken at pod start;
        # installer metadata, kubeconfig and the T0 marker appear later
        # through the live shared-dir secret mount.
        self.write_identity()
        mount = self.directory / "mount"
        mount.mkdir()
        env = {**self.env, "AZURE_API_DIAG_SHARED_MOUNT": str(mount), "AZURE_API_DIAG_MAX_SAMPLES": "3",
               "FAKE_SLEEP_SECONDS": "0.2"}
        with subprocess.Popen(self.command(OBSERVER), env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              text=True) as process:
            time.sleep(1)
            self.assertIsNone(process.poll(), "observer must keep waiting for the cluster metadata")
            self.write_cluster()
            for name in ("metadata.json", "kubeconfig", "kubeadmin-password"):
                shutil.move(str(self.shared / name), str(mount / name))
            (mount / "azure-api-diag-t0").write_text("2000-01-01T00:00:00Z\n", encoding="utf-8")
            stdout, stderr = process.communicate(timeout=60)
        self.assertEqual(process.returncode, 0, stderr)
        summary = self.summary()
        self.assertEqual((summary["termination_reason"], summary["samples_taken"]), ("max_samples", 3))
        self.assertTrue(summary["target_resolved"] and summary["discovered"])
        self.assertEqual(summary["api_probe"]["readyz"], {"http_200": 3})
        self.assertEqual(summary["t0"], "2000-01-01T00:00:00Z")
        self.assertTrue(all(c[c.index("--resource-group") + 1] == f"{INFRA_ID}-rg"
                            for c in self.az_calls() if "--resource-group" in c))
        self.assert_no_leak(stdout, stderr)
        self.assert_workdir_removed()

    def test_t0_marker_splits_samples(self):
        self.write_identity()
        self.write_cluster()
        (self.shared / "azure-api-diag-t0").write_text("2000-01-01T00:00:00Z\n", encoding="utf-8")
        result = self.run_script(OBSERVER, {"AZURE_API_DIAG_MAX_SAMPLES": "2"})
        self.assertEqual(result.returncode, 0, result.stderr)
        summary = self.summary()
        self.assertEqual(summary["t0"], "2000-01-01T00:00:00Z")
        self.assertEqual((summary["samples_before_t0"], summary["samples_at_or_after_t0"]), (0, 2))

    def test_redaction_guard_withholds_detail(self):
        self.write_identity()
        self.write_cluster()
        # A cluster name equal to a published category forces the guard to trip.
        metadata = json.loads((self.shared / "metadata.json").read_text(encoding="utf-8"))
        metadata["clusterName"] = "handshake_ok"
        (self.shared / "metadata.json").write_text(json.dumps(metadata), encoding="utf-8")
        result = self.run_script(OBSERVER, {"AZURE_API_DIAG_MAX_SAMPLES": "2"})
        self.assertEqual(result.returncode, 0, result.stderr)
        summary = self.summary()
        self.assertEqual(summary["redaction_guard"], "tripped")
        self.assertFalse((self.artifacts / "azure-api-diag/samples.jsonl").exists())
        self.assertIn("redaction guard tripped", result.stdout)

    def test_leak_guard_function(self):
        sensitive = self.directory / "sensitive.txt"
        sensitive.write_text(SP_FIELD_SENTINEL + "\n", encoding="utf-8")
        cases = {"clean": ('{"readyz":"http_200","t":"2026-11-26T05:40:00Z","backends":{"master-0":100}}', 0),
                 "sentinel": (f'{{"x":"{SP_FIELD_SENTINEL}"}}', 1), "ip": ('{"x":"10.1.2.3"}', 1),
                 "ipv6": ('{"x":"fd00:1234::5"}', 1), "ipv6-full": ('{"x":"2001:db8:20e:3:0:0:0:23c"}', 1),
                 "guid": (f'{{"x":"{SUBSCRIPTION_ID.upper()}"}}', 1), "url": ('{"x":"https://a.b"}', 1),
                 "sig-param": ('{"x":"ref sig="}', 1), "sig-param-encoded": ('{"x":"sig%3D"}', 1),
                 "subscriptions": ('{"x":"/SUBSCRIPTIONS/x"}', 1), "host": ('{"x":"vm.cloudapp.azure"}', 1)}
        for name, (content, expected) in cases.items():
            sample = self.directory / f"{name}.json"
            sample.write_text(content, encoding="utf-8")
            result = subprocess.run(["bash", "-c", f'source "{OBSERVER}"; SENSITIVE="{sensitive}"; leak_guard "{sample}"'],
                                    env=self.env, capture_output=True, text=True, check=False)
            self.assertEqual(result.returncode, expected, name)
        missing = subprocess.run(["bash", "-c", f'source "{OBSERVER}"; SENSITIVE="{sensitive}"; '
                                  f'leak_guard "{self.directory}/does-not-exist"'],
                                 env=self.env, capture_output=True, text=True, check=False)
        self.assertEqual(missing.returncode, 1, "grep errors must fail closed")

    def test_guard_patterns_match_between_steps(self):
        def pattern(path):
            return [line for line in path.read_text(encoding="utf-8").splitlines()
                    if line.startswith("GENERIC_PATTERNS=")]
        self.assertEqual(len(pattern(OBSERVER)), 1)
        self.assertEqual(pattern(OBSERVER), pattern(PRE_ROLLOUT))


class ObserverMetricTests(Harness):
    """Load balancer metric collection: bounds, per-backend series, timestamps and fallback."""

    def test_oversize_backfill_is_bounded_and_published(self):
        # The rehearsal backfill failed with "Argument list too long"; records
        # are now built from files and every series is capped.
        self.write_identity()
        self.write_cluster()
        result = self.run_script(OBSERVER, {"AZURE_API_DIAG_MAX_SAMPLES": "2", "FAKE_BACKFILL_POINTS": "2500",
                                            "FAKE_OUTAGE_AFTER": "2200", "AZURE_API_DIAG_BACKFILL_LOOKBACK": "90000"},
                                 timeout=300)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("Argument list too long", result.stderr)
        backfill = self.backfill_record()
        api = [s for s in backfill["lb"] if s["metric"] == "DipAvailability" and s["port"] == 6443]
        self.assertTrue(api)
        # The window is capped at 1500 whole minutes; the fake has 2500 minutes
        # of history, so every series is (nearly) full but never larger.
        self.assertTrue(all(1490 <= len(s["points"]) <= 1500 for s in api), [len(s["points"]) for s in api])
        summary = self.summary()
        self.assertNotIn("emit", summary["errors"])
        self.assertEqual(summary["backfill"]["series"], len(backfill["lb"]))
        series = next(s for s in summary["lb_health"] if s["role"] == "internal" and s["port"] == 6443
                      and s["metric"] == "DipAvailability")
        points = sorted(api[0]["points"], key=lambda p: p["minute"])
        first_down = next(i for i, p in enumerate(points) if p["avg"] == 0)
        self.assertGreater(first_down, 1000)
        self.assertEqual((series["first_all_down"], series["last_all_up"]),
                         (points[first_down]["minute"], points[first_down - 1]["minute"]))
        self.assert_no_leak(result.stdout, result.stderr)

    def test_per_backend_series_stay_distinct(self):
        self.write_identity()
        self.write_cluster()
        result = self.run_script(OBSERVER, {"AZURE_API_DIAG_MAX_SAMPLES": "2", "FAKE_EXTRA_BACKENDS": "1"})
        self.assertEqual(result.returncode, 0, result.stderr)
        series = next(s for s in self.summary()["lb_health"]
                      if s["role"] == "public" and s["metric"] == "DipAvailability" and s["port"] == 6443)
        self.assertEqual([b["backend"] for b in series["backends"]],
                         ["master-0", "master-1", "master-2", "unmapped-1", "unmapped-2", "worker-1", "worker-2"])
        sample = [r for r in self.samples() if r["kind"] == "sample"][-1]
        labels = [e["backend"] for e in sample["lb"] if e["role"] == "public" and e["metric"] == "DipAvailability"
                  and e["port"] == 6443]
        self.assertEqual(len(labels), len(set(labels)))
        self.assertFalse({"worker", "unmapped", "unmapped-other"} & set(labels))
        self.assert_no_leak(result.stdout, result.stderr)

    def test_delayed_duplicate_and_invalid_metrics(self):
        self.write_identity()
        self.write_cluster()
        result = self.run_script(OBSERVER, {"AZURE_API_DIAG_MAX_SAMPLES": "3", "FAKE_DELAYED": "1",
                                            "FAKE_DUPLICATES": "1", "FAKE_BAD_TIMESTAMPS": "1"})
        self.assertEqual(result.returncode, 0, result.stderr)
        sample = [r for r in self.samples() if r["kind"] == "sample"][-1]
        latest = {e["backend"]: e["minute"] for e in sample["lb"]
                  if e["role"] == "internal" and e["metric"] == "DipAvailability" and e["port"] == 6443}
        self.assertLess(latest["master-1"], latest["master-0"], "a delayed backend keeps its own latest minute")
        for series in self.backfill_record()["lb"]:
            minutes = [p["minute"] for p in series["points"]]
            self.assertEqual(len(minutes), len(set(minutes)), "duplicate minutes are merged")
            self.assertTrue(all(m.endswith(":00Z") for m in minutes))
            self.assertNotIn(55, [p["avg"] for p in series["points"]], "the last non-null duplicate wins")
        summary = self.summary()
        self.assertGreaterEqual(summary["errors"]["metric_DipAvailability"]["invalid_timestamp"], 1)
        self.assertNotIn("2026-11-26T09:00:00Z", json.dumps(summary["lb_health"]), "non-UTC timestamps are dropped")
        self.assert_no_leak(result.stdout, result.stderr)

    def test_backfill_failure_keeps_sampled_series(self):
        for failing, expect in (("all", {"DipAvailability": "samples", "VipAvailability": "samples"}),
                                ("vip", {"DipAvailability": "backfill", "VipAvailability": "samples"})):
            with self.subTest(failing=failing):
                shutil.rmtree(self.artifacts)
                self.artifacts.mkdir()
                for path in self.state.iterdir():
                    path.unlink()
                self.write_identity()
                self.write_cluster()
                result = self.run_script(OBSERVER, {"AZURE_API_DIAG_MAX_SAMPLES": "4", "FAKE_FAIL_BACKFILL": failing,
                                                    "FAKE_OUTAGE_AFTER": "2"})
                self.assertEqual(result.returncode, 0, result.stderr)
                summary = self.summary()
                self.assertTrue(summary["lb_health"])
                for series in summary["lb_health"]:
                    self.assertEqual(series["source"], expect[series["metric"]], series)
                api = next(s for s in summary["lb_health"] if s["role"] == "internal" and s["port"] == 6443
                           and s["metric"] == "DipAvailability")
                self.assertGreater(api["minutes_all_down"], 0)
                self.assertIn("permission_denied", summary["errors"]["metric_" + ("VipAvailability" if failing == "vip"
                                                                                  else "DipAvailability")])
                self.assert_no_leak(result.stdout, result.stderr)

    def test_backend_leaving_part_way_does_not_hide_outage(self):
        # The deleted bootstrap VM stays in the backfill window as unmapped-1
        # with data only at the start; it must not block all-down detection.
        self.write_identity()
        self.write_cluster()
        result = self.run_script(OBSERVER, {"AZURE_API_DIAG_MAX_SAMPLES": "6", "FAKE_OUTAGE_AFTER": "3",
                                            "FAKE_PARTIAL_BACKEND": "1"})
        self.assertEqual(result.returncode, 0, result.stderr)
        series = next(s for s in self.summary()["lb_health"] if s["role"] == "internal" and s["port"] == 6443
                      and s["metric"] == "DipAvailability")
        minutes = sorted({p["minute"] for b in self.backfill_record()["lb"] for p in b["points"]})
        self.assertEqual(series["active_backends"], 4)
        self.assertEqual((series["first_all_down"], series["last_all_up"]), (minutes[3], minutes[2]))
        self.assertEqual((series["minutes_all_down"], series["minutes_incomplete"]), (3, 0))
        self.assert_no_leak(result.stdout, result.stderr)

    def test_unmapped_backends_are_capped(self):
        self.write_identity()
        self.write_cluster()
        result = self.run_script(OBSERVER, {"AZURE_API_DIAG_MAX_SAMPLES": "2", "FAKE_MANY_UNMAPPED": "10"})
        self.assertEqual(result.returncode, 0, result.stderr)
        summary = self.summary()
        labels = {b["backend"] for s in summary["lb_health"] for b in s["backends"]}
        self.assertEqual({label for label in labels if label.startswith("unmapped-") and label != "unmapped-other"},
                         {f"unmapped-{n}" for n in range(1, 9)})
        self.assertIn("unmapped-other", labels)
        self.assertGreaterEqual(summary["errors"]["metric_DipAvailability"]["unmapped_backend_overflow"], 1)
        self.assert_no_leak(result.stdout, result.stderr)

    def test_backfill_gaps_are_filled_from_samples(self):
        self.write_identity()
        self.write_cluster()
        result = self.run_script(OBSERVER, {"AZURE_API_DIAG_MAX_SAMPLES": "4", "FAKE_BACKFILL_NULLS": "1"})
        self.assertEqual(result.returncode, 0, result.stderr)
        series = next(s for s in self.summary()["lb_health"] if s["role"] == "internal" and s["port"] == 6443
                      and s["metric"] == "DipAvailability")
        master0 = next(b for b in series["backends"] if b["backend"] == "master-0")
        self.assertEqual(master0["source"], "merged")
        self.assertGreater(master0["minutes_up"], 0)
        self.assertEqual(series["source"], "merged")

    def test_serial_console_gaps_and_resets(self):
        self.write_identity()
        self.write_cluster()
        result = self.run_script(OBSERVER, {"AZURE_API_DIAG_MAX_SAMPLES": "4", "AZURE_API_DIAG_BOOTLOG_EVERY": "1",
                                            "FAKE_SERIAL_GROW": "1", "FAKE_SERIAL_FAIL_CALLS": "3,4,5",
                                            "FAKE_SERIAL_RESET_FROM": "12"})
        self.assertEqual(result.returncode, 0, result.stderr)
        summary = self.summary()
        snapshots = sorted(r["t"] for r in self.samples() if r["kind"] == "serial_console")
        timeline = [e for e in summary["serial_console_timeline"] if e["vm"] == "master-0"]
        self.assertTrue(any(e["category"] == "reboot" and e["from"] == snapshots[0] for e in timeline),
                        "a failed read is skipped, not used as a baseline")
        self.assertTrue(any(e["category"] == "console_log_reset" for e in timeline))
        self.assertGreaterEqual(summary["errors"]["serial_console"]["permission_denied"], 3)
        self.assert_no_leak(result.stdout, result.stderr)

    def test_serial_console_timeline(self):
        self.write_identity()
        self.write_cluster()
        result = self.run_script(OBSERVER, {"AZURE_API_DIAG_MAX_SAMPLES": "3", "AZURE_API_DIAG_BOOTLOG_EVERY": "1",
                                            "FAKE_SERIAL_GROW": "1"})
        self.assertEqual(result.returncode, 0, result.stderr)
        timeline = self.summary()["serial_console_timeline"]
        categories = {e["category"] for e in timeline if e["vm"] == "master-0"}
        self.assertEqual(categories, {"kubelet_started", "kubelet_stopped", "crio_started", "reboot"})
        self.assertTrue(all(e["from"] <= e["to"] and e["delta"] > 0 for e in timeline))
        self.assert_no_leak(result.stdout, result.stderr)

    def test_malformed_metrics_fail_closed(self):
        self.write_identity()
        self.write_cluster()
        result = self.run_script(OBSERVER, {"AZURE_API_DIAG_MAX_SAMPLES": "2", "FAKE_MALFORMED": "1"})
        self.assertEqual(result.returncode, 0, result.stderr)
        summary = self.summary()
        self.assertNotIn("summary_error", summary)
        self.assertEqual(summary["samples_taken"], 2)
        dip = [e for r in self.samples() if r["kind"] == "sample" for e in r["lb"] if e["metric"] == "DipAvailability"]
        self.assertTrue(all(e["avg"] is None for e in dip))
        self.assert_no_leak(result.stdout, result.stderr)

    def test_metric_windows_are_whole_minutes(self):
        self.write_identity()
        self.write_cluster()
        started = time.time()
        result = self.run_script(OBSERVER, {"AZURE_API_DIAG_MAX_SAMPLES": "2"})
        self.assertEqual(result.returncode, 0, result.stderr)
        windows = [(c[c.index("--start-time") + 1], c[c.index("--end-time") + 1])
                   for c in self.az_calls() if c[:3] == ["monitor", "metrics", "list"]]
        self.assertTrue(windows)
        for start, end in windows:
            self.assertTrue(start.endswith(":00Z") and end.endswith(":00Z"), (start, end))
            end_epoch = time.mktime(time.strptime(end, "%Y-%m-%dT%H:%M:%SZ")) - time.timezone
            self.assertLessEqual(end_epoch, time.time(), "the in-progress minute is excluded")
            self.assertGreater(end_epoch, started - 180)


class LeakAssertionTests(Harness):
    """The confidentiality assertion itself rejects every inert sentinel."""

    def test_sentinel_in_stream_fails_assertion(self):
        for sentinel in FIXTURE_SENTINELS:
            with self.subTest(sentinel=sentinel), self.assertRaises(AssertionError):
                self.assert_no_leak(f"log line {sentinel} end")

    def test_sentinel_in_artifact_fails_assertion(self):
        artifact = self.artifacts / "azure-api-diag" / "summary.json"
        artifact.parent.mkdir()
        artifact.write_text(json.dumps({"note": SERIAL_TEXT_SENTINEL}), encoding="utf-8")
        with self.assertRaises(AssertionError):
            self.assert_no_leak()
        artifact.write_text('{"readyz":"http_200","t":"2026-11-26T05:40:00Z"}', encoding="utf-8")
        self.assert_no_leak()

    def test_identifier_patterns_fail_assertion(self):
        for sample in ("10.9.8.7", "0f0f0f0f-1111-2222-3333-444444444444", "https://a.b/x"):
            with self.subTest(sample=sample), self.assertRaises(AssertionError):
                self.assert_no_leak(f"value {sample}")


class PreRolloutTests(Harness):
    """Pre-rollout baseline and T0 marker."""

    def setUp(self):
        super().setUp()
        self.write_executable("oc", FAKE_OC_HEALTHY)
        self.write_cluster()

    def test_baseline_is_allowlisted_and_marks_t0(self):
        result = self.run_script(PRE_ROLLOUT)
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads((self.artifacts / "azure-api-diag/pre-rollout.json").read_text(encoding="utf-8"))
        self.assertEqual(report["kube_apiserver_conditions"],
                         {"Available": "True", "Progressing": "False", "Degraded": "False"})
        self.assertEqual(report["kube_apiserver_revisions"],
                         {"latest_available_revision": 7, "nodes": 3, "nodes_at_latest": 2, "nodes_rolling": 1})
        self.assertEqual(report["feature_set"], "Default")
        self.assertEqual(report["tls_profile"], {"type": "Custom", "adherence": "StrictAllComponents",
                                                 "custom_min_version": "VersionTLS13",
                                                 "custom_groups": ["SecP384r1MLKEM1024", "other"]})
        self.assertEqual(report["nodes"], {"control_plane_ready": 3, "control_plane_not_ready": 0,
                                           "other_ready": 0, "other_not_ready": 1})
        self.assertEqual(report["settle_seconds"], 300)
        self.assertEqual((self.state / "sleep-calls").read_text(encoding="utf-8").split(), ["300"])
        self.assertEqual((self.shared / "azure-api-diag-t0").read_text(encoding="utf-8").strip(), report["t0"])
        self.assert_no_leak(result.stdout, result.stderr)

    def test_api_outage_never_fails_and_is_visible(self):
        result = self.run_script(PRE_ROLLOUT, {"FAKE_OC_OUTAGE": "1", "AZURE_API_DIAG_PRE_ROLLOUT_SETTLE": "99999"})
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads((self.artifacts / "azure-api-diag/pre-rollout.json").read_text(encoding="utf-8"))
        self.assertEqual(set(report["api_status"].values()), {"timeout"})
        self.assertIsNone(report["kube_apiserver_conditions"])
        self.assertEqual(report["settle_seconds"], 1800)
        self.assertTrue((self.shared / "azure-api-diag-t0").exists())
        self.assert_no_leak(result.stdout, result.stderr)


class RevisionGuardTests(Harness):
    """Operator revision guard."""

    def guard(self, head, job_spec=None, expected=TARGET_REVISION, git_fails=False):
        self.write_executable("git", "#!/bin/bash\n" + ("exit 128\n" if git_fails else
                                                         f'[[ "$*" == *rev-parse\\ HEAD* ]] && echo {head}\nexit 0\n'))
        extra = {"EXPECTED_OPERATOR_REVISION": expected}
        if job_spec is not None:
            extra["JOB_SPEC"] = json.dumps(job_spec)
        result = self.run_script(GUARD, extra)
        report = json.loads((self.artifacts / "revision-guard.json").read_text(encoding="utf-8"))
        return result, report

    def test_matching_revision_passes(self):
        spec = {"refs": {"org": "openshift", "repo": "release", "pulls": [{"number": 1}]},
                "extra_refs": [{"org": "openshift", "repo": "secrets-store-csi-driver-operator", "base_ref": "main"}]}
        result, report = self.guard(TARGET_REVISION, spec)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual((report["result"], report["pull_requests_merged"], report["job_spec_check"]),
                         ("ok", "0", "checked"))

    def test_moved_branch_fails(self):
        result, report = self.guard("35f997b2a566d91b0d9d153c1865c54bd904eae4")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(report["result"], "revision_mismatch")

    def test_merged_pull_request_fails(self):
        spec = {"refs": {"org": "openshift", "repo": "secrets-store-csi-driver-operator",
                         "pulls": [{"number": 157, "sha": "35f997b2a566d91b0d9d153c1865c54bd904eae4"}]}}
        result, report = self.guard(TARGET_REVISION, spec)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(report["result"], "pull_requests_merged")

    def test_job_spec_without_operator_repo_is_reported(self):
        spec = {"refs": {"org": "openshift", "repo": "release", "pulls": [{"number": 1}]}}
        result, report = self.guard(TARGET_REVISION, spec)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(report["job_spec_check"], "repo_not_in_job_spec")

    def test_unverifiable_or_invalid_input_fails_closed(self):
        result, report = self.guard(TARGET_REVISION, git_fails=True)
        self.assertEqual((result.returncode, report["result"]), (1, "revision_unverifiable"))
        result, report = self.guard(TARGET_REVISION, expected="main")
        self.assertEqual((result.returncode, report["result"]), (1, "invalid_expected_revision"))


def pin_stream(value, stream):
    """Return value with every ocp release stream reference replaced by stream."""
    if isinstance(value, list):
        return [pin_stream(v, stream) for v in value]
    if isinstance(value, dict):
        pinned = {k: pin_stream(v, stream) for k, v in value.items()}
        if pinned.get("namespace") == "ocp" and re.fullmatch(r"[0-9]+\.[0-9]+", str(pinned.get("name", ""))):
            pinned["name"] = stream
        return pinned
    return value


class SummaryFilterTests(unittest.TestCase):
    """Exact summary statistics for partial data: missing is neither up nor down."""

    MINUTES = [f"2026-11-27T12:0{m}:00Z" for m in range(10)]

    def summarize(self, series):
        records = [{"kind": "backfill", "t": self.MINUTES[-1], "window_start": self.MINUTES[0],
                    "window_end": self.MINUTES[-1], "vm_cpu": [],
                    "lb": [{"role": role, "idx": 0, "metric": metric, "port": port, "backend": backend,
                            "points": [{"minute": self.MINUTES[m], "avg": v} for m, v in values]}
                           for (role, metric, port, backend), values in series.items()]}]
        meta = {"schema": "test", "started": self.MINUTES[0], "ended": self.MINUTES[-1], "reason": "test", "t0": None,
                "target_resolved": True, "identity": True, "az_ready": True, "discovered": True, "tools": {},
                "config": {}}
        with tempfile.NamedTemporaryFile("w", suffix=".json", encoding="utf-8") as handle:
            json.dump(records, handle)
            handle.flush()
            result = subprocess.run(
                ["bash", "-c", f'source "{OBSERVER}"; jq -n --slurpfile records "{handle.name}" --argjson errors "[]" '
                               f'--argjson meta "$META" "(\\$records[0]) as \\$records | ${{summary_filter}}"'],
                env={**os.environ, "META": json.dumps(meta)}, capture_output=True, text=True, check=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        summary = json.loads(result.stdout)
        return {(s["role"], s["metric"], s["port"]): s for s in summary["lb_health"]}

    @staticmethod
    def values(*avgs):
        return [(m, v) for m, v in enumerate(avgs) if v != "absent"]

    def test_missing_minutes_are_incomplete_not_up_or_down(self):
        dip = ("internal", "DipAvailability", 6443)
        stats = self.summarize({dip + ("master-0",): self.values(100, 100, 0, 0, 0),
                                dip + ("master-1",): self.values(100, None, 0, None, 0),
                                dip + ("master-2",): self.values(100, 100, 0, 0, 0),
                                dip + ("unmapped-1",): self.values(None, None, None, None, None)})[dip]
        self.assertEqual((stats["active_backends"], stats["inactive_backends"]), (3, 1))
        self.assertEqual((stats["minutes_all_up"], stats["minutes_all_down"], stats["minutes_mixed"],
                          stats["minutes_incomplete"], stats["minutes_any_down"]), (1, 2, 0, 2, 3))
        self.assertEqual((stats["first_all_down"], stats["last_all_up"]), (self.MINUTES[2], self.MINUTES[0]))
        master1 = next(b for b in stats["backends"] if b["backend"] == "master-1")
        self.assertEqual((master1["minutes_up"], master1["minutes_down"], master1["minutes_partial"],
                          master1["minutes_no_data"]), (1, 2, 0, 2))
        unmapped = next(b for b in stats["backends"] if b["backend"] == "unmapped-1")
        self.assertEqual((unmapped["minutes_up"], unmapped["minutes_down"], unmapped["minutes_no_data"]), (0, 0, 5))

    def test_lagging_backend_stays_expected(self):
        # master-1 stops reporting two minutes before the series ends: lagging,
        # so those minutes are incomplete rather than all-down.
        dip = ("internal", "DipAvailability", 22623)
        stats = self.summarize({dip + ("master-0",): self.values(100, 100, 0, 0, 0),
                                dip + ("master-1",): self.values(100, 100, 0, None, None),
                                dip + ("master-2",): self.values(100, 100, 0, 0, 0)})[dip]
        self.assertEqual((stats["minutes_all_up"], stats["minutes_all_down"], stats["minutes_incomplete"]), (2, 1, 2))
        self.assertEqual((stats["first_all_down"], stats["last_all_up"]), (self.MINUTES[2], self.MINUTES[1]))

    def test_silent_master_is_never_up_or_down(self):
        # A master that stops reporting mid-run stays expected: the minutes it
        # misses are incomplete whatever the other masters report.
        for others, field in ((0, "minutes_all_down"), (100, "minutes_all_up")):
            with self.subTest(others=others):
                dip = ("internal", "DipAvailability", 6443)
                rest = self.values(*([100] * 3 + [others] * 7))
                stats = self.summarize({dip + ("master-0",): rest, dip + ("master-2",): rest,
                                        dip + ("master-1",): self.values(100, 100, 100, *([None] * 7))})[dip]
                self.assertEqual(stats["minutes_incomplete"], 7)
                self.assertEqual(stats[field], 0 if others == 0 else 3)
                self.assertEqual(stats["first_all_down"], None)

    def test_departed_backend_is_not_expected(self):
        # A bootstrap address that disappears early does not hold back the
        # control-plane outage that starts minutes later.
        dip = ("public", "DipAvailability", 6443)
        masters = self.values(100, 100, 100, 100, 100, 0, 0, 0, 0, 0)
        stats = self.summarize({dip + ("unmapped-1",): self.values(100, 100),
                                **{dip + (f"master-{n}",): masters for n in range(3)}})[dip]
        self.assertEqual((stats["active_backends"], stats["minutes_incomplete"]), (4, 0))
        self.assertEqual((stats["minutes_all_up"], stats["minutes_all_down"]), (5, 5))
        self.assertEqual((stats["first_all_down"], stats["last_all_up"]), (self.MINUTES[5], self.MINUTES[4]))

    def test_partial_values_are_mixed_and_missing_is_no_data(self):
        vip = ("public", "VipAvailability", 6443)
        stats = self.summarize({vip + ("frontend",): self.values(100, 50, None)})[vip]
        frontend = stats["backends"][0]
        self.assertEqual((frontend["minutes_up"], frontend["minutes_partial"], frontend["minutes_no_data"]), (1, 1, 1))
        self.assertEqual((stats["minutes_all_up"], stats["minutes_mixed"], stats["minutes_all_down"],
                          stats["minutes_incomplete"]), (1, 1, 0, 1))


class VariantConfigTests(unittest.TestCase):
    """The diagnostic variant only adds instrumentation around the unchanged test."""

    @classmethod
    def setUpClass(cls):
        cls.main = yaml.safe_load(MAIN_CONFIG.read_text(encoding="utf-8"))
        cls.variant = yaml.safe_load(VARIANT_CONFIG.read_text(encoding="utf-8"))
        cls.workflow = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["workflow"]
        cls.original = next(t for t in cls.main["tests"] if t["as"] == "tls-groups-scanner")
        cls.test = cls.variant["tests"][0]

    def test_build_inputs_match_main(self):
        # Same build graph as main, with the ocp stream pinned to the failed run.
        for key in ("base_images", "releases"):
            self.assertEqual(self.variant[key], pin_stream(self.main[key], FAILED_RUN_STREAM), key)
            self.assertEqual(pin_stream(self.variant[key], FAILED_RUN_STREAM), self.variant[key], key)
        for key in ("build_root", "operator", "resources", "binary_build_commands", "test_binary_build_commands"):
            self.assertEqual(self.variant[key], self.main[key], key)
        self.assertEqual(self.variant["images"]["items"], self.main["images"]["items"])
        self.assertNotIn("promotion", self.variant)
        self.assertEqual(self.variant["zz_generated_metadata"]["variant"], "azure-api-diag")

    def test_single_optional_manual_test(self):
        self.assertEqual(len(self.variant["tests"]), 1)
        self.assertEqual((self.test["as"], self.test["always_run"], self.test["optional"]),
                         ("tls-groups-scanner", False, True))
        self.assertEqual(self.variant["images"]["run_if_changed"], "x^")
        self.assertTrue(self.variant["prowgen"]["skip_operator_presubmits"])

    def test_steps_wrap_unchanged_tls_settings(self):
        steps, original = self.test["steps"], self.original["steps"]
        for key in ("cluster_profile", "dependencies", "workflow"):
            self.assertEqual(steps[key], original[key], key)
        env = dict(steps["env"])
        self.assertEqual(env.pop("EXPECTED_OPERATOR_REVISION"), TARGET_REVISION)
        self.assertEqual(env, original["env"])
        self.assertEqual(steps["test"], [{"ref": "openshift-e2e-azure-csi-secrets-store-api-diag-pre-rollout"}]
                         + original["test"])
        self.assertEqual(steps["pre"], [{"ref": "openshift-e2e-azure-csi-secrets-store-api-diag-revision-guard"}]
                         + self.workflow["steps"]["pre"])
        self.assertNotIn("post", steps)
        self.assertEqual(steps["observers"], {"enable": ["openshift-e2e-azure-csi-secrets-store-api-diag-observer"]})


if __name__ == "__main__":
    unittest.main()
