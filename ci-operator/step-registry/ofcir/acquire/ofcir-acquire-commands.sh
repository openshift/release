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

function getCIR(){
    OFCIRURL="https://ofcir.apps-int.master.ci.devcluster.openshift.com/v1/ofcir"
    OFCIRTOKEN="$(cat "${CLUSTER_PROFILE_DIR}/ofcir-auth-token")"
    echo "Attempting to acquire a Host type $CIRTYPE from OFCIR"
    IPFILE=$SHARED_DIR/server-ip
    PORTFILE=$SHARED_DIR/server-sshport
    CIRFILE=$SHARED_DIR/cir

    # ofcir may be unavailable in the cluster(or the ingress machinery), retry
    # we can retry several times, preventing CIR leaking should be done by OFCIR with pool size
    if ! curl --retry-all-errors --max-time 65 --retry-delay 60 --retry 3 --retry-max-time 370 --fail-with-body -kX POST -H "X-OFCIRTOKEN: $OFCIRTOKEN" "$OFCIRURL?name=$JOB_NAME/$BUILD_ID&type=$CIRTYPE" -o "$CIRFILE" ; then
        BODY=$(cat "$CIRFILE")
        set +x
        echo "<==== OFCIR ERROR RESPONSE BODY ====="
        echo "$BODY"
        echo ">===================================="
        set -x
        exit_with_failure "Could not acquire CI resource: $BODY"
    fi

    NAME=$(jq -er '.name | strings | select(length > 0)' < "$CIRFILE") ||
        exit_with_failure "OFCIR did not return a lease name"
    # Keep the acquired lease identity even if a later status response fails.
    printf '%s\n' "$NAME" > "$SHARED_DIR/ofcir-lease-name" ||
        exit_with_failure "Could not record OFCIR lease $NAME"
    echo "Got CIR $NAME"

    # If the node is being provisioned on demand it may take some time to be provisioned
    # wait upto 30 minutes to allow this to happen
    echo "Waiting for CIR to switch state to 'in use' and have an IP"
    local ip=""
    for _ in $(seq 60) ; do
        curl --retry-all-errors --retry-delay 60 --retry 1 -kfs -H "X-OFCIRTOKEN: $OFCIRTOKEN" "$OFCIRURL/$NAME" -o "${CIRFILE}.next" ||
            exit_with_failure "Could not read OFCIR status for $NAME"
        jq -e --arg name "$NAME" '.name == $name and (.status | type == "string")' "${CIRFILE}.next" >/dev/null ||
            exit_with_failure "Unexpected OFCIR status response for $NAME"
        mv "${CIRFILE}.next" "$CIRFILE" || exit_with_failure "Could not save OFCIR status for $NAME"
        if ip=$(jq -er 'select(.status == "in use") | .ip | strings | select(length > 0)' "$CIRFILE"); then
            break
        fi
        sleep 30
    done

    if [[ -z "$ip" ]]; then
        exit_with_failure "Timeout waiting for CI resource provisioning"
    fi
    jq -r ".extra | select( . != \"\") // {}" < "$CIRFILE" | jq ".ofcir_port_ssh // 22" -r > "$PORTFILE" ||
        exit_with_failure "Could not write the SSH port for OFCIR lease $NAME"
    printf '%s\n' "$ip" > "$IPFILE" || exit_with_failure "Could not write the IP for OFCIR lease $NAME"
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

getCIR && exit_with_success
exit_with_failure "Failed to create ci resource: ipi-${NAMESPACE}-${UNIQUE_HASH}-${BUILD_ID}"
