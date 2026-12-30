#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

echo "************ ofcir setup command ************"

function send_slack(){
    echo "Sending Slack message"
    SLACK_AUTH_TOKEN="T027F3GAJ/B011TAG710V/$(cat "$CLUSTER_PROFILE_DIR/slackhook")"

    curl -X POST --data "payload={\"text\":\"<https://prow.ci.openshift.org/view/gs/test-platform-results-public/logs/$JOB_NAME/$BUILD_ID|Ofcir setup failed> $1\n\"}" \
        "https://hooks.slack.com/services/${SLACK_AUTH_TOKEN}"
}

function exit_with_success(){
  echo "Success, exiting"
  cat >"${ARTIFACT_DIR}/junit_metal_setup.xml" <<EOF
  <testsuite name="metal infra" tests="1" failures="0">
    <testcase name="[sig-metal] should get working host from infra provider"/>
  </testsuite>
EOF
  exit 0
}

function exit_with_failure(){
  # TODO: update message to reflect job name/link
  MESSAGE="${1:-"Failed to create ci resource: ipi-${NAMESPACE}-${UNIQUE_HASH}-${BUILD_ID}"}"
  echo "$MESSAGE"
  cat >"${ARTIFACT_DIR}/junit_metal_setup.xml" <<EOF
  <testsuite name="metal infra" tests="1" failures="1">
    <testcase name="[sig-metal] should get working host from infra provider">
      <failure message="">$MESSAGE</failure>
   </testcase>
  </testsuite>
EOF
  send_slack "$MESSAGE"
  exit 1
}

trap 'exit_with_failure' ERR

cd

echo "Setting up packet-conf.sh"
cat > "${SHARED_DIR}/packet-conf.sh" <<-EOF
    # Ensure our UID, which is randomly generated, is in /etc/passwd. This is required
    # to be able to SSH.
    if ! whoami &> /dev/null; then
        if [[ -w /etc/passwd ]]; then
            echo "\${USER_NAME:-default}:x:\$(id -u):0:\${USER_NAME:-default} user:\${HOME}:/sbin/nologin" >> "/etc/passwd"
        else
            echo "/etc/passwd is not writeable, and user matching this uid is not found."
        fi
    fi

    IP=\$(cat "\${SHARED_DIR}/server-ip")
    PORT=22
    if [[ -f "\${SHARED_DIR}/server-sshport" ]]; then
        PORT=\$(<"\${SHARED_DIR}/server-sshport")
    fi

    SSHOPTS=( -o Port=\$PORT -o 'ConnectTimeout=5' -o 'StrictHostKeyChecking=no' -o 'UserKnownHostsFile=/dev/null' -o 'ServerAliveInterval=90' -o LogLevel=ERROR -i "\${CLUSTER_PROFILE_DIR}/packet-ssh-key")

    # Checkout server
    for x in \$(seq 10) ; do
        test "\${x}" -eq 10 && exit 1
        # Equinix hosts
        ssh "\${SSHOPTS[@]}" "root@\${IP}" hostname && break
        # Ironic hosts
        ssh "\${SSHOPTS[@]}" "centos@\${IP}" sudo dd if=/home/centos/.ssh/authorized_keys of=/root/.ssh/authorized_keys && break
        # Ironic hosts CS9
        ssh "\${SSHOPTS[@]}" "cloud-user@\${IP}" sudo dd if=/home/cloud-user/.ssh/authorized_keys of=/root/.ssh/authorized_keys && break
        sleep 10
    done
EOF

