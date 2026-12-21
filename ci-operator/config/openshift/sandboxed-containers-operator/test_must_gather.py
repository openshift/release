#!/usr/bin/env python3
"""Exercise must-gather behavior without registry or cluster access."""

import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[4]
REGISTRY = ROOT / "ci-operator/step-registry/sandboxed-containers-operator"
SCRIPTS = (
    REGISTRY / "gather-must-gather/sandboxed-containers-operator-gather-must-gather-commands.sh",
    REGISTRY / "post-install/isolation/common/mirror-operator/sandboxed-containers-operator-post-install-isolation-common-mirror-operator-commands.sh",
)
IMAGE = "quay.io/redhat-user-workloads/ose-osc-tenant/osc-must-gather"


def page(names, additional=False):
    return json.dumps({"tags": [{"name": name} for name in names], "has_additional": additional})


class MustGatherResolverTest(unittest.TestCase):
    def resolve(self, script, image, first="", second="", fail=False):
        source = script.read_text()
        function = "resolve_must_gather_image() {" + source.split("resolve_must_gather_image() {", 1)[1].split("\n}\n", 1)[0] + "\n}\n"
        mock = r'''
curl() {
    [[ "${FAIL_CURL}" != true ]] || return 1
    case "$*" in
        *page=1\&*) printf '%s' "$PAGE_ONE" ;;
        *page=2\&*) printf '%s' "$PAGE_TWO" ;;
        *) return 1 ;;
    esac
}
'''
        env = dict(os.environ, PAGE_ONE=first, PAGE_TWO=second, FAIL_CURL=str(fail).lower())
        return subprocess.run(
            ["bash", "-euo", "pipefail", "-c", mock + function + 'resolve_must_gather_image "$1"', "test", image],
            env=env, text=True, capture_output=True, check=False,
        )

    def test_latest_uses_highest_epoch_across_pages(self):
        first = page(["latest", "pr-123", "1.14-1794506149", "1.14-9999999999.sig"], True)
        second = page(["1.15.0-1794506150", "sha256-deadbeef", "1.14-100"])
        for script in SCRIPTS:
            with self.subTest(script=script):
                result = self.resolve(script, f"{IMAGE}:latest", first, second)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.strip(), f"{IMAGE}:1.15.0-1794506150")

    def test_explicit_image_is_not_resolved(self):
        for image in (f"{IMAGE}:pr-3800", f"{IMAGE}@sha256:abcdef", "example.org/custom:latest"):
            for script in SCRIPTS:
                with self.subTest(script=script, image=image):
                    result = self.resolve(script, image, fail=True)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(result.stdout.strip(), image)

    def test_no_tag_invalid_response_and_network_failure(self):
        for script in SCRIPTS:
            for content, fail in ((page(["latest", "pr-123"]), False), ("not json", False), ("", True)):
                with self.subTest(script=script, content=content, fail=fail):
                    result = self.resolve(script, f"{IMAGE}:latest", content, fail=fail)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("ERROR:", result.stderr)


