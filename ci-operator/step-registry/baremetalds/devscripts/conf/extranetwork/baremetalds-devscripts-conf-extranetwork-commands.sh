#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

echo "************ baremetalds devscripts conf extra network command ************"

if [[ -n "${EXTRA_NETWORK_CONFIG:-}" ]]; then
  readarray -t config <<< "${EXTRA_NETWORK_CONFIG}"
  for var in "${config[@]}"; do
    if [[ ! -z "${var}" ]]; then
      echo "export ${var}" >> "${SHARED_DIR}/dev-scripts-additional-config"
    fi
  done
fi

read -r -a dns_interfaces <<< "${EXTRA_NETWORK_IGNORE_DNS_INTERFACES:-}"
if [[ -n "${dns_interfaces[*]:-}" ]]; then
  {
    cat <<'EOF'
apiVersion: machineconfiguration.openshift.io/v1
kind: MachineConfig
metadata:
  labels:
    machineconfiguration.openshift.io/role: master
  name: 99-master-extra-network-ignore-dns
spec:
  config:
    ignition:
      version: 3.2.0
    storage:
      files:
EOF
    # Prefer this profile over generated Ethernet profiles while keeping automatic addressing.
    for interface in "${dns_interfaces[@]}"; do
      nm_config=$(base64 -w0 <<EOF
[connection]
id=${interface}-extra-network
type=ethernet
interface-name=${interface}
autoconnect=true
autoconnect-priority=100

[ipv4]
method=auto
ignore-auto-dns=true

[ipv6]
method=auto
ignore-auto-dns=true
EOF
      )
      cat <<EOF
      - path: /etc/NetworkManager/system-connections/${interface}-extra-network.nmconnection
        mode: 0600
        overwrite: true
        contents:
          source: data:text/plain;charset=utf-8;base64,${nm_config}
EOF
    done
  } > "${SHARED_DIR}/manifest_master-extra-network-ignore-dns.yaml"
fi
