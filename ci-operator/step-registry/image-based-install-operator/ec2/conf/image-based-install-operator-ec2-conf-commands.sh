#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

echo "************ image based install operator ec2 conf command ************"

SSH_KEY_FILE="${CLUSTER_PROFILE_DIR}/ssh-privatekey"
IP="$(<"${SHARED_DIR}/public_address")"
HOST_USER="$(<"${SHARED_DIR}/ssh_user")"

# Our UID is randomly generated and must be in /etc/passwd to be able to SSH.
if ! whoami &> /dev/null; then
    if [[ -w /etc/passwd ]]; then
        echo "${USER_NAME:-default}:x:$(id -u):0:${USER_NAME:-default} user:${HOME}:/sbin/nologin" >> "/etc/passwd"
    else
        echo "/etc/passwd is not writeable, and user matching this uid is not found."
    fi
fi

SSHOPTS=(-o 'ConnectTimeout=5'
  -o 'StrictHostKeyChecking=no'
  -o 'UserKnownHostsFile=/dev/null'
  -o 'ServerAliveInterval=90'
  -o LogLevel=ERROR
  -i "${SSH_KEY_FILE}")

# The dev-scripts and IBIO steps log in as root. The EC2 host only accepts
# the cloud user, so give root the same authorized key and enable the repo
# dev-scripts needs on RHEL.
ssh "${SSHOPTS[@]}" "${HOST_USER}@${IP}" sudo bash -s -- "${HOST_USER}" << "EOF"
set -xeuo pipefail

HOST_USER="$1"

install -d -m 0700 -o root -g root /root/.ssh
install -m 0600 -o root -g root "/home/${HOST_USER}/.ssh/authorized_keys" /root/.ssh/authorized_keys
restorecon -R /root/.ssh || true

echo "PermitRootLogin prohibit-password" > /etc/ssh/sshd_config.d/00-ci-root-login.conf
systemctl reload sshd

# dev-scripts only enables CodeReady Builder on RHEL through
# subscription-manager. This host gets its packages from RHUI instead.
source /etc/os-release
if [[ "${ID}" == "rhel" ]]; then
    # dev-scripts upgrades every package before it installs its own. An upgrade
    # of the RHUI client replaces the repo file and disables the repo again,
    # so upgrade the client first.
    dnf -y upgrade 'rh-amazon-rhui-client*' || echo "Could not upgrade the RHUI client"

    CRB_REPO="$(dnf repolist --all | awk '$1 ~ /^codeready-builder-.*-rhui-rpms$/ {print $1}')"
    if [[ -n "${CRB_REPO}" ]]; then
        dnf config-manager --set-enabled "${CRB_REPO}"
        dnf repolist --enabled
    else
        echo "No RHUI CodeReady Builder repo found, dev-scripts may fail to install its packages"
    fi
fi
EOF

echo "${IP}" > "${SHARED_DIR}/server-ip"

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

    SSHOPTS=( -o Port=\$PORT -o 'ConnectTimeout=5' -o 'StrictHostKeyChecking=no' -o 'UserKnownHostsFile=/dev/null' -o 'ServerAliveInterval=90' -o LogLevel=ERROR -i "\${CLUSTER_PROFILE_DIR}/ssh-privatekey")

    # Checkout server
    for x in \$(seq 10) ; do
        test "\${x}" -eq 10 && exit 1
        ssh "\${SSHOPTS[@]}" "root@\${IP}" hostname && break
        sleep 10
    done
EOF

# shellcheck source=/dev/null
source "${SHARED_DIR}/packet-conf.sh"

ssh "${SSHOPTS[@]}" "root@${IP}" cat /etc/os-release
