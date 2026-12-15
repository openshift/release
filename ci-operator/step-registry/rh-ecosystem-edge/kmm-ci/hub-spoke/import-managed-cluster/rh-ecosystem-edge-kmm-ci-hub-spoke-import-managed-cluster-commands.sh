#!/usr/bin/env bash

set -euo pipefail

: "${ARTIFACT_DIR:?}"
: "${KUBECONFIG:?The native cluster claim must provide the Hub kubeconfig}"
: "${SHARED_DIR:?}"

spoke_kubeconfig="${SHARED_DIR}/managed-cluster-kubeconfig"
managed_name_file="${SHARED_DIR}/managed-cluster-name"
import_timeout_seconds=$((KMM_ACM_IMPORT_TIMEOUT_MINUTES * 60))

if [[ ! -r "${spoke_kubeconfig}" ]]; then
  echo "Managed spoke kubeconfig is not readable: ${spoke_kubeconfig}" >&2
  exit 1
fi
if [[ ! -r "${managed_name_file}" ]]; then
  echo "Managed spoke name is missing: ${managed_name_file}" >&2
  exit 1
fi
managed_name="$(<"${managed_name_file}")"
if [[ -z "${managed_name}" ]]; then
  echo "Managed spoke name is empty" >&2
  exit 1
fi
import_secret="${managed_name}-import"

mkdir -p "${ARTIFACT_DIR}"

echo "Registering ${managed_name} as an ACM ManagedCluster on the Hub."
oc apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: ${managed_name}
---
apiVersion: cluster.open-cluster-management.io/v1
kind: ManagedCluster
metadata:
  name: ${managed_name}
spec:
  hubAcceptsClient: true
EOF
printf '%s\n' "${managed_name}" > "${SHARED_DIR}/managed-cluster-imported"

echo "Waiting for ACM to generate the spoke import secret."
deadline=$((SECONDS + import_timeout_seconds))
while (( SECONDS < deadline )); do
  if oc get secret "${import_secret}" -n "${managed_name}" >/dev/null 2>&1; then
    break
  fi
  sleep 10
done
if ! oc get secret "${import_secret}" -n "${managed_name}" >/dev/null 2>&1; then
  echo "ACM did not generate ${managed_name}/${import_secret} within ${KMM_ACM_IMPORT_TIMEOUT_MINUTES} minutes." >&2
  oc get managedcluster "${managed_name}" -o yaml > "${ARTIFACT_DIR}/managedcluster.yaml" || true
  oc get events -n "${managed_name}" --sort-by=.lastTimestamp > "${ARTIFACT_DIR}/managedcluster-events.txt" || true
  exit 1
fi

crds_manifest="$(mktemp)"
import_manifest="$(mktemp)"
trap 'rm -f "${crds_manifest}" "${import_manifest}"' EXIT

oc get secret "${import_secret}" -n "${managed_name}" \
  -o jsonpath='{.data.crds\.yaml}' | base64 --decode > "${crds_manifest}"
if [[ -s "${crds_manifest}" ]]; then
  echo "Applying ACM import CRDs to the separate Hive-pool spoke."
  crd_names="$(oc --kubeconfig="${spoke_kubeconfig}" apply -f "${crds_manifest}" -o name)"
  crd_args=()
  while IFS= read -r crd; do
    [[ -z "${crd}" ]] && continue
    crd_args+=("${crd}")
  done <<< "${crd_names}"
  if ((${#crd_args[@]} > 0)); then
    oc --kubeconfig="${spoke_kubeconfig}" wait \
      --for=condition=Established=True \
      --timeout="${KMM_ACM_CRD_TIMEOUT}" \
      "${crd_args[@]}"
  fi
else
  echo "The ACM import secret contained no CRD manifest; using existing spoke CRDs."
fi

oc get secret "${import_secret}" -n "${managed_name}" \
  -o jsonpath='{.data.import\.yaml}' | base64 --decode > "${import_manifest}"
if [[ ! -s "${import_manifest}" ]]; then
  echo "The ACM import secret contained no import manifest." >&2
  exit 1
fi

echo "Applying the ACM import manifest to the separate Hive-pool spoke."
oc --kubeconfig="${spoke_kubeconfig}" apply -f "${import_manifest}" >/dev/null

echo "Waiting for ${managed_name} to become Available in ACM."
if ! oc wait managedcluster "${managed_name}" \
  --for=condition=ManagedClusterConditionAvailable=True \
  --timeout="${KMM_ACM_AVAILABLE_TIMEOUT}"; then
  oc get managedcluster "${managed_name}" -o yaml > "${ARTIFACT_DIR}/managedcluster.yaml" || true
  oc get events -n "${managed_name}" --sort-by=.lastTimestamp > "${ARTIFACT_DIR}/managedcluster-events.txt" || true
  exit 1
fi

oc get managedcluster "${managed_name}" -o json \
  | jq '{name: .metadata.name, conditions: .status.conditions}' \
  > "${ARTIFACT_DIR}/managedcluster-status.json"
echo "The separate Hive-pool spoke is imported and Available."
