#!/bin/bash

set -e
set -u
set -o pipefail

JUNIT_SUITE="Kernel reclaim watermarks"
JUNIT_TEST="Pools updated with kernel reclaim watermarks"

MCPS="${MCO_CONF_DAY2_WATERMARK_MCPS:-master}"
WSF="${MCO_CONF_DAY2_WATERMARK_SCALE_FACTOR:-125}"
MFK="${MCO_CONF_DAY2_WATERMARK_MIN_FREE_KBYTES:-262144}"
TIMEOUT="${MCO_CONF_DAY2_WATERMARK_TIMEOUT:-45m}"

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

  cat >"${ARTIFACT_DIR}/junit_kernel_watermarks.xml" <<EOF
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

  cat >"${ARTIFACT_DIR}/junit_kernel_watermarks.xml" <<EOF
<testsuite name="$SUITE_NAME" tests="1" failures="0">
  <testcase name="$TEST_NAME"/>
</testsuite>
EOF
}

function create_machine_configs() {
  local MCPS=$1
  local WSF=$2
  local MFK=$3

  local CONTENTS
  CONTENTS=$(printf 'vm.watermark_scale_factor=%s\nvm.min_free_kbytes=%s\n' "$WSF" "$MFK" | base64 -w0)

  for MCP in $MCPS; do
    MC_NAME="99-day2-$MCP-kernel-reclaim-watermarks"

    echo "Creating kernel reclaim watermarks MachineConfig $MC_NAME for pool $MCP"

    oc create -f - << EOF
apiVersion: machineconfiguration.openshift.io/v1
kind: MachineConfig
metadata:
  labels:
    machineconfiguration.openshift.io/role: $MCP
  name: $MC_NAME
spec:
  config:
    ignition:
      version: 3.4.0
    storage:
      files:
      - path: /etc/sysctl.d/75-kernel-reclaim-watermarks.conf
        mode: 420
        overwrite: true
        contents:
          source: data:text/plain;base64,$CONTENTS
EOF
  done
}

function wait_for_pools_to_update() {
  local MCPS=$1
  local TIMEOUT=$2

  for MCP in $MCPS; do
    echo "Waiting for $MCP MachineConfigPool to start updating..."
    # The pool may transition through Updating very quickly (or apply the
    # change without rebooting), so do not fail if this wait times out.
    oc wait mcp "$MCP" --for='condition=Updating=True' --timeout=300s || \
      echo "$MCP did not report Updating within 300s, continuing"
  done

  for MCP in $MCPS; do
    echo "Waiting for $MCP MachineConfigPool to be updated..."
    if oc wait mcp "$MCP" --for='condition=Updated=True' --timeout="$TIMEOUT"; then
      echo "Pool $MCP has been properly updated"
    else
      echo "$MCP could not be updated with the kernel reclaim watermarks MachineConfig"
      create_failed_junit "$JUNIT_SUITE" "$JUNIT_TEST" "$MCP could not be updated with the kernel reclaim watermarks MachineConfig"
      exit 255
    fi
  done
}

function check_watermarks() {
  local MCPS=$1
  local WSF=$2
  local MFK=$3

  for MCP in $MCPS; do
    echo "Checking kernel watermarks on nodes of MachineConfigPool $MCP"

    for NODE in $(oc get nodes -o name -l "node-role.kubernetes.io/$MCP"); do
      echo "Checking watermarks on node $NODE"

      ACTUAL_WSF=$(oc -n default debug -q "$NODE" -- chroot /host cat /proc/sys/vm/watermark_scale_factor)
      ACTUAL_MFK=$(oc -n default debug -q "$NODE" -- chroot /host cat /proc/sys/vm/min_free_kbytes)

      echo "watermark_scale_factor=$ACTUAL_WSF (expected $WSF), min_free_kbytes=$ACTUAL_MFK (expected $MFK)"

      if [[ "$ACTUAL_WSF" != "$WSF" || "$ACTUAL_MFK" != "$MFK" ]]; then
        echo "Watermarks not applied on node $NODE"
        create_failed_junit "$JUNIT_SUITE" "$JUNIT_TEST" "Node $NODE in MCP $MCP has watermark_scale_factor=$ACTUAL_WSF (expected $WSF) and min_free_kbytes=$ACTUAL_MFK (expected $MFK)"
        exit 255
      fi
    done
  done
}

set_proxy

create_machine_configs "$MCPS" "$WSF" "$MFK"

wait_for_pools_to_update "$MCPS" "$TIMEOUT"

oc get mcp "$MCPS" -o wide

check_watermarks "$MCPS" "$WSF" "$MFK"

create_passed_junit "$JUNIT_SUITE" "$JUNIT_TEST"
