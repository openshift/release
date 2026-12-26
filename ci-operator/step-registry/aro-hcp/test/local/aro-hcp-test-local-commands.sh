#!/bin/bash
set -o errexit
set -o nounset
set -o pipefail

export HYPERSHIFT_V2_LABEL_FILTER="${HYPERSHIFT_V2_LABEL_FILTER:-}"

env_file="${SHARED_DIR}/aro-hcp-slot.env"
if [[ ! -f "${env_file}" ]]; then
    printf 'Missing runtime lease export file: %s\n' "${env_file}" >&2
    exit 1
fi

# shellcheck disable=SC1090
source "${env_file}"

export LOCATION="${SELECTED_LOCATION:-${LOCATION:-}}"
: "${LOCATION:?LOCATION must be provided by SELECTED_LOCATION or the legacy runtime slot export file}"

# Source CPO image override if present (set by aro-hcp-hypershift-images-push)
cpo_env="${SHARED_DIR}/hypershift-cpo-override.env"
if [[ -f "${cpo_env}" ]]; then
    # shellcheck disable=SC1090
    source "${cpo_env}"
fi

export CLUSTER_PROFILE_DIR="/var/run/aro-hcp-${VAULT_SECRET_PROFILE}"

export AZURE_CLIENT_ID; AZURE_CLIENT_ID=$(cat "${CLUSTER_PROFILE_DIR}/client-id")
export AZURE_TENANT_ID; AZURE_TENANT_ID=$(cat "${CLUSTER_PROFILE_DIR}/tenant")
export AZURE_CLIENT_SECRET; AZURE_CLIENT_SECRET=$(cat "${CLUSTER_PROFILE_DIR}/client-secret")
export INFRA_SUBSCRIPTION_ID; INFRA_SUBSCRIPTION_ID=$(cat "${CLUSTER_PROFILE_DIR}/infra-${ARO_HCP_DEPLOY_ENV}-subscription-id")
export DEPLOY_ENV="${ARO_HCP_DEPLOY_ENV}"
export ARO_HCP_CONFIG_FILE="${PWD}/config/config.yaml"
export REGION="${LOCATION}"

az login --service-principal -u "${AZURE_CLIENT_ID}" -p "${AZURE_CLIENT_SECRET}" --tenant "${AZURE_TENANT_ID}" --output none

unset GOFLAGS
export TEMPLATIZE_USE_PREBUILT=1

# This block prepares the environment to run the tests in.
# It runs against INFRA_SUBSCRIPTION.
az account set --subscription "${INFRA_SUBSCRIPTION_ID}"
if [[ -n "${HYPERSHIFT_V2_BINARY:-}" ]]; then
    if [[ ! -x "${HYPERSHIFT_V2_BINARY}" ]]; then
        echo "Missing executable HYPERSHIFT_V2_BINARY: ${HYPERSHIFT_V2_BINARY}" >&2
        exit 1
    fi
    # Keep management access separate from the service kubeconfig used below.
    export HYPERSHIFT_V2_MANAGEMENT_KUBECONFIG="${PWD}/hypershift-v2-mgmt.kubeconfig"
    make -C dev-infrastructure/ mgmt.aks.kubeconfig.pipeline \
      MGMT_KUBECONFIG_FILE=../hypershift-v2-mgmt.kubeconfig DEPLOY_ENV="${DEPLOY_ENV}"
    chmod 600 "${HYPERSHIFT_V2_MANAGEMENT_KUBECONFIG}"

    mkdir -p "${ARTIFACT_DIR}"
    go version -m "${HYPERSHIFT_V2_BINARY}" > "${ARTIFACT_DIR}/hypershift-v2-build-info.txt"
    ho_image=$(yq -r ".clouds.dev.environments.${DEPLOY_ENV}.defaults.hypershift.image | .registry + \"/\" + .repository + \"@\" + .digest" "${SHARED_DIR}/hypershift-image-overrides.yaml")
    jq -n \
      --arg test_runner_image "${ARO_HCP_TEST_RUNNER_IMAGE}" \
      --arg upstream_test_image "${HYPERSHIFT_V2_TEST_IMAGE}" \
      --arg test_binary_sha256 "$(sha256sum "${HYPERSHIFT_V2_BINARY}" | cut -d ' ' -f 1)" \
      --arg label_filter "${HYPERSHIFT_V2_LABEL_FILTER}" \
      --arg pull_refs "${PULL_REFS:-}" \
      --arg ho_image "${ho_image}" \
      --arg cpo_image "${CPO_IMAGE_OVERRIDE:?CPO image override is required for HyperShift v2}" \
      '{test_runner_image: $test_runner_image, upstream_test_image: $upstream_test_image, test_binary_sha256: $test_binary_sha256, label_filter: $label_filter, pull_refs: $pull_refs, ho_image: $ho_image, cpo_image: $cpo_image}' \
      > "${ARTIFACT_DIR}/hypershift-v2-provenance.json"
