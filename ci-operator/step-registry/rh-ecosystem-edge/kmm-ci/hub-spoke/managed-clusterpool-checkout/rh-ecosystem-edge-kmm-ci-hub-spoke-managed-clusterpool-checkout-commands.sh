#!/usr/bin/env bash

set -euo pipefail

: "${ARTIFACT_DIR:?}"
: "${KMM_CLUSTERPOOL_NAME:?KMM_CLUSTERPOOL_NAME must be set}"
: "${KMM_CLUSTERPOOL_NAMESPACE:?KMM_CLUSTERPOOL_NAMESPACE must be set}"
: "${SHARED_DIR:?}"

suffix="$(printf '%s' "$$-$(date +%s%N)-${RANDOM}" | sha256sum | cut -c1-5)"
claim="managed-1-${suffix}"
claims_file="${SHARED_DIR}/${CLUSTER_CLAIM_FILE}"
mkdir -p "${ARTIFACT_DIR}"

# Record the claim before contacting Hive so the post step can check it in if
# this step is interrupted after the claim is created.
printf '%s\n' "${claim}" > "${claims_file}"

temp_dir="$(mktemp -d -t kmm-clusterpool-XXXXXX)"
trap 'rm -rf "${temp_dir}"' EXIT
cp "${MAKEFILE}" "${temp_dir}/Makefile"
cd "${temp_dir}"

token_file="${KMM_CLUSTERPOOL_TOKEN_DIR}/token"
if [[ ! -r "${token_file}" ]]; then
  echo "Hosted Management cluster-pool token is not readable: ${token_file}" >&2
  exit 1
fi

export CLUSTERPOOL_HOST_API="${KMM_CLUSTERPOOL_HOST_API}"
export CLUSTERPOOL_HOST_NAMESPACE="${KMM_CLUSTERPOOL_NAMESPACE}"
export CLUSTERPOOL_HOST_PROW_KUBE_SECRET="${CLUSTERPOOL_HOST_PROW_KUBE_SECRET}"
export CLUSTERPOOL_GROUP_NAME="${KMM_CLUSTERPOOL_GROUP_NAME}"
export CLUSTERPOOL_LIFETIME="${KMM_CLUSTERPOOL_LIFETIME}"
export CLUSTERPOOL_CHECKOUT_TIMEOUT_MINUTES="${KMM_CLUSTERPOOL_CHECKOUT_TIMEOUT_MINUTES}"
export OC_CLUSTER_URL="${KMM_CLUSTERPOOL_HOST_API}"
OC_CLUSTER_TOKEN="$(<"${token_file}")"
export OC_CLUSTER_TOKEN

echo "Claiming a managed cluster from ${KMM_CLUSTERPOOL_NAME} ..."
set +e
make clusterpool/checkout \
  CLUSTERPOOL_NAME="${KMM_CLUSTERPOOL_NAME}" \
  CLUSTERPOOL_CLUSTER_CLAIM="${claim}" \
  2>&1 | tee "${ARTIFACT_DIR}/clusterpool-checkout.log"
checkout_rc="${PIPESTATUS[0]}"
set -e
if [[ "${checkout_rc}" != 0 ]]; then
  echo "Cluster-pool checkout failed for ${claim}" >&2
  exit "${checkout_rc}"
fi

namespace="$(make -s oc/command \
  OC_COMMAND="get clusterclaim.hive ${claim} -n ${KMM_CLUSTERPOOL_NAMESPACE} -o jsonpath='{.spec.namespace}'")"
namespace="${namespace//$'\n'/}"
if [[ -z "${namespace}" ]]; then
  echo "The cluster claim did not report a Hive namespace: ${claim}" >&2
  exit 1
fi

secret_name="$(make -s oc/command \
  OC_COMMAND="get -n ${namespace} clusterdeployment ${namespace} -o jsonpath='{.spec.clusterMetadata.adminKubeconfigSecretRef.name}'")"
secret_name="${secret_name//$'\n'/}"
if [[ -z "${secret_name}" ]]; then
  echo "The claimed ClusterDeployment has no admin kubeconfig secret: ${namespace}" >&2
  exit 1
fi

encoded_kubeconfig="${temp_dir}/kubeconfig.b64"
make -s oc/command \
  OC_COMMAND="get -n ${namespace} secret ${secret_name} -o jsonpath='{.data.kubeconfig}'" \
  > "${encoded_kubeconfig}"
base64 --decode "${encoded_kubeconfig}" > "${SHARED_DIR}/managed-cluster-kubeconfig"

if ! KUBECONFIG="${SHARED_DIR}/managed-cluster-kubeconfig" oc get clusterversion version >/dev/null 2>&1; then
  echo "The claimed cluster kubeconfig cannot reach the spoke cluster" >&2
  exit 1
fi

# The name is used by the ACM import and by the KMM Hub tests. It is distinct
# from the Hive namespace and stable for the lifetime of this job.
managed_name="kmm-spoke-${claim##*-}"
printf '%s\n' "${managed_name}" > "${SHARED_DIR}/managed-cluster-name"
printf '%s\n' "${claim}" > "${ARTIFACT_DIR}/cluster-claim.txt"
printf '%s\n' "${namespace}" > "${ARTIFACT_DIR}/cluster-namespace.txt"
printf '%s\n' "${managed_name}" > "${ARTIFACT_DIR}/managed-cluster-name.txt"
echo "Managed cluster kubeconfig saved for ${managed_name}."
