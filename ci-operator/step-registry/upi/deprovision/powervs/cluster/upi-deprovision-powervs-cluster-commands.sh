#!/bin/bash

set -o nounset
set -o pipefail

# Variables
IBMCLOUD_HOME=/tmp/ibmcloud
export IBMCLOUD_HOME
NO_OF_RETRY=${NO_OF_RETRY:-"5"}
VPC_REGION=$(< "${SHARED_DIR}/VPC_REGION")
export VPC_REGION

IBMCLOUD_HOME_FOLDER=/tmp/ibmcloud
export IBMCLOUD_HOME_FOLDER

# PATH Override
export PATH="${IBMCLOUD_HOME}"/ocp-install-dir/:"${PATH}"

############################################################
# Functions

# Reports the error and where the line it occurs.
function error_handler() {
  echo "Error: (${1}) occurred on (${2})"
}

# setup home folder
function setup_home() {
    mkdir -p "${IBMCLOUD_HOME}"/ocp-install-dir
}

# Retry an input a set number of times
function retry {
  cmd=$1
  for retry in $(seq 1 "${NO_OF_RETRY}")
  do
    echo "Attempt: $retry/${NO_OF_RETRY}"
    ret_code=0
    $cmd || ret_code=$?
    if [ $ret_code = 0 ]
    then
      break
    elif [ "$retry" == "${NO_OF_RETRY}" ]
    then
      error_handler "All retry attempts failed! Please try running the script again after some time" $ret_code
    else
      sleep 30
    fi
  done
}

# Report on builds and save the OCP VERSION
function report_build(){
    echo "Invoking installation of UPI based PowerVS cluster"
    echo "BUILD ID - ${BUILD_ID}"
    TRIM_BID=$(echo "${BUILD_ID}" | cut -c 1-6)
    echo "TRIMMED BUILD ID - ${TRIM_BID}"

    # Saving the OCP VERSION so we can use in a subsequent deprovision
    echo "${OCP_VERSION}" > "${SHARED_DIR}"/OCP_VERSION
    echo "OCP_VERSION: ${OCP_VERSION}"
}

# setup ibmcloud cli and the necessary plugins
function setup_ibmcloud_cli() {
    if [ -z "$(command -v ibmcloud)" ]
    then
        echo "ibmcloud CLI doesn't exist, installing"
        curl -fsSL https://clis.cloud.ibm.com/install/linux | sh
    fi

    retry "ibmcloud config --check-version=false"
    retry "ibmcloud version"

    # Servibmcloudes/Plugins installed are for PowerVS, Transit Gateway, VPC, CIS
    retry "ibmcloud plugin install -f power-iaas tg-cli vpc-infrastructure cis"
}

# login to the ibmcloud
function login_ibmcloud() {
    echo "IC: Logging into the cloud"
    ibmcloud login --apikey "@${CLUSTER_PROFILE_DIR}/ibmcloud-api-key" -g "$(< ${SHARED_DIR}/RESOURCE_GROUP)" -r "${VPC_REGION}"
}

# Download automation code
function download_automation_code() {
    echo "Downloading the head for ocp-upi-powervs"
    cd "${IBMCLOUD_HOME}" \
        && curl -L https://github.com/prb112/ocp4-upi-powervs/archive/refs/heads/terraform-updates.tar.gz \
            -o "${IBMCLOUD_HOME}"/ocp.tar.gz \
        && tar -xzf "${IBMCLOUD_HOME}"/ocp.tar.gz \
        && mv "${IBMCLOUD_HOME}/ocp4-upi-powervs-terraform-updates" "${IBMCLOUD_HOME}"/ocp4-upi-powervs
    echo "Down ... Downloading the head for ocp-upi-powervs"
}

# Downloads the terraform binary and puts into the path
function download_terraform_binary() {
    echo "Attempting to install terraform using gzip"
    curl -L -o "${IBMCLOUD_HOME}"/ocp-install-dir/terraform.gz -L https://releases.hashicorp.com/terraform/"${TERRAFORM_VERSION}"/terraform_"${TERRAFORM_VERSION}"_linux_amd64.zip \
        && gunzip "${IBMCLOUD_HOME}"/ocp-install-dir/terraform.gz \
        && chmod +x "${IBMCLOUD_HOME}"/ocp-install-dir/terraform
    echo "Terraform installed. expect to see version"
    terraform version
}

