#!/bin/bash

set -euo pipefail

export ECO_TEST_FEATURES="${ECO_TEST_FEATURES:-modules}"
export ECO_TEST_LABELS="${ECO_TEST_LABELS:-module && !kmm-longrun}"
export ECO_TEST_TIMEOUT="${ECO_TEST_TIMEOUT:-80m}"
export ECO_TEST_VERBOSE="${ECO_TEST_VERBOSE:-true}"
export ECO_HWACCEL_KMM_DEVICE_PLUGIN_IMAGE="${ECO_HWACCEL_KMM_DEVICE_PLUGIN_IMAGE:-quay.io/cvultur/device-plugin:latest-%s}"
export ECO_HWACCEL_KMM_REGISTRY="${ECO_HWACCEL_KMM_REGISTRY:-quay.io/ocp-edge-qe}"

# The KMM Hive-pool Hub/Spoke workflow writes these files to SHARED_DIR. Keep
# the existing single-cluster jobs unchanged while allowing the same test step
# to discover the real, separate spoke cluster.
if [[ -z "${ECO_HWACCEL_KMM_SPOKE_KUBECONFIG:-}" && \
  -r "${SHARED_DIR}/managed-cluster-kubeconfig" ]]; then
  export ECO_HWACCEL_KMM_SPOKE_KUBECONFIG="${SHARED_DIR}/managed-cluster-kubeconfig"
fi
if [[ -z "${ECO_HWACCEL_KMM_SPOKE_CLUSTER_NAME:-}" && \
  -r "${SHARED_DIR}/managed-cluster-name" ]]; then
  spoke_cluster_name="$(<"${SHARED_DIR}/managed-cluster-name")"
  export ECO_HWACCEL_KMM_SPOKE_CLUSTER_NAME="${spoke_cluster_name}"
fi

if [[ -z "${ECO_HWACCEL_KMM_PULL_SECRET:-}" ]]; then
  pull_secret_file="${ECO_HWACCEL_KMM_PULL_SECRET_FILE:-/var/run/secrets/kmm-quay-push/kmm-pull-secret}"
  if [[ ! -r "${pull_secret_file}" ]]; then
    echo "KMM pull-secret file is not readable: ${pull_secret_file}" >&2
    exit 1
  fi

  ECO_HWACCEL_KMM_PULL_SECRET="$(tr -d '\r\n' < "${pull_secret_file}")"
  if [[ -z "${ECO_HWACCEL_KMM_PULL_SECRET}" ]]; then
    echo "The KMM pull-secret file is empty: ${pull_secret_file}" >&2
    exit 1
  fi
  export ECO_HWACCEL_KMM_PULL_SECRET
fi

# Keep eco-gotests on-failure CR dumps (Hub MCM/MIC/MBSC) inside the artifact directory so they get uploaded.
export ECO_REPORTS_DUMP_DIR="${ECO_REPORTS_DUMP_DIR:-${ARTIFACT_DIR}/failed-tests}"

# Enable eco-gotests on-failure dumps (hub CRs and, with a spoke kubeconfig, spoke CRs + nodes/pods/events/logs).
export ECO_DUMP_FAILED_TESTS=true

mkdir -p "${ARTIFACT_DIR}"
oc version || true
{
  echo "ready_status:"
  oc get nodes \
    -o custom-columns='NAME:.metadata.name,READY:.status.conditions[?(@.type=="Ready")].status'
} > "${ARTIFACT_DIR}/nodes.txt" 2>&1 || true

set +e
./scripts/test-runner.sh \
  --junit-report=junit-kmm.xml \
  --json-report=ginkgo-kmm.json \
  --output-dir="${ARTIFACT_DIR}"

test_rc="$?"

# Hub-side delivery state relevant to Hub/Spoke (MCM -> build -> ManifestWork -> spoke Module).
{
  echo "===== MCM (hub) ====="
  oc get managedclustermodules.hub.kmm.sigs.x-k8s.io -o yaml || true
  echo
  echo "===== MIC (hub) ====="
  oc get moduleimagesconfigs.kmm.sigs.x-k8s.io --all-namespaces -o yaml || true
  echo
  echo "===== MBSC (hub) ====="
  oc get modulebuildsignconfigs.kmm.sigs.x-k8s.io --all-namespaces -o yaml || true
  echo
  echo "===== ManifestWorks (hub) ====="
  # ManifestWork workloads can embed Secret objects; keep readiness metadata only.
  oc get manifestworks.work.open-cluster-management.io --all-namespaces -o json |
    jq '{apiVersion, kind, items: [.items[] | {
      metadata: {
        name: .metadata.name,
        namespace: .metadata.namespace,
        labels: .metadata.labels
      },
      status: .status
    }]}' || true
  echo
  echo "===== ManagedCluster (hub) ====="
  oc get managedclusters.cluster.open-cluster-management.io -o yaml || true
} > "${ARTIFACT_DIR}/hub-delivery-state.yaml" 2>&1 || true

