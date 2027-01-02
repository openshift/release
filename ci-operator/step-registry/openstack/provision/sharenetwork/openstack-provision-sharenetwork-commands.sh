#!/usr/bin/env bash

set -euo pipefail

if [[ "${TEST_CSI_DRIVER_MANIFEST:-}" != *manila* ]]; then
    echo 'Not running Manila tests, skipping share network creation'
    exit 0
fi

export OS_CLIENT_CONFIG_FILE="${SHARED_DIR}/clouds.yaml"

# The installer image includes openstackclient but not the Manila CLI plugin.
python3 -m venv /tmp/manila-client
/tmp/manila-client/bin/pip install python-openstackclient python-manilaclient
export PATH="/tmp/manila-client/bin:${PATH}"

# The test StorageClass uses the default share type. DHSS=false backends do not
# accept a share network and must retain the existing StorageClass behaviour.
dhss=$(openstack share type show default -f json | jq -er '.required_extra_specs.driver_handles_share_servers | tostring | ascii_downcase')
case "${dhss}" in
    false) exit 0 ;;
    true) ;;
    *) echo "Unexpected driver_handles_share_servers value: ${dhss}" >&2; exit 1 ;;
esac

if [[ -n "${MANILA_KUBECONFIG_FILE:-}" ]]; then
    export KUBECONFIG="${SHARED_DIR}/${MANILA_KUBECONFIG_FILE}"
    if [[ ! -s "${KUBECONFIG}" ]]; then
        echo "Missing or empty kubeconfig for Manila tests: ${MANILA_KUBECONFIG_FILE}" >&2
        exit 1
    fi
fi

# Discover the network from a worker in the cluster running the tests. In nested
# HyperShift jobs the shared installer metadata describes the management cluster,
# so it cannot be used to find the guest's machine subnet.
node=$(oc get nodes -l node-role.kubernetes.io/worker -o json | jq -er '.items[0]')
server_id=$(jq -er '.spec.providerID | select(startswith("openstack://")) | split("/") | last | select(length > 0)' <<< "${node}")
node_ips=$(jq -c '[.status.addresses[] | select(.type == "InternalIP") | .address]' <<< "${node}")
subnets=$(openstack port list --server "${server_id}" -f json | jq -c --argjson ips "${node_ips}" '
    [.[]."Fixed IP Addresses"[] | select(.ip_address as $ip | $ips | index($ip)) | .subnet_id] | unique')
# Fail rather than silently selecting an unrelated interface on multihomed or
# dual-stack nodes. Manila's IPv4 client network is sufficient for these jobs.
subnet_ids=$(jq -r '.[]' <<< "${subnets}")
client_subnets=()
for subnet_id in ${subnet_ids}; do
    subnet=$(openstack subnet show "${subnet_id}" -f json)
    if [[ $(jq -r '.ip_version' <<< "${subnet}") == 4 ]]; then
        client_subnets+=("${subnet}")
    fi
done
if [[ ${#client_subnets[@]} != 1 ]]; then
    echo 'Expected exactly one IPv4 worker InternalIP subnet for Manila' >&2
    exit 1
fi
subnet_id=$(jq -er '.id' <<< "${client_subnets[0]}")
network_id=$(jq -er '.network_id' <<< "${client_subnets[0]}")
if [[ $(openstack network show "${network_id}" -f json | jq -r '."router:external"') != false ]]; then
    echo 'Refusing to create a Manila share network on an external network' >&2
    exit 1
fi

# Keep a separate ownership marker so teardown never deletes a configured,
# pre-existing share network. Write it immediately after creation, before any
# subsequent steps can fail.
printf '%s\n' "${subnet_id}" > "${SHARED_DIR}/MANILA_SHARE_SUBNET_ID"
openstack share network create --name "$(<"${SHARED_DIR}/CLUSTER_NAME")-manila" \
    --neutron-net-id "${network_id}" --neutron-subnet-id "${subnet_id}" \
    -f value -c id > "${SHARED_DIR}/MANILA_CREATED_SHARE_NETWORK_ID"
cp "${SHARED_DIR}/MANILA_CREATED_SHARE_NETWORK_ID" "${SHARED_DIR}/OPENSTACK_SHARE_NETWORK_ID"
