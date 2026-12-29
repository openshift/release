#!/usr/bin/env bash

set -Eeuo pipefail

function wait_for_network() {
    # Wait up to 2 minutes for the network to be ready
    for _ in $(seq 1 12); do
        NETWORK_ATTACHMENT_DEFINITIONS=$(oc get network-attachment-definitions "${ADDITIONAL_NETWORK}" -n "${IPV6_NAMESPACE}" -o jsonpath='{.metadata.name}' || true)
        if [ "${NETWORK_ATTACHMENT_DEFINITIONS}" == "${ADDITIONAL_NETWORK}" ]; then
            FOUND_NAD=1
            break
        fi
        echo "Waiting for network ${ADDITIONAL_NETWORK} to be attached"
        sleep 10
    done

    if [ -n "${FOUND_NAD:-}" ] ; then
        echo "Network ${ADDITIONAL_NETWORK} is attached"
    else
        echo "Network ${ADDITIONAL_NETWORK} is not attached after two minutes"
        oc get network-attachment-definitions "${ADDITIONAL_NETWORK}" -n "${IPV6_NAMESPACE}" -o jsonpath='{.metadata.name}'
        exit 1
    fi
}

function check_pod_status() {
    if oc wait -n "${IPV6_NAMESPACE}" --for=condition=Ready "pod/${IPV6_POD}" --timeout=300s; then
        echo "Pod ${IPV6_POD} has successfully been deployed"
        return 0
    fi

    echo "Pod ${IPV6_POD} did not successfully deploy"
    oc get pod -n "${IPV6_NAMESPACE}" "${IPV6_POD}" -o yaml
    oc describe pod -n "${IPV6_NAMESPACE}" "${IPV6_POD}"
    oc logs -n "${IPV6_NAMESPACE}" "${IPV6_POD}"
    return 1
}

function get_additional_port_id() {
    local worker_name="$1"
    local port_ids
    port_ids=$(openstack port list --network "${ADDITIONAL_NETWORK}" \
        --name "${worker_name}-1" -c ID -f value) || return
    if [[ -z "${port_ids}" || "${port_ids}" == *$'\n'* ]]; then
        echo "Expected exactly one additional port for worker ${worker_name} on network ${ADDITIONAL_NETWORK}" >&2
        return 1
    fi
    printf '%s\n' "${port_ids}"
}

# For disconnected or otherwise unreachable environments, we want to
# have steps use an HTTP(S) proxy to reach the API server. This proxy
# configuration file should export HTTP_PROXY, HTTPS_PROXY, and NO_PROXY
# environment variables, as well as their lowercase equivalents (note
# that libcurl doesn't recognize the uppercase variables).
if test -f "${SHARED_DIR}/proxy-conf.sh"
then
	# shellcheck disable=SC1090
	source "${SHARED_DIR}/proxy-conf.sh"
fi

export OS_CLIENT_CONFIG_FILE="${SHARED_DIR}/clouds.yaml"

IPV6_NAMESPACE="ipv6-slaac"
oc new-project "${IPV6_NAMESPACE}"
echo "Created ${IPV6_NAMESPACE} Namespace"

WORKERS=$(oc get nodes --selector=node-role.kubernetes.io/worker -o custom-columns=NAME:.metadata.name --no-headers)
# We just need access to one node to identify the interface name to use
FIRST_WORKER_NODE=$(echo ${WORKERS}| cut -f 1 -d " ")
FIRST_WORKER_ADDITIONAL_PORT=$(get_additional_port_id "${FIRST_WORKER_NODE}")
FIXED_IPS=$(openstack port show "${FIRST_WORKER_ADDITIONAL_PORT}" -c fixed_ips -f json)
IP_ADDRESS=$(echo -e ${FIXED_IPS} | jq  -rM .fixed_ips[0].ip_address)
INTERFACE_NAME=$(oc debug node/${FIRST_WORKER_NODE} -- ip a |grep ${IP_ADDRESS} | awk '{print $9}')

