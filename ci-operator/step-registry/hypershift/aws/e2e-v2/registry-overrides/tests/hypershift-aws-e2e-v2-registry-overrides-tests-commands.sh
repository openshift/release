#!/bin/bash

set -xuo pipefail

export KUBECONFIG="${SHARED_DIR}/management_cluster_kubeconfig"
export AWS_SHARED_CREDENTIALS_FILE="/etc/hypershift-ci-jobs-awscreds/credentials"
export AWS_GUEST_INFRA_CREDENTIALS_FILE="/etc/hypershift-ci-jobs-awscreds/credentials"
export PULL_SECRET_FILE="/etc/ci-pull-credentials/.dockerconfigjson"
if [[ -f "${SHARED_DIR}/test-plan.yaml" ]]; then
  export TEST_PLAN="${SHARED_DIR}/test-plan.yaml"
fi
if [[ ! -f "${SHARED_DIR}/registry-overrides.env" ]]; then
  echo "SHARED_DIR/registry-overrides.env is missing: hypershift-mirror-registry-setup must run first" >&2
  exit 1
fi
# shellcheck disable=SC1091
source "${SHARED_DIR}/registry-overrides.env"

/hypershift/bin/run-tests
rc=$?

# run-tests fails on an empty selection, but not when every selected spec
# skipped (for example because E2E_REGISTRY_OVERRIDES didn't reach the tests),
# and Informing failures don't fail it either. Require at least one test case
# that wasn't skipped in each required group, so a green run is coverage.
for group in ${REGISTRY_OVERRIDES_REQUIRED_GROUPS}; do
  junit="${ARTIFACT_DIR}/junit_${group}.xml"
  if [[ ! -f "${junit}" ]]; then
    echo "JUnit ${junit} is missing: group ${group} didn't run" >&2
    rc=1
    continue
  fi
  cases=$(grep -o '<testcase' "${junit}" | wc -l)
  skipped=$(grep -o '<skipped' "${junit}" | wc -l)
  if (( cases == 0 || skipped >= cases )); then
    echo "Group ${group}: ${cases} test cases, ${skipped} skipped: nothing was verified" >&2
    rc=1
  fi
done

exit "${rc}"
