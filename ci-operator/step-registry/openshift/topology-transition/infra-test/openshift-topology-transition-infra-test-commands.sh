#!/bin/bash
set -euo pipefail

report_result() {
  local result=$?

  trap - EXIT
  if [[ -n "${timing_pid:-}" ]]; then
    kill "${timing_pid}" 2>/dev/null || true
    wait "${timing_pid}" 2>/dev/null || true
  fi
  if (( result == 0 )); then
    echo 'Topology test step: completed successfully'
  else
    printf 'Topology test step: failed (exit %s)\n' "${result}" >&2
  fi

  exit "${result}"
}
trap report_result EXIT

echo 'Topology test step: starting'

if [[ ! "${TEST_SUITE}" =~ ^[a-zA-Z0-9][a-zA-Z0-9/_-]*$ || ! "${TEST_SUITE_TIMEOUT}" =~ ^[1-9][0-9]*[smh]$ ]]; then
  echo 'TEST_SUITE must be a suite name and TEST_SUITE_TIMEOUT a positive duration (s, m, or h)' >&2
  exit 1
fi
printf 'Test suite: %s\n' "${TEST_SUITE}"

# The dev-scripts kubeconfig reaches the API through the OFCIR host proxy.
if [[ -f "${SHARED_DIR}/proxy-conf.sh" ]]; then
  # shellcheck source=/dev/null
  source "${SHARED_DIR}/proxy-conf.sh"
fi
export KUBECONFIG="${SHARED_DIR}/kubeconfig"

# Origin reads these from the environment; the standard suite also runs
# oc adm transition topology, which needs the oc in this test image on PATH.
export TARGET_CONTROL_PLANE_TOPOLOGY TARGET_INFRASTRUCTURE_TOPOLOGY TARGET_CONTROL_PLANE_NODES \
  TARGET_COMPUTE_NODES TARGET_ARBITER_NODES TARGET_CONTROL_PLANE_NODES_SCHEDULABLE

# The fixture step already waits for settled operators. Skip the runner's
# generic startup health check; the suites check operators, nodes, etcd and
# workloads around the topology change.
export OPENSHIFT_TESTS_SKIP_STABLE_CLUSTER=true

# Avoid the optional operator-pod rebalance adding more setup disruption.
export OPENSHIFT_TESTS_SKIP_SINGLETON_REBALANCE=true

# The transition deliberately restarts and reconfigures cluster components.
# As in the SNO to compact lane, keep only the monitor data collectors so the
# timelines and intervals remain available for triage without general
# monitor assertions.
monitor_collectors=(
  event-collector
  clusteroperator-collector
  watch-namespaces
  timeline-serializer
  interval-serializer
  tracked-resources-serializer
  cluster-info-serializer
)
printf -v monitor_names '%s,' "${monitor_collectors[@]}"
monitor_names=${monitor_names%,}

evidence="${ARTIFACT_DIR}/topology-evidence"
mkdir -p "${evidence}"

timing_pid=''
case "${TEST_SUITE}" in
  openshift/topology-transitions|openshift/topology-transitions/recovery)
    # Both suites commit a transition. A final snapshot would only show the end
    # state, so sample the topology and completion condition while the suite runs.
    (
      jsonpath='{.metadata.generation}{"\t"}{.spec.infrastructureTopology}{"\t"}{.status.infrastructureTopology}{"\t"}'
      jsonpath+='{range .status.topologyTransitionStatus.conditions[?(@.type=="TopologyTransitionCompleted")]}'
      jsonpath+='{.observedGeneration}{"\t"}{.status}{"\t"}{.reason}{"\t"}{.lastTransitionTime}{end}'
      printf 'sampledAt\tgeneration\tspecInfrastructure\tstatusInfrastructure\tcompletedObservedGeneration\tcompletedStatus\tcompletedReason\tcompletedLastTransitionTime\n'
      previous=''
      while true; do
        if sample=$(oc --request-timeout=10s get infrastructure cluster -o jsonpath="${jsonpath}" 2>/dev/null) &&
          [[ -n "${sample}" && "${sample}" != "${previous}" ]]; then
          printf '%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${sample}"
          previous=${sample}
        fi
        sleep 5
      done
    ) > "${evidence}/topology-transition-timing.tsv" &
    timing_pid=$!
    ;;
esac

printf 'Running test suite: %s\n' "${TEST_SUITE}"
# Origin keeps its own suite and CLI limits; this bounds the whole process.
set +e
timeout --signal=TERM --kill-after=2m "${TEST_SUITE_TIMEOUT}" openshift-tests run "${TEST_SUITE}" \
  --monitor="${monitor_names}" -o "${ARTIFACT_DIR}/e2e.log" --junit-dir="${ARTIFACT_DIR}/junit"
suite_result=$?
set -e
printf 'Test suite finished (exit %s)\n' "${suite_result}"

# Topology, operator and worker state after the suite, kept even on failure.
echo 'Recording topology, operator and worker evidence'
oc --request-timeout=30s get infrastructure cluster -o yaml > "${evidence}/infrastructure.yaml" 2>&1 || true
oc --request-timeout=30s get nodes -o wide > "${evidence}/nodes.txt" 2>&1 || true
oc --request-timeout=30s get clusteroperators > "${evidence}/clusteroperators.txt" 2>&1 || true
oc --request-timeout=30s get machineconfigpools > "${evidence}/machineconfigpools.txt" 2>&1 || true
oc --request-timeout=30s -n openshift-ingress-operator get ingresscontroller default -o yaml \
  > "${evidence}/ingresscontroller.yaml" 2>&1 || true
{
  oc --request-timeout=30s -n openshift-ingress get deployment router-default -o wide
  oc --request-timeout=30s -n openshift-console get deployment console -o wide
  oc --request-timeout=30s -n openshift-monitoring get statefulset prometheus-k8s alertmanager-main -o wide
  oc --request-timeout=30s get pods -A -o wide --field-selector=status.phase!=Running,status.phase!=Succeeded
} > "${evidence}/workloads.txt" 2>&1 || true

exit "${suite_result}"