cat <<EOF > "${SHARED_DIR}/additionalnetwork-ipv6.yaml"
spec:
  additionalNetworks:
  - name: ${ADDITIONAL_NETWORK}
    namespace: ${IPV6_NAMESPACE}
    rawCNIConfig: '{ "cniVersion": "0.3.1", "name": "${ADDITIONAL_NETWORK}", "type": "macvlan", "master": "${INTERFACE_NAME}"}'
    type: Raw
EOF

oc patch network.operator cluster --patch "$(cat "${SHARED_DIR}/additionalnetwork-ipv6.yaml")" --type=merge
wait_for_network

for i in $(seq 1 2); do
    WORKER_NAME=$(echo $WORKERS | cut -f $i -d " ")
    PORT_ID=$(get_additional_port_id "${WORKER_NAME}")
    openstack port set --no-security-group --disable-port-security "${PORT_ID}"

    echo $WORKER_NAME
    IPV6_POD=$(
    oc create -f - -o jsonpath='{.metadata.name}' <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: pod-$i
  namespace: ${IPV6_NAMESPACE}
  annotations:
    k8s.v1.cni.cncf.io/networks: ${ADDITIONAL_NETWORK}
spec:
  nodeName: ${WORKER_NAME}
  securityContext:
    runAsNonRoot: true
    seccompProfile:
      type: RuntimeDefault
  containers:
  - image: quay.io/kuryr/demo
    readinessProbe:
      httpGet:
        path: /
        port: 8080
      initialDelaySeconds: 5
      periodSeconds: 10
    securityContext:
      allowPrivilegeEscalation: false
      capabilities:
        drop:
        - ALL
    imagePullPolicy: Always
    name: demo
EOF
)
    echo "Created ipv6 Pod ${IPV6_POD}"
    check_pod_status
done

POD1_IPV6_ADDRESS=""
for _ in $(seq 1 12); do
    # Choose the first IPv6 address in non-transient states
    if POD1_ADDRESSES=$(oc exec -n "${IPV6_NAMESPACE}" pod-1 -- \
        ip -6 addr show dev net1 scope global); then
        POD1_IPV6_ADDRESS=$(awk '
            $1 == "inet6" && $0 !~ /[[:space:]](tentative|dadfailed)([[:space:]]|$)/ {
                sub(/\/.*/, "", $2)
                print $2
                exit
            }
        ' <<< "${POD1_ADDRESSES}")
        [[ -n "${POD1_IPV6_ADDRESS}" ]] && break
    fi
    echo "Waiting for IPv6 address on Pod pod-1"
    sleep 10
done

FAILED=true
if [[ -z "${POD1_IPV6_ADDRESS}" ]]; then
    echo "IPv6 address not found for Pod pod-1 after two minutes"
    echo "POD addresses:"
    echo "${POD1_ADDRESSES:-}"
    echo "Pod Info:"
    oc get pod -n "${IPV6_NAMESPACE}" pod-1 -o yaml || true
    oc describe pod -n "${IPV6_NAMESPACE}" pod-1 || true
else
    for i in $(seq 1 10); do
        echo "Attempting to connect to '${POD1_IPV6_ADDRESS}' #$i ..."

        # Verify the exit code and curl output.
        if CONNECTION_OUTPUT=$(oc exec -n "${IPV6_NAMESPACE}" pod-2 -- \
            curl --fail -v -g --max-time 30 "http://[${POD1_IPV6_ADDRESS}]:8080/") &&
            [[ "${CONNECTION_OUTPUT}" == *HELLO* ]]; then
            echo "Successfully connected from Pod-2 to Pod-1"
            FAILED=false
            break
        fi
        printf 'Unable to connect from Pod-2 to Pod-1; response body: %s\n' \
            "${CONNECTION_OUTPUT}"

        sleep 5
    done
fi

echo "Cleaning ${IPV6_NAMESPACE} namespace"
oc delete namespace "${IPV6_NAMESPACE}"

echo "Removing additionalNetworks from network.operator"
oc patch network.operator cluster --patch '{"spec":{"additionalNetworks": []}}' --type=merge

if [[ ${FAILED} == "true" ]]; then
    exit 99
fi

echo "Successfully ran IPv6 test as additional network"