# Spoke-side diagnostics: everything that decides whether the module gets loaded on the spoke.
if [[ -r "${SHARED_DIR}/managed-cluster-kubeconfig" ]]; then
  spoke_dir="${ARTIFACT_DIR}/spoke"
  mkdir -p "${spoke_dir}"
  hub_kubeconfig="${KUBECONFIG:-}"
  export KUBECONFIG="${SHARED_DIR}/managed-cluster-kubeconfig"
  {
    echo "===== oc version ====="
    oc version || true
    echo
    echo "===== nodes ====="
    oc get nodes --show-labels -o wide || true
    oc get nodes -o yaml || true
    echo
    echo "===== csv (openshift-kmm) ====="
    oc get csv -n openshift-kmm -o yaml || true
    echo
    echo "===== deployment/kmm-operator-controller (openshift-kmm) ====="
    oc get deployment/kmm-operator-controller -n openshift-kmm -o yaml || true
    echo
    echo "===== pods (openshift-kmm) ====="
    oc get pods -n openshift-kmm -o wide || true
    oc get pods -n openshift-kmm -o yaml || true
    echo
    echo "===== modules (openshift-kmm) ====="
    oc get modules.kmm.sigs.x-k8s.io -n openshift-kmm -o yaml || true
    echo
    echo "===== moduleimagesconfigs (openshift-kmm) ====="
    oc get moduleimagesconfigs.kmm.sigs.x-k8s.io -n openshift-kmm -o yaml || true
    echo
    echo "===== modulebuildsignconfigs (openshift-kmm) ====="
    oc get modulebuildsignconfigs.kmm.sigs.x-k8s.io -n openshift-kmm -o yaml || true
    echo
    echo "===== nodemodulesconfigs ====="
    oc get nodemodulesconfigs.kmm.sigs.x-k8s.io -o yaml || true
    echo
    echo "===== appliedmanifestworks (spoke) ====="
    oc get appliedmanifestworks.work.open-cluster-management.io --all-namespaces -o yaml || true
    echo
    echo "===== klusterlet work agent logs ====="
    oc logs -n open-cluster-management-agent -l app=klusterlet-work --since=1h --tail=500 --all-containers || true
    echo
    echo "===== pods (open-cluster-management-agent-addon) ====="
    oc get pods -n open-cluster-management-agent-addon -o wide || true
    echo
    echo "===== events (open-cluster-management-agent-addon) ====="
    oc get events -n open-cluster-management-agent-addon --sort-by=.lastTimestamp || true
    echo
    echo "===== klusterlet-addon-workmgr logs ====="
    oc logs -n open-cluster-management-agent-addon deploy/klusterlet-addon-workmgr --since=2h --tail=2000 --all-containers || true
    echo
    echo "===== kmm-operator-controller logs ====="
    oc logs -n openshift-kmm deploy/kmm-operator-controller --since=2h --tail=2000 --all-containers || true
    echo
    echo "===== events (openshift-kmm) ====="
    oc get events -n openshift-kmm --sort-by=.lastTimestamp || true
    echo
    echo "===== events (open-cluster-management-agent) ====="
    oc get events -n open-cluster-management-agent --sort-by=.lastTimestamp || true
    echo
    echo "===== openshift-kmm pods describe+logs ====="
    for p in $(oc get pods -n openshift-kmm -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null); do
      echo "----- ${p}"
      oc describe pod "${p}" -n openshift-kmm || true
      oc logs "${p}" -n openshift-kmm --all-containers --tail=100 || true
    done
  } > "${spoke_dir}/spoke-diagnostics.txt" 2>&1 || true
  if [[ -n "${hub_kubeconfig}" ]]; then
    export KUBECONFIG="${hub_kubeconfig}"
  else
    unset KUBECONFIG
  fi
fi

oc get modules.kmm.sigs.x-k8s.io --all-namespaces \
  -o custom-columns='NAMESPACE:.metadata.namespace,NAME:.metadata.name,MODULE_LOADER_AVAILABLE:.status.moduleLoader.availableNumber,MODULE_LOADER_DESIRED:.status.moduleLoader.desiredNumber,DEVICE_PLUGIN_AVAILABLE:.status.devicePlugin.availableNumber,DEVICE_PLUGIN_DESIRED:.status.devicePlugin.desiredNumber' \
  > "${ARTIFACT_DIR}/kmm-modules.yaml" 2>&1 || true
oc get pods --all-namespaces \
  -o custom-columns='NAMESPACE:.metadata.namespace,NAME:.metadata.name,PHASE:.status.phase,REASON:.status.reason,READY:.status.containerStatuses[*].ready,RESTARTS:.status.containerStatuses[*].restartCount' \
  > "${ARTIFACT_DIR}/kmm-pods.txt" 2>&1 || true
oc get events --all-namespaces --sort-by=.lastTimestamp \
  -o custom-columns='NAMESPACE:.metadata.namespace,LAST:.lastTimestamp,TYPE:.type,REASON:.reason,OBJECT:.involvedObject.kind/.involvedObject.name,MESSAGE:.message' \
  > "${ARTIFACT_DIR}/kmm-events.txt" 2>&1 || true
oc get csv --namespace openshift-kmm \
  -o custom-columns='NAME:.metadata.name,PHASE:.status.phase,REASON:.status.reason' \
  > "${ARTIFACT_DIR}/kmm-csvs.yaml" 2>&1 || true

{
  echo "Failed or build pod diagnostics:"
  while IFS=$'\t' read -r namespace name phase; do
    [[ -n "${namespace}" && -n "${name}" ]] || continue
    if [[ "${phase}" == "Failed" || "${name}" == *-build ]]; then
      echo
      echo "===== ${namespace}/${name} (${phase}) ====="
      oc describe pod "${name}" --namespace "${namespace}" || true
      oc logs "${name}" --namespace "${namespace}" --all-containers --tail=200 || true
    fi
  done < <(
    oc get pods --all-namespaces \
      -o jsonpath='{range .items[*]}{.metadata.namespace}{"\t"}{.metadata.name}{"\t"}{.status.phase}{"\n"}{end}' \
      2>/dev/null || true
  )
} > "${ARTIFACT_DIR}/build-pod-diagnostics.txt" 2>&1 || true

exit "${test_rc}"
