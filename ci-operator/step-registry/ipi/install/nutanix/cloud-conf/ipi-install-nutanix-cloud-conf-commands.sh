#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

if test -f "${SHARED_DIR}/proxy-conf.sh"; then
	# shellcheck disable=SC1090
	source "${SHARED_DIR}/proxy-conf.sh"
fi

export KUBECONFIG="${SHARED_DIR}/kubeconfig"

# shellcheck disable=SC1091
source "${SHARED_DIR}/nutanix_context.sh"

NAMESPACE="openshift-cloud-controller-manager"

# 4.12 sets cloud-controller-manager Upgradeable=False until this ConfigMap
# exists (OCPBUGS-7898). The conformance check treats that as a failed operator.
cat >"${SHARED_DIR}/nutanix-cloud-conf.yaml" <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: cloud-conf
  namespace: ${NAMESPACE}
data:
  cloud.conf: |
    {
      "prismCentral": {
        "address": "${NUTANIX_HOST}",
        "port": ${NUTANIX_PORT},
        "credentialRef": {
          "kind": "Secret",
          "name": "nutanix-credentials",
          "namespace": "${NAMESPACE}"
        }
      },
      "topologyDiscovery": {
        "type": "Prism",
        "topologyCategories": null
      },
      "enableCustomLabeling": true
    }
EOF

oc apply -f "${SHARED_DIR}/nutanix-cloud-conf.yaml"

echo "$(date -u --rfc-3339=seconds) - Waiting for cloud-controller-manager to be upgradeable"
for _ in $(seq 1 60); do
	status="$(oc get clusteroperator cloud-controller-manager -o jsonpath='{.status.conditions[?(@.type=="Upgradeable")].status}')"
	echo "Upgradeable=${status}"
	if [[ "${status}" == "True" ]]; then
		exit 0
	fi
	sleep 10
done

oc get clusteroperator cloud-controller-manager -o yaml
exit 1
