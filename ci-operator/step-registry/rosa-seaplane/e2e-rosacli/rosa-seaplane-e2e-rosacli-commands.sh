#!/bin/bash
# rosa-seaplane-e2e-rosacli — runs the rosacli Seaplane lifecycle e2e suite
# from openshift/rosa (openshift/rosa#3717) against a provisioned ephemeral
# rosa-seaplane environment.
#
# Checks out rosa-seaplane (platform setup hooks), builds a matching rosa
# and ginkgo CLI from ROSA_REPO_URL@ROSA_REPO_BRANCH, logs in to the
# provisioned Seaplane endpoint, and runs `make e2e_test TEST_PROFILE=...`,
# which auto-detects Seaplane mode (LabelFilter unset) and runs the
# profile's phased day1/day1-readiness/tests/destroy/destroy-post lifecycle.

set -euo pipefail

CREDS_DIR="${CREDS_DIR:-/var/run/rosa-credentials}"
export AWS_CONFIG_FILE="${AWS_CONFIG_FILE:-${CREDS_DIR}/aws_config}"
export AWS_DEFAULT_REGION="${AWS_REGION:-us-east-1}"

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT

# ---------------------------------------------------------------------------
# 1. Resolve the Seaplane API URL and authz table prefix from the
#    provisioned environment.
# ---------------------------------------------------------------------------
TF_OUTPUTS="${SHARED_DIR}/regional-terraform-outputs.json"

resolve_from_tf() { # <var> <tf-key> <creds-file>
  local var="$1" tf_key="$2" creds_file="$3" value=""
  if [[ -n "${!var:-}" ]]; then
    return 0 # caller-provided value wins
  elif [[ -r "${CREDS_DIR}/${creds_file}" ]]; then
    value="$(cat "${CREDS_DIR}/${creds_file}")"
  elif [[ -r "${TF_OUTPUTS}" ]]; then
    value="$(jq -r "${tf_key} // empty" "${TF_OUTPUTS}")"
  fi
  [[ -n "${value}" ]] && export "${var}=${value}"
  return 0
}

resolve_from_tf SEAPLANE_URL '.api_gateway_invoke_url.value' api_url
resolve_from_tf ZOA_DEPLOYMENT_NAME '.deployment_name.value' zoa_deployment_name

if [[ -z "${SEAPLANE_URL:-}" ]]; then
  echo "ERROR: could not resolve the Seaplane API URL from ${TF_OUTPUTS} (set SEAPLANE_URL to override)" >&2
  exit 1
fi
export SEAPLANE_URL
export BASE_URL="${SEAPLANE_URL}" # read by the rosa-seaplane platform hooks below

# OCP release image for the e2e HCP cluster. An explicit OCP_IMAGE wins over
# one resolved by rosa-seaplane-resolve-ocp-image.
RESOLVED_OCP_IMAGE_FILE="${SHARED_DIR}/ocp-image"
if [[ -z "${OCP_IMAGE:-}" ]] && [[ -r "${RESOLVED_OCP_IMAGE_FILE}" ]]; then
  OCP_IMAGE="$(cat "${RESOLVED_OCP_IMAGE_FILE}")"
fi
export OCP_IMAGE="${OCP_IMAGE:-}"

# ---------------------------------------------------------------------------
# 2. Check out rosa-seaplane at the provisioned commit — not to run its
#    tests, but for its platform setup hooks (ci/e2e-hooks/before-suites.sh
#    and after-suites.sh): these enroll the RC and customer AWS accounts
#    with the fresh Platform API instance and seed their authz grants.
#    Without this, any caller (rosa CLI included) fails with
#    "AUTH-002: Account is not registered".
# ---------------------------------------------------------------------------
PLATFORM_URL="https://github.com/openshift-online/rosa-seaplane.git"
PLATFORM_REF="${ROSA_REGIONAL_PLATFORM_REF:-main}"
SOURCE_ENV="${SHARED_DIR}/rosa-seaplane-source.env"
if [[ -r "${SOURCE_ENV}" ]]; then
  # shellcheck source=/dev/null
  source "${SOURCE_ENV}" # sets REPOSITORY_URL and PINNED_SHA
  PLATFORM_URL="${REPOSITORY_URL}"
  PLATFORM_REF="${PINNED_SHA}"
  echo "Using provisioned rosa-seaplane commit: ${PLATFORM_URL}@${PLATFORM_REF}"
