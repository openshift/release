#!/bin/bash
set -euo pipefail

export KUBECONFIG="${SHARED_DIR}/kubeconfig"
cluster_name=$(printf '%s' "${PROW_JOB_ID:?}" | sha256sum | cut -c1-20)
namespace=clusters
vip=192.168.111.50

if ! oc get services -A -o json | jq -e --arg vip "${vip}" '
    all(.items[].status.loadBalancer.ingress[]?; .ip != $vip)
' >/dev/null; then
    echo "Could not confirm that MetalLB address ${vip} is unassigned." >&2
    exit 1
fi

# Carve the last address out of the existing pool on the OFCIR-leased management
# cluster. Refuse to reserve it if the pool definition changed.
oc -n metallb-system patch ipaddresspool metallb --type=json -p '[
  {"op":"test","path":"/spec/addresses","value":["192.168.111.30-192.168.111.50"]},
  {"op":"replace","path":"/spec/addresses","value":["192.168.111.30-192.168.111.49"]}
]'

oc create -f - <<EOF
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: deterministic-kubevirt-kas-ip
  namespace: metallb-system
spec:
  autoAssign: false
  addresses:
  - ${vip}/32
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata:
  name: deterministic-kubevirt-kas-ip
  namespace: metallb-system
spec:
  ipAddressPools:
  - deterministic-kubevirt-kas-ip
EOF

printf '%s\n' "${cluster_name}" > "${SHARED_DIR}/cluster-name"
printf '%s\n' "${vip}" > "${SHARED_DIR}/kubevirt_deterministic_lb_ip"
oc create namespace "${namespace}" --dry-run=client -o yaml | oc apply -f -
oc -n openshift-ingress-operator patch ingresscontroller default --type=merge \
    -p '{"spec":{"routeAdmission":{"wildcardPolicy":"WildcardsAllowed"}}}'

# KubeVirt's Ingress publishing mode uses a LoadBalancer for the API when
# ExternalDNS is disabled. Use non-overlapping CIDRs as in bare-metal conformance.
/hypershift/bin/hypershift create cluster kubevirt \
    --name="${cluster_name}" --namespace="${namespace}" \
    --node-pool-replicas=2 --memory=16Gi --cores=4 --root-volume-size=64 \
    --network-type=OVNKubernetes --service-cidr=172.32.0.0/16 --cluster-cidr=10.136.0.0/14 \
    --release-image="${RELEASE_IMAGE_LATEST}" --control-plane-operator-image="${CONTROL_PLANE_OPERATOR_IMAGE}" \
    --pull-secret=/etc/ci-pull-credentials/.dockerconfigjson --generate-ssh --etcd-storage-class=lvms-vg1 \
    --service-publishing-strategy=Ingress --kas-service-annotations="metallb.io/loadBalancerIPs=${vip}" \
    --labels="hypershift.openshift.io/e2e-run=${cluster_name}" --labels=hypershift.openshift.io/e2e-jira=CNTRLPLANE-5201 \
    --annotations="hypershift.openshift.io/prow-job-id=${PROW_JOB_ID}"

oc -n "${namespace}" wait "hostedcluster/${cluster_name}" --for=condition=DeterministicLBIPSupported=True --timeout=10m
oc -n "${namespace}" wait "hostedcluster/${cluster_name}" --for=condition=Available=True --timeout=30m
oc -n "${namespace}-${cluster_name}" wait service/kube-apiserver --timeout=5m \
    --for="jsonpath={.status.loadBalancer.ingress[0].ip}=${vip}"
/hypershift/bin/hypershift create kubeconfig --name="${cluster_name}" --namespace="${namespace}" > "${SHARED_DIR}/nested_kubeconfig"
