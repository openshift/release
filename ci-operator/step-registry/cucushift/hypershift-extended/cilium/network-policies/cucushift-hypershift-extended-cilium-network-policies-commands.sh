#!/bin/bash

set -euo pipefail

if [ -f "${SHARED_DIR}/proxy-conf.sh" ] ; then
  source "${SHARED_DIR}/proxy-conf.sh"
fi

set -x

if [[ -f "${SHARED_DIR}/nested_kubeconfig" ]]; then
    export KUBECONFIG="${SHARED_DIR}/nested_kubeconfig"
fi

OCP_VERSION=$(oc get clusterversion version -o jsonpath='{.status.desired.version}' | cut -d. -f1-2)
OCP_MINOR=$(echo "$OCP_VERSION" | cut -d. -f2)
OCP_MAJOR=$(echo "$OCP_VERSION" | cut -d. -f1)
if [[ "$OCP_MAJOR" -eq 4 && "$OCP_MINOR" -le 21 ]]; then
    echo "OCP version ${OCP_VERSION}, skipping NetworkPolicy workarounds"
    exit 0
fi

# One shared deadline for both prerequisite waits below, so the step always
# keeps part of its 35m timeout to apply the policies and report what is
# missing: two independent 30m waits could exhaust the budget and get the step
# killed mid-wait. Each wait is still wrapped in `timeout` with the remaining
# budget, so a hung `oc` call cannot silently burn the deadline.
WAIT_DEADLINE=$(( SECONDS + 25 * 60 ))

# The API server advertises the resource after observing Established=True.
# Query cilium.io/v2 directly to check the resource oc apply needs and bypass
# the local discovery cache.
echo "Waiting for cilium.io/v2 CiliumNetworkPolicy in API discovery..."
REMAINING=$(( WAIT_DEADLINE - SECONDS ))
if ! timeout "${REMAINING}s" bash <<'EOF'
until discovery=$(oc get --raw /apis/cilium.io/v2 2>/dev/null) &&
    [[ ${discovery} =~ \"name\"[[:space:]]*:[[:space:]]*\"ciliumnetworkpolicies\" ]]; do
    sleep 10
done
EOF
then
    echo "ERROR: cilium.io/v2 CiliumNetworkPolicy did not appear in the hosted cluster API discovery before the deadline; cannot apply the NetworkPolicy workarounds" >&2
    exit 1
fi

# Required for OCP 4.22: See https://redhat.atlassian.net/browse/OCPBUGS-85607
oc apply -f - <<'EOF'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: dns-allow-kube-apiserver
  namespace: openshift-dns
spec:
  endpointSelector:
    matchLabels:
      dns.operator.openshift.io/daemonset-dns: default
  egress:
  - toEntities:
    - host
EOF

# Required for OCP 5.1+ on the hosted cluster: the compatibility-requirements
# operator's NetworkPolicy (allow-ingress-to-webhook) only admits pod
# identities, so kube-apiserver calls to its CRD-validating webhook are
# dropped and CRD creation fails with a webhook timeout. On the hosted
# cluster the kube-apiserver reaches the webhook through konnectivity, whose
# agent dials the pod from the node, so allow the host, remote-node and
# kube-apiserver entities. See https://redhat.atlassian.net/browse/OCPBUGS-147916
# (the same workaround is applied on the management cluster by cilium-conf).
# The operator only exists on 5.1+; its namespace may still be missing early
# in the hosted cluster's payload rollout, so wait for it within the shared
# deadline. If it never appears the required policy cannot be applied, so
# fail the step with the unmet prerequisite instead of reporting success.
# Payloads that intentionally omit the operator can skip the policy
# explicitly via ALLOW_MISSING_COMPATIBILITY_REQUIREMENTS_OPERATOR.
if [[ "$OCP_MAJOR" -gt 5 ]] || { [[ "$OCP_MAJOR" -eq 5 ]] && [[ "$OCP_MINOR" -ge 1 ]]; }; then
    if [[ "${ALLOW_MISSING_COMPATIBILITY_REQUIREMENTS_OPERATOR:-false}" == "true" ]]; then
        echo "ALLOW_MISSING_COMPATIBILITY_REQUIREMENTS_OPERATOR=true, skipping the compatibility-requirements webhook CiliumNetworkPolicy"
    else
        echo "Waiting for the openshift-compatibility-requirements-operator namespace..."
        REMAINING=$(( WAIT_DEADLINE - SECONDS ))
        if ! timeout "${REMAINING}s" bash -c "until oc get namespace openshift-compatibility-requirements-operator &>/dev/null; do sleep 10; done"; then
            echo "ERROR: the openshift-compatibility-requirements-operator namespace did not appear before the deadline; cannot apply the compatibility-requirements webhook CiliumNetworkPolicy required on OCP 5.1+. If this payload intentionally omits the operator, set ALLOW_MISSING_COMPATIBILITY_REQUIREMENTS_OPERATOR=true." >&2
            exit 1
        fi
        oc apply -f - <<'EOF'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: allow-kube-apiserver-to-compatibility-webhook
  namespace: openshift-compatibility-requirements-operator
spec:
  endpointSelector:
    matchLabels:
      k8s-app: compatibility-requirements-controllers
  ingress:
  - fromEntities:
    - host
    - remote-node
    - kube-apiserver
    toPorts:
    - ports:
      - port: "9443"
        protocol: TCP
EOF
    fi
fi

echo "Cilium NetworkPolicy workarounds applied successfully"
