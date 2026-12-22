#!/bin/bash

set -e
set -u
set -o pipefail

JUNIT_SUITE="kubelet MemoryQoS tiered reservation"
JUNIT_TEST="Burstable tier protected with memoryReservationPolicy"

TIMEOUT="${MCO_CONF_DAY2_MEMORYQOS_TIMEOUT:-45m}"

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
  cat >"${ARTIFACT_DIR}/junit_memoryqos.xml" <<EOF
<testsuite name="$1" tests="1" failures="1">
  <testcase name="$2">
    <failure message="">$3
    </failure>
  </testcase>
</testsuite>
EOF
}

function create_passed_junit() {
  cat >"${ARTIFACT_DIR}/junit_memoryqos.xml" <<EOF
<testsuite name="$1" tests="1" failures="0">
  <testcase name="$2"/>
</testsuite>
EOF
}

# Drop-in for the kubelet configuration. kubelet runs with
# --config-dir=/etc/openshift/kubelet.conf.d and merges every
# KubeletConfiguration document found there into the base config
# (/etc/kubernetes/kubelet.conf). The MemoryQoS feature gate is Beta and
# enabled by default since kubelet 1.37, but its default
# memoryReservationPolicy (None) writes nothing; TieredReservation makes
# kubelet set memory.low on the Burstable QoS slice equal to the sum of
# the pod memory requests in that tier (and memory.min for Guaranteed
# pods). memoryThrottlingFactor stays null, so no memory.high is ever
# written - pods without limits stay uncapped.
CONTENTS=$(printf 'apiVersion: kubelet.config.k8s.io/v1beta1\nkind: KubeletConfiguration\nmemoryReservationPolicy: TieredReservation\n' | base64 -w0)

set_proxy

echo "Creating kubelet MemoryQOS MachineConfig for the master pool"
oc create -f - << EOF
apiVersion: machineconfiguration.openshift.io/v1
kind: MachineConfig
metadata:
  labels:
    machineconfiguration.openshift.io/role: master
  name: 99-day2-master-kubelet-memoryqos
spec:
  config:
    ignition:
      version: 3.4.0
    storage:
      files:
      - path: /etc/openshift/kubelet.conf.d/80-memory-qos.conf
        mode: 420
        overwrite: true
        contents:
          source: data:text/plain;base64,$CONTENTS
EOF

echo "Waiting for master MachineConfigPool to update"
oc wait mcp master --for='condition=Updating=True' --timeout=300s || \
  echo "master pool did not report Updating within 300s, continuing"
if ! oc wait mcp master --for='condition=Updated=True' --timeout="$TIMEOUT"; then
  create_failed_junit "$JUNIT_SUITE" "$JUNIT_TEST" "master MachineConfigPool could not be updated with the MemoryQoS drop-in"
  exit 255
fi

echo "Verifying memoryReservationPolicy and the Burstable tier floor on every master"
ALL_OK=1
for NODE in $(oc get nodes -o name -l node-role.kubernetes.io/master); do
  SHORT="${NODE#node/}"

  POLICY=$(oc get --raw "/api/v1/nodes/$SHORT/proxy/configz" | python3 -c '
import json, sys
d = json.load(sys.stdin)
kc = d["kubeletconfig"] if isinstance(d.get("kubeletconfig"), dict) else json.loads(d["kubeletconfig"])
print(kc.get("memoryReservationPolicy", "ABSENT"))
')
  if [ "$POLICY" != "TieredReservation" ]; then
    echo "$SHORT: memoryReservationPolicy is '$POLICY' (expected TieredReservation)"
    ALL_OK=0
    continue
  fi

  TIER_LOW=$(oc -n default debug -q "$NODE" -- chroot /host \
    cat /sys/fs/cgroup/kubepods.slice/kubepods-burstable.slice/memory.low)
  if [ -n "$TIER_LOW" ] && [ "$TIER_LOW" != "0" ]; then
    echo "$SHORT: memoryReservationPolicy=TieredReservation, Burstable tier memory.low=$TIER_LOW"
  else
    echo "$SHORT: Burstable tier memory.low is unset"
    ALL_OK=0
  fi
done

if [ $ALL_OK -eq 1 ]; then
  create_passed_junit "$JUNIT_SUITE" "$JUNIT_TEST"
else
  create_failed_junit "$JUNIT_SUITE" "$JUNIT_TEST" "One or more masters do not have memoryReservationPolicy=TieredReservation or a non-zero Burstable tier memory.low"
  exit 255
fi
