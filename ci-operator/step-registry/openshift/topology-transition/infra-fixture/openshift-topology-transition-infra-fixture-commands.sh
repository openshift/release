#!/bin/bash
set -euo pipefail

finish_step() {
  local result=$?

  trap - EXIT
  if (( result != 0 )); then
    printf 'Infrastructure fixture step: failed (exit %s)\n' "${result}" >&2
  else
    echo 'Infrastructure fixture step: completed successfully'
  fi

  exit "${result}"
}
trap finish_step EXIT

echo 'Infrastructure fixture step: starting'

# The dev-scripts kubeconfig reaches the API through the OFCIR host proxy.
if [[ -f "${SHARED_DIR}/proxy-conf.sh" ]]; then
  # shellcheck source=/dev/null
  source "${SHARED_DIR}/proxy-conf.sh"
fi
export KUBECONFIG="${SHARED_DIR}/kubeconfig"

evidence="${ARTIFACT_DIR}/fixture"
mkdir -p "${evidence}"
printf 'phase\tseconds\n' > "${evidence}/timing.tsv"
phase_started=${SECONDS}

finish_phase() {
  printf '%s\t%s\n' "$1" "$((SECONDS - phase_started))" >> "${evidence}/timing.tsv"
  phase_started=${SECONDS}
}

# Public triage state only: no secrets, kubeconfigs, or Ignition.
snapshot() {
  local label=$1

  oc --request-timeout=30s get infrastructure cluster -o yaml > "${evidence}/${label}-infrastructure.yaml" 2>&1 || true
  oc --request-timeout=30s get nodes -o wide > "${evidence}/${label}-nodes.txt" 2>&1 || true
  oc --request-timeout=30s get nodes -o yaml > "${evidence}/${label}-nodes.yaml" 2>&1 || true
  oc --request-timeout=30s get clusteroperators > "${evidence}/${label}-clusteroperators.txt" 2>&1 || true
  oc --request-timeout=30s get machineconfigpools > "${evidence}/${label}-machineconfigpools.txt" 2>&1 || true
  oc --request-timeout=30s -n openshift-ingress-operator get ingresscontroller default -o yaml \
    > "${evidence}/${label}-ingresscontroller.yaml" 2>&1 || true
  {
    oc --request-timeout=30s -n openshift-ingress get deployment router-default -o wide
    oc --request-timeout=30s -n openshift-console get deployment console -o wide
    oc --request-timeout=30s -n openshift-monitoring get statefulset prometheus-k8s alertmanager-main -o wide
    oc --request-timeout=30s -n openshift-ingress get pods -o wide
    oc --request-timeout=30s -n openshift-monitoring get pods -o wide \
      -l 'app.kubernetes.io/name in (prometheus,alertmanager)'
  } > "${evidence}/${label}-workloads.txt" 2>&1 || true
}

# Poll a check function until it succeeds or the limit in seconds is reached.
wait_for() {
  local description=$1 limit=$2 check=$3 started=${SECONDS} attempt=0

  while true; do
    attempt=$((attempt + 1))
    printf '%s: attempt %s, elapsed %ss of %ss\n' "${description}" "${attempt}" "$((SECONDS - started))" "${limit}"
    if "${check}"; then
      printf '%s: passed\n' "${description}"
      return 0
    fi
    if (( SECONDS - started >= limit )); then
      printf '%s: timed out\n' "${description}" >&2
      return 1
    fi
    sleep 10
  done
}

# Matches the Origin readiness rule: observed generation, desired and Ready counts.
workload_ready() {
  local kind=$1 namespace=$2 name=$3 want=$4

  oc --request-timeout=30s -n "${namespace}" get "${kind}" "${name}" -o json 2>/dev/null | jq -e --argjson want "${want}" '
    .status.observedGeneration == .metadata.generation and
    .spec.replicas == $want and (.status.readyReplicas // 0) == $want' >/dev/null
}

single_replica_workloads_ready() {
  workload_ready deployment openshift-ingress router-default 1 &&
    workload_ready deployment openshift-console console 2 &&
    workload_ready statefulset openshift-monitoring prometheus-k8s 1 &&
    workload_ready statefulset openshift-monitoring alertmanager-main 1
}

operators_settled() {
  oc --request-timeout=30s get clusteroperators -o json 2>/dev/null | jq -e '.items | length > 0 and all(.[];
    any(.status.conditions[]; .type == "Available" and .status == "True") and
    all(.status.conditions[]; (.type != "Degraded" and .type != "Progressing") or .status == "False"))' >/dev/null
}

pools_settled() {
  oc --request-timeout=30s get machineconfigpools -o json 2>/dev/null | jq -e '.items | length > 0 and all(.[];
    any(.status.conditions[]; .type == "Updated" and .status == "True") and
    all(.status.conditions[]; (.type != "Degraded" and .type != "Updating") or .status == "False"))' >/dev/null
}