# Runs a delete command: delete_if_present <name or id> <lister command...> -- <delete command...>
# If the delete fails, the lister (prints one name or id per line) is run: the failure is accepted only
# when that lookup succeeds and the resource is not listed. An inconclusive lookup is a failure.
function delete_if_present() {
    local resource="${1}"
    local -a lister=()
    local out present
    shift
    while [ "${1}" != "--" ]
    do
        lister+=("${1}")
        shift
    done
    shift
    if out=$("$@" 2>&1)
    then
        echo "${out}"
        return 0
    fi
    echo "${out}"
    if ! present="$("${lister[@]}")"
    then
        echo "ERROR: could not verify whether ${resource} still exists" >&2
        return 1
    fi
    if grep -qFx -- "${resource}" <<< "${present}"
    then
        return 1
    fi
    echo "${resource} is already absent"
    return 0
}

function list_sg_names() {
    ibmcloud is security-groups --vpc "${1}" --output json | jq -r '.[].name'
}

function list_pvm_ids() {
    ibmcloud pi instance ls --json | jq -r '.pvmInstances[].id'
}

function list_subnet_ids() {
    ibmcloud pi subnet ls --json | jq -r '.networks[].networkID'
}

# Lists names for a PowerVS resource type (ssh-key, volume); the JSON shape is not assumed
function list_pi_names() {
    ibmcloud pi "${1}" list --json | jq -r '.. | .name? // empty'
}

# Lists the names of the load balancers of this cluster: name prefix "$2" AND attached to a subnet of VPC "$1"
function list_cluster_lbs() {
    local vpc_subnet_ids
    vpc_subnet_ids="$(ibmcloud is subnets --output json | jq -r --arg vpc "${1}" '.[] | select(.vpc.name == $vpc) | .id')" || return 1
    ibmcloud is load-balancers --output json \
        | jq -r --arg p "${2}" --arg ids "${vpc_subnet_ids}" \
            '($ids | split("\n")) as $s | .[] | select((.name | startswith($p)) and any(.subnets[]?; .id | IN($s[]))) | .name'
}

# Lists the PowerVS instance names that belong to this cluster (workspace must be targeted)
function list_cluster_pvms() {
    ibmcloud pi instance ls --json | jq -r --arg p "${1}" '.pvmInstances[] | select(.name | startswith($p)) | .name'
}

# Polls "$@" (prints what is left) until it prints nothing: <description> <max checks> <list command...>
# Checks every 10s, with a final check after the last sleep.
# Returns 0 when gone, 1 when still present, 2 when the listing itself failed.
function wait_until_gone() {
    local what="${1}"
    local tries="${2}"
    local i remaining
    shift 2
    for ((i = 1; i <= tries; i++))
    do
        remaining="$("$@")" || { echo "ERROR: could not list ${what}" >&2; return 2; }
        [ -z "${remaining}" ] && return 0
        if [ "${i}" -lt "${tries}" ]
        then
            echo "Waiting for ${what} to be deleted: ${remaining}"
            sleep 10
        fi
    done
    echo "ERROR: ${what} still present: ${remaining}" >&2
    return 1
}

