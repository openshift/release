#!/bin/bash

set -euo pipefail

if [[ "$(<"${SHARED_DIR}/ofcir-role")" != source ]]; then
  echo "The source management cluster must be active" >&2
  exit 1
fi
export KUBECONFIG="${SHARED_DIR}/kubeconfig"
if [[ -f "${SHARED_DIR}/proxy-conf.sh" ]]; then
  # shellcheck source=/dev/null
  source "${SHARED_DIR}/proxy-conf.sh"
fi

prerequisites="${SHARED_DIR}/hypershift-kubevirt-prerequisites.yaml"
rendered_cluster="${SHARED_DIR}/hypershift_create_cluster_render.yaml"
for input in "${prerequisites}" "${rendered_cluster}"; do
  if [[ ! -s "${input}" ]]; then
    echo "Missing source create output ${input##*/}" >&2
    exit 1
  fi
done

cluster_name="$(printf '%s' "${PROW_JOB_ID}" | sha256sum | cut -c-20)"
cluster_namespace="${E2E_HOSTED_CLUSTER_NAMESPACE:-local-cluster}"
management_base_domain="$(oc get dns cluster -o jsonpath='{.spec.baseDomain}')"
[[ -n "${management_base_domain}" ]] || { echo "Management base domain is empty" >&2; exit 1; }
kas_dns_name="api.${cluster_name}.apps.${management_base_domain}"
cert_secret="${cluster_name}-kas-serving-cert"

render_dir="$(mktemp -d)"
trap 'rm -rf -- "${render_dir}"' EXIT
cp "${rendered_cluster}" "${render_dir}/cluster.yaml"
cat > "${render_dir}/kustomization.yaml" <<EOF
resources:
- cluster.yaml
patches:
- patch: |-
    apiVersion: hypershift.openshift.io/v1beta1
    kind: HostedCluster
    metadata:
      name: ${cluster_name}
      namespace: ${cluster_namespace}
    spec:
      kubeAPIServerDNSName: ${kas_dns_name}
      configuration:
        apiServer:
          servingCerts:
            namedCertificates:
            - names:
              - ${kas_dns_name}
              servingCertificate:
                name: ${cert_secret}
EOF
oc kustomize "${render_dir}" > "${render_dir}/configured-cluster.yaml"

oc patch ingresscontroller -n openshift-ingress-operator default --type=json -p \
  '[{ "op": "add", "path": "/spec/routeAdmission", "value": {"wildcardPolicy": "WildcardsAllowed"}}]'
oc apply -f "${prerequisites}"

# HostedCluster admission requires the referenced Secret. OADP backs it up in
# the HostedCluster namespace. Reuse the certificate if the step is retried.
existing_cert="$(oc get secret "${cert_secret}" -n "${cluster_namespace}" --ignore-not-found -o name)"
if [[ -z "${existing_cert}" ]]; then
  openssl req -x509 -sha256 -newkey rsa:2048 -nodes -days 2 \
    -subj '/CN=HyperShift CI kube-apiserver' \
    -addext "subjectAltName=DNS:${kas_dns_name}" \
    -addext 'basicConstraints=critical,CA:FALSE' \
    -addext 'keyUsage=critical,digitalSignature,keyEncipherment' \
    -addext 'extendedKeyUsage=serverAuth' \
    -keyout "${render_dir}/tls.key" -out "${render_dir}/tls.crt"
  oc create secret tls "${cert_secret}" -n "${cluster_namespace}" \
    --cert="${render_dir}/tls.crt" --key="${render_dir}/tls.key"
fi

oc apply -f "${render_dir}/configured-cluster.yaml"
printf '%s\n' "${cluster_name}" > "${SHARED_DIR}/cluster-name"
