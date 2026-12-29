#!/bin/bash
set -euo pipefail

[ -z "${AUX_HOST}" ] && { echo "AUX_HOST is not filled. Failing."; exit 1; }

BASTION_HOST="root@${AUX_HOST}"
AUX_MACHINE="root@$(<"${CLUSTER_PROFILE_DIR}/ove_iso_storage_host")"

SSHOPTS=(-o 'ConnectTimeout=5'
  -o 'StrictHostKeyChecking=no'
  -o 'UserKnownHostsFile=/dev/null'
  -o 'ServerAliveInterval=90'
  -o LogLevel=ERROR
  -i "${CLUSTER_PROFILE_DIR}/ssh-key")

check_services() {
    local rc

    echo "CHECK bastion...."

    if ssh "${SSHOPTS[@]}" "$BASTION_HOST" bash -s -- \
        "$AUX_MACHINE" "${JOB_NAME:-}" <<'BASTION_SCRIPT'

set -euo pipefail

AUX_MACHINE=$1
JOB_NAME=${2:-}

check_containers() {
    local label=$1
    shift

    local container
    local running
    local failed=0

    for container in "$@"; do
        if running=$(podman container inspect \
            --format '{{.State.Running}}' "$container" 2>/dev/null); then

            if [[ "$running" == true ]]; then
                echo "PASS $label/$container: running"
            else
                echo "FAIL $label/$container: not running"
                failed=1
            fi
        else
            echo "FAIL $label/$container: missing or inspection unavailable"
            failed=1
        fi
    done

    return "$failed"
}

echo "PASS bastion: SSH access"

if ! check_containers bastion dhcp dhcp-mgmt nginx bind9 squid-proxy; then
    echo "FAIL: Bastion container validation failed. Skipping AUX checks."
    exit 1
fi

echo "PASS: Bastion validation completed."

if [[ "${JOB_NAME:-}" == *-ove-* ]]; then
    echo "CHECK aux...."
    if ! {
        # Transfer the function definition.
        declare -f check_containers

        cat <<'AUX_SCRIPT'
set -euo pipefail

echo "PASS aux: SSH access"
check_containers aux nginx
AUX_SCRIPT
    } | ssh -T \
        -o ConnectTimeout=5 \
        -o LogLevel=ERROR \
        "$AUX_MACHINE" 'bash -s'
    then
        echo "FAIL: AUX validation failed."
        exit 1
    fi

    echo "PASS: AUX validation completed."
fi

BASTION_SCRIPT
    then
        return 0
    else
        rc=$?
        echo "FAIL bastion: validation failed or incomplete (exit $rc)"
    fi
    return 1
}

if ! check_services; then
    echo "FAIL: Pre-check failed."
    exit 1
fi

echo "PASS: SSH access and all required containers are running."