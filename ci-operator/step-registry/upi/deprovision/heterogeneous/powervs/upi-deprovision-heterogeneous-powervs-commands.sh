#!/bin/bash

set -euo pipefail

##### Constants
IBMCLOUD_HOME=/tmp/ibmcloud
export IBMCLOUD_HOME

export PATH=$PATH:/tmp:"${IBMCLOUD_HOME}"

# Variables
# OCP Version
if [ ! -f "${SHARED_DIR}/OCP_VERSION" ]
then
    echo "Provisioning never happened"
    exit 0
fi

OCP_VERSION=$(cat "${SHARED_DIR}/OCP_VERSION")
CLEAN_VERSION=$(echo "${OCP_VERSION}" | tr '.' '-')

# Region: ci-operator exports the bare region from the Boskos lease name. For example,
# "eu-gb--ibmcloud-multi-ppc64le-quota-slice-0" is exported as "eu-gb". A bare "<region>"
# (what the ipi-conf-ibmcloud steps consume as LEASED_RESOURCE) is therefore the common case.
# The %%--* strip is kept for safety in case the full lease name is ever passed here.
REGION="${LEASED_RESOURCE%%--*}"
if ! [[ "${REGION}" =~ ^[a-z]{2}-[a-z]+$ ]]
then
    echo "ERROR: cannot derive an IBM Cloud region from LEASED_RESOURCE='${LEASED_RESOURCE:-}'" >&2
    exit 1
fi
export REGION

# Workspace name: the install step records the PowerVS zone it derived from the same lease
if [ ! -s "${SHARED_DIR}/POWERVS_REGION" ]
then
    echo "ERROR: ${SHARED_DIR}/POWERVS_REGION is missing; cannot derive the workspace name" >&2
    exit 1
fi
POWERVS_REGION=$(cat "${SHARED_DIR}/POWERVS_REGION")
WORKSPACE_NAME="multi-arch-x-px-${POWERVS_REGION}-1"
export WORKSPACE_NAME

RESOURCE_GROUP=$(cat "${SHARED_DIR}/RESOURCE_GROUP")
export RESOURCE_GROUP