fi
make -C dev-infrastructure/ svc.aks.kubeconfig.pipeline SVC_KUBECONFIG_FILE=../kubeconfig DEPLOY_ENV="${DEPLOY_ENV}"
export KUBECONFIG=kubeconfig
export AZURE_TOKEN_CREDENTIALS=prod
FRONTEND_ADDRESS="https://$(kubectl get virtualservice -n aro-hcp aro-hcp-vs-frontend -o jsonpath='{.spec.hosts[0]}')"
ADMIN_API_ADDRESS="https://$(kubectl get virtualservice -n aro-hcp-admin-api admin-api-vs -o jsonpath='{.spec.hosts[0]}')"
make frontend-grant-ingress DEPLOY_ENV="${DEPLOY_ENV}"

# This block runs the tests against CUSTOMER_SUBSCRIPTION.
az account set --subscription "${CUSTOMER_SUBSCRIPTION}"
make e2e-local/setup FRONTEND_ADDRESS="${FRONTEND_ADDRESS}"
echo "Selected ARO HCP e2e suite: ${ARO_HCP_E2E_SUITE:-rp-api-compat-all/parallel}"
if [[ -n "${HYPERSHIFT_V2_BINARY:-}" ]]; then
    # Ignore reports left by earlier invocations, including local reruns.
    v2_run_marker=$(mktemp "${ARTIFACT_DIR}/hypershift-v2-started.XXXXXX")
fi
make e2e-local/run -o test/aro-hcp-tests \
  FRONTEND_ADDRESS="${FRONTEND_ADDRESS}" \
  ADMIN_API_ADDRESS="${ADMIN_API_ADDRESS}" \
  SKIP_CERT_VERIFICATION=true \
  ARO_HCP_CLOUD="dev" \
  ARO_HCP_E2E_SUITE="${ARO_HCP_E2E_SUITE:-rp-api-compat-all/parallel}"

if [[ -n "${HYPERSHIFT_V2_BINARY:-}" ]]; then
    # An older promoted ARO-HCP image can ignore the v2 opt-in or label filter.
    # Require fresh reports with non-empty target.json labelFilter metadata
    # (temporarily accepting legacy target.json label during runner rollout, and
    # matching HYPERSHIFT_V2_LABEL_FILTER when explicitly overridden), at least
    # one passing testcase, and zero blocking failures.
    # BEGIN HYPERSHIFT_V2_JUNIT_VALIDATION
    python3 - "${ARTIFACT_DIR}" "${v2_run_marker}" "${HYPERSHIFT_V2_LABEL_FILTER}" <<'PY'
import json
from pathlib import Path
import sys
import xml.etree.ElementTree as ET

if len(sys.argv) not in (3, 4):
    sys.exit("Usage: junit-validator.py ARTIFACT_DIR RUN_MARKER [HYPERSHIFT_V2_LABEL_FILTER]")
root = Path(sys.argv[1])
marker = Path(sys.argv[2])
expected_filter = (sys.argv[3] if len(sys.argv) == 4 else "").strip()

try:
    marker_mtime_ns = marker.stat().st_mtime_ns
except OSError as exc:
    sys.exit(f"Missing HyperShift v2 run marker {marker}: {exc}")

