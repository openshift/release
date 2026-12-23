#!/bin/bash
set -o errexit

typeset secretDir=/secret/es
ES_PASSWORD=$(<"${secretDir}/es-password--${CHAOS_TEAM_NAME}")
ES_USERNAME=$(<"${secretDir}/es-username--${CHAOS_TEAM_NAME}")

export ES_PASSWORD
export ES_USERNAME

case "${CHAOS_TEAM_NAME}" in
  chaos)
    ES_SERVER="https://search-ocp-qe-perf-scale-test-elk-hcm7wtsqpxy7xogbu72bor4uve.us-east-1.es.amazonaws.com"
    ;;
  lp-chaos)
    ES_SERVER="https://open-search.lp-chaos--svc--web-app.chaos.lp.devcluster.openshift.com"
    ;;
  *)
    ES_SERVER=""
    ;;
esac
export ES_SERVER

echo "kubeconfig loc $$KUBECONFIG"
echo "Using the flattened version of kubeconfig"
oc config view --flatten > /tmp/config
export KUBECONFIG=/tmp/config

export KRKN_KUBE_CONFIG=$KUBECONFIG
export NAMESPACE=$TARGET_NAMESPACE 
export ALERTS_PATH="/home/krkn/kraken/config/alerts_openshift.yaml"
telemetry_password=$(cat "/secret/telemetry/telemetry_password" || true)
export TELEMETRY_PASSWORD=$telemetry_password

oc get nodes --kubeconfig $KRKN_KUBE_CONFIG

# Check for health check configuration
if [[ -f "$SHARED_DIR/health-check-url" ]]; then
    HEALTH_CHECK_URL=$(cat "$SHARED_DIR/health-check-url" 2>/dev/null)
    if [[ -n "$HEALTH_CHECK_URL" ]]; then
        export HEALTH_CHECK_URL
        echo "✅ Using external health check URL for chaos monitoring: $HEALTH_CHECK_URL"
        
        # Store expected external IP for post-chaos validation if available
        if [[ -f "$SHARED_DIR/expected-external-ip" ]]; then
            EXPECTED_EXTERNAL_IP=$(cat "$SHARED_DIR/expected-external-ip" 2>/dev/null)
            export EXPECTED_EXTERNAL_IP
            echo "✅ Expected external IP for validation: $EXPECTED_EXTERNAL_IP"
        fi
    else
        console_url=$(oc get routes -n openshift-console console -o jsonpath='{.spec.host}')
        export HEALTH_CHECK_URL=https://$console_url
    fi
else
    console_url=$(oc get routes -n openshift-console console -o jsonpath='{.spec.host}')
    export HEALTH_CHECK_URL=https://$console_url
    echo "Using console health check URL: $HEALTH_CHECK_URL"
fi

collect_artifacts() {
  local rc=$?
  set +o errexit
  # Done running the test
  oc get pods -n "$TARGET_NAMESPACE" -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.phase}{"\t"}{.status.conditions[?(@.type=="Ready")].lastTransitionTime}{"\t"}{.status.startTime}{"\t"}{.metadata.creationTimestamp}{"\n"}{end}'
  cat /tmp/*.log 2>/dev/null
  if [[ "${TELEMETRY_EVENTS_BACKUP:-}" == "True" && -f /tmp/events.json ]]; then
    cp /tmp/events.json "${ARTIFACT_DIR}/events.json"
  fi
  if [[ -f /tmp/report.out.pdf ]]; then
    cp /tmp/report.out.pdf "${ARTIFACT_DIR}/kraken.report.pdf"
  fi
  exit "$rc"
}

trap collect_artifacts EXIT

set -euxo pipefail; shopt -s inherit_errexit

# ---------------------------------------------------------------------------
# Identify the current etcd leader pod so the scenario can target it.
# Candidate pods are selected either by label ($POD_LABEL) or by an explicit
# space-separated list of pod names ($TARGET_POD_NAMES). Each pod's
# etcdctl endpoint status reports whether that member is the leader
# ("IS LEADER" is the 5th column of the table output).
# ---------------------------------------------------------------------------
if [[ -n "${TARGET_POD_NAMES:-}" ]]; then
  ETCD_POD_CANDIDATES="$TARGET_POD_NAMES"
else
  ETCD_POD_CANDIDATES=$(oc get pods -n "$TARGET_NAMESPACE" -l "${POD_LABEL:-k8s-app=etcd}" -o jsonpath='{.items[*].metadata.name}')
fi
echo "etcd pods to check for leadership: $ETCD_POD_CANDIDATES"

ETCD_LEADER_POD=""
for pod in $ETCD_POD_CANDIDATES; do
  if oc exec -n "$TARGET_NAMESPACE" "$pod" -c etcd -- etcdctl endpoint status 2>/dev/null \
      | awk '$5 == "true" { found=1 } END { exit !found }'; then
    ETCD_LEADER_POD="$pod"
    break
  fi
done

if [[ -z "$ETCD_LEADER_POD" ]]; then
  echo "WARNING: unable to determine the etcd leader pod; krkn will pick a pod matching the label '$POD_LABEL'"
else
  echo "Current etcd leader: $ETCD_LEADER_POD"
fi

# Target the leader pod by name: krkn-hub uses the name-pattern based
# scenario template when POD_LABEL is empty. Set TARGET_LEADER=False to
# fall back to label-based selection (krkn picks a matching pod at random).
if [[ -n "$ETCD_LEADER_POD" && "${TARGET_LEADER:-True}" == "True" ]]; then
  ESCAPED_LEADER=${ETCD_LEADER_POD//./\\.}
  export NAME_PATTERN="^${ESCAPED_LEADER}$"
  export POD_LABEL=""
  export DISRUPTION_COUNT=1
  echo "Targeting etcd leader pod by name pattern: $NAME_PATTERN"
fi

./pod-scenarios/prow_run.sh