#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail


source "${SHARED_DIR}/packet-conf.sh"
proxy_port=8213
if [[ -f "${SHARED_DIR}/proxy-conf.sh" ]]; then
    proxy_port="$(awk -F= '/^export PROXYPORT=/{print $2}' "${SHARED_DIR}/proxy-conf.sh")"
    proxy_port="${proxy_port:-8213}"
fi
[[ "${proxy_port}" =~ ^[0-9]+$ ]] || { echo "Invalid OFCIR proxy port" >&2; exit 1; }
scp "${SSHOPTS[@]}" "${SHARED_DIR}/nested_kubeconfig" "root@${IP}:nested_kubeconfig"

# shellcheck disable=SC2087
ssh "${SSHOPTS[@]}" "root@${IP}" bash - << 'EOF' |& sed -e 's/.*auths.*/*** PULL_SECRET ***/g'
API_SERVER=$(yq -r '.clusters[0].cluster.server' nested_kubeconfig | sed -E 's#^https?://([^:/]+).*#\1#')
[[ -n "${API_SERVER}" ]] || { echo "Guest API server URL is missing" >&2; exit 1; }
sed -i "1 s|$| $API_SERVER|" $HOME/squid.conf

sudo setenforce 0
sudo podman stop -t 120 external-squid
sudo podman run -d --rm \
     --net host \
     --volume $HOME/squid.conf:/etc/squid/squid.conf \
     --name external-squid \
     --dns 127.0.0.1 \
     quay.io/openshifttest/squid-proxy:multiarch

# Wait for the squid proxy to actually accept connections before handing the
# proxied kubeconfig to the next step: podman run -d returns as soon as the
# container is created, before squid is listening on the port, which made the
# first API call of the following step fail with "connection refused".
for i in $(seq 30); do
    if (echo > /dev/tcp/127.0.0.1/8213) 2>/dev/null; then
        echo "squid is accepting connections"
        break
    fi
    if [[ "$i" == "30" ]]; then
        echo "squid did not start listening on 8213 within 60s"
        exit 1
    fi
    sleep 2
done

EOF

echo "Adding proxy-url in kubeconfig"
sed -i "/- cluster/ a\    proxy-url: http://${IP}:${proxy_port}/" "${SHARED_DIR}"/nested_kubeconfig
if [[ -f "${SHARED_DIR}/ofcir-role" ]]; then
    role="$(<"${SHARED_DIR}/ofcir-role")"
    if [[ "${role}" == source || "${role}" == target ]]; then
        cp "${SHARED_DIR}/nested_kubeconfig" "${SHARED_DIR}/nested_kubeconfig_${role}"
    fi
fi
