#!/bin/bash
set -o errexit
set -o nounset
set -o pipefail

install_config="${SHARED_DIR}/install-config.yaml"
yq=$(mktemp /tmp/ovn-conf-yq.XXXXXX)

if ! http_status=$(curl --fail --silent --show-error --location \
  --retry 3 --retry-connrefused --retry-max-time 90 --connect-timeout 10 --max-time 30 \
  --output "${yq}" --write-out '%{http_code}' \
  "https://github.com/mikefarah/yq/releases/download/3.3.0/yq_linux_$(uname -m | sed 's/aarch64/arm64/;s/x86_64/amd64/')") ||
  [[ "${http_status}" != 200 || ! -s "${yq}" ]]; then
  echo "Failed to download a complete yq binary (HTTP status ${http_status})." >&2
  rm -f -- "${yq}"
  exit 1
fi

status=0
chmod u+x "${yq}" &&
  touch "${install_config}" &&
  "${yq}" w -i "${install_config}" 'networking.networkType' OVNKubernetes || status=$?
rm -f -- "${yq}"
if (( status != 0 )); then
  exit "${status}"
fi

if [[ ! -z "${GATEWAY_MODE}" ]]; then
  echo "Overriding OVN gateway mode with \"${GATEWAY_MODE}\""
  cat >> "${SHARED_DIR}/manifest_cluster-network-00-gateway-mode.yaml" << EOF
apiVersion: v1
kind: ConfigMap
metadata:
    name: gateway-mode-config
    namespace: openshift-network-operator
data:
    mode: "${GATEWAY_MODE}"
immutable: true
EOF
  echo "manifest_cluster-network-00-gateway-mode.yaml"
  echo "---------------------------------------------"
  cat ${SHARED_DIR}/manifest_cluster-network-00-gateway-mode.yaml
fi
