#!/usr/bin/env python3
"""Exercise catalog resolution and its consumers without a cluster or Quay."""

import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[4]
REGISTRY = ROOT / "ci-operator/step-registry/sandboxed-containers-operator"
RESOLVER = REGISTRY / "pre/resolve-catalog-images/sandboxed-containers-operator-pre-resolve-catalog-images-commands.sh"
OSC = REGISTRY / "install-osc-operator/sandboxed-containers-operator-install-osc-operator-commands.sh"
TRUSTEE = REGISTRY / "install-trustee-operator/sandboxed-containers-operator-install-trustee-operator-commands.sh"
MIRROR = REGISTRY / "post-install/isolation/common/mirror-operator/sandboxed-containers-operator-post-install-isolation-common-mirror-operator-commands.sh"
METADATA = REGISTRY / "record-metadata/sandboxed-containers-operator-record-metadata-commands.sh"
OSC_REPO = "quay.io/example/osc"
TRUSTEE_REPO = "quay.io/example/trustee"


def page(names, additional=False):
    return json.dumps({"tags": [{"name": name} for name in names], "has_additional": additional})


class CatalogImagesTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.shared = self.root / "shared"
        self.artifacts = self.root / "artifacts"
        self.bin = self.root / "bin"
        self.shared.mkdir()
        self.artifacts.mkdir()
        self.bin.mkdir()
        curl = self.bin / "curl"
        curl.write_text(
            '#!/bin/bash\n'
            '[[ -z "${CURL_LOG:-}" ]] || printf "called\\n" >> "${CURL_LOG}"\n'
            '[[ "${CURL_FAIL:-}" != true ]] || exit 1\n'
            'case "$*" in\n'
            '  *example/osc/tag/*page=1\\&*) printf "%s" "$OSC_PAGE_ONE" ;;\n'
            '  *example/osc/tag/*page=2\\&*) printf "%s" "$OSC_PAGE_TWO" ;;\n'
            '  *example/trustee/tag/*page=1\\&*) printf "%s" "$TRUSTEE_PAGE_ONE" ;;\n'
            '  *) exit 1 ;;\n'
            'esac\n'
        )
        curl.chmod(0o755)
        self.env = dict(
            os.environ,
            PATH=f"{self.bin}:/usr/bin:/bin",
            SHARED_DIR=str(self.shared),
            ARTIFACT_DIR=str(self.artifacts),
            CATALOG_SOURCE_IMAGE=f"{OSC_REPO}:latest",
            TRUSTEE_CATALOG_SOURCE_IMAGE=f"{TRUSTEE_REPO}:latest",
            OSC_PAGE_ONE=page(["latest", "1.14.0-100", "1.14.0-999.sig"], True),
            OSC_PAGE_TWO=page(["1.13.0-300", "1.14.0-200", "pr-123"]),
            TRUSTEE_PAGE_ONE=page(["latest", "1.1.0-250"]),
        )

    def run_script(self, script, env=None):
        return subprocess.run(
            ["bash", str(script)], env=env or self.env, capture_output=True, text=True, check=False
        )

    def test_both_catalogs_use_highest_epoch_and_are_recorded(self):
        result = self.run_script(RESOLVER)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.shared / "resolved-osc-catalog-image").read_text(), f"{OSC_REPO}:1.13.0-300\n")
        self.assertEqual((self.shared / "resolved-trustee-catalog-image").read_text(), f"{TRUSTEE_REPO}:1.1.0-250\n")
        self.assertEqual(
            (self.artifacts / "catalog-images.txt").read_text(),
            f"CATALOG_SOURCE_IMAGE={OSC_REPO}:1.13.0-300\n"
            f"TRUSTEE_CATALOG_SOURCE_IMAGE={TRUSTEE_REPO}:1.1.0-250\n",
        )

    def test_explicit_and_empty_images_do_not_query_quay(self):
        for osc, trustee in (("", ""), (f"{OSC_REPO}@sha256:abcd", "example.org/trustee:latest"),
                             (f"{OSC_REPO}:pr-12", f"{TRUSTEE_REPO}:1.1.0-250")):
            with self.subTest(osc=osc, trustee=trustee):
                env = dict(self.env, CATALOG_SOURCE_IMAGE=osc, TRUSTEE_CATALOG_SOURCE_IMAGE=trustee, CURL_FAIL="true")
                result = self.run_script(RESOLVER, env)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual((self.shared / "resolved-osc-catalog-image").read_text(), osc + "\n")
                self.assertEqual((self.shared / "resolved-trustee-catalog-image").read_text(), trustee + "\n")

    def test_lookup_errors_fail_without_falling_back(self):
        for overrides in (
            {"CURL_FAIL": "true"},
            {"OSC_PAGE_ONE": "invalid json"},
            {"OSC_PAGE_ONE": page(["latest", "pr-123"])},
            {"OSC_PAGE_ONE": page(["1.2.3-100"], True), "OSC_PAGE_TWO": "invalid json"},
        ):
            with self.subTest(overrides=overrides):
                result = self.run_script(RESOLVER, dict(self.env, **overrides))
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("ERROR:", result.stderr)
                self.assertFalse((self.artifacts / "catalog-images.txt").exists())

    def test_legacy_shared_osc_image_is_resolved_when_input_is_empty(self):
        (self.shared / "catalog-source-image").write_text(f"{OSC_REPO}:latest\n")
        env = dict(self.env, CATALOG_SOURCE_IMAGE="", TRUSTEE_CATALOG_SOURCE_IMAGE="")
        result = self.run_script(RESOLVER, env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.shared / "resolved-osc-catalog-image").read_text(), f"{OSC_REPO}:1.13.0-300\n")

    def test_workflows_resolve_before_first_catalog_consumer(self):
        workflows = (
            "e2e/aro/sandboxed-containers-operator-e2e-aro-workflow.yaml",
            "e2e/aws/sandboxed-containers-operator-e2e-aws-workflow.yaml",
            "e2e/aws-sts/sandboxed-containers-operator-e2e-aws-sts-workflow.yaml",
            "e2e/azure/sandboxed-containers-operator-e2e-azure-workflow.yaml",
            "e2e/azure-sts/sandboxed-containers-operator-e2e-azure-sts-workflow.yaml",
            "e2e/azure/isolation/restricted/proxy-mirror/sandboxed-containers-operator-e2e-azure-isolation-restricted-proxy-mirror-workflow.yaml",
        )
        resolver = "- ref: sandboxed-containers-operator-pre-resolve-catalog-images"
        for workflow in workflows:
            with self.subTest(workflow=workflow):
                text = (REGISTRY / workflow).read_text()
                self.assertEqual(text.count(resolver), 1)
                self.assertLess(text.index(resolver), text.index("- chain: sandboxed-containers-operator-pre"))
                mirror = "- ref: sandboxed-containers-operator-post-install-isolation-common-mirror-operator"
                if mirror in text:
                    self.assertLess(text.index(resolver), text.index(mirror))

    def test_other_installer_callers_run_resolver_first(self):
        agent_registry = REGISTRY.parent / "agent-sandbox"
        agent_workflows = (
            "kata-e2e/azure/agent-sandbox-kata-e2e-azure-workflow.yaml",
            "kata-e2e/gcp/agent-sandbox-kata-e2e-gcp-workflow.yaml",
            "peerpods-e2e/azure/agent-sandbox-peerpods-e2e-azure-workflow.yaml",
            "peerpods-e2e/aws/agent-sandbox-peerpods-e2e-aws-workflow.yaml",
        )
        config_dir = ROOT / "ci-operator/config/openshift/sandboxed-containers-operator"
        configs = (
            config_dir / "openshift-sandboxed-containers-operator-devel.yaml",
            config_dir / "openshift-sandboxed-containers-operator-osc-release-v1.14.yaml",
        )
        resolver = "- ref: sandboxed-containers-operator-pre-resolve-catalog-images"
        installer = "- ref: sandboxed-containers-operator-install-osc-operator"
        for path in (*(agent_registry / name for name in agent_workflows), *configs):
            with self.subTest(path=path):
                text = path.read_text()
                self.assertEqual(text.count(installer), 1)
                self.assertEqual(text.count(resolver), 1)
                self.assertLess(text.index(resolver), text.index(installer))
                peerpods = "- ref: sandboxed-containers-operator-peerpods-param-cm"
                if peerpods in text:
                    self.assertLess(text.index(resolver), text.index(peerpods))

    def test_installer_rejects_unresolved_quay_latest_without_querying(self):
        (self.bin / "bash").symlink_to("/bin/bash")
        env = dict(self.env, OSC_INSTALL="true", PATH=str(self.bin), CURL_FAIL="true")
        result = self.run_script(OSC, env)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("sandboxed-containers-operator-pre-resolve-catalog-images", result.stderr)
        self.assertNotIn("helm not found", result.stdout)

        # Resolved tags, digests, GA, and non-Quay images pass the guard.
        for image in (f"{OSC_REPO}:1.13.0-300", f"{OSC_REPO}@sha256:abcd",
                      "", "example.org/custom:latest"):
            with self.subTest(image=image):
                (self.shared / "resolved-osc-catalog-image").write_text(image + "\n")
                result = self.run_script(OSC, env)
                self.assertIn("helm not found", result.stdout)
                self.assertNotIn("sandboxed-containers-operator-pre-resolve-catalog-images", result.stderr)

    def test_installer_setup_reuses_resolved_image_without_quay_lookup(self):
        image = f"{OSC_REPO}:1.13.0-300"
        source = OSC.read_text()
        body = source.split("function setup_catalog_source() {", 1)[1].split("\n}\n", 1)[0]
        script = "oc() { return 1; }\nfunction setup_catalog_source() {" + body + "\n}\nsetup_catalog_source\n"
        marker = self.shared / "konflux-mirrors-applied"
        marker.touch()
        curl_log = self.root / "curl.log"
        env = dict(self.env, CATALOG_SOURCE_IMAGE=image, CURL_LOG=str(curl_log), CURL_FAIL="true",
                   KONFLUX_MIRRORS_MARKER=str(marker), OSC_DEV_CATALOG_NAME="osc-operator-dev-catalog")
        result = subprocess.run(["bash", "-euo", "pipefail", "-c", script],
                                env=env, capture_output=True, text=True, check=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.shared / "catalog-source-image.env").read_text(), f"CATALOG_SOURCE_IMAGE={image}\n")
        self.assertFalse(curl_log.exists())

    def test_consumers_use_shared_values_and_metadata_uses_source_in_mirror_mode(self):
        self.assertEqual(self.run_script(RESOLVER).returncode, 0)
        # Run each script's real initialization without invoking cluster operations.
        for script, end, variable, expected in (
            (OSC, "OSC_CHARTS_REPO=", "CATALOG_SOURCE_IMAGE", f"{OSC_REPO}:1.13.0-300"),
            (TRUSTEE, "TRUSTEE_CHARTS_REPO=", "TRUSTEE_CATALOG_SOURCE_IMAGE", f"{TRUSTEE_REPO}:1.1.0-250"),
            (MIRROR, "MIRROR_REGISTRY_HOST=", "CATALOG_SOURCE_IMAGE", f"{OSC_REPO}:1.13.0-300"),
        ):
            with self.subTest(script=script):
                prefix = script.read_text().split(end, 1)[0]
                result = subprocess.run(
                    ["bash", "-c", prefix + f'\nprintf "%s" "${variable}"\n'],
                    env=self.env, capture_output=True, text=True, check=False,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, expected)
        (self.shared / "disconnected_catalog_source_name").write_text("osc-pre-ga\n")
        (self.shared / "catalog-source-image.env").write_text("CATALOG_SOURCE_IMAGE=wrong:latest\n")
        env = dict(self.env, CURL_FAIL="true", KUBECONFIG=str(self.root / "no-kubeconfig"))
        result = self.run_script(METADATA, env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(",1.13.0-300,", (self.artifacts / "test-metadata.csv").read_text())

    def test_resolver_artifact_survives_installer_failure(self):
        self.assertEqual(self.run_script(RESOLVER).returncode, 0)
        (self.bin / "bash").symlink_to("/bin/bash")
        env = dict(self.env, OSC_INSTALL="true", PATH=str(self.bin))
        result = self.run_script(OSC, env)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("helm not found", result.stdout)
        self.assertIn(f"CATALOG_SOURCE_IMAGE={OSC_REPO}:1.13.0-300", (self.artifacts / "catalog-images.txt").read_text())


if __name__ == "__main__":
    unittest.main()
