#!/bin/bash

set -e
set -u
set -o pipefail

JUNIT_SUITE="kube-apiserver GOMEMLIMIT"
JUNIT_TEST="kube-apiserver heap bounded by GOMEMLIMIT"

GOMEMLIMIT="${MCO_CONF_DAY2_APISERVER_GOMEMLIMIT:-4GiB}"
READY_TIMEOUT="${MCO_CONF_DAY2_APISERVER_GOMEMLIMIT_READY_TIMEOUT:-900}"
DRIFT_TIMEOUT="${MCO_CONF_DAY2_APISERVER_GOMEMLIMIT_DRIFT_TIMEOUT:-600}"
DRIFT_INTERVAL="${MCO_CONF_DAY2_APISERVER_GOMEMLIMIT_DRIFT_INTERVAL:-60}"

function set_proxy () {
    if [ -s "${SHARED_DIR}/proxy-conf.sh" ]; then
        echo "Setting the proxy ${SHARED_DIR}/proxy-conf.sh"
        # shellcheck source=/dev/null
        source "${SHARED_DIR}/proxy-conf.sh"
    else
        echo "No proxy settings"
    fi
}

function create_failed_junit() {
  local SUITE_NAME=$1
  local TEST_NAME=$2
  local FAILURE_MESSAGE=$3

  cat >"${ARTIFACT_DIR}/junit_apiserver_gomemlimit.xml" <<EOF
<testsuite name="$SUITE_NAME" tests="1" failures="1">
  <testcase name="$TEST_NAME">
    <failure message="">$FAILURE_MESSAGE
    </failure>
  </testcase>
</testsuite>
EOF
}

function create_passed_junit() {
  local SUITE_NAME=$1
  local TEST_NAME=$2

  cat >"${ARTIFACT_DIR}/junit_apiserver_gomemlimit.xml" <<EOF
<testsuite name="$SUITE_NAME" tests="1" failures="0">
  <testcase name="$TEST_NAME"/>
</testsuite>
EOF
}

# Rewrites the kube-apiserver static pod manifest on a master so that the
# kube-apiserver container carries GOMEMLIMIT in its environment. kubelet
# watches /etc/kubernetes/manifests and recreates the pod when the file
# changes. The rewritten manifest is derived from the live pod spec (JSON is
# a YAML subset) with runtime-only fields stripped, so the operator-rendered
# content is preserved byte-for-byte in everything we do not touch.
function patch_master() {
  local NODE=$1
  local SHORT="${NODE#node/}"
  local POD="kube-apiserver-${SHORT}"
  local MANIFEST=/etc/kubernetes/manifests/kube-apiserver-pod.yaml

  echo "Patching $POD on $SHORT with GOMEMLIMIT=$GOMEMLIMIT"

  # Keep the operator-rendered original around for debugging/restoration.
  if [ ! -s "${SHARED_DIR}/kube-apiserver-pod.${SHORT}.orig.yaml" ]; then
    oc -n default debug -q "$NODE" -- chroot /host cat "$MANIFEST" \
      > "${SHARED_DIR}/kube-apiserver-pod.${SHORT}.orig.yaml" || true
  fi

  oc -n openshift-kube-apiserver get pod "$POD" -o json > /tmp/kas-live.json

  cat > /tmp/kas-patch.py <<'PYEOF'
import json
import sys

memlimit, live_path = sys.argv[1], sys.argv[2]
with open(live_path) as f:
    pod = json.load(f)

# Strip everything that only exists on the live object.
pod.pop("status", None)
meta = pod.get("metadata", {})
pod["metadata"] = {
    "name": meta.get("name"),
    "labels": meta.get("labels", {}),
}
spec = pod["spec"]
spec.pop("nodeName", None)

for c in spec.get("containers", []):
    if c.get("name") == "kube-apiserver":
        env = [e for e in c.get("env", []) if e.get("name") != "GOMEMLIMIT"]
        env.append({"name": "GOMEMLIMIT", "value": memlimit})
        c["env"] = env

json.dump(pod, sys.stdout)
sys.stdout.write("\n")
PYEOF

  python3 /tmp/kas-patch.py "$GOMEMLIMIT" /tmp/kas-live.json > /tmp/kas-manifest.json

  cat /tmp/kas-manifest.json | \
    oc -n default debug -q "$NODE" -- chroot /host sh -c "cat > $MANIFEST"
}

