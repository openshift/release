#!/usr/bin/env bash

set -euo pipefail

# Never delete the provider default or an explicitly configured share network.
if [[ ! -s "${SHARED_DIR}/MANILA_CREATED_SHARE_NETWORK_ID" ]]; then
    exit 0
fi

export OS_CLIENT_CONFIG_FILE="${SHARED_DIR}/clouds.yaml"

# The installer image includes openstackclient but not the Manila CLI plugin.
python3 -m venv /tmp/manila-client
/tmp/manila-client/bin/pip install python-openstackclient python-manilaclient
export PATH="/tmp/manila-client/bin:${PATH}"
share_network_id=$(<"${SHARED_DIR}/MANILA_CREATED_SHARE_NETWORK_ID")
subnet_id=$(<"${SHARED_DIR}/MANILA_SHARE_SUBNET_ID")

# Tests normally remove their shares, but failed tests can leave resources which
# would prevent share-network deletion and subsequently block cluster teardown.
share_ids=$(openstack share list --share-network "${share_network_id}" -f value -c ID)
for share_id in ${share_ids}; do
    snapshot_ids=$(openstack share snapshot list --share "${share_id}" -f value -c ID)
    for snapshot_id in ${snapshot_ids}; do
        openstack share snapshot delete --wait "${snapshot_id}"
    done
    openstack share delete --wait "${share_id}"
done

# Record Manila client ports before requesting asynchronous server deletion.
# The generic driver attaches ports to service VMs in its service project, so
# Nova can change their owner from manila to compute:nova. Other drivers retain
# a manila:* owner. Do not wait for the cluster's own compute or router ports.
project_id=$(openstack subnet show "${subnet_id}" -f value -c project_id)
port_ids=$(openstack port list --fixed-ip "subnet=${subnet_id}" -f value -c ID)
manila_ports=()
for port_id in ${port_ids}; do
    port=$(openstack port show "${port_id}" -f json)
    if jq -e --arg project "${project_id}" '
        (.device_owner | startswith("manila")) or
        ((.device_owner | startswith("compute:")) and .project_id != $project)
    ' <<< "${port}" > /dev/null; then
        manila_ports+=("${port_id}")
    fi
done

# Deleting the share network also asks Manila to delete its unused share servers;
# no administrator-only share-server API calls are needed.
openstack share network delete --wait "${share_network_id}"

# The share-network record can disappear before its servers and Neutron ports.
# Wait for their client ports before allowing the cluster subnet to be deleted.
for ((attempt=0; attempt<60; attempt++)); do
    ports=$(openstack port list --fixed-ip "subnet=${subnet_id}" -f value -c ID)
    remaining=false
    for port_id in "${manila_ports[@]}"; do
        if grep -Fxq "${port_id}" <<< "${ports}"; then
            remaining=true
        fi
    done
    if ! ${remaining}; then
        exit 0
    fi
    sleep 10
done
echo 'Timed out waiting for Manila client ports to be deleted' >&2
exit 1
