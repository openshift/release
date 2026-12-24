#!/bin/bash

set -e
set -u
set -o pipefail

JUNIT_SUITE="kube-apiserver GOMEMLIMIT"
JUNIT_TEST="kube-apiserver heap bounded by GOMEMLIMIT"

GOMEMLIMIT="${MCO_CONF_DAY2_APISERVER_GOMEMLIMIT:-4GiB}"
NODE_READY_TIMEOUT="${MCO_CONF_DAY2_APISERVER_GOMEMLIMIT_NODE_READY_TIMEOUT:-600}"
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

  # The live (mirror) pod name is <base>-<nodeName>; kubelet generates that
  # suffix itself from the manifest name, so the manifest must carry the
  # BASE name. Rehearsal 2134405604872032256 showed that keeping the live
  # name in the manifest makes kubelet create a mirror pod named
  # <base>-<node>-<node>: a different pod identity, so kubelet kills the old
  # pod and tries to admit a new one while the old one is still gracefully
  # draining and holding its host ports - the admission fails and kubelet
  # never retries until the manifest file changes again.
  cat > /tmp/kas-patch.py <<'PYEOF'
import json
import sys

memlimit, live_path, node_name = sys.argv[1], sys.argv[2], sys.argv[3]
with open(live_path) as f:
    pod = json.load(f)

# Strip runtime-only fields but keep namespace and the operator's
# annotations/labels - dropping them made kubelet treat the manifest as a
# foreign static pod in earlier rehearsals. Strip the node-name suffix from
# the name: kubelet appends it to the mirror pod name itself.
pod.pop("status", None)
meta = pod.get("metadata", {})
name = meta.get("name", "")
suffix = "-" + node_name
if name.endswith(suffix):
    name = name[: -len(suffix)]
new_meta = {
    "name": name,
    "namespace": meta.get("namespace"),
    "labels": meta.get("labels", {}),
}
# Keep operator-provided annotations, drop kubelet-owned ones
# (kubernetes.io/config.*, kubernetes.io/psp etc.) which kubelet regenerates.
anns = {k: v for k, v in (meta.get("annotations") or {}).items()
        if not k.startswith("kubernetes.io/")}
if anns:
    new_meta["annotations"] = anns
pod["metadata"] = new_meta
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

  python3 /tmp/kas-patch.py "$GOMEMLIMIT" /tmp/kas-live.json "$SHORT" > /tmp/kas-manifest.json

  # Do NOT pipe the manifest into `oc debug` via stdin: streaming large stdin
  # through the debug pod is unreliable and a truncated manifest makes kubelet
  # drop the config and delete the static pod (observed in rehearsal
  # 2134331975593365504: all three kube-apiservers went away simultaneously).
  # Pass it base64-encoded on the command line instead, where truncation is
  # impossible, and verify the written bytes afterwards.
  local B64
  B64=$(base64 -w0 /tmp/kas-manifest.json)
  oc -n default debug -q "$NODE" -- chroot /host \
    sh -c "echo $B64 | base64 -d > $MANIFEST"

  # Read the manifest back and compare byte-for-byte with what we intended.
  oc -n default debug -q "$NODE" -- chroot /host cat "$MANIFEST" > /tmp/kas-readback.json
  if ! cmp -s /tmp/kas-manifest.json /tmp/kas-readback.json; then
    echo "Manifest write on $SHORT did not round-trip; restoring backup"
    restore_master "$NODE"
    return 1
  fi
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

# Restore the operator-rendered manifest from the backup taken before the
# first patch. kubelet will recreate the unmodified pod. This only works
# while the API server is reachable (oc debug needs it), which is why
# masters are patched one at a time: as long as one kube-apiserver is up,
# rollback is always possible.
function restore_master() {
  local NODE=$1
  local SHORT="${NODE#node/}"
  local MANIFEST=/etc/kubernetes/manifests/kube-apiserver-pod.yaml
  local BACKUP="${SHARED_DIR}/kube-apiserver-pod.${SHORT}.orig.yaml"

  if [ ! -s "$BACKUP" ]; then
    echo "No backup manifest for $SHORT, cannot restore"
    return 1
  fi
  echo "Restoring original kube-apiserver manifest on $SHORT"
  local B64
  B64=$(base64 -w0 "$BACKUP")
  oc -n default debug -q "$NODE" -- chroot /host \
    sh -c "echo $B64 | base64 -d > $MANIFEST" || return 1
  return 0
}

# Wait until every master's kube-apiserver pod is Ready and carries the env
# var. (Per-node waiting happens in the main loop; this remains for the
# final verification.)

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

# Patch ONE master at a time and wait for it to come back Ready before
# touching the next. Rehearsal 2134331975593365504 showed that a bad
# manifest makes kubelet drop the config and delete the static pod, and
# doing that on all three masters at once takes the API server (and with
# it every possibility of rollback via `oc debug`) away. With one master
# patched at a time the other two keep the API alive, so any failure can
# be rolled back.
for NODE in $MASTERS; do
  POD="kube-apiserver-${NODE#node/}"
  if ! patch_master "$NODE"; then
    create_failed_junit "$JUNIT_SUITE" "$JUNIT_TEST" "Manifest write failed or did not round-trip on ${NODE#node/}; backup restored"
    exit 255
  fi

  NODE_DEADLINE=$(( SECONDS + NODE_READY_TIMEOUT ))
  NODE_OK=0
  while [ $SECONDS -lt $NODE_DEADLINE ]; do
    if pod_has_memlimit "$POD" && pod_ready "$POD"; then
      echo "$POD is Ready with GOMEMLIMIT set"
      NODE_OK=1
      break
    fi
    sleep 10
  done

  if [ $NODE_OK -ne 1 ]; then
    echo "$POD did not come back within ${NODE_READY_TIMEOUT}s, rolling back"
    restore_master "$NODE"
    create_failed_junit "$JUNIT_SUITE" "$JUNIT_TEST" "kube-apiserver pod $POD did not become Ready with GOMEMLIMIT=$GOMEMLIMIT within ${NODE_READY_TIMEOUT}s after patching; the original manifest was restored"
    exit 255
  fi
done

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
