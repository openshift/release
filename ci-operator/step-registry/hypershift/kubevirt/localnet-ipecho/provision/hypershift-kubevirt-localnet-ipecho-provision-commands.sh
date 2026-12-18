#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

echo "************ hypershift-kubevirt localnet ip-echo provision ************"

# shellcheck disable=SC1090
source "${SHARED_DIR}/packet-conf.sh"

# Defaults to the ostestbm bridge, which is the guests' own segment and gateway on the
# multinet-localnet topology. Point it at the extra network's gateway (192.168.221.1)
# on secondary-localnet so the echo is reached over the secondary NIC instead of br-ex.
IPECHO_HOST_IP="${IPECHO_HOST_IP:-192.168.111.1}"
IPECHO_PORT="${IPECHO_PORT:-9095}"

# The image the OCP networking tests are written against: it answers with the caller's
# address as the whole body, no path and no trailing newline, which is what an exact
# string comparison against the expected EgressIP needs. It is in the CI mirror list
# (mirror-images/qe-test-images), so it is also available to disconnected lanes.
IPECHO_IMAGE="${IPECHO_IMAGE:-quay.io/openshifttest/ip-echo:1.2.0}"
IPECHO_CONTAINER="ipecho"

# When the guest nodes egress over an 802.1Q VLAN rather than over the untagged
# network, the echo target has to sit on that VLAN too: a tagged frame leaving the node
# is only delivered to a host netdev that carries the same tag. IPECHO_VLAN_ID creates
# that subinterface on whichever bridge holds IPECHO_HOST_IP, and IPECHO_VLAN_CIDR
# gives it an address.
IPECHO_VLAN_ID="${IPECHO_VLAN_ID:-}"
IPECHO_VLAN_CIDR="${IPECHO_VLAN_CIDR:-}"

# Bridge addresses of any further guest-facing networks. The server binds :: so it
# already answers on every host address; what is missing is the firewalld permission,
# and zones are per interface. These addresses are also used to check the echo reports
# its caller correctly, so listing one here widens that check as well.
IPECHO_EXTRA_HOST_IPS="${IPECHO_EXTRA_HOST_IPS:-}"

if [[ -n "${IPECHO_VLAN_ID}" && -z "${IPECHO_VLAN_CIDR}" ]] ||
   [[ -z "${IPECHO_VLAN_ID}" && -n "${IPECHO_VLAN_CIDR}" ]]; then
  echo "ERROR: IPECHO_VLAN_ID and IPECHO_VLAN_CIDR must be set together"
  exit 1
fi

# These values are interpolated into a remote command line below, so reject anything
# that is not an address, a prefix, a port or a space-separated list of those. Without
# this a stray quote in a workflow's env would be remote shell input.
for pair in "IPECHO_PORT=${IPECHO_PORT}" "IPECHO_HOST_IP=${IPECHO_HOST_IP}" \
            "IPECHO_VLAN_ID=${IPECHO_VLAN_ID}" "IPECHO_VLAN_CIDR=${IPECHO_VLAN_CIDR}" \
            "IPECHO_EXTRA_HOST_IPS=${IPECHO_EXTRA_HOST_IPS}"; do
  if [[ ! "${pair#*=}" =~ ^[0-9a-fA-F.:/[:space:]]*$ ]]; then
    echo "ERROR: ${pair%%=*} contains characters that are not allowed here"
    exit 1
  fi
done
if [[ ! "${IPECHO_IMAGE}" =~ ^[0-9a-zA-Z._:/@-]+$ ]]; then
  echo "ERROR: IPECHO_IMAGE is not a plain image reference"
  exit 1
fi

# Everything downstream targets this: the VLAN address when there is one, otherwise the
# plain bridge address, so consumers never need to know which topology is running.
IPECHO_SERVICE_IP="${IPECHO_HOST_IP}"
if [[ -n "${IPECHO_VLAN_ID}" ]]; then
  IPECHO_SERVICE_IP="${IPECHO_VLAN_CIDR%/*}"
fi

# Variables are passed as a remote environment prefix rather than as positional
# arguments, which is the form baremetalds-e2e-ovn-bgp-pre and the metallb steps use.
# An empty positional argument does not survive the round trip - ssh flattens argv into
# one string and the remote shell re-splits it, so "" disappears and every later
# argument shifts down one, which with "set -u" surfaces as an unbound variable from a
# line that looks correct. An empty assignment, VAR='', survives.
ssh "${SSHOPTS[@]}" "root@${IP}" \
  "IPECHO_PORT='${IPECHO_PORT}' \
   IPECHO_HOST_IP='${IPECHO_HOST_IP}' \
   IPECHO_VLAN_ID='${IPECHO_VLAN_ID}' \
   IPECHO_VLAN_CIDR='${IPECHO_VLAN_CIDR}' \
   IPECHO_SERVICE_IP='${IPECHO_SERVICE_IP}' \
   IPECHO_EXTRA_HOST_IPS='${IPECHO_EXTRA_HOST_IPS}' \
   IPECHO_IMAGE='${IPECHO_IMAGE}' \
   IPECHO_CONTAINER='${IPECHO_CONTAINER}'" \
  bash -s << 'EOF'