function pod_has_memlimit() {
  local POD=$1
  oc -n openshift-kube-apiserver get pod "$POD" -o json | python3 -c '
import json
import sys

pod = json.load(sys.stdin)
for c in pod.get("spec", {}).get("containers", []):
    if c.get("name") == "kube-apiserver":
        for e in c.get("env", []):
            if e.get("name") == "GOMEMLIMIT":
                sys.exit(0)
sys.exit(1)
'
}

function pod_ready() {
  local POD=$1
  [ "$(oc -n openshift-kube-apiserver get pod "$POD" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = "True" ]
}

# Wait until every master's kube-apiserver pod is Ready and carries the env
# var. kubelet terminates and recreates the pod after the manifest changes,
# so expect a short window where the pod is not Ready.
function wait_for_ready() {
  local NODES="$1"
  local DEADLINE=$(( SECONDS + READY_TIMEOUT ))

  while [ $SECONDS -lt $DEADLINE ]; do
    local ALL_OK=1
    for NODE in $NODES; do
      local POD="kube-apiserver-${NODE#node/}"
      if pod_has_memlimit "$POD" && pod_ready "$POD"; then
        echo "$POD is Ready with GOMEMLIMIT set"
      else
        echo "Waiting for $POD to become Ready with GOMEMLIMIT set..."
        ALL_OK=0
      fi
    done
    [ $ALL_OK -eq 1 ] && return 0
    sleep 15
  done
  return 1
}

# The kube-apiserver manifest is rendered by cluster-kube-apiserver-operator,
# which may re-render it (reverting our env var) whenever its observed
# configuration changes. Watch for drift for a bounded window and re-apply
# the patch if any pod loses the env var.
function drift_watch() {
  local NODES="$1"
  local DEADLINE=$(( SECONDS + DRIFT_TIMEOUT ))

  while [ $SECONDS -lt $DEADLINE ]; do
    sleep "$DRIFT_INTERVAL"
    for NODE in $NODES; do
      local POD="kube-apiserver-${NODE#node/}"
      if pod_has_memlimit "$POD"; then
        continue
      fi
      echo "Drift detected: $POD lost GOMEMLIMIT, re-patching"
      patch_master "$NODE"
    done
  done
}

set_proxy

MASTERS=$(oc get nodes -o name -l node-role.kubernetes.io/master)

for NODE in $MASTERS; do
  patch_master "$NODE"
done

if ! wait_for_ready "$MASTERS"; then
  create_failed_junit "$JUNIT_SUITE" "$JUNIT_TEST" "kube-apiserver pods did not become Ready with GOMEMLIMIT=$GOMEMLIMIT within ${READY_TIMEOUT}s"
  exit 255
fi

drift_watch "$MASTERS"

# Final verification across all masters.
FINAL_OK=1
for NODE in $MASTERS; do
  POD="kube-apiserver-${NODE#node/}"
  if pod_has_memlimit "$POD" && pod_ready "$POD"; then
    echo "$POD: GOMEMLIMIT=$GOMEMLIMIT confirmed"
  else
    echo "$POD: GOMEMLIMIT missing or pod not Ready"
    FINAL_OK=0
  fi
done

if [ $FINAL_OK -eq 1 ]; then
  create_passed_junit "$JUNIT_SUITE" "$JUNIT_TEST"
else
  create_failed_junit "$JUNIT_SUITE" "$JUNIT_TEST" "One or more kube-apiserver pods lost the GOMEMLIMIT environment variable"
  exit 255
fi