def is_informing(case):
    if case.get("lifecycle") == "informing":
        return True
    for prop in case.findall("./properties/property"):
        if prop.get("name") == "lifecycle" and prop.get("value") == "informing":
            return True
    return False

def verify_target_metadata(report):
    target_path = report.parent / "target.json"
    try:
        metadata = json.loads(target_path.read_text())
    except (OSError, json.JSONDecodeError) as exc:
        sys.exit(f"Missing or malformed target.json alongside {report}: {exc}")
    if not isinstance(metadata, dict):
        sys.exit(f"Malformed target.json alongside {report}: expected JSON object")
    actual_filter = metadata.get("labelFilter")
    if not isinstance(actual_filter, str) or not actual_filter.strip():
        # Temporary transition fallback for older promoted ARO-HCP runner images
        # that wrote "label" before "labelFilter" was introduced.
        actual_filter = metadata.get("label")
    if not isinstance(actual_filter, str) or not actual_filter.strip():
        sys.exit(
            f"Missing or empty target.json labelFilter alongside {report}. "
            "Verify that the ARO-HCP runner image supports HYPERSHIFT_V2_LABEL_FILTER."
        )
    actual_filter = actual_filter.strip()
    if expected_filter and actual_filter != expected_filter:
        sys.exit(
            f"Expected target.json labelFilter {expected_filter!r} alongside {report}, "
            f"found {actual_filter!r}. Verify that the ARO-HCP runner image supports HYPERSHIFT_V2_LABEL_FILTER."
        )
    return actual_filter

def verify_junit_report(report, actual_filter):
    try:
        report_root = ET.parse(report).getroot()
    except (ET.ParseError, OSError) as exc:
        sys.exit(f"Malformed HyperShift v2 JUnit report {report}: {exc}")
    if report_root.tag not in ("testsuite", "testsuites"):
        sys.exit(f"Malformed HyperShift v2 JUnit report {report}: unexpected root element {report_root.tag!r}")
    suites = [report_root] if report_root.tag == "testsuite" else report_root.findall(".//testsuite")
    if not suites:
        sys.exit(f"Malformed HyperShift v2 JUnit report {report}: no testsuite elements")
    if report_root.tag == "testsuites" and report_root.findall("./testcase"):
        sys.exit(f"Malformed HyperShift v2 JUnit report {report}: testcase outside testsuite")
    cases = [case for suite in suites for case in suite.findall("./testcase")]
    if not cases:
        sys.exit(f"Empty HyperShift v2 JUnit report {report}")

    passed = 0
    skipped = 0
    informing_failed = 0
    for case in cases:
        name = case.get("name", "")
        if not name.strip():
            sys.exit(f"Malformed HyperShift v2 testcase without a name in {report}")
        if case.find("failure") is not None or case.find("error") is not None:
            if not is_informing(case):
                sys.exit(f"Blocking HyperShift v2 testcase {name!r} failed in {report}")
            informing_failed += 1
        elif case.find("skipped") is not None:
            skipped += 1
        else:
            passed += 1

    if passed == 0:
        sys.exit(f"No passing HyperShift v2 testcases in {report}")
    print(
        f"Verified HyperShift v2 JUnit report {report} "
        f"(labelFilter={actual_filter}, passed={passed}, skipped={skipped}, informing_failed={informing_failed})"
    )

reports = sorted(
    p for p in root.rglob("junit_hypershift_v2.xml")
    if p.is_file() and p.stat().st_mtime_ns > marker_mtime_ns
)
if not reports:
    sys.exit(
        "Expected at least one fresh HyperShift v2 JUnit report, found 0. "
        "Verify that the ARO-HCP runner image contains the v2 adapter."
    )

for report in reports:
    actual_filter = verify_target_metadata(report)
    verify_junit_report(report, actual_filter)
PY
    # END HYPERSHIFT_V2_JUNIT_VALIDATION
fi

# the make target produces a junit.xml in ARTIFACT_DIR.  We want to copy to SHARED_DIR so we can create
# direct debugging links for the individual tests that failed. Gzip it due to 3mb SHARED_DIR limit.
gzip -c "${ARTIFACT_DIR}/junit.xml" > "${SHARED_DIR}/junit-e2e.xml.gz"