# Deletes what terraform destroy left behind.
# Strictly scoped to this cluster: every name must start with NAME_PREFIX (e.g. p-px-<id>-<zone>-).
# The shared workspace, VPC, subnet, transit gateway and 'ocp-net' network are never touched.
# Returns non-zero if anything could not be removed or discovered.
function cleanup_residual() {
    local prefix="${1}"
    local rc=0
    local vpc_name workspace_name resource_group service_instance_id lbs sg crns crn ids id net_ids net_id

    workspace_name="$(< "${SHARED_DIR}/WORKSPACE_NAME")"
    vpc_name="${workspace_name}"
    resource_group="$(< "${SHARED_DIR}/RESOURCE_GROUP")"
    echo "Sweeping leftover resources with prefix ${prefix}"

    # VPC: load balancers first, the security group is still bound to them
    ibmcloud target -r "${VPC_REGION}" -g "${resource_group}" || rc=1
    lbs="$(list_cluster_lbs "${vpc_name}" "${prefix}")" || { echo "ERROR: could not list load balancers" >&2; rc=1; lbs=""; }
    for lb in ${lbs}
    do
        echo "Deleting load balancer ${lb}"
        delete_if_present "${lb}" list_cluster_lbs "${vpc_name}" "${prefix}" -- ibmcloud is load-balancer-delete "${lb}" --force --vpc "${vpc_name}" || rc=1
    done
    wait_until_gone "load balancers" 60 list_cluster_lbs "${vpc_name}" "${prefix}" || rc=1
    sg="${prefix}ocp-sec-group"
    echo "Deleting security group ${sg}"
    delete_if_present "${sg}" list_sg_names "${vpc_name}" -- ibmcloud is security-group-delete "${sg}" --vpc "${vpc_name}" --force || rc=1

    # PowerVS: instances, then the objects they were holding.
    # The workspace is resolved by the service instance ID saved at install time, not by name.
    service_instance_id="$(< "${SHARED_DIR}/POWERVS_SERVICE_INSTANCE_ID")" || service_instance_id=""
    crns=""
    if [ -n "${service_instance_id}" ]
    then
        crns="$(ibmcloud pi workspace ls --json | jq -r --arg id "${service_instance_id}" '.Payload.workspaces[] | select(.id == $id).details.crn')" || { echo "ERROR: could not list PowerVS workspaces" >&2; crns=""; }
    fi
    if [ -z "${crns}" ]
    then
        echo "ERROR: could not resolve the PowerVS workspace for service instance '${service_instance_id}'" >&2
        rc=1
    fi
    for crn in ${crns}
    do
        ibmcloud pi workspace target "${crn}" || { rc=1; continue; }
        ids="$(ibmcloud pi instance ls --json | jq -r --arg p "${prefix}" '.pvmInstances[] | select(.name | startswith($p)) | .id')" || { echo "ERROR: could not list PVM instances" >&2; rc=1; ids=""; }
        for id in ${ids}
        do
            echo "Deleting PVM instance ${id}"
            delete_if_present "${id}" list_pvm_ids -- ibmcloud pi instance delete "${id}" --delete-data-volumes || rc=1
        done
        wait_until_gone "PVM instances" 90 list_cluster_pvms "${prefix}" || rc=1
        echo "Deleting SSH key ${prefix}keypair"
        delete_if_present "${prefix}keypair" list_pi_names ssh-key -- ibmcloud pi ssh-key delete "${prefix}keypair" || rc=1
        echo "Deleting volume ${prefix}nfs-volume"
        delete_if_present "${prefix}nfs-volume" list_pi_names volume -- ibmcloud pi volume delete "${prefix}nfs-volume" || rc=1
        net_ids="$(ibmcloud pi subnet ls --json | jq -r --arg n "${prefix}pub-net" '.networks[] | select(.name == $n) | .networkID')" || { echo "ERROR: could not list PowerVS networks" >&2; rc=1; net_ids=""; }
        for net_id in ${net_ids}
        do
            echo "Deleting network ${net_id}"
            delete_if_present "${net_id}" list_subnet_ids -- ibmcloud pi subnet delete "${net_id}" || rc=1
        done
    done
    return "${rc}"
}

