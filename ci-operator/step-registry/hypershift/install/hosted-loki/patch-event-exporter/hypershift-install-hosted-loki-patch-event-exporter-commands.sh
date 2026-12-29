#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

if [[ "${LOKI_ENABLED:-true}" != "true" ]]; then
  exit 0
fi

if [[ "${JOB_NAME:-}" =~ .*ipv6.* ]]; then
  echo "IPv6 clusters are disconnected and do not install Loki; skipping event-exporter patch."
  exit 0
fi

# Restrict event-exporter tolerations so it does not tolerate karpenter.sh/disrupted:NoExecute
# or node.kubernetes.io/unschedulable:NoSchedule and block worker node drains/consolidation.
PATCH_JSON='[{"op":"add","path":"/spec/template/spec/tolerations","value":[{"effect":"NoSchedule","key":"node-role.kubernetes.io/master","operator":"Exists"},{"effect":"NoSchedule","key":"node-role.kubernetes.io/control-plane","operator":"Exists"}]}]'

patch_event_exporter() {
  local guest_kubeconfig="$1"
  local output

  if output="$(oc --kubeconfig="${guest_kubeconfig}" -n openshift-e2e-loki patch deployment event-exporter --type=json -p "${PATCH_JSON}" 2>&1)"; then
    printf '%s\n' "${output}"
    return 0
  fi

  printf '%s\n' "${output}" >&2
  if [[ "${output}" == *"NotFound"* || "${output}" == *"not found"* ]]; then
    echo "event-exporter deployment not found for ${guest_kubeconfig}; skipping."
    return 0
  fi
  if [[ "${output}" == *"dial tcp "* && "${output}" == *"i/o timeout"* ]]; then
    echo "Guest API at ${guest_kubeconfig} is unreachable; skipping event-exporter patch."
    return 0
  fi
  return 1
}

LOKI_INSTALL_MODE="${LOKI_INSTALL_MODE:-guest-cluster}"
case "${LOKI_INSTALL_MODE}" in
  guest-cluster)
    GUEST_KUBECONFIG="${SHARED_DIR}/nested_kubeconfig"
    if [[ ! -s "${GUEST_KUBECONFIG}" ]]; then
      echo "Guest cluster kubeconfig not found at ${GUEST_KUBECONFIG}" >&2
      exit 1
    fi
    patch_event_exporter "${GUEST_KUBECONFIG}"
    ;;
  guest-cluster-multi)
    CLUSTER_MANIFEST="${SHARED_DIR}/cluster-manifests.json"
    if [[ ! -s "${CLUSTER_MANIFEST}" ]]; then
      echo "Cluster manifest not found at ${CLUSTER_MANIFEST}" >&2
      exit 1
    fi
    if ! jq -e '.clusters | type == "array" and length > 0' "${CLUSTER_MANIFEST}" >/dev/null; then
      echo "Cluster manifest does not contain a non-empty clusters array: ${CLUSTER_MANIFEST}" >&2
      exit 1
    fi

    while IFS= read -r cluster_name; do
      if [[ -z "${cluster_name}" ]]; then
        echo "Cluster manifest contains an entry without a name" >&2
        exit 1
      fi
      GUEST_KUBECONFIG="${SHARED_DIR}/${cluster_name}_kubeconfig"
      if [[ ! -s "${GUEST_KUBECONFIG}" ]]; then
        echo "Guest cluster kubeconfig not found at ${GUEST_KUBECONFIG}" >&2
        exit 1
      fi
      echo "Patching openshift-e2e-loki/event-exporter tolerations on ${cluster_name}"
      patch_event_exporter "${GUEST_KUBECONFIG}"
    done < <(jq -r '.clusters[] | .name' "${CLUSTER_MANIFEST}")
    ;;
  *)
    echo "Unsupported LOKI_INSTALL_MODE: ${LOKI_INSTALL_MODE}" >&2
    exit 1
    ;;
esac
