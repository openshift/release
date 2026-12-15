#!/bin/bash
set +x
set -euo pipefail
umask 077
: "${SHARED_DIR:?}" "${ARTIFACT_DIR:?}"
# 1. Connect to the verified target and read the exact images checked earlier.
# IMG and VALIDATOR_IMG are the variable names consumed by SSP make deploy.
export KUBECONFIG="${SHARED_DIR}/kubeconfig"
[[ -s $KUBECONFIG ]] || { echo 'Provisioned kubeconfig is missing' >&2; exit 1; }
# This is a separate pod. Make the same direct VPN connection for oc and the
# Go clients used by make deploy and make functest, even when a proxy is set.
internal_ip=$(cat "${CLUSTER_PROFILE_DIR:?}/internal_ip")
export NO_PROXY="${NO_PROXY:-${no_proxy:-}},$internal_ip"
export no_proxy="$NO_PROXY"
export IMG VALIDATOR_IMG
IMG=$(jq -er '.operator' "${SHARED_DIR}/ssp-images.json")
VALIDATOR_IMG=$(jq -er '.validator' "${SHARED_DIR}/ssp-images.json")
export GOFLAGS=
export SKIP_CLEANUP_AFTER_TESTS=true
phase=storage
# Keep a small, non-sensitive result even when setup fails. Retain the dedicated
# cluster for diagnosis after the rehearsal.
# shellcheck disable=SC2329
finish() {
  local result=$?
  trap - EXIT
  jq -n --arg phase "$phase" --argjson exit_code "$result" \
    '{phase:$phase,exit_code:$exit_code}' > "${ARTIFACT_DIR}/ssp-result.json" || true
  exit "$result"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# 2. Check the storage prerequisite before installing dependencies.
# Infra supplies a working default provisioner (HPP is supported on s390x).
# Its existence is only a prerequisite; PVC functionality is exercised by tests.
# First select the defaults, then validate their count and provisioning mode.
default_storage=$(oc --request-timeout=30s get storageclasses -o json | jq '
  [.items[] | select(.metadata.annotations["storageclass.kubernetes.io/is-default-class"] == "true" or
    .metadata.annotations["storageclass.beta.kubernetes.io/is-default-class"] == "true")]
')
if ! jq -e 'length == 1' <<< "$default_storage" >/dev/null; then
  echo 'Require exactly one default StorageClass' >&2
  exit 1
fi
if ! jq -e '.[0].provisioner != "kubernetes.io/no-provisioner"' <<< "$default_storage" >/dev/null; then
  echo 'Default StorageClass must support dynamic provisioning' >&2
  exit 1
fi
# 3. Prepare the virtualization dependencies before deploying SSP.
phase=dependencies
case "${CLUSTER_API_ACTION:-disabled}" in
  reuse)
    # SSP's combined installer reapplies KubeVirt and patches its feature gates.
    # Leave the existing configuration alone, even if KubeVirt is still starting.
    echo 'Reusing KubeVirt. Waiting for it to be available.'
    oc wait --for=condition=Available --timeout=10m -n kubevirt kv/kubevirt

    # A first run may have neither the CDI API nor a CDI instance. Only an
    # empty result means absence. API and permission errors must stop setup.
    cdi_resource=
    cdi_crd=$(oc --request-timeout=30s get crd cdis.cdi.kubevirt.io --ignore-not-found -o name)
    if [[ -n $cdi_crd ]]; then
      cdi_resource=$(oc --request-timeout=30s get cdis.cdi.kubevirt.io -o name)
    fi
    if [[ -z $cdi_resource ]]; then
      # Use the same release and manifests as SSP's combined installer.
      # shellcheck disable=SC1091
      source ./automation/common/versions.sh
      echo "Installing CDI ${CDI_VERSION:?SSP did not select a CDI release}."
      release="https://github.com/kubevirt/containerized-data-importer/releases/download/$CDI_VERSION"
      operator=$(oc --request-timeout=30s get deployment cdi-operator -n cdi --ignore-not-found -o name)
      if [[ -z $operator || -z $cdi_crd ]]; then
        oc create namespace cdi --dry-run=client -o yaml | oc apply --server-side -f -
        oc apply --server-side -n cdi -f "$release/cdi-operator.yaml"
      fi
      oc wait --for=condition=Established --timeout=2m crd/cdis.cdi.kubevirt.io
      oc apply --server-side -n cdi -f "$release/cdi-cr.yaml"
      cdi_resource=cdi/cdi
    else
      echo 'Reusing the existing CDI installation.'
    fi
    echo 'Waiting for CDI to be available.'
    oc wait --for=condition=Available --timeout=10m "$cdi_resource"
    ;;
  rebuild)
    ./automation/common/deploy-kubevirt-and-cdi.sh
    cdi_resource=cdi/cdi
    ;;
  *)
    echo 'Functional tests require CLUSTER_API_ACTION=reuse or rebuild' >&2
    exit 1
    ;;
esac
oc --request-timeout=30s get kubevirt kubevirt -n kubevirt -o json | \
  jq '{component:"kubevirt",version:.status.observedKubeVirtVersion}' > "${ARTIFACT_DIR}/kubevirt-version.json"
oc --request-timeout=30s get "$cdi_resource" -o json | \
  jq '{component:"cdi",version:.status.observedVersion}' > "${ARTIFACT_DIR}/cdi-version.json"
# 4. Apply SSP network policy, deploy the checked images and wait for rollout.
# A failed deployment stops the script before functional tests begin.
phase=deploy
echo 'Deploying SSP and waiting for rollout.'
KUBECTL=oc ./hack/install-network-policy.sh
make deploy
oc --request-timeout=11m rollout status deployment/ssp-operator -n kubevirt --timeout=10m
# 5. Run the existing SSP suite. Its exit status becomes the step result; the
# EXIT trap records the phase so setup failures can be distinguished from tests.
phase=functest
echo 'Running SSP functional tests.'
make functest
phase=complete
