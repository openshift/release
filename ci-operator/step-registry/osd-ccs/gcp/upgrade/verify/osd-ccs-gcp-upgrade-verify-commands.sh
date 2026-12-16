#!/bin/bash
set -euo pipefail
umask 077

export OCM_ENV=staging CLUSTER_TOPOLOGY=osd-gcp
if [[ -s "${CLUSTER_PROFILE_DIR}/sso-client-id" && -s "${CLUSTER_PROFILE_DIR}/sso-client-secret" ]]; then
  OCM_CLIENT_ID=$(<"${CLUSTER_PROFILE_DIR}/sso-client-id")
  OCM_CLIENT_SECRET=$(<"${CLUSTER_PROFILE_DIR}/sso-client-secret")
  export OCM_CLIENT_ID OCM_CLIENT_SECRET
else
  OCM_TOKEN=$(<"${CLUSTER_PROFILE_DIR}/ocm-token")
  export OCM_TOKEN
fi
CLUSTER_ID=$(<"${SHARED_DIR}/cluster-id")
UPGRADE_TARGET_VERSION=$(<"${SHARED_DIR}/osd-gcp-upgraded-to")
export CLUSTER_ID UPGRADE_TARGET_VERSION

/usr/local/bin/e2e.test --ginkgo.junit-report="${ARTIFACT_DIR}/junit-rosa-e2e.xml" \
  --ginkgo.json-report=/tmp/osd-upgrade-specs.json --ginkgo.fail-on-empty \
  --ginkgo.label-filter='Platform:OSD-GCP && !Access:MC' --ginkgo.focus='Upgrade: Post-Upgrade Verification'
jq -e '[.[].SpecReports[] | select(.LeafNodeType == "It" and .State == "passed") | .LeafNodeText] | sort ==
  ["should have all ClusterOperators healthy after upgrade", "should have workloads accessible after upgrade"]' /tmp/osd-upgrade-specs.json >/dev/null
