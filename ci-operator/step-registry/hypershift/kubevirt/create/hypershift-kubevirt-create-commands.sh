#!/bin/bash

set -exuo pipefail

HCP_CLI="/usr/bin/hcp"

MCE=${MCE_VERSION:-""}
CLUSTER_NAME=$(echo -n "${PROW_JOB_ID}"|sha256sum|cut -c-20)
if [[ -n ${MCE} ]] ; then
    CLUSTER_NAMESPACE_PREFIX=local-cluster
else
    CLUSTER_NAMESPACE_PREFIX=clusters
fi
CONTROL_PLANE_NAMESPACE="${CLUSTER_NAMESPACE_PREFIX}-${CLUSTER_NAME}"

if [ -f "${SHARED_DIR}/proxy-conf.sh" ] ; then
    # Disable xtrace: proxy-conf.sh may export HTTP_PROXY with embedded credentials.
    set +x
    # shellcheck source=/dev/null
    source "${SHARED_DIR}/proxy-conf.sh"
    set -x
fi

work_dir="$(mktemp -d)"
trap 'rm -rf -- "${work_dir}"' EXIT
yq_bin="${work_dir}/yq"
yq_arch="$(uname -m | sed 's/aarch64/arm64/;s/x86_64/amd64/')"
curl --fail --location "https://github.com/mikefarah/yq/releases/download/v4.31.2/yq_linux_${yq_arch}" -o "${yq_bin}"
chmod +x "${yq_bin}"

stable_dns="${KUBEVIRT_CROSS_CLUSTER_STABLE_DNS:-false}"
if [[ "${stable_dns}" == "true" ]]; then
  if [[ "$(<"${SHARED_DIR}/ofcir-role")" != source ]]; then
    echo "The source management cluster must be active" >&2
    exit 1
  fi
  export KUBECONFIG="${SHARED_DIR}/kubeconfig"
  # The rendered manifest includes the pull and SSH Secrets.
  umask 077
fi

if [[ -n ${MCE} ]] ; then
  arch=$(arch)
  if [ "$arch" == "x86_64" ]; then
    downURL=$(oc get ConsoleCLIDownload hcp-cli-download -o=jsonpath='{.spec.links[?(@.text=="Download hcp CLI for Linux for x86_64")].href}') && curl -k --output "/tmp/hcp.tar.gz" "${downURL}"
    cd /tmp && tar -xvf "/tmp/hcp.tar.gz"
    chmod +x "/tmp/hcp"
    HCP_CLI="/tmp/hcp"
    cd -
  fi
fi

if [[ ! -f $HCP_CLI ]]; then
  # we have to fall back to hypershift in cases where the new hcp cli isn't available yet
  HCP_CLI="/usr/bin/hypershift"
fi
echo "Using $HCP_CLI for cli"

RUN_HOSTEDCLUSTER_CREATION="${RUN_EXTERNAL_INFRA_TEST:-$RUN_HOSTEDCLUSTER_CREATION}"

if [ "${RUN_HOSTEDCLUSTER_CREATION}" != "true" ]
then
  echo "Creation of a kubevirt hosted cluster has been skipped."
  exit 0
fi

nodepool_release_skew=false
if [[ -n "${MCE}" && -n "${HOSTEDCLUSTER_RELEASE_IMAGE_LATEST}" &&
      -n "${NODEPOOL_RELEASE_IMAGE_LATEST}" &&
      "${HOSTEDCLUSTER_RELEASE_IMAGE_LATEST}" != "${NODEPOOL_RELEASE_IMAGE_LATEST}" ]]; then
  nodepool_release_skew=true
fi

read -r -a kubevirt_args <<< "${EXTRA_ARGS//$'\n'/ }"

if [ -n "${KUBEVIRT_CSI_INFRA}" ]
then
  kubevirt_args+=("--infra-storage-class-mapping=${KUBEVIRT_CSI_INFRA}/${KUBEVIRT_CSI_INFRA}")