set -euxo pipefail

# Run the echo as a container, the way the other dev-scripts host services in this
# registry do (baremetalds-e2e-ovn-bgp-pre runs FRR, baremetalds-devscripts-proxy runs
# squid, openshift-qe-egress-ip-bastion-echo-deploy runs its echo). podman is already
# on the host; dev-scripts cannot come up without it.
#
# --replace makes a rerun against a warm host idempotent instead of failing on a name
# collision, and --restart=always covers a crash of the server itself.
#
# --network host rather than -p: a published port cannot work for this step. The DNAT
# that implements -p rewrites the destination into podman's own bridge subnet, and the
# packet then matches the MASQUERADE rule libvirt installs for the guest network in
# POSTROUTING, so it reaches the container sourced from the bridge gateway (10.88.0.1).
# Every caller gets that same body, verifyEgressIPWithIPEcho never matches, and the lane
# reports a broken EgressIP on a healthy cluster. In the host namespace there is no DNAT
# and nothing rewrites the guest's EgressIP. The port is not lost by dropping -p: the
# image's own command is "./echo-ip -p 80 -b ::", so IPECHO_PORT goes to the flag.
podman pull "${IPECHO_IMAGE}"
podman run -d --replace --restart=always \
    --name "${IPECHO_CONTAINER}" \
    --network host \
    "${IPECHO_IMAGE}" \
    ./echo-ip -p "${IPECHO_PORT}" -b ::
podman ps --filter "name=${IPECHO_CONTAINER}"

# The server binds :: in the host namespace, so it answers on every host address. What
# still has to hold is that the address we advertise is actually on this host, and that
# firewalld lets the guests reach the port on that bridge.
IPECHO_BRIDGE="$(ip -o -4 addr show |
    awk -v ip="${IPECHO_HOST_IP}" '{split($4, a, "/"); if (a[1] == ip) {print $2; exit}}')"
if [[ -z "${IPECHO_BRIDGE}" ]]; then
    echo "ERROR: no interface on this host holds ${IPECHO_HOST_IP}"
    echo "       On secondary-localnet this address comes from the libvirt extranet"
    echo "       network, so check EXTRA_NETWORK_CONFIG and that dev-scripts ran."
    ip -o -4 addr show
    exit 1
fi
echo "ipecho address ${IPECHO_HOST_IP} is on ${IPECHO_BRIDGE}"

IPECHO_IFACES="${IPECHO_BRIDGE}"

if [[ -n "${IPECHO_VLAN_ID}" ]]; then
    # Tagged frames only cross the bridge untouched while VLAN filtering is off, which
    # is how libvirt creates NAT network bridges. If something has turned it on, the
    # guests' tagged traffic is dropped at the bridge and the symptom downstream is an
    # unreachable echo server rather than anything pointing back here.
    filtering="$(cat "/sys/class/net/${IPECHO_BRIDGE}/bridge/vlan_filtering" 2>/dev/null || echo 0)"
    if [[ "${filtering}" != "0" ]]; then
        echo "ERROR: ${IPECHO_BRIDGE} has vlan_filtering=${filtering}; tagged frames from the"
        echo "       guests will not reach a VLAN subinterface on this bridge."
        exit 1
    fi

    IPECHO_VLAN_IFACE="${IPECHO_BRIDGE}.${IPECHO_VLAN_ID}"
    if ! ip link show "${IPECHO_VLAN_IFACE}" >/dev/null 2>&1; then
        ip link add link "${IPECHO_BRIDGE}" name "${IPECHO_VLAN_IFACE}" \
            type vlan id "${IPECHO_VLAN_ID}"
    fi
    # Idempotent so a rerun against a warm host does not fail on EEXIST.
    ip addr replace "${IPECHO_VLAN_CIDR}" dev "${IPECHO_VLAN_IFACE}"
    ip link set "${IPECHO_VLAN_IFACE}" up
    ip -o -4 addr show dev "${IPECHO_VLAN_IFACE}"

    IPECHO_IFACES="${IPECHO_IFACES} ${IPECHO_VLAN_IFACE}"
fi

for extra_ip in ${IPECHO_EXTRA_HOST_IPS}; do
    # Nothing is created here - these bridges already exist. They are listed only so
    # the port gets opened in their zone as well.
    extra_bridge="$(ip -o -4 addr show |
        awk -v ip="${extra_ip}" '{split($4, a, "/"); if (a[1] == ip) {print $2; exit}}')"
    if [[ -z "${extra_bridge}" ]]; then
        echo "ERROR: no interface on this host holds ${extra_ip}"
        ip -o -4 addr show
        exit 1
    fi
    echo "additional guest-facing bridge for ${extra_ip}: ${extra_bridge}"
    IPECHO_IFACES="${IPECHO_IFACES} ${extra_bridge}"
done