# Destroy the cluster based on the set configuration / tfvars.
# Sets DESTROY_RC and NAME_PREFIX; a failed destroy must not hide the failure.
function destroy_upi_cluster() {
    echo "destroy terraform to build PowerVS UPI cluster"

    cp "${CLUSTER_PROFILE_DIR}"/ssh-privatekey "${IBMCLOUD_HOME}"/ocp4-upi-powervs/data/id_rsa
    cp "${CLUSTER_PROFILE_DIR}"/ssh-publickey "${IBMCLOUD_HOME}"/ocp4-upi-powervs/data/id_rsa.pub
    chmod 0600 "${IBMCLOUD_HOME}"/ocp4-upi-powervs/data/id_rsa

    cp "${CLUSTER_PROFILE_DIR}/pull-secret" "${IBMCLOUD_HOME}"/ocp4-upi-powervs/data/pull-secret.txt
    echo "Copied the pull secret"

    # Loads the tfvars if it exists in the shared directory
    if [ ! -f "${SHARED_DIR}"/var-multi-arch-upi.tfvars ]
    then
        echo "No tfvars provided. exiting..."
        exit 0
    fi

    cp "${SHARED_DIR}"/var-multi-arch-upi.tfvars "${IBMCLOUD_HOME}"/ocp4-upi-powervs/var-multi-arch-upi.tfvars 
    echo "UPI TFVARS copied: ${IBMCLOUD_HOME}"/ocp4-upi-powervs/var-multi-arch-upi.tfvars

    # Loads the tfstate if it exists in the shared directory
    if [ ! -f "${SHARED_DIR}"/terraform.tfstate ]
    then
        echo "No tfstate file provided"
        exit 0
    fi

    # Resource name prefix of this cluster, taken from the managed PowerVS key ("<prefix>keypair") or,
    # when there is no key in the state, the public network ("<prefix>pub-net") recorded in the state.
    # Root outputs are only written to the state after a fully successful apply, so they cannot be used here.
    # Only a "p-px-" prefix is trusted; otherwise NAME_PREFIX stays empty and no sweep is done.
    NAME_PREFIX="$(jq -r '[.resources[]? | select(.mode == "managed") | .type as $t | .instances[]?.attributes
        | if $t == "ibm_pi_key" then ((.name // .pi_key_name // "") | select(endswith("keypair")) | sub("keypair$"; ""))
          elif $t == "ibm_pi_network" then ((.pi_network_name // "") | select(endswith("pub-net")) | sub("pub-net$"; ""))
          else empty end
        | select(startswith("p-px-"))][0] // ""' "${SHARED_DIR}"/terraform.tfstate)" || NAME_PREFIX=""

    # Destroys the current installation for this run
    echo "Running init"
    DESTROY_PHASE="init"
    if ! "${IBMCLOUD_HOME_FOLDER}"/ocp-install-dir/terraform -chdir="${IBMCLOUD_HOME}"/ocp4-upi-powervs/ init -upgrade -no-color
    then
        DESTROY_RC=1
        return
    fi
    echo "Running destroy"
    DESTROY_PHASE="destroy"
    OUTPUT="yes"
    "${IBMCLOUD_HOME_FOLDER}"/ocp-install-dir/terraform -chdir="${IBMCLOUD_HOME}"/ocp4-upi-powervs/ destroy \
        -var-file="${SHARED_DIR}"/var-multi-arch-upi.tfvars -auto-approve -no-color \
        -state="${SHARED_DIR}"/terraform.tfstate \
        | sed '/.client-certificate-data/d; /.token/d; /.client-key-data/d; /- name: /d; /Login to the console with user/d' | \
                while read LINE
                do
                    if [[ "${LINE}" == "BEGIN RSA PRIVATE KEY" ]]
                    then
                    OUTPUT=""
                    fi
                    if [ ! -z "${OUTPUT}" ]
                    then
                        echo "${LINE}"
                    fi
                    if [[ "${LINE}" == "END RSA PRIVATE KEY" ]]
                    then
                    OUTPUT="yes"
                    fi
                done
    DESTROY_RC=${PIPESTATUS[0]}
    echo "Finished Running"
}

############################################################
# Execution Path

trap 'error_handler $? $LINENO' ERR

echo "Invoking upi deprovision heterogeneous powervs"

DESTROY_RC=0
DESTROY_PHASE="destroy"
NAME_PREFIX=""

setup_home
setup_ibmcloud_cli
download_terraform_binary
download_automation_code
login_ibmcloud
destroy_upi_cluster

if [ "${DESTROY_RC}" -ne 0 ]
then
    echo "ERROR: terraform ${DESTROY_PHASE} failed (exit code ${DESTROY_RC}); sweeping leftover resources" >&2
    if [ -z "${NAME_PREFIX}" ]
    then
        echo "ERROR: cluster name prefix is unknown, refusing to sweep unscoped" >&2
        exit "${DESTROY_RC}"
    fi
    cleanup_residual "${NAME_PREFIX}" || echo "ERROR: leftover resources could not be removed" >&2
    exit "${DESTROY_RC}"
fi

echo "IBM Cloud PowerVS resources destroyed successfully $(date)"

exit 0