fi
REPO_ROOT="${WORK_DIR}/platform"
git init -q "${REPO_ROOT}"
git -C "${REPO_ROOT}" fetch -q --depth 1 "${PLATFORM_URL}" "${PLATFORM_REF}"
git -C "${REPO_ROOT}" checkout -q FETCH_HEAD
export REPO_ROOT

# shellcheck source=/dev/null
source "${REPO_ROOT}/ci/e2e-hooks/before-suites.sh"

if [[ "${CUSTOMER_AWS_PROFILE:-}" != "rrp-customer" ]]; then
  echo "ERROR: customer account was not allowlisted (no rrp-customer credentials mounted) — rosa-cli needs customer credentials" >&2
  exit 1
fi
export AWS_PROFILE="${CUSTOMER_AWS_PROFILE}"

# ---------------------------------------------------------------------------
# 3. Build a matching rosa and ginkgo CLI from the target ref.
# ---------------------------------------------------------------------------
echo "Cloning ${ROSA_REPO_URL}@${ROSA_REPO_BRANCH}..."
git init -q "${WORK_DIR}/rosa"
git -C "${WORK_DIR}/rosa" fetch -q --depth 1 "${ROSA_REPO_URL}" "${ROSA_REPO_BRANCH}"
git -C "${WORK_DIR}/rosa" checkout -q FETCH_HEAD

export GOTOOLCHAIN=auto
export GOPATH="${GOPATH:-$(go env GOPATH)}"
export GOBIN="${GOBIN:-${GOPATH}/bin}"
mkdir -p "${GOBIN}"
export PATH="${GOBIN}:${PATH}"

echo "Building the rosa CLI..."
make -C "${WORK_DIR}/rosa" install

# Built from the rosa repo's own go.sum so the ginkgo CLI version matches
# the ginkgo package version the e2e specs are compiled against.
echo "Building a matching ginkgo CLI..."
(cd "${WORK_DIR}/rosa" && go install github.com/onsi/ginkgo/v2/ginkgo)

command -v rosa >/dev/null || { echo "ERROR: rosa binary not found on PATH after install" >&2; exit 1; }
command -v ginkgo >/dev/null || { echo "ERROR: ginkgo binary not found on PATH after install" >&2; exit 1; }

# ---------------------------------------------------------------------------
# 4. Log in to the Seaplane endpoint. `make e2e_test` reads the endpoint
#    from the rosa CLI's own config (written by `rosa login`), so a session
#    must already exist before it runs.
# ---------------------------------------------------------------------------
echo "Logging in to Seaplane endpoint ${SEAPLANE_URL}..."
rosa login --seaplane-url="${SEAPLANE_URL}"

# ---------------------------------------------------------------------------
# 5. Run the profile-driven lifecycle. LabelFilter is intentionally left
#    unset so `make e2e_test` auto-detects Seaplane mode.
#
# The test code resolves WORKSPACE/TEST_PROFILE_DIR relative to its own
# package directory when unset, not the repo root, so both must be passed
# explicitly as absolute paths pointing at the rosa checkout. Its default
# output dir also falls back to SHARED_DIR; override that to a scratch
# directory so the suite's own cluster-config/resources.json/etc. do not
# land in ci-operator's real SHARED_DIR alongside the files other steps read.
# ---------------------------------------------------------------------------
ROSA_TEST_OUTPUT_DIR="$(mktemp -d)"
echo "Running make e2e_test (TEST_PROFILE=${TEST_PROFILE:-<default>})..."
rc=0
WORKSPACE="${WORK_DIR}/rosa" \
TEST_PROFILE_DIR="${WORK_DIR}/rosa/tests/ci/data/profiles" \
SHARED_DIR="${ROSA_TEST_OUTPUT_DIR}" \
make -C "${WORK_DIR}/rosa" e2e_test \
  TEST_PROFILE="${TEST_PROFILE}" \
  CLUSTER_TIMEOUT="${CLUSTER_TIMEOUT}" \
  NODEPOOL_TIMEOUT="${NODEPOOL_TIMEOUT}" \
  GINKGO_SEED="${GINKGO_SEED}" || rc=$?

[[ ${rc} -eq 0 ]] && export E2E_OVERALL_RESULT=pass || export E2E_OVERALL_RESULT=fail
# shellcheck source=/dev/null
source "${REPO_ROOT}/ci/e2e-hooks/after-suites.sh"

exit "${rc}"
