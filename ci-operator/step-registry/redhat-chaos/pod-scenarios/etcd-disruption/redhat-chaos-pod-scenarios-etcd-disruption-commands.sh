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
# If the target namespace is an etcd namespace, exclude the current etcd
# leader from the disruption set. Skipped (without failing) for non-etcd
# namespaces, since this step is shared among other target namespaces.
# ---------------------------------------------------------------------------
if [[ "${TARGET_NAMESPACE:-}" == *etcd* ]]; then
  ETCD_LEADER_POD=""
  status_json=""
  for pod in $(oc get pods -n "$TARGET_NAMESPACE" -l "${POD_LABEL:-k8s-app=etcd}" -o jsonpath='{.items[*].metadata.name}'); do
    # Query this member's own endpoint; the pod's ETCDCTL_* env vars provide
    # the client certs. etcdctl >= 3.6 fatals when the ETCDCTL_ENDPOINTS env
    # var conflicts with the --endpoints flag, so unset it for this exec.
    # The member whose own member_id matches the reported leader id is the
    # current leader.
    pod_ip=$(oc get pod -n "$TARGET_NAMESPACE" "$pod" -o jsonpath='{.status.podIP}' 2>/dev/null || true)
    status_json=$(oc exec -n "$TARGET_NAMESPACE" "$pod" -c etcd -- \
      env -u ETCDCTL_ENDPOINTS etcdctl --endpoints="https://${pod_ip}:2379" endpoint status -w json 2>&1 || true)
    member_id=$(grep -oiE '"member_?id":["0-9]*' <<<"$status_json" | grep -oE '[0-9]+' | head -1)
    leader_id=$(grep -oiE '"leader":["0-9]*' <<<"$status_json" | grep -oE '[0-9]+' | head -1)
    if [[ -n "$member_id" && "$member_id" == "$leader_id" ]]; then
      ETCD_LEADER_POD="$pod"
      echo "LEADER: $pod"
      break
    else
      echo "not the leader: $pod"
    fi
  done

  if [[ -n "$ETCD_LEADER_POD" ]]; then
    echo "Current etcd leader: $ETCD_LEADER_POD; disrupting only non-leader etcd pods"
    # Negative lookahead skips the leader pod; krkn-hub switches to the
    # name-pattern template when POD_LABEL is empty.
    export NAME_PATTERN="^(?!${ETCD_LEADER_POD//./\\.}$)etcd-.*"
    export POD_LABEL=""
    echo "Targeting all etcd pods except the leader with name pattern: $NAME_PATTERN"
  else
    echo "WARNING: unable to determine the etcd leader pod (last etcdctl output: '${status_json:-}'); falling back to label selection '$POD_LABEL'"
  fi
fi

./pod-scenarios/prow_run.sh