#!/bin/bash
set -euo pipefail

export KUBECONFIG="${SHARED_DIR}/kubeconfig"
vip=$(<"${SHARED_DIR}/agent_deterministic_lb_ip")
: "${vip:?expected the reserved MetalLB VIP}"
cluster_name=$(printf '%s' "${PROW_JOB_ID:?}" | sha256sum | cut -c1-20)
namespace=agent-deterministic-lb
base_domain=$(oc get dns/cluster -o jsonpath='{.spec.baseDomain}')
: "${base_domain:?expected the management cluster DNS domain}"
work_dir=$(mktemp -d)
trap 'rm -rf -- "${work_dir}"' EXIT
trap 'exit 1' TERM INT

oc extract secret/pull-secret -n openshift-config --to="${work_dir}"
# Prefer ImageDigestMirrorSet mirrors, then append any distinct legacy mirrors.
oc get imagedigestmirrorsets,imagecontentsourcepolicies -o json | jq '
  [.items[] | select(.kind == "ImageDigestMirrorSet") | .spec.imageDigestMirrors[]] +
  [.items[] | select(.kind == "ImageContentSourcePolicy") | .spec.repositoryDigestMirrors[]] |
  map(select((.mirrors // []) | length > 0)) |
  group_by(.source) | map({
    source: .[0].source,
    mirrors: (reduce .[].mirrors[] as $mirror ([];
      if index($mirror) == null then . + [$mirror] else . end))
  })
' > "${work_dir}/mirror-config.json"

# The test exercises the management MetalLB service for the guest API.
/hypershift/bin/hypershift create cluster agent \
    --name="${cluster_name}" --namespace="${namespace}" --agent-namespace="${AGENT_NAMESPACE}" \
    --base-domain="${base_domain}" --node-pool-replicas=0 \
    --release-image="${RELEASE_IMAGE_LATEST}" --control-plane-operator-image="${CONTROL_PLANE_OPERATOR_IMAGE}" \
    --pull-secret="${work_dir}/.dockerconfigjson" --ssh-key="${SHARED_DIR}/id_rsa.pub" \
    --image-content-sources="${work_dir}/mirror-config.json" \
    --labels="hypershift.openshift.io/e2e-run=${cluster_name}" --labels=hypershift.openshift.io/e2e-jira=CNTRLPLANE-5198 \
    --annotations="hypershift.openshift.io/prow-job-id=${PROW_JOB_ID}" \
    --disable-cluster-capabilities=Ingress,Console \
    --service-publishing-strategy=LoadBalancer \
    --kas-load-balancer-class=metallb.io/metallb \
    --kas-service-annotations="metallb.io/loadBalancerIPs=${vip}"

oc -n "${namespace}" label nodepool/"${cluster_name}" \
    "hypershift.openshift.io/e2e-run=${cluster_name}" hypershift.openshift.io/e2e-jira=CNTRLPLANE-5198
printf '%s\n' "${cluster_name}" > "${SHARED_DIR}/cluster-name"

oc -n "${namespace}" wait hostedcluster/"${cluster_name}" \
    --for=condition=DeterministicLBIPSupported=True --timeout=10m
oc -n "${namespace}" wait hostedcluster/"${cluster_name}" --for=condition=Available=True --timeout=25m
oc -n "${namespace}-${cluster_name}" wait service/kube-apiserver --timeout=5m \
    --for="jsonpath={.status.loadBalancer.ingress[0].ip}=${vip}"
/hypershift/bin/hypershift create kubeconfig --name="${cluster_name}" --namespace="${namespace}" > "${SHARED_DIR}/nested_kubeconfig"
