import base64
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


AUTH_SCRIPT = (
    Path(__file__).resolve().parents[2]
    / "ci-operator/step-registry/hypershift/gcp/wif-auth"
    / "hypershift-gcp-wif-auth-commands.sh"
)
TOKEN_PATH = "/var/run/secrets/kubernetes.io/serviceaccount/token"


class TestHyperShiftGCPWIFAuth(unittest.TestCase):
    def test_unmapped_issuer_stops_before_gcloud(self):
        with tempfile.TemporaryDirectory() as directory:
            fixture = Path(directory)
            token = fixture / "token"
            payload = json.dumps({"iss": "https://example.invalid/unmapped"}).encode()
            encoded = base64.urlsafe_b64encode(payload).decode().rstrip("=")
            token.write_text(f"mock.{encoded}.mock")

            (fixture / "wif-config.json").write_text(
                json.dumps(
                    {
                        "project_number": "1234",
                        "pool_id": "mock-pool",
                        "service_account": "mock@example.invalid",
                        "issuer_map": {
                            "https://example.invalid/mapped": "mock-provider",
                        },
                    }
                )
            )

            gcloud = fixture / "gcloud"
            gcloud.write_text('#!/bin/sh\ntouch "$SHARED_DIR/gcloud-invoked"\nexit 88\n')
            gcloud.chmod(0o755)

            script = AUTH_SCRIPT.read_text()
            self.assertEqual(script.count(TOKEN_PATH), 1)
            result = subprocess.run(
                ["bash", "-c", script.replace(TOKEN_PATH, str(token))],
                env={
                    "PATH": f"{fixture}:{os.environ['PATH']}",
                    "CLUSTER_PROFILE_DIR": directory,
                    "SHARED_DIR": directory,
                },
                check=False,
                capture_output=True,
                text=True,
                timeout=10,
            )

            self.assertEqual(result.returncode, 1)
            self.assertIn("not found in .issuer_map", result.stdout)
            self.assertFalse((fixture / "wif-cred.json").exists())
            self.assertFalse((fixture / "gcloud-invoked").exists())
