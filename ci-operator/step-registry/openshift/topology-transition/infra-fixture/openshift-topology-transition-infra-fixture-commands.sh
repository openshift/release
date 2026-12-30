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

# SSH requires an entry for the random UID assigned to this container.
if ! whoami &> /dev/null; then
  if [[ -w /etc/passwd ]]; then
    echo "${USER_NAME:-default}:x:$(id -u):0:${USER_NAME:-default} user:${HOME}:/sbin/nologin" >> /etc/passwd
  else
    echo '/etc/passwd is not writable, and no user exists for the current UID.' >&2
    exit 1
  fi
fi

SSHOPTS=(-o ConnectTimeout=10 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
  -o ServerAliveInterval=30 -o ServerAliveCountMax=6 -o LogLevel=ERROR
  -i "${CLUSTER_PROFILE_DIR}/ssh-privatekey")
remote="$(cat "${SHARED_DIR}/ssh_user")@$(cat "${SHARED_DIR}/public_address")"
workdir=$(cat "${SHARED_DIR}/remote_workdir")
mkdir -p "${ARTIFACT_DIR}/fixture"

# The API is only reachable from the EC2 host, so the fixture runs there.
set +e
ssh "${SSHOPTS[@]}" "${remote}" "sudo bash -s -- $(printf '%q' "${workdir}")" <<'REMOTE'
set -euo pipefail
cd "$1"
restore_ownership() {
  local result=$?

  trap - EXIT
  chown -R ec2-user:ec2-user results 2>/dev/null || true
  exit "${result}"
}
trap restore_ownership EXIT
# shellcheck source=/dev/null
source common.sh

evidence=results/fixture
rm -rf "${evidence}"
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

echo 'Recording the installed HA state'
snapshot before
finish_phase snapshot-before

echo 'Checking the installed cluster before patching'
nodes_match_fixture
oc get featuregate cluster -o json | jq -e '.spec.featureSet == "CustomNoUpgrade" and
  any(.status.featureGates[]; any(.enabled[]; .name == "MutableTopology"))' >/dev/null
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

# The ingress operator creates the default IngressController without
# spec.replicas and derives the router count from the infrastructure topology on
# each sync: 1 for SingleReplica, 2 for HA. An explicit spec.replicas is a user
# override that a topology transition never changes, so clear any value and
# restart the operator so it syncs against the patched topology now.
echo 'Leaving the default IngressController replica count to follow the infrastructure topology'
oc --request-timeout=30s -n openshift-ingress-operator patch ingresscontroller default --type merge \
  -p '{"spec":{"replicas":null}}' >/dev/null
oc --request-timeout=30s -n openshift-ingress-operator delete pod -l name=ingress-operator \
  --wait=false >/dev/null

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
# The router must follow the topology, or the transition can never scale it to 2.
oc --request-timeout=30s -n openshift-ingress-operator get ingresscontroller default -o json |
  jq -e '.spec.replicas == null' >/dev/null
infra=$(oc --request-timeout=30s get infrastructure cluster -o json)
jq -r '"Fixture topology: controlPlane=\(.status.controlPlaneTopology) infrastructure=\(.status.infrastructureTopology) specControlPlane=\(.spec.controlPlaneTopology // "") specInfrastructure=\(.spec.infrastructureTopology // "")"' <<< "${infra}"
jq -e '.status.controlPlaneTopology == "HighlyAvailable" and .status.infrastructureTopology == "SingleReplica" and
  ((.spec.infrastructureTopology // "") == "")' <<< "${infra}" >/dev/null
snapshot after
finish_phase snapshot-after
echo 'Fixture ready: controlPlaneTopology=HighlyAvailable, infrastructureTopology=SingleReplica'
REMOTE
fixture_result=$?
set -e

echo 'Copying fixture evidence to the step artifacts'
artifact_result=0
scp "${SSHOPTS[@]}" -r "${remote}:${workdir}/results/fixture/." "${ARTIFACT_DIR}/fixture/" 2>/dev/null || artifact_result=$?
if (( artifact_result != 0 )); then
  printf 'Could not copy fixture evidence (exit %s)\n' "${artifact_result}" >&2
fi

if (( fixture_result != 0 )); then
  exit "${fixture_result}"
fi
exit "${artifact_result}"
