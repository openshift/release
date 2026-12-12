#!/bin/bash

set -o nounset
set -o pipefail

echo "************ hypershift-kubevirt localnet ip-echo deprovision ************"

if [[ ! -f "${SHARED_DIR}/ipecho_url" ]]; then
  echo "No ${SHARED_DIR}/ipecho_url; the provision step did not run. Nothing to do."
  exit 0
fi

if [[ ! -f "${SHARED_DIR}/packet-conf.sh" ]]; then
  echo "No packet-conf.sh; the provisioning host is already gone. Nothing to do."
  exit 0
fi

# shellcheck disable=SC1090
source "${SHARED_DIR}/packet-conf.sh"

# Written by the provision step only when the echo target was moved onto a VLAN. The
# provisioning host outlives the cluster, so a leftover subinterface would collide with
# the next job that asks for the same tag.
IPECHO_VLAN_ID=""
if [[ -f "${SHARED_DIR}/ipecho_vlan_id" ]]; then
  IPECHO_VLAN_ID="$(cat "${SHARED_DIR}/ipecho_vlan_id")"
fi

# Passed as an environment prefix, not as a positional argument: ssh flattens argv into
# one string and the remote shell re-splits it, so an empty "" argument disappears and
# shifts everything after it. An empty assignment survives.
ssh "${SSHOPTS[@]}" "root@${IP}" \
  "IPECHO_VLAN_ID='${IPECHO_VLAN_ID}' IPECHO_CONTAINER='ipecho'" bash -s << 'EOF' || true
# Logs first: this runs before the dump step in the deprovision chain, and the
# container is the only place the echo's view of the test traffic exists.
podman logs "${IPECHO_CONTAINER}" 2>&1 | tail -n 50 || true
podman rm -f "${IPECHO_CONTAINER}" || true

if [[ -n "${IPECHO_VLAN_ID}" ]]; then
    # A VLAN link renders as "<parent>.<id>@<parent>", so the tag alone is enough to
    # find it without rediscovering which bridge it was built on.
    for iface in $(ip -o link show |
        awk -F': ' -v tag=".${IPECHO_VLAN_ID}@" 'index($2, tag) {split($2, a, "@"); print a[1]}'); do
        echo "removing VLAN subinterface ${iface}"
        ip link del "${iface}" || true
    done
fi

echo "ipecho server cleaned up"
EOF

echo "ipecho deprovision complete"