if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    # libvirt puts each NAT network's bridge in the "libvirt" zone, which permits only
    # DHCP/DNS/SSH/TFTP, so the echo port has to be opened explicitly. A VLAN netdev is
    # created outside NetworkManager and lands in the default zone rather than
    # inheriting the bridge's, so each interface is handled on its own.
    #
    # This loop is load-bearing, not belt-and-braces. Publishing a port used to make
    # podman insert its own ACCEPT rules ahead of firewalld; running in the host
    # namespace means firewalld is the only thing standing between the guests and the
    # port, so a zone missed here is an unreachable echo server.
    for iface in ${IPECHO_IFACES}; do
        zone="$(firewall-cmd --get-zone-of-interface="${iface}" 2>/dev/null || true)"
        if [[ -z "${zone}" || "${zone}" == "no zone" ]]; then
            zone="$(firewall-cmd --get-default-zone)"
        fi
        firewall-cmd --zone="${zone}" --add-port="${IPECHO_PORT}/tcp" || true
        firewall-cmd --zone="${zone}" --list-ports || true
    done
else
    echo "firewalld not running; relying on the host's default filtering"
fi

# Verify the service answers on the address the guests will actually target.
ipecho_ready=false
for i in $(seq 1 30); do
    # --noproxy: these are host-local addresses, and a proxy in the host's environment
    # would answer for the server and make both this check and the one below meaningless.
    if curl -sf -m 5 --noproxy '*' "http://${IPECHO_SERVICE_IP}:${IPECHO_PORT}" >/dev/null 2>&1; then
        ipecho_ready=true
        break
    fi
    echo "Waiting for ipecho server... attempt ${i}/30"
    sleep 2
done

if [[ "${ipecho_ready}" != "true" ]]; then
    echo "ERROR: ipecho server did not become ready"
    podman ps -a --filter "name=${IPECHO_CONTAINER}" || true
    podman logs "${IPECHO_CONTAINER}" 2>&1 | tail -n 20 || true
    exit 1
fi
echo "ipecho server is ready on ${IPECHO_SERVICE_IP}:${IPECHO_PORT}"

# Answering is not the same as answering correctly, and the difference is the whole
# value of this step. Any NAT between the caller and the server collapses every client
# to one address: the server still returns 200, a liveness check still passes, and the
# lane then fails every EgressIP comparison hours later with a body that has nothing to
# do with the guest. Assert the contract instead - the body must be the caller's own
# address - from each guest-facing address on this host, so a rewrite anywhere in the
# path fails here, in the step that owns it.
ipecho_sources=""
for iface in ${IPECHO_IFACES}; do
    addr="$(ip -o -4 addr show dev "${iface}" scope global |
        awk '{split($4, a, "/"); print a[1]; exit}')"
    if [[ -n "${addr}" ]]; then
        ipecho_sources="${ipecho_sources} ${addr}"
    fi
done
if [[ -z "${ipecho_sources// /}" ]]; then
    echo "ERROR: no IPv4 address found on any of: ${IPECHO_IFACES}"
    ip -o -4 addr show
    exit 1
fi

echo "Checking the echo reports the caller's address..."
ipecho_bad=0
for src in ${ipecho_sources}; do
    body="$(curl -s -m 10 --noproxy '*' --interface "${src}" \
        "http://${IPECHO_SERVICE_IP}:${IPECHO_PORT}" 2>/dev/null || true)"
    if [[ "${body}" == "${src}" ]]; then
        echo "  ${src} -> ${body}"
    else
        echo "  ${src} -> '${body}' (expected '${src}')"
        ipecho_bad=$((ipecho_bad + 1))
    fi
done

if [[ "${ipecho_bad}" -gt 0 ]]; then
    echo "ERROR: the echo server does not report its caller's address."
    echo "       ${ipecho_bad} of the addresses above came back wrong, which means a NAT"
    echo "       sits between the guests and the container. EgressIP checks downstream"
    echo "       would compare against that NAT address and fail on a healthy cluster."
    podman ps -a --filter "name=${IPECHO_CONTAINER}" || true
    podman logs "${IPECHO_CONTAINER}" 2>&1 | tail -n 20 || true
    iptables -t nat -S POSTROUTING 2>/dev/null | tail -n 20 || true
    exit 1
fi
EOF

echo "ipecho server deployed successfully"

# Outputs for downstream steps. These carry the VLAN address when there is one, so a
# consumer never has to know which topology the job is running.
echo "${IPECHO_SERVICE_IP}" > "${SHARED_DIR}/ipecho_host_ip"
echo "http://${IPECHO_SERVICE_IP}:${IPECHO_PORT}" > "${SHARED_DIR}/ipecho_url"
if [[ -n "${IPECHO_VLAN_ID}" ]]; then
  echo "${IPECHO_VLAN_ID}" > "${SHARED_DIR}/ipecho_vlan_id"
fi

echo "ipecho_host_ip: ${IPECHO_SERVICE_IP}"
echo "ipecho_url: http://${IPECHO_SERVICE_IP}:${IPECHO_PORT}"