fi

if [ "$(oc get infrastructure cluster -o=jsonpath='{.status.platformStatus.type}')" == "AWS" ]; then
  if [ -z "$ETCD_STORAGE_CLASS" ]; then
    echo "AWS infra detected. Setting --etcd-storage-class"
    ETCD_STORAGE_CLASS="gp3-csi"
  fi
fi

if [ -n "${ETCD_STORAGE_CLASS}" ]
then
  kubevirt_args+=("--etcd-storage-class=${ETCD_STORAGE_CLASS}")
fi

PULL_SECRET_PATH="/etc/ci-pull-credentials/.dockerconfigjson"
if [[ $ENABLE_ICSP == "true" ]]; then
  kubevirt_args+=(--image-content-sources "${SHARED_DIR}/mgmt_icsp.yaml")
  echo "extract secret/pull-secret"
  oc extract secret/pull-secret -n openshift-config --to=/tmp --confirm
  PULL_SECRET_PATH="/tmp/.dockerconfigjson"
  oc get imagecontentsourcepolicy -oyaml | "${yq_bin}" '.items[] | .spec.repositoryDigestMirrors' > "${SHARED_DIR}/mgmt_icsp.yaml"
fi

# Enable wildcard routes on the management cluster
oc patch ingresscontroller -n openshift-ingress-operator default --type=json -p \
  '[{ "op": "add", "path": "/spec/routeAdmission", "value": {wildcardPolicy: "WildcardsAllowed"}}]'


RELEASE_IMAGE=${HYPERSHIFT_HC_RELEASE_IMAGE:-$RELEASE_IMAGE_LATEST}

