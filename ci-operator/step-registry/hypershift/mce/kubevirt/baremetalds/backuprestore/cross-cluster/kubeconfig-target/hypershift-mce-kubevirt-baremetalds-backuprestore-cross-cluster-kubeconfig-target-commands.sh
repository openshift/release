#!/bin/bash

set -euo pipefail

role="$(<"${SHARED_DIR}/ofcir-role")"
[[ "${role}" == source || "${role}" == target ]] || { echo "Invalid OFCIR role" >&2; exit 1; }
export KUBECONFIG="${SHARED_DIR}/management_cluster_kubeconfig_${role}"
if [[ "${role}" == source && ! -s "${KUBECONFIG}" ]]; then
  export KUBECONFIG="${SHARED_DIR}/kubeconfig"
fi
if [[ -f "${SHARED_DIR}/proxy-conf.sh" ]]; then
  # The management API and MCE CLI download can be exposed through the virthost proxy.
  # shellcheck source=/dev/null
  source "${SHARED_DIR}/proxy-conf.sh"
fi
cluster_name="$(<"${SHARED_DIR}/cluster-name")"
cluster_namespace="${E2E_HOSTED_CLUSTER_NAMESPACE:-local-cluster}"

oc wait --timeout=30m --for=condition=Available --namespace="${cluster_namespace}" \
  "hostedcluster/${cluster_name}"

temp_dir="$(mktemp -d)"
trap 'rm -rf -- "${temp_dir}"' EXIT
guest_kubeconfig="${temp_dir}/nested_kubeconfig"

if [[ "${KUBEVIRT_CROSS_CLUSTER_STABLE_DNS:-false}" == "true" ]]; then
  # The custom kubeconfig has the stable API name and trusts its named serving certificate.
  hosted_cluster="$(oc wait --timeout=5m --for='jsonpath={.status.customKubeconfig.name}' \
    -n "${cluster_namespace}" "hostedcluster/${cluster_name}" -o json)"
  secret_name="$(jq -er '.status.customKubeconfig.name' <<< "${hosted_cluster}")"
  secret_key="$(jq -r '.status.customKubeconfig.key // "kubeconfig"' <<< "${hosted_cluster}")"
  if ! oc get secret "${secret_name}" -n "${cluster_namespace}" -o json |
    jq -er --arg key "${secret_key}" '.data[$key] | select(length > 0)' |
    base64 --decode > "${guest_kubeconfig}"; then
    echo "Could not read the custom kubeconfig from the HostedCluster's Secret" >&2
    exit 1
  fi
else
  hcp_cli=/usr/bin/hcp
  if [[ -n "${MCE_VERSION:-}" && "$(arch)" == x86_64 ]]; then
    download_url="$(oc get ConsoleCLIDownload hcp-cli-download -o json |
      jq -r '.spec.links[] | select(.text == "Download hcp CLI for Linux for x86_64").href')"
    [[ -n "${download_url}" ]] || { echo "MCE hcp CLI download URL is missing" >&2; exit 1; }
    curl --insecure --fail --location --silent --show-error \
      --output "${temp_dir}/hcp.tar.gz" "${download_url}"
    tar -xzf "${temp_dir}/hcp.tar.gz" -C "${temp_dir}"
    hcp_cli="${temp_dir}/hcp"
    chmod +x "${hcp_cli}"
  fi
  if [[ ! -x "${hcp_cli}" ]]; then
    hcp_cli=/usr/bin/hypershift
  fi
  "${hcp_cli}" create kubeconfig --namespace="${cluster_namespace}" --name="${cluster_name}" > "${guest_kubeconfig}"
fi

install -m 600 "${guest_kubeconfig}" "${SHARED_DIR}/nested_kubeconfig"
install -m 600 "${guest_kubeconfig}" "${SHARED_DIR}/nested_kubeconfig_${role}"
