#!/bin/bash
set -euo pipefail

export KUBECONFIG="${SHARED_DIR}/management_cluster_kubeconfig"
resource_group=$(oc get infrastructure cluster -o jsonpath='{.status.platformStatus.azure.resourceGroupName}')
: "${resource_group:?expected the nested Azure management cluster resource group}"
management_cluster=$(<"${SHARED_DIR}/management_cluster_name")
: "${management_cluster:?expected the nested Azure management cluster name}"
: "${PROW_JOB_ID:?expected the Prow job ID}"

set +x
credentials=/etc/hypershift-ci-jobs-self-managed-azure/credentials.json
client_id=$(jq -er '.clientId' "${credentials}")
client_secret=$(jq -er '.clientSecret' "${credentials}")
tenant_id=$(jq -er '.tenantId' "${credentials}")
subscription_id=$(jq -er '.subscriptionId' "${credentials}")
az login --service-principal --username "${client_id}" --password "${client_secret}" --tenant "${tenant_id}" --output none

# Azure resources do not inherit resource group tags automatically.
resource_group_tags=$(az group show --subscription "${subscription_id}" --name "${resource_group}" --query tags --output json)
public_ip_tags=$(jq -ce --arg job "${PROW_JOB_ID}" --arg infra "${management_cluster}" '
  (. // {}) + {"prow-job-id": $job, "infra-id": $infra, jira: "CNTRLPLANE-5200", purpose: "deterministic-lb-e2e"}
' <<< "${resource_group_tags}")
tags=()
while IFS= read -r -d '' tag; do
  tags+=("${tag}")
done < <(jq -j 'to_entries[] | "\(.key)=\(.value)\u0000"' <<< "${public_ip_tags}")

# Azure CCM looks up public IPs in the management cluster's infrastructure
# resource group. Its normal teardown also removes the IP if this step fails.
public_ip=$(az network public-ip create \
  --subscription "${subscription_id}" \
  --resource-group "${resource_group}" \
  --name deterministic-kas-ip \
  --sku Standard --version IPv4 --allocation-method Static --zone 1 2 3 \
  --tags "${tags[@]}" \
  --query publicIp.ipAddress --output tsv)
: "${public_ip:?Azure did not allocate a public IPv4 address}"
printf '%s\n' "${public_ip}" > "${SHARED_DIR}/azure_deterministic_lb_ip"