class MustGatherBehaviorTest(unittest.TestCase):
    def test_step_defaults_enable_collection_and_mirroring(self):
        for script in SCRIPTS:
            ref = script.with_name(script.name.replace("-commands.sh", "-ref.yaml"))
            with self.subTest(ref=ref):
                self.assertIn('- name: ENABLE_MUST_GATHER\n    default: "true"', ref.read_text())
        self.assertIn("optional_on_success: false", SCRIPTS[0].with_name(
            SCRIPTS[0].name.replace("-commands.sh", "-ref.yaml")).read_text())

    def run_gather(self, enabled=None, failures=0, kubeconfig=True):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            artifacts = root / "artifacts"
            shared = root / "shared"
            bins = root / "bin"
            for directory in (artifacts, shared, bins):
                directory.mkdir()
            (artifacts / "junit_suite.xml").write_text(f'<testsuite failures="{failures}"/>')
            config = root / "kubeconfig"
            if kubeconfig:
                config.touch()
            oc = bins / "oc"
            oc.write_text('#!/bin/bash\nprintf "%s\\n" "$*" > "$OC_MARKER"\n')
            oc.chmod(0o755)
            curl = bins / "curl"
            curl.write_text("#!/bin/bash\nprintf '#!/bin/bash\\nexit 0\\n'\n")
            curl.chmod(0o755)
            script = root / "gather.sh"
            script.write_text(SCRIPTS[0].read_text().replace("/tmp/mco-sanitize", str(root / "mco-sanitize")))
            env = dict(
                os.environ, ARTIFACT_DIR=str(artifacts), SHARED_DIR=str(shared),
                KUBECONFIG=str(config), MUST_GATHER_IMAGE="example.org/osc:tag",
                OC_MARKER=str(root / "oc-called"), PATH=f"{bins}:{os.environ['PATH']}",
            )
            env.pop("BASH_ENV", None)
            env.pop("ENABLE_MUST_GATHER", None)
            if enabled is not None:
                env["ENABLE_MUST_GATHER"] = enabled
            result = subprocess.run(["bash", str(script)], env=env, text=True, capture_output=True, check=False)
            called = (root / "oc-called").exists()
            archive = (artifacts / "must-gather-osc.tar.gz").exists()
            return result, called, archive

    def test_gathers_after_passing_and_failing_suites(self):
        for failures in (0, 1):
            for enabled in (None, "true", "unexpected"):
                with self.subTest(failures=failures, enabled=enabled):
                    result, called, archive = self.run_gather(enabled, failures)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertTrue(called)
                    self.assertTrue(archive)

    def test_only_explicit_false_disables_collection(self):
        result, called, archive = self.run_gather("false", kubeconfig=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(called)
        self.assertFalse(archive)

    def test_missing_kubeconfig_is_an_error(self):
        result, called, _ = self.run_gather(kubeconfig=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("No kubeconfig", result.stderr)
        self.assertFalse(called)

    def test_mirror_respects_same_enable_default(self):
        source = SCRIPTS[1].read_text()
        block = source.split('if [[ "${ENABLE_MUST_GATHER:-true}" != "false" ]]; then', 1)[1].split("\nfi\n", 1)[0]
        block = 'if [[ "${ENABLE_MUST_GATHER:-true}" != "false" ]]; then' + block + "\nfi\n"
        for enabled in (None, "true", "false", "unexpected"):
            with self.subTest(enabled=enabled), tempfile.TemporaryDirectory() as tmp:
                env = dict(os.environ, SHARED_DIR=tmp, MUST_GATHER_IMAGE="example.org/osc:tag",
                           MIRROR_REGISTRY_HOST="mirror.example.org")
                env.pop("BASH_ENV", None)
                env.pop("ENABLE_MUST_GATHER", None)
                if enabled is not None:
                    env["ENABLE_MUST_GATHER"] = enabled
                mock = 'DEST_TLS_ARGS=()\nresolve_must_gather_image() { echo "$1"; }\nskopeo() { :; }\n'
                result = subprocess.run(["bash", "-euo", "pipefail", "-c", mock + block],
                                        env=env, text=True, capture_output=True, check=False)
                self.assertEqual(result.returncode, 0, result.stderr)
                mirrored = Path(tmp) / "must-gather-mirrored-image"
                self.assertEqual(mirrored.exists(), enabled != "false")
                if mirrored.exists():
                    self.assertEqual(mirrored.read_text().strip(), "mirror.example.org/extra/osc-must-gather:ci-must-gather")

    def test_workflows_run_gather_after_suites(self):
        chain = (REGISTRY / "testsuites/sandboxed-containers-operator-testsuites-chain.yaml").read_text()
        lines = chain.splitlines()
        suite_refs = sum(line.strip().startswith("- ref: sandboxed-containers-operator-testsuites-") for line in lines)
        self.assertGreater(suite_refs, 0)
        self.assertEqual(sum(line.strip() == "best_effort: true" for line in lines), suite_refs)
        workflows = list((REGISTRY / "e2e").rglob("*-workflow.yaml"))
        checked = 0
        for workflow in workflows:
            source = workflow.read_text()
            if "sandboxed-containers-operator-gather-must-gather" not in source:
                continue
            with self.subTest(workflow=workflow):
                self.assertIn("allow_best_effort_post_steps: true", source)
                self.assertLess(source.index("- chain: sandboxed-containers-operator-testsuites"),
                                source.index("- ref: sandboxed-containers-operator-gather-must-gather"))
                checked += 1
        self.assertGreater(checked, 0)


if __name__ == "__main__":
    unittest.main()
