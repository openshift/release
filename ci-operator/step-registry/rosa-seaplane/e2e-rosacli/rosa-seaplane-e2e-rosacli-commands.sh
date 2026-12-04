#!/bin/bash
# rosa-seaplane-e2e-rosacli — runs the rosacli Seaplane lifecycle e2e suite
# from openshift/rosa (openshift/rosa#3717) against a provisioned ephemeral
# rosa-seaplane environment.
#
# Clones ROSA_REPO_URL@ROSA_REPO_BRANCH, builds a matching rosa and ginkgo
# CLI, logs in to the provisioned Seaplane endpoint, and runs
# `make e2e_test TEST_PROFILE=<profile>`, which auto-detects Seaplane mode
# (LabelFilter unset) and runs the profile's phased
# day1/day1-readiness/tests/destroy/destroy-post lifecycle.

set -euo pipefail

CREDS_DIR="${CREDS_DIR:-/var/run/rosa-credentials}"
export AWS_CONFIG_FILE="${AWS_CONFIG_FILE:-${CREDS_DIR}/aws_config}"
export AWS_PROFILE="rrp-customer"
export AWS_DEFAULT_REGION="${AWS_REGION:-us-east-1}"

# ---------------------------------------------------------------------------
# 1. Resolve the Seaplane API URL from the provisioned environment.
# ---------------------------------------------------------------------------
TF_OUTPUTS="${SHARED_DIR}/regional-terraform-outputs.json"
if [[ -z "${SEAPLANE_URL:-}" && -r "${TF_OUTPUTS}" ]]; then
  SEAPLANE_URL="$(jq -r '.api_gateway_invoke_url.value // empty' "${TF_OUTPUTS}")"
fi
if [[ -z "${SEAPLANE_URL:-}" ]]; then
  echo "ERROR: could not resolve the Seaplane API URL from ${TF_OUTPUTS} (set SEAPLANE_URL to override)" >&2
  exit 1
fi
export SEAPLANE_URL

# OCP release image for the e2e HCP cluster. An explicit OCP_IMAGE wins over
# one resolved by rosa-seaplane-resolve-ocp-image.
RESOLVED_OCP_IMAGE_FILE="${SHARED_DIR}/ocp-image"
if [[ -z "${OCP_IMAGE:-}" ]] && [[ -r "${RESOLVED_OCP_IMAGE_FILE}" ]]; then
  OCP_IMAGE="$(cat "${RESOLVED_OCP_IMAGE_FILE}")"
fi
export OCP_IMAGE="${OCP_IMAGE:-}"

# ---------------------------------------------------------------------------
# 2. Build a matching rosa and ginkgo CLI from the target ref.
# ---------------------------------------------------------------------------
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT

echo "Cloning ${ROSA_REPO_URL}@${ROSA_REPO_BRANCH}..."
git init -q "${WORK_DIR}"
git -C "${WORK_DIR}" fetch -q --depth 1 "${ROSA_REPO_URL}" "${ROSA_REPO_BRANCH}"
git -C "${WORK_DIR}" checkout -q FETCH_HEAD

export GOTOOLCHAIN=auto
export GOPATH="${GOPATH:-$(go env GOPATH)}"
export GOBIN="${GOBIN:-${GOPATH}/bin}"
mkdir -p "${GOBIN}"
export PATH="${GOBIN}:${PATH}"

echo "Building the rosa CLI..."
make -C "${WORK_DIR}" install

# Built from the rosa repo's own go.sum so the ginkgo CLI version matches
# the ginkgo package version the e2e specs are compiled against.
echo "Building a matching ginkgo CLI..."
(cd "${WORK_DIR}" && go install github.com/onsi/ginkgo/v2/ginkgo)

command -v rosa >/dev/null || { echo "ERROR: rosa binary not found on PATH after install" >&2; exit 1; }
command -v ginkgo >/dev/null || { echo "ERROR: ginkgo binary not found on PATH after install" >&2; exit 1; }

# ---------------------------------------------------------------------------
# 3. Log in to the Seaplane endpoint. `make e2e_test` reads the endpoint
#    from the rosa CLI's own config (written by `rosa login`), so a session
#    must already exist before it runs.
# ---------------------------------------------------------------------------
echo "Logging in to Seaplane endpoint ${SEAPLANE_URL}..."
rosa login --seaplane-url="${SEAPLANE_URL}"

# ---------------------------------------------------------------------------
# 4. Run the profile-driven lifecycle. LabelFilter is intentionally left
#    unset so `make e2e_test` auto-detects Seaplane mode.
#
# The test code resolves WORKSPACE/TEST_PROFILE_DIR relative to its own
# package directory when unset, not the repo root, so both must be passed
# explicitly as absolute paths pointing at WORK_DIR. Its default output dir
# also falls back to SHARED_DIR; override that to a scratch directory so the
# suite's own cluster-config/resources.json/etc. do not land in
# ci-operator's real SHARED_DIR alongside the files other steps read.
# ---------------------------------------------------------------------------
ROSA_TEST_OUTPUT_DIR="$(mktemp -d)"
echo "Running make e2e_test (TEST_PROFILE=${TEST_PROFILE:-<default>})..."
WORKSPACE="${WORK_DIR}" \
TEST_PROFILE_DIR="${WORK_DIR}/tests/ci/data/profiles" \
SHARED_DIR="${ROSA_TEST_OUTPUT_DIR}" \
make -C "${WORK_DIR}" e2e_test \
  TEST_PROFILE="${TEST_PROFILE}" \
  CLUSTER_TIMEOUT="${CLUSTER_TIMEOUT}" \
  NODEPOOL_TIMEOUT="${NODEPOOL_TIMEOUT}" \
  GINKGO_SEED="${GINKGO_SEED}"