# Three dedicated control-plane nodes and two Ready, schedulable dedicated
# workers. Origin requires that no control-plane node carries the worker role.
nodes_match_fixture() {
  oc --request-timeout=30s get nodes -o json 2>/dev/null | jq -e '
    def ready: any(.status.conditions[]?; .type == "Ready" and .status == "True");
    def cp: .metadata.labels | has("node-role.kubernetes.io/master") or has("node-role.kubernetes.io/control-plane");
    def worker: .metadata.labels | has("node-role.kubernetes.io/worker");
    (.items | length) == 5 and all(.items[]; ready) and
    ([.items[] | select(cp and (worker | not))] | length) == 3 and
    ([.items[] | select(worker and (cp | not) and (.spec.unschedulable | not))] | length) == 2' >/dev/null
}

mutable_topology_enabled() {
  oc --request-timeout=30s get featuregate cluster -o json 2>/dev/null | jq -e '.spec.featureSet == "CustomNoUpgrade" and
    any(.status.featureGates[]; any(.enabled[]; .name == "MutableTopology"))' >/dev/null
}

echo 'Recording the installed HA state'
snapshot before
finish_phase snapshot-before

echo 'Checking the installed cluster before patching'
wait_for 'Node role check (3 dedicated control-plane, 2 schedulable workers)' 600 nodes_match_fixture
mutable_topology_enabled || { echo 'MutableTopology is not enabled through CustomNoUpgrade' >&2; exit 1; }
wait_for 'Cluster operator settle check' 1200 operators_settled
infra=$(oc --request-timeout=30s get infrastructure cluster -o json)
jq -r '"Installed topology: platform=\(.status.platformStatus.type) controlPlane=\(.status.controlPlaneTopology) infrastructure=\(.status.infrastructureTopology) specControlPlane=\(.spec.controlPlaneTopology // "") specInfrastructure=\(.spec.infrastructureTopology // "")"' <<< "${infra}"
if ! jq -e '.status.platformStatus.type == "None" and .status.controlPlaneTopology == "HighlyAvailable"' <<< "${infra}" >/dev/null; then
  echo 'The fixture requires platform None with controlPlaneTopology=HighlyAvailable' >&2
  exit 1
fi
# A set spec value equal to status is not a request, but SingleReplica status
# under a HighlyAvailable spec would be. Only an unset infrastructure intent is safe.
if ! jq -e '((.spec.infrastructureTopology // "") == "") and
    ((.spec.controlPlaneTopology // "") | IN("", "HighlyAvailable"))' <<< "${infra}" >/dev/null; then
  echo 'The cluster already records a topology request; it cannot be used as a fresh fixture' >&2
  exit 1
fi
finish_phase precheck

# Test-scenario setup from two-node-toolbox infra-to-ha: the observed topology
# is a status field, so simulate a SingleReplica infrastructure install on HA.
if jq -e '.status.infrastructureTopology != "SingleReplica"' <<< "${infra}" >/dev/null; then
  echo 'Patching Infrastructure status: infrastructureTopology=SingleReplica'
  oc --request-timeout=30s patch infrastructure cluster --type merge --subresource status \
    -p '{"status":{"infrastructureTopology":"SingleReplica"}}' >/dev/null
fi
status_is_single_replica() {
  oc --request-timeout=30s get infrastructure cluster -o json 2>/dev/null | jq -e '
    .status.controlPlaneTopology == "HighlyAvailable" and .status.infrastructureTopology == "SingleReplica"' >/dev/null
}
wait_for 'Infrastructure status check' 60 status_is_single_replica
finish_phase status-patch

# The ingress operator sets spec.replicas on the default IngressController when it
# creates it: 1 for SingleReplica infrastructure, 2 for HA. Set the value a
# SingleReplica install would have created.
echo 'Setting the default IngressController to the SingleReplica replica count'
oc --request-timeout=30s -n openshift-ingress-operator patch ingresscontroller default --type merge \
  -p '{"spec":{"replicas":1}}' >/dev/null

# The monitoring operator derives Prometheus and Alertmanager replicas from the
# infrastructure topology on each sync. Restart it so it syncs now.
echo 'Restarting the cluster monitoring operator to apply the SingleReplica topology'
oc --request-timeout=30s -n openshift-monitoring delete pod -l app.kubernetes.io/name=cluster-monitoring-operator \
  --wait=false >/dev/null
wait_for 'SingleReplica workload readiness (router 1, Prometheus 1, Alertmanager 1, Console 2)' 1500 \
  single_replica_workloads_ready
finish_phase workloads-single-replica

wait_for 'Cluster operator settle check' 1200 operators_settled
wait_for 'Machine config pool settle check' 600 pools_settled
finish_phase operators-settled

echo 'Verifying the fixture starting state'
nodes_match_fixture
single_replica_workloads_ready
infra=$(oc --request-timeout=30s get infrastructure cluster -o json)
jq -r '"Fixture topology: controlPlane=\(.status.controlPlaneTopology) infrastructure=\(.status.infrastructureTopology) specControlPlane=\(.spec.controlPlaneTopology // "") specInfrastructure=\(.spec.infrastructureTopology // "")"' <<< "${infra}"
jq -e '.status.controlPlaneTopology == "HighlyAvailable" and .status.infrastructureTopology == "SingleReplica" and
  ((.spec.infrastructureTopology // "") == "")' <<< "${infra}" >/dev/null
snapshot after
finish_phase snapshot-after
echo 'Fixture ready: controlPlaneTopology=HighlyAvailable, infrastructureTopology=SingleReplica'