broker_url=${OFCIR_URL:-https://ofcir.apps-int.master.ci.devcluster.openshift.com/v1/ofcir}
[[ $broker_url =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?/v1/ofcir$ ]] || { echo 'OFCIR: invalid broker URL' >&2; exit 1; }
broker_options=(--disable --insecure --proto '=https' --noproxy '*')
if [[ -e ${CLUSTER_PROFILE_DIR}/ofcir-ca.crt ]]; then
    [[ -s ${CLUSTER_PROFILE_DIR}/ofcir-ca.crt ]] || { echo 'OFCIR: empty broker CA bundle' >&2; exit 1; }
    broker_options+=(--cacert "${CLUSTER_PROFILE_DIR}/ofcir-ca.crt")
fi

check_broker() {
    local status
    if ! status=$(curl "${broker_options[@]}" --silent --head --max-time 15 --output /dev/null --write-out '%{http_code}' "$broker_url") ||
        [[ ! $status =~ ^[1-5][0-9]{2}$ ]]; then
        echo 'OFCIR: verified HTTPS preflight failed; no acquisition attempted' >&2
        return 1
    fi
}

acquire_lease() {
    local role=$1 lease_type=$2 token id poll ip port status
    local requester=$JOB_NAME/$BUILD_ID file_prefix=''
    local state_prefix=$SHARED_DIR/ofcir-$role
    if [[ $role == arm ]]; then
        requester+=-dpf-arm
        file_prefix=arm-
    fi
    local cir=$SHARED_DIR/${file_prefix}cir
    if ! token=$(<"${CLUSTER_PROFILE_DIR}/ofcir-auth-token") || [[ ! $token =~ ^[[:graph:]]+$ ]]; then
        echo "OFCIR $role: missing or malformed broker credential; no acquisition attempted" >&2
        return 1
    fi
    if ! (set -o noclobber; printf '%s\n' "$requester" > "$state_prefix-requested"); then
        echo "OFCIR $role: could not reserve fresh request state; refusing POST" >&2
        return 1
    fi
    echo "Attempting to acquire a Host type $lease_type from OFCIR"
    # Do not replay the allocation request if its response is lost.
    if ! status=$(curl "${broker_options[@]}" --max-time 65 --fail-with-body --write-out '%{http_code}' -X POST \
        -H "X-OFCIRTOKEN: $token" "$broker_url?name=$requester&type=$lease_type" -o "$cir"); then
        if [[ $status == 404 && -s $cir ]]; then
            # Emit only known broker messages, never arbitrary response contents.
            case $(<"$cir") in
                "No available pool found of type [$lease_type]") echo "OFCIR $role: no matching pool available to this job" >&2 ;;
                "No available resource found of type [$lease_type]") echo "OFCIR $role: matching pool has no available resource" >&2 ;;
            esac
        fi
        echo "OFCIR $role: acquisition not confirmed; reconcile by requester" >&2
        return 1
    fi
    id=$(jq -er '.name | strings' "$cir") || return 1
    if [[ $id == null || ! $id =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]]; then
        echo "OFCIR $role: invalid lease ID; reconcile by requester" >&2
        return 1
    fi
    printf '%s\n' "$id" > "$state_prefix-id.tmp" || return 1
    mv -- "$state_prefix-id.tmp" "$state_prefix-id" || return 1
    echo "Got CIR $id"

    # Keep the last valid lease record on disk if polling fails.
    echo "Waiting for CIR to switch state to 'in use' and have an IP"
    for ((poll=0; poll<60; poll++)); do
        curl "${broker_options[@]}" --max-time 65 --retry-all-errors --retry-delay 60 --retry 1 -fs \
            -H "X-OFCIRTOKEN: $token" "$broker_url/$id" -o "$cir.poll" || return 1
        jq -e --arg id "$id" '.name == $id' "$cir.poll" >/dev/null || return 1
        mv -- "$cir.poll" "$cir" || return 1
        if ip=$(jq -er 'select(.status == "in use") | .ip | strings | select(length > 0)' "$cir"); then
            port=$(jq -er '.extra | (if type == "string" then (try fromjson catch {}) elif type == "object" then . else {} end) | (.ofcir_port_ssh // 22) | tonumber | select(. >= 1 and . <= 65535 and floor == .)' "$cir") || return 1
            printf '%s\n' "$ip" > "$SHARED_DIR/${file_prefix}server-ip" || return 1
            printf '%s\n' "$port" > "$SHARED_DIR/${file_prefix}server-sshport" || return 1
            return 0
        fi
        sleep 30
    done
    echo "OFCIR $role: timed out waiting for a ready lease" >&2
    return 1
}

CIRTYPE=host_el9
#CLUSTERTYPE can be one of "virt", "virt-arm64" or "baremetal"
[ "$CLUSTERTYPE" == "baremetal" ] && CIRTYPE=cluster_el9
[ "$CLUSTERTYPE" == "virt-arm64" ] && CIRTYPE=host_arm
[ "$CLUSTERTYPE" == "lab-small" ] && CIRTYPE=host_lab_small
[ "$CLUSTERTYPE" == "host_384gb_el9" ] && CIRTYPE=host_384gb_el9
[ "$CLUSTERTYPE" == "assisted_large_el9" ] && CIRTYPE=assisted_large_el9
[ "$CLUSTERTYPE" == "assisted_medium_el9" ] && CIRTYPE=assisted_medium_el9
[ "$CLUSTERTYPE" == "assisted_small_el9" ] && CIRTYPE=assisted_small_el9
[ "$CLUSTERTYPE" == "osac" ] && CIRTYPE=osac
[ "$CLUSTERTYPE" == "osac-aws" ] && CIRTYPE=osac-aws

check_broker || exit 1
acquire_lease x86 "$CIRTYPE" || exit 1
if [[ ${OFCIR_SECONDARY_ARM:-false} == true ]]; then
    acquire_lease arm assisted_arm64_el9 || exit 1
fi
exit_with_success