# Cleans up the resources of this job's cluster from the shared workspace and transit gateway.
function cleanup_ibmcloud_powervs() {
    echo "Cleaning up prior runs - version: ${CLEAN_VERSION} - workspace_name: ${WORKSPACE_NAME}"

    echo "VPC Region is ${REGION}"
    echo "PowerVS region is ${POWERVS_REGION}"

    # C7: Derive the cluster name prefix from install-config so that only workers belonging to
    # THIS cluster are deleted, not workers from other concurrent CI jobs sharing the workspace.
    local CLEANUP_PREFIX
    CLEANUP_PREFIX=$(yq-v4 -r '.metadata.name' "${SHARED_DIR}/install-config.yaml" | cut -c1-32)
    if [ -z "${CLEANUP_PREFIX}" ] || [ "${CLEANUP_PREFIX}" = "null" ]; then
        echo "ERROR: metadata.name is missing in ${SHARED_DIR}/install-config.yaml; refusing worker cleanup to protect other jobs" >&2
        return 1
    fi
    echo "Cleaning up only workers matching prefix: ${CLEANUP_PREFIX}"

    # Delete the current TGW VPC Connection from the static transit gateway.
    # M3: Use JSON output throughout for reliable field extraction instead of table grep/awk.
    echo "Clean up transit gateway - VPC connection"
    local RESOURCE_GROUP_ID
    RESOURCE_GROUP_ID=$(ibmcloud resource groups --output json \
        | jq -r --arg name "${RESOURCE_GROUP}" '.[] | select(.name == $name) | .id')
    if [ -z "${RESOURCE_GROUP_ID}" ]; then
        echo "ERROR: resource group ${RESOURCE_GROUP} not found" >&2
        return 1
    fi

    local TRANSIT_GW_NAME="multi-arch-x-px-${POWERVS_REGION}-1-tg"
    echo ":started searching for gateway... output expected:"
    local GW
    while IFS= read -r GW
    do
        echo ":gateway: ${GW}"
        local VPC_NAME_PREFIX
        VPC_NAME_PREFIX=$(yq-v4 -r '.metadata.name' "${SHARED_DIR}/install-config.yaml")
        local VPC_NAME
        while IFS= read -r VPC_NAME
        do
            echo ":VPC: ${VPC_NAME}"
            # M3: Parse the connection ID from JSON output instead of table grep/awk.
            # This correctly handles names regardless of column widths or whitespace.
            local CONN_JSON VPC_CONN_ID
            CONN_JSON=$(ibmcloud tg connections "${GW}" --all-pages --output json 2>/dev/null) || CONN_JSON="[]"
            VPC_CONN_ID=$(printf '%s' "${CONN_JSON}" \
                | jq -r --arg name "${VPC_NAME}-vpc" \
                    'if type == "array" then
                        map(select(.name == $name)) | if length == 1 then .[0].id else empty end
                     else empty end')
            if [ -n "${VPC_CONN_ID}" ]
            then
                echo "deleting VPC connection ${VPC_CONN_ID} (${VPC_NAME}-vpc)"
                local del_rc=0
                ibmcloud tg connection-delete "${GW}" "${VPC_CONN_ID}" --force || del_rc=$?
                if [ "${del_rc}" -ne 0 ]; then
                    echo "WARNING: connection-delete returned rc=${del_rc}; it may have already been removed"
                fi
                sleep 120
                echo "Done Cleaning up GW VPC Connection"
            else
                echo "GW VPC Connection not found for ${VPC_NAME}-vpc. VPC Cleanup not needed."
            fi
        done < <(ibmcloud is vpcs --output json \
            | jq -r --arg mn "${VPC_NAME_PREFIX}" '.[] | select(.name | contains($mn)) | .name')
    done < <(ibmcloud tg gateways --output json \
        | jq -r --arg rg "${RESOURCE_GROUP_ID}" --arg name "${TRANSIT_GW_NAME}" \
            '.[] | select(.resource_group.id == $rg) | select(.name == $name) | .id')

    echo "reporting out the remaining TGs in the resource_group and region"
    ibmcloud tg gws --output json \
        | jq -r --arg rg "${RESOURCE_GROUP_ID}" --arg loc "${REGION}" \
            '.[] | select(.resource_group.id == $rg and .location == $loc)' || true

    echo "Cleaning up workspaces for ${WORKSPACE_NAME}"
    local CRN
    while IFS= read -r CRN
    do
        echo "Targetting power cloud instance: ${CRN}"
        ibmcloud pi workspace target "${CRN}"

        # C7: Only delete workers whose name matches <CLEANUP_PREFIX>-worker-<N> exactly.
        # This prevents deleting workers belonging to other concurrent CI jobs.
        echo "Deleting the PVM worker Instances for cluster ${CLEANUP_PREFIX}"
        local INSTANCE_ID INSTANCE_NAME
        while IFS=$'\t' read -r INSTANCE_ID INSTANCE_NAME
        do
            [ -n "${INSTANCE_ID}" ] || continue
            echo "Deleting PVM Instance ${INSTANCE_NAME} (${INSTANCE_ID})"
            ibmcloud pi instance delete "${INSTANCE_ID}" --delete-data-volumes
            sleep 60
        done < <(ibmcloud pi instance ls --json \
            | jq -r --arg prefix "${CLEANUP_PREFIX}" \
                '.pvmInstances[] | select(.name | test("^" + $prefix + "-worker-[0-9]+$")) | [.id, .name] | @tsv')
    done < <(ibmcloud pi workspace ls --json 2>/dev/null \
        | jq -r --arg name "${WORKSPACE_NAME}" \
            '.Payload.workspaces[] | select(.name == $name) | .details.crn' 2>/dev/null || true)
    echo "Done cleaning up prior runs"
}

# var.tfvars used to provision the powervs nodes is copied to the ${SHARED_DIR}
echo "Invoking upi deprovision heterogeneous powervs for ${WORKSPACE_NAME}"

mkdir -p "${IBMCLOUD_HOME}"

if [ -z "$(command -v ibmcloud)" ]
then
  echo "ibmcloud CLI doesn't exist, installing"
  curl -fsSL https://clis.cloud.ibm.com/install/linux | sh
fi

ibmcloud version
ibmcloud login --apikey "@${CLUSTER_PROFILE_DIR}/ibmcloud-api-key" -r "${REGION}"
ibmcloud plugin install -f cloud-internet-services vpc-infrastructure cloud-object-storage power-iaas is tg-cli

echo "Check if the terraform.tfstate exists in ${SHARED_DIR}"
if [ -f "${SHARED_DIR}/terraform.tfstate" ]
then
  # The must-gather chain can not be called twice, as the ibmcloud embeds must-gather in deprovision
  # we must call must-gather specific to ppc64le at this location.
  MUST_GATHER_TIMEOUT=${MUST_GATHER_TIMEOUT:-"15m"}
  MUST_GATHER_IMAGE=${MUST_GATHER_IMAGE:-""}
  oc get nodes -l kubernetes.io/arch=ppc64le -o yaml > "${ARTIFACT_DIR}"/nodes_with_ppc64le.txt || true

  # Download the MCO sanitizer binary from mirror
  curl -sL "https://openshift-mirror-list.ci-systems.workers.dev/pub/ci/$(arch)/mco-sanitize/mco-sanitize" > /tmp/mco-sanitize
  chmod +x /tmp/mco-sanitize

  mkdir -p ${ARTIFACT_DIR}/must-gather-ppc64le
  oc adm must-gather \
      --node-selector=kubernetes.io/arch=ppc64le \
      --insecure-skip-tls-verify $MUST_GATHER_IMAGE \
      --timeout=$MUST_GATHER_TIMEOUT \
      --dest-dir ${ARTIFACT_DIR}/must-gather-ppc64le > ${ARTIFACT_DIR}/must-gather-ppc64le/must-gather-ppc64le.log \
      || true
  
  
  # Sanitize MCO resources to remove sensitive information.
  # If the sanitizer fails, fall back to manual redaction.
  if ! /tmp/mco-sanitize --input="${ARTIFACT_DIR}/must-gather-ppc64le"; then
    find "${ARTIFACT_DIR}/must-gather-ppc64le" -type f -path '*/cluster-scoped-resources/machineconfiguration.openshift.io/*' -exec sh -c 'echo "REDACTED" > "$1" && mv "$1" "$1.redacted"' _ {} \;
  fi   
  
  tar -czC "${ARTIFACT_DIR}/must-gather-ppc64le" -f "${ARTIFACT_DIR}/must-gather-ppc64le.tar.gz" .
  rm -rf "${ARTIFACT_DIR}"/must-gather-ppc64le

  # short-circuit to download and install terraform. The release archive is a ZIP (since terraform 1.6
  # it also holds LICENSE.txt, so a gzip tool cannot be used); only the terraform member is extracted.
  curl -fsSL -o "${IBMCLOUD_HOME}"/terraform.zip https://releases.hashicorp.com/terraform/"${TERRAFORM_VERSION}"/terraform_"${TERRAFORM_VERSION}"_linux_amd64.zip \
    && unzip -o -q "${IBMCLOUD_HOME}"/terraform.zip terraform -d "${IBMCLOUD_HOME}" \
    && chmod +x "${IBMCLOUD_HOME}"/terraform \
    || echo "WARNING: unable to install terraform ${TERRAFORM_VERSION}; terraform destroy cannot run"
  rm -f "${IBMCLOUD_HOME}"/terraform.zip

  "${IBMCLOUD_HOME}"/terraform -version -json

  echo "Destroy the terraform"
  # Fetch the ocp4-upi-compute-powervs repo to perform deprovisioning
  cd "${IBMCLOUD_HOME}" && curl -L "https://github.com/IBM/ocp4-upi-compute-powervs/archive/refs/heads/main.tar.gz" -o "${IBMCLOUD_HOME}/ocp-${OCP_VERSION}.tar.gz" \
      && tar -xzf "${IBMCLOUD_HOME}/ocp-${OCP_VERSION}.tar.gz" \
      && mv "${IBMCLOUD_HOME}/ocp4-upi-compute-powervs-main" "${IBMCLOUD_HOME}/ocp4-upi-compute-powervs"
  # copy the var.tfvars file from ${SHARED_DIR}
  cp "${SHARED_DIR}/var.tfvars" ${IBMCLOUD_HOME}/ocp4-upi-compute-powervs/data/var.tfvars
  cp "${SHARED_DIR}/terraform.tfstate" ${IBMCLOUD_HOME}/ocp4-upi-compute-powervs/terraform.tfstate

  # Copy over the key files and kubeconfig
  export PRIVATE_KEY_FILE="${CLUSTER_PROFILE_DIR}/ssh-privatekey"
  export PUBLIC_KEY_FILE="${CLUSTER_PROFILE_DIR}/ssh-publickey"
  export KUBECONFIG="${SHARED_DIR}/kubeconfig"
  cp "${PUBLIC_KEY_FILE}" "${IBMCLOUD_HOME}/ocp4-upi-compute-powervs/data/id_rsa.pub"
  cp "${PRIVATE_KEY_FILE}" "${IBMCLOUD_HOME}/ocp4-upi-compute-powervs/data/id_rsa"
  cp "${KUBECONFIG}" "${IBMCLOUD_HOME}/ocp4-upi-compute-powervs/data/kubeconfig"

  # Invoke the destroy command.
  # M4: The previous "... || sleep 30 || terraform destroy ... || true" chain was broken:
  # sleep always exits 0, so the second destroy was never executed. Use explicit retry logic.
  cd "${IBMCLOUD_HOME}/ocp4-upi-compute-powervs"
  "${IBMCLOUD_HOME}"/terraform init -upgrade -no-color
  destroy_rc=0
  "${IBMCLOUD_HOME}"/terraform destroy -var-file=data/var.tfvars -auto-approve -no-color || destroy_rc=$?
  if [ "${destroy_rc}" -ne 0 ]; then
      echo "WARNING: First terraform destroy attempt failed (rc=${destroy_rc}); retrying after 30s..."
      sleep 30
      destroy_rc=0
      "${IBMCLOUD_HOME}"/terraform destroy -var-file=data/var.tfvars -auto-approve -no-color || destroy_rc=$?
      if [ "${destroy_rc}" -ne 0 ]; then
          echo "ERROR: terraform destroy failed after retry (rc=${destroy_rc}); continuing with manual cleanup"
      fi
  fi
else
  echo "Error: File ${SHARED_DIR}/var.tfvars does not exists."
fi

# Delete the workspace created
if [ -f "${SHARED_DIR}/POWERVS_SERVICE_CRN" ]
then
  cleanup_ibmcloud_powervs
else
  echo "WARNING: No RESOURCE_GROUP or POWERVS_SERVICE_INSTANCE_ID found, not deleting the workspace"
fi

echo "IBM Cloud PowerVS resources destroyed successfully $(date)"
