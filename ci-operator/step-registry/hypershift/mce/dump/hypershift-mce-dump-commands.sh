#!/bin/bash

set -xeuo pipefail

if [ -f "${SHARED_DIR}/proxy-conf.sh" ] ; then
  # Disable xtrace: proxy-conf.sh may export HTTP_PROXY with embedded credentials.
  set +x
  source "${SHARED_DIR}/proxy-conf.sh"
  set -x
fi

if [[ -f "${SHARED_DIR}/cluster-name" ]]; then
  CLUSTER_NAME="$(<"${SHARED_DIR}/cluster-name")"
else
  CLUSTER_NAME="$(echo -n $PROW_JOB_ID|sha256sum|cut -c-20)"
fi

DUMP_GUEST_CLUSTER=${DUMP_GUEST_CLUSTER:-"true"}
# When provisioning fails before the HostedCluster is created there is nothing to dump.
# Without this the jsonpath errors out and this step fails the post phase, masking the
# real failure from the create step.
HOSTED_CLUSTER_NS=$(oc get hostedcluster -A -ojsonpath='{.items[0].metadata.namespace}' 2>/dev/null || true)
if [[ -z "${HOSTED_CLUSTER_NS}" ]]; then
  echo "no HostedCluster found on the management cluster, nothing to dump"
  exit 0
fi
EXTRA_ARGS=""
PLATFORM_TYPE=$(oc get hostedclusters -n ${HOSTED_CLUSTER_NS} ${CLUSTER_NAME} -ojsonpath="{.spec.platform.type}")
if [[ "${PLATFORM_TYPE}" == "Agent" ]]; then
  EXTRA_ARGS="${EXTRA_ARGS} --agent-namespace local-cluster-${CLUSTER_NAME}"
fi

bin/hypershift dump cluster "${EXTRA_ARGS}" \
--artifact-dir="${ARTIFACT_DIR}" \
--namespace "${HOSTED_CLUSTER_NS}" \
--dump-guest-cluster="${DUMP_GUEST_CLUSTER}" \
--name="${CLUSTER_NAME}"