if [[ "${DISCONNECTED}" == "true" ]];
then
  mirror_registry=$(oc get imagecontentsourcepolicy cnv-repo -o=jsonpath='{.spec.repositoryDigestMirrors[0].mirrors[0]}')
  mirror_registry=${mirror_registry%%/*}
  if [[ $mirror_registry == "" ]] ; then
      echo "Warning: Can not find the mirror registry, abort !!!"
      exit 1
  fi
  echo "mirror registry is ${mirror_registry}"

  OLM_CATALOGS_R_OVERRIDES=registry.redhat.io/redhat=${mirror_registry}/olm-index
  PAYLOADIMAGE=$(oc get clusterversion version -ojsonpath='{.status.desired.image}')
  RELEASE_IMAGE="${PAYLOADIMAGE}"

  if [ ! -f "${SHARED_DIR}/ho_operator_image" ] ; then
      echo "Warning: Can not find ho_operator_image, abort !!!"
      exit 1
  fi
  HO_OPERATOR_IMAGE=$(cat "${SHARED_DIR}/ho_operator_image")

  kubevirt_args+=(
    "--additional-trust-bundle=${SHARED_DIR}/registry.2.crt"
    "--annotations=hypershift.openshift.io/control-plane-operator-image=${HO_OPERATOR_IMAGE}"
    "--annotations=hypershift.openshift.io/olm-catalogs-is-registry-overrides=${OLM_CATALOGS_R_OVERRIDES}"
  )

  ### workaround for https://issues.redhat.com/browse/OCPBUGS-32770
  if [[ -z ${MCE} ]] ; then
    if [ ! -f "${SHARED_DIR}/capi_provider_kubevirt_image" ] ; then
        echo "Warning: Can not find capi_provider_kubevirt_image, abort !!!"
        exit 1
    fi
    CAPI_PROVIDER_KUBEVIRT_IMAGE=$(cat "${SHARED_DIR}/capi_provider_kubevirt_image")

    kubevirt_args+=("--annotations=hypershift.openshift.io/capi-provider-kubevirt-image=${CAPI_PROVIDER_KUBEVIRT_IMAGE}")
  fi
  ###

fi

oc create namespace "${CLUSTER_NAMESPACE_PREFIX}" --dry-run=client -o yaml | oc apply -f -
oc create namespace "${CONTROL_PLANE_NAMESPACE}" --dry-run=client -o yaml | oc apply -f -
if [[ -n "${ATTACH_DEFAULT_NETWORK}" ]]; then
  # The longest namespace is 34 bytes (local-cluster- plus a 20-character hash).
  # With the slash and this 19-byte name, the reference is at most 54 bytes (NodePool limit: 55).
  ADDITIONAL_NETWORK_NAME=macvlan-whereabouts
  oc apply -f - <<EOF
apiVersion: "k8s.cni.cncf.io/v1"
kind: NetworkAttachmentDefinition
metadata:
  name: ${ADDITIONAL_NETWORK_NAME}
  namespace: ${CONTROL_PLANE_NAMESPACE}
spec:
  config: '{
      "cniVersion": "0.3.1",
      "name": "whereabouts",
      "type": "macvlan",
      "master": "enp3s0",
      "mode": "bridge",
      "ipam": {
        "type": "whereabouts",
        "range": "192.168.221.0/24"
      }
  }'
EOF
  if [[ "${ATTACH_DEFAULT_NETWORK}" == "true" ]]; then
    kubevirt_args+=(--attach-default-network=true)
  else
    kubevirt_args+=(--attach-default-network=false)
  fi
  kubevirt_args+=(--additional-network "name:local-cluster-${CLUSTER_NAME}/macvlan-bridge-whereabouts")
fi

if [[ -f "${SHARED_DIR}/GPU_DEVICE_NAME" ]]; then
  kubevirt_args+=(--host-device-name "$(<"${SHARED_DIR}/GPU_DEVICE_NAME"),count:2")
fi

kubevirt_args+=("--network-type=${HYPERSHIFT_NETWORK_TYPE}")

if [[ $HYPERSHIFT_NP_AUTOREPAIR == "true" ]]; then
  kubevirt_args+=(--auto-repair)
fi

if [[ "${HYPERSHIFT_NODE_QOS_CLASS:-}" == "Guaranteed" ]]; then
  # Only pass --qos-class when explicitly opting into Guaranteed. Older hcp
  # binaries (e.g. the one shipped with MCE 2.4) reject the flag entirely,
  # even with the default Burstable value.
  kubevirt_args+=(--qos-class Guaranteed)
fi

case "${IP_STACK}" in
 "v4")
   kubevirt_args+=(--service-cidr 172.32.0.0/16 --cluster-cidr 10.136.0.0/14)
   ;;
 "v4v6")
   # Use explicit CIDRs with IPv4 first (primary) since --default-dual doesn't work for KubeVirt
   # Use non-conflicting IPv6 CIDRs (fd03::/48, fd04::/112) to avoid conflicts with management cluster
   kubevirt_args+=(--cluster-cidr 10.132.0.0/14 --cluster-cidr fd03::/48 --service-cidr 172.31.0.0/16 --service-cidr fd04::/112)
   ;;
 "v6v4")
   # Use explicit CIDRs with IPv6 first (primary) for v6v4 stack
   kubevirt_args+=(--cluster-cidr fd03::/48 --cluster-cidr 10.132.0.0/14 --service-cidr fd04::/112 --service-cidr 172.31.0.0/16)
   ;;
 "v6")
   kubevirt_args+=(--cluster-cidr fd03::/48 --service-cidr fd04::/112)
   ;;
esac

echo "$(date) Creating HyperShift guest cluster ${CLUSTER_NAME}"
create_cluster=(
  "${HCP_CLI}" create cluster kubevirt "${kubevirt_args[@]}"
  --name "${CLUSTER_NAME}"
  --namespace "${CLUSTER_NAMESPACE_PREFIX}"
  --node-pool-replicas "${HYPERSHIFT_NODE_COUNT}"
  --memory "${HYPERSHIFT_NODE_MEMORY}Gi"
  --cores "${HYPERSHIFT_NODE_CPU_CORES}"
  --root-volume-size 64
  --release-image "${RELEASE_IMAGE}"
  --pull-secret "${PULL_SECRET_PATH}"
  --generate-ssh
  --control-plane-availability-policy "${CONTROL_PLANE_AVAILABILITY}"
  --infra-availability-policy "${INFRA_AVAILABILITY}"
)

# Explicit rendering works around release validation on disconnected clusters.
# https://issues.redhat.com/browse/OCPBUGS-42867
rendered_manifest=""
if [[ "${HYPERSHIFT_CREATE_CLUSTER_RENDER}" == "true" ]]; then
  rendered_manifest="${SHARED_DIR}/hypershift_create_cluster_render.yaml"
fi
if [[ "${nodepool_release_skew}" == "true" || "${stable_dns}" == "true" ]]; then
  rendered_manifest="${rendered_manifest:-${work_dir}/cluster.yaml}"
fi

if [[ -n "${rendered_manifest}" ]]; then
  # Use the MCE version when configured. Other jobs use the OpenShift server version.
  if [[ -n "${MCE}" ]]; then
    release_version="${MCE}"
    render_sensitive_min_version="2.7"
  else
    release_version="$(oc version | grep '^Server Version:' | cut -d ' ' -f3)"
    release_version="${release_version#v}"
    render_sensitive_min_version="4.17"
  fi
  render_args=(--render)
  # From version 2.7/4.17, the hypershift cli supports the --render-sensitive flag.
  if [[ "$(printf '%s\n' "${render_sensitive_min_version}" "${release_version}" | sort -V | head -n1)" == "${render_sensitive_min_version}" ]]; then
    render_args+=(--render-sensitive)
  fi

  "${create_cluster[@]}" "${render_args[@]}" > "${rendered_manifest}"

  # Support NodePool release image skew.
  if [[ "${nodepool_release_skew}" == "true" ]]; then
    NODEPOOL_RELEASE_IMAGE_LATEST="${NODEPOOL_RELEASE_IMAGE_LATEST}" "${yq_bin}" e -i \
      '(select(.kind == "NodePool").spec.release.image) = strenv(NODEPOOL_RELEASE_IMAGE_LATEST)' "${rendered_manifest}"
  fi

  # Support stable DNS
  if [[ "${stable_dns}" == "true" ]]; then
    echo "Configuring the source API serving certificate"
    # Keep the API hostname and generated certificate setup out of xtrace.
    set +x
    management_base_domain="$(oc get dns cluster -o jsonpath='{.spec.baseDomain}')"
    [[ -n "${management_base_domain}" ]] || { echo "Management base domain is empty" >&2; exit 1; }
    kas_dns_name="api.${CLUSTER_NAME}.apps.${management_base_domain}"
    cert_secret="${CLUSTER_NAME}-kas-serving-cert"
    configured_manifest="${work_dir}/configured-cluster.yaml"

    KAS_DNS_NAME="${kas_dns_name}" KAS_CERT_SECRET="${cert_secret}" "${yq_bin}" '
      (select(.kind == "HostedCluster").spec) |= (
        .kubeAPIServerDNSName = strenv(KAS_DNS_NAME) |
        .configuration.apiServer.servingCerts.namedCertificates = [
          {"names": [strenv(KAS_DNS_NAME)], "servingCertificate": {"name": strenv(KAS_CERT_SECRET)}}
        ]
      )
    ' "${rendered_manifest}" > "${configured_manifest}"

    # HostedCluster admission requires the Secret. OADP backs it up with the
    # HostedCluster. Reuse the certificate if the step is retried.
    existing_cert="$(oc get secret "${cert_secret}" -n "${CLUSTER_NAMESPACE_PREFIX}" --ignore-not-found -o name)"
    if [[ -z "${existing_cert}" ]]; then
      openssl req -x509 -sha256 -newkey rsa:2048 -nodes -days 2 \
        -subj '/CN=HyperShift CI kube-apiserver' \
        -addext "subjectAltName=DNS:${kas_dns_name}" \
        -addext 'basicConstraints=critical,CA:FALSE' \
        -addext 'keyUsage=critical,digitalSignature,keyEncipherment' \
        -addext 'extendedKeyUsage=serverAuth' \
        -keyout "${work_dir}/tls.key" -out "${work_dir}/tls.crt"
      oc create secret tls "${cert_secret}" -n "${CLUSTER_NAMESPACE_PREFIX}" \
        --cert="${work_dir}/tls.crt" --key="${work_dir}/tls.key"
    fi
    set -x
    rendered_manifest="${configured_manifest}"
  fi

  oc apply -f "${rendered_manifest}"
else
  "${create_cluster[@]}"
fi

printf '%s\n' "${CLUSTER_NAME}" > "${SHARED_DIR}/cluster-name"
if [[ "${stable_dns}" == "true" ]]; then
  # DNS is configured in the next step before the guest readiness checks.
  exit 0
fi

echo "Waiting for cluster to become available"
oc wait --timeout=30m --for=condition=Available --namespace=${CLUSTER_NAMESPACE_PREFIX} "hostedcluster/${CLUSTER_NAME}"
echo "Cluster became available, creating kubeconfig"
$HCP_CLI create kubeconfig --namespace="${CLUSTER_NAMESPACE_PREFIX}" --name="${CLUSTER_NAME}" >"${SHARED_DIR}/nested_kubeconfig"

# Workaround for OCPBUGS-54574: Apply NetworkPolicies for virt-launcher
if [[ "${CNI_PROVIDER}" == "cilium" ]]; then

  if ! oc get crd ciliumnetworkpolicies.cilium.io &>/dev/null; then
    echo "CiliumNetworkPolicy CRD not found, aborting"
    exit 1
  fi

  oc apply -f - <<EOF
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: virt-launcher-egress
  namespace: ${CONTROL_PLANE_NAMESPACE}
spec:
  endpointSelector:
    matchLabels:
      k8s:kubevirt.io: virt-launcher
  egress:
    # In pure Kubernetes semantics, 0.0.0.0/0 excluding the Pod and Service CIDRs
    # would include 192.168.111.4. However, Cilium classifies this peer as the
    # host identity. CIDR/ipBlock rules do not match Cilium-managed host identities.
    - toEntities:
        - world
        - host
---
# The four NetworkPolicies below are also added in https://github.com/openshift/hypershift/pull/9515
# They can be removed once the PR is merged and backported to the respective release branches.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-konnectivity-from-nodes
  namespace: ${CONTROL_PLANE_NAMESPACE}
spec:
  podSelector:
    matchLabels:
      app: kube-apiserver
  ingress:
    - ports:
        - protocol: TCP
          port: 8091
  policyTypes:
    - Ingress
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-ingress-to-ignition-server-proxy
  namespace: ${CONTROL_PLANE_NAMESPACE}
spec:
  podSelector:
    matchLabels:
      app: ignition-server-proxy
  policyTypes:
    - Ingress
  ingress:
    - ports:
        - protocol: TCP
          port: 8443
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allows-ingress-to-ignition-server
  namespace: ${CONTROL_PLANE_NAMESPACE}
spec:
  podSelector:
    matchLabels:
      app: ignition-server
  ingress:
    - ports:
        - protocol: TCP
          port: 9090
  policyTypes:
    - Ingress
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allows-ingress-to-oauth-openshift
  namespace: ${CONTROL_PLANE_NAMESPACE}
spec:
  podSelector:
    matchLabels:
      app: oauth-openshift
  ingress:
    - ports:
        - protocol: TCP
          port: 6443
  policyTypes:
    - Ingress
EOF

  echo "NetworkPolicies applied to namespace ${CONTROL_PLANE_NAMESPACE}"
fi
