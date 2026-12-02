#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# save the exit code for junit xml file generated in step gather-must-gather
# pre configuration steps before running installation, exit code 100 if failed,
# save to install-pre-config-status.txt
# post check steps after cluster installation, exit code 101 if failed,
# save to install-post-check-status.txt
EXIT_CODE=100
trap 'if [[ "$?" == 0 ]]; then EXIT_CODE=0; fi; echo "${EXIT_CODE}" > "${SHARED_DIR}/install-pre-config-status.txt"' EXIT TERM

function run_command() {
    local CMD="$1"
    echo "Running Command: ${CMD}"
    eval "${CMD}"
}

# run_command, with the secrets named after the command elided from the echoed line. The VHD
# copy path puts a storage account key and a read-capable SAS URL on the command line, and these
# job logs are public -- run_command would publish both. The values are quoted inside the
# substitution so a '?' or '/' in a SAS URL or a base64 key is matched literally rather than as
# a glob.
function run_command_redacted() {
    local CMD="$1"; shift
    local SHOWN="${CMD}" secret
    for secret in "$@"; do
        [[ -n "${secret}" ]] && SHOWN="${SHOWN//"${secret}"/<redacted>}"
    done
    echo "Running Command: ${SHOWN}"
    eval "${CMD}"
}

function run_command_with_retries()
{
    local try=0 cmd="$1" retries="${2:-}" ret=0 max
    [[ -z ${retries} ]] && max="20" || max=${retries}
    echo "Trying ${max} times max to run '${cmd}'"

    eval "${cmd}" || ret=$?
    while [ "${ret}" != "0" ] && [ ${try} -lt "${max}" ]; do
        echo "'${cmd}' did not return success, waiting 60 sec....."
        sleep 60
        try=$((try + 1))
        ret=0
        eval "${cmd}" || ret=$?
    done
    if [ "${ret}" != "0" ]; then
        echo "Never succeed or Timeout"
        return 1
    fi
    echo "Succeed"
    return 0
}

function wait_public_dns() {
    echo "Wait public DNS - $1 take effect"
    local try=0 retries=10

    while [ "$(dig +short "$1")" == "" ] && [ "$try" -lt "$retries" ]; do
        echo "$1 does not take effect yet on internet, waiting..."
        sleep 60
        try=$((try + 1))
    done
    if [ "$(dig +short "$1")" == "" ]; then
        echo "!!!!!!!!!!"
        echo "Something wrong, pls check your dns provider"
        return 4
    fi
    return 0

}

# Find an unused CIDR of the requested family and prefix length.
# mode=contained: fully inside the VNET prefixes, no overlap with existing subnets.
# mode=expand: a private/ULA CIDR that does not overlap the VNET prefixes (caller
#              must add it to the VNET before creating a subnet).
# Prints the CIDR on stdout, or exits 1 if none fit.
# usage:
#   find_available_cidr contained ipv4 24 "${vnet_prefixes}" "${existing_subnets}"
#   find_available_cidr expand ipv4 24 "${vnet_prefixes}" ""
function find_available_cidr() {
    local mode="$1"
    local family="$2"
    local prefixlen="$3"
    local vnet_prefixes="$4"
    local existing_prefixes="$5"

    CIDR_MODE="${mode}" CIDR_FAMILY="${family}" CIDR_PREFIXLEN="${prefixlen}" \
    VNET_PREFIXES="${vnet_prefixes}" EXISTING_PREFIXES="${existing_prefixes}" \
    python3 <<'PY'
import ipaddress
import os
import sys

mode = os.environ["CIDR_MODE"]
family = os.environ["CIDR_FAMILY"]
prefixlen = int(os.environ["CIDR_PREFIXLEN"])
version = 4 if family == "ipv4" else 6

def parse_cidrs(raw):
    cidrs = []
    for token in raw.replace(",", " ").split():
        token = token.strip()
        if not token or token.lower() == "null":
            continue
        try:
            cidrs.append(ipaddress.ip_network(token, strict=False))
        except ValueError as exc:
            print(f"Skipping invalid CIDR {token!r}: {exc}", file=sys.stderr)
    return cidrs

vnets = [n for n in parse_cidrs(os.environ.get("VNET_PREFIXES", "")) if n.version == version]
existing = [n for n in parse_cidrs(os.environ.get("EXISTING_PREFIXES", "")) if n.version == version]

def emit(candidate):
    print(candidate.with_prefixlen)
    sys.exit(0)

if mode == "contained":
    if not vnets:
        print(f"ERROR: no IPv{version} prefixes in VNET address space", file=sys.stderr)
        sys.exit(1)
    for vnet in vnets:
        if vnet.prefixlen > prefixlen:
            print(f"Skipping {vnet}: too small to contain a /{prefixlen}", file=sys.stderr)
            continue
        for candidate in vnet.subnets(new_prefix=prefixlen):
            if any(candidate.overlaps(other) for other in existing):
                continue
            emit(candidate)
    print(f"ERROR: no unused IPv{version}/{prefixlen} remains inside the VNET", file=sys.stderr)
    sys.exit(1)

# mode == expand: pick a private/ULA block that does not overlap current VNET prefixes
occupied = vnets
if version == 4:
    pools = [
        ipaddress.ip_network("10.0.0.0/8"),
        ipaddress.ip_network("172.16.0.0/12"),
        ipaddress.ip_network("192.168.0.0/16"),
    ]
    for pool in pools:
        if pool.prefixlen > prefixlen:
            continue
        for candidate in pool.subnets(new_prefix=prefixlen):
            if any(candidate.overlaps(other) for other in occupied):
                continue
            emit(candidate)
else:
    for i in range(0, 65536):
        candidate = ipaddress.ip_network(f"fd00:{i:x}::/{prefixlen}")
        if any(candidate.overlaps(other) for other in occupied):
            continue
        emit(candidate)

print(f"ERROR: no unused IPv{version}/{prefixlen} private/ULA range found", file=sys.stderr)
sys.exit(1)
PY
}

#####################################
##############Initialize#############
#####################################
# dump out from 'openshift-install coreos print-stream-json' on 4.10.0-rc.1
bastion_source_vhd_uri="${BASTION_VHD_URI}"

CLUSTER_NAME="${NAMESPACE}-${UNIQUE_HASH}"
bastion_name="${CLUSTER_NAME}-bastion"
bastion_ignition_file="${SHARED_DIR}/${CLUSTER_NAME}-bastion.ign"

if [[ ! -f "${bastion_ignition_file}" ]]; then
  echo "'${bastion_ignition_file}' not found, abort." && exit 1
fi

metadata_file="${SHARED_DIR}/metadata.json"
if [ -z "${RESOURCE_GROUP}" ]; then
  rg_file="${SHARED_DIR}/resourcegroup"
  if [ -f "${rg_file}" ]; then
    bastion_rg=$(cat "${rg_file}")
  elif [ -f "${metadata_file}" ]; then
    bastion_rg="$(jq -r .infraID "${metadata_file}")-rg"
  else
    echo "Could not determine the resource group name!"
    exit 1
  fi
else
  bastion_rg="${RESOURCE_GROUP}"
fi

bastion_subnet=""
bastion_nsg=""
if [ -z "${VNET_NAME}" ]; then
  vnet_file="${SHARED_DIR}/customer_vnet_subnets.yaml"
  if [ -f "${vnet_file}" ]; then
    bastion_vnet_name=$(yq-go r "${vnet_file}" 'platform.azure.virtualNetwork')
  elif [ -f "${metadata_file}" ]; then
    # Standard IPI case - get VNET name from infraID
    infra_id=$(jq -r .infraID "${SHARED_DIR}/metadata.json")
    bastion_vnet_name="${infra_id}-vnet"
    # Do NOT set bastion_subnet or bastion_nsg here - let them be created below
  else
    echo "Could not determine the bastion vnet name!"
    exit 1
  fi
else
  bastion_vnet_name="${VNET_NAME}"
fi

# The VNET normally lives in the same resource group as the bastion, and everything below assumed
# that. VNET_RESOURCE_GROUP breaks the two apart for the case where the VNET is a shared, permanent
# fixture that the run must not own: the bastion and all of its disposable resources go into
# ${bastion_rg}, which the caller can delete wholesale at teardown, while the subnet is carved out
# of a VNET in ${bastion_vnet_rg} that outlives the run.
#
# Default is empty, which keeps ${bastion_vnet_rg} == ${bastion_rg} and every command identical to
# what it was before.
if [ -z "${VNET_RESOURCE_GROUP}" ]; then
  bastion_vnet_rg="${bastion_rg}"
else
  bastion_vnet_rg="${VNET_RESOURCE_GROUP}"
fi
echo "bastion resource group: ${bastion_rg}"
echo "vnet resource group   : ${bastion_vnet_rg}"

# The Azure Stack path builds the NIC inside an ARM template, where resourceId() always resolves
# in the deployment's own resource group. There is no way to point it at a VNET elsewhere without
# rewriting the template, and no Azure Stack job needs this, so refuse rather than silently
# deploying against a VNET that does not exist.
if [[ "${bastion_vnet_rg}" != "${bastion_rg}" && "${CLUSTER_TYPE}" == "azurestack" ]]; then
    echo "ERROR: VNET_RESOURCE_GROUP is not supported on azurestack."
    exit 1
fi

#####################################
###############Log In################
#####################################
# az should already be there
command -v az
az --version

# set the parameters we'll need as env vars
AZURE_AUTH_LOCATION="${CLUSTER_PROFILE_DIR}/osServicePrincipal.json"
AZURE_AUTH_CLIENT_ID="$(<"${AZURE_AUTH_LOCATION}" jq -r .clientId)"
AZURE_AUTH_CLIENT_SECRET="$(<"${AZURE_AUTH_LOCATION}" jq -r .clientSecret)"
AZURE_AUTH_TENANT_ID="$(<"${AZURE_AUTH_LOCATION}" jq -r .tenantId)"
AZURE_AUTH_SUBSCRIPTION_ID="$(<"${AZURE_AUTH_LOCATION}" jq -r .subscriptionId)"

# log in with az
if [[ "${CLUSTER_TYPE}" == "azuremag" ]]; then
    az cloud set --name AzureUSGovernment
elif [[ "${CLUSTER_TYPE}" == "azurestack" ]]; then
    if [ ! -f "${CLUSTER_PROFILE_DIR}/cloud_name" ]; then
        echo "Unable to get specific ASH cloud name!"
        exit 1
    fi
    cloud_name=$(< "${CLUSTER_PROFILE_DIR}/cloud_name")

    AZURESTACK_ENDPOINT=$(cat "${SHARED_DIR}"/AZURESTACK_ENDPOINT)
    SUFFIX_ENDPOINT=$(cat "${SHARED_DIR}"/SUFFIX_ENDPOINT)

    if [[ -f "${CLUSTER_PROFILE_DIR}/ca.pem" ]]; then
        cp "${CLUSTER_PROFILE_DIR}/ca.pem" /tmp/ca.pem
        cat /usr/lib64/az/lib/python*/site-packages/certifi/cacert.pem >> /tmp/ca.pem
        export REQUESTS_CA_BUNDLE=/tmp/ca.pem
    fi
    az cloud register \
        -n "${cloud_name}" \
        --endpoint-resource-manager "${AZURESTACK_ENDPOINT}" \
        --suffix-storage-endpoint "${SUFFIX_ENDPOINT}"
    az cloud set --name "${cloud_name}"
    az cloud update --profile 2019-03-01-hybrid
else
    az cloud set --name AzureCloud
fi
az login --service-principal -u "${AZURE_AUTH_CLIENT_ID}" -p "${AZURE_AUTH_CLIENT_SECRET}" --tenant "${AZURE_AUTH_TENANT_ID}" --output none
az account set --subscription "${AZURE_AUTH_SUBSCRIPTION_ID}"

#####################################
##########Create Bastion#############
#####################################
if [[ -z "${BASTION_BOOT_IMAGE}" ]]; then
    echo "azure vhd uri: ${bastion_source_vhd_uri}"

    echo "Create a Storage Account for bastion vhd"
    # 'account_name' must have length less than 24, so hardcode the basion sa name
    sa_name_prefix=$(echo "${NAMESPACE}" | sed "s/ci-op-//" | sed 's/[-_]//g')
    sa_name="${sa_name_prefix}${UNIQUE_HASH}basa"
    run_command_with_retries "az storage account create -g ${bastion_rg} --name ${sa_name} --kind StorageV2 --sku Standard_LRS" "5"
    account_key=$(az storage account keys list -g "${bastion_rg}" --account-name "${sa_name}" --query "[0].value" -o tsv)

    echo "Copy bastion vhd from public blob URI to the bastion Storage Account"
    storage_contnainer="${bastion_name}vhd"
    vhd_name=$(basename "${bastion_source_vhd_uri}")
    status="unknown"
    run_command_redacted "az storage container create --name ${storage_contnainer} --account-name ${sa_name} --account-key ${account_key}" "${account_key}" &&
    run_command_redacted "az storage blob copy start --account-name ${sa_name} --account-key ${account_key} --destination-blob ${vhd_name} --destination-container ${storage_contnainer} --source-uri '${bastion_source_vhd_uri}'" "${account_key}" || exit 2
    bastion_url_expiry=$(date -u -d "10 hours" '+%Y-%m-%dT%H:%MZ')
    bastion_url=$(az storage blob generate-sas -c "${storage_contnainer}" -n "${vhd_name}" --https-only --full-uri --permissions r --expiry "${bastion_url_expiry}" --account-name "${sa_name}" --account-key "${account_key}" -o tsv)
    try=0 retries=30 interval=60
    while [ "${status}" != "success" ] && [ "$try" -lt "$retries" ]; do
        echo "check copy complete, ${try} try..."
        if [[ "${CLUSTER_TYPE}" == "azurestack" ]]; then
            cmd="az storage blob show --container-name ${storage_contnainer} --name '${vhd_name}' --account-name ${sa_name} --account-key ${account_key} -o tsv --query properties.copy.status"
        else
            cmd="az storage blob show --blob-url '${bastion_url}' -o tsv --query properties.copy.status"
        fi
        # Both branches carry a secret: the azurestack one the account key, the other a
        # read-capable SAS URL valid for 10 hours. Echo the command with those elided.
        shown="${cmd//"${account_key}"/<redacted>}"
        shown="${shown//"${bastion_url}"/<redacted SAS URL>}"
        echo "Command: ${shown}"
        status=$(eval "$cmd" || echo "pending")
        echo "Status: $status"
        sleep "$interval"
        try=$((try + 1))
    done
    if [ "$status" != "success" ]; then
        echo  "Something wrong, copy timeout or failed!"
        exit 2
    fi
    vhd_blob_url=$(az storage blob url --account-name "${sa_name}" --account-key "${account_key}" -c "${storage_contnainer}" -n "${vhd_name}" -o tsv)

    echo "Deploy the bastion image from bastion vhd"
    run_command "az image create --resource-group ${bastion_rg} --name '${bastion_name}-image' --source ${vhd_blob_url} --os-type Linux --storage-sku Standard_LRS" || exit 2
    bastion_image_id=$(az image show --resource-group "${bastion_rg}" --name "${bastion_name}-image" | jq -r '.id')
else
    bastion_image_id=${BASTION_BOOT_IMAGE}
fi

open_port="22 873 3128 3129 5000 6001 6002 12000-65535"
if [[ -z "${bastion_subnet}" ]] && [[ -z "${bastion_nsg}" ]]; then
    echo "Create bastion subnet"
    bastion_nsg="${bastion_name}-nsg" bastion_subnet="${bastion_name}Subnet"
    run_command "az network nsg create -g ${bastion_rg} -n ${bastion_nsg}"
    run_command "az network nsg rule create -g ${bastion_rg} --nsg-name '${bastion_nsg}' -n '${bastion_name}-allow' --priority 1000 --access Allow --source-port-ranges '*' --destination-port-ranges ${open_port}"

    echo "Querying VNET address prefixes from ${bastion_vnet_name}..."
    vnet_address_prefixes=$(az network vnet show --resource-group "${bastion_vnet_rg}" --name "${bastion_vnet_name}" --query 'addressSpace.addressPrefixes' -o tsv)
    if [[ -z "${vnet_address_prefixes}" ]]; then
        echo "Falling back to AZURE_VNET_ADDRESS_PREFIXES / AZURE_VNET_IPV6_ADDRESS_PREFIXES"
        vnet_address_prefixes="${AZURE_VNET_ADDRESS_PREFIXES} ${AZURE_VNET_IPV6_ADDRESS_PREFIXES:-}"
    fi
    if [[ -z "${vnet_address_prefixes// /}" ]]; then
        echo "ERROR: Could not determine VNET address prefixes" && exit 1
    fi
    echo "VNET address prefixes: ${vnet_address_prefixes}"

    echo "Querying existing subnet prefixes (addressPrefix and addressPrefixes)..."
    existing_subnet_prefixes=$(az network vnet subnet list --resource-group "${bastion_vnet_rg}" --vnet-name "${bastion_vnet_name}" -o json \
        | jq -r '.[] | ((.addressPrefixes // [])[]), (.addressPrefix // empty)' | awk 'NF && $0 != "null"' | sort -u)
    echo "Existing subnet prefixes: ${existing_subnet_prefixes:-<none>}"

    echo "Finding an unused IPv4 /24 fully contained in the VNET..."
    bastion_subnet_cidr=$(find_available_cidr contained ipv4 24 "${vnet_address_prefixes}" "${existing_subnet_prefixes}") || true
    if [[ -z "${bastion_subnet_cidr}" ]]; then
        # Only ever grow a VNET this run owns. Adding an address prefix is irreversible here:
        # teardown deletes subnets but never a prefix, so expanding a VNET that outlives the run
        # permanently enlarges shared infrastructure that CI cannot recreate.
        if [[ "${bastion_vnet_rg}" != "${bastion_rg}" ]]; then
            echo "ERROR: no free IPv4 /24 in VNET ${bastion_vnet_name} (${bastion_vnet_rg})."
            echo "This VNet is outside the run's resource group (${bastion_rg}). Refusing to add an"
            echo "address prefix: teardown never removes one, and CI cannot recreate this VNet."
            exit 1
        fi
        echo "Existing VNET address space is fully allocated; adding a new IPv4 prefix..."
        bastion_subnet_cidr=$(find_available_cidr expand ipv4 24 "${vnet_address_prefixes}" "")
        echo "Selected new VNET prefix: ${bastion_subnet_cidr}"
        vnet_prefix_args=$(echo "${vnet_address_prefixes}" | tr '\n' ' ')
        run_command_with_retries "az network vnet update --resource-group ${bastion_vnet_rg} --name ${bastion_vnet_name} --address-prefixes ${vnet_prefix_args} ${bastion_subnet_cidr}" "3" || {
            echo "ERROR: failed to add address prefix ${bastion_subnet_cidr} to VNET ${bastion_vnet_name}"
            exit 1
        }
        vnet_address_prefixes="${vnet_address_prefixes} ${bastion_subnet_cidr}"
    fi
    echo "Found available IPv4 subnet: ${bastion_subnet_cidr}"

    if [[ "${CLUSTER_TYPE}" == "azurestack" ]]; then
        # for ash wwt, the parameter name get changed
        vnet_subnet_address_parameter="--address-prefix ${bastion_subnet_cidr}"
    else
        vnet_subnet_address_parameter="--address-prefixes ${bastion_subnet_cidr}"
    fi
    if [[ "${IP_FAMILY}" == *"DualStack"* ]]; then
        echo "Finding an unused IPv6 /64 fully contained in the VNET..."
        bastion_subnet_cidr_ipv6=$(find_available_cidr contained ipv6 64 "${vnet_address_prefixes}" "${existing_subnet_prefixes}") || true
        if [[ -z "${bastion_subnet_cidr_ipv6}" ]]; then
            # Same reasoning as the IPv4 branch above: never grow a VNET the run does not own.
            if [[ "${bastion_vnet_rg}" != "${bastion_rg}" ]]; then
                echo "ERROR: no free IPv6 /64 in VNET ${bastion_vnet_name} (${bastion_vnet_rg})."
                echo "This VNet is outside the run's resource group (${bastion_rg}). Refusing to add an"
                echo "address prefix: teardown never removes one, and CI cannot recreate this VNet."
                exit 1
            fi
            echo "Existing VNET IPv6 address space is fully allocated; adding a new IPv6 prefix..."
            bastion_subnet_cidr_ipv6=$(find_available_cidr expand ipv6 64 "${vnet_address_prefixes}" "")
            echo "Selected new VNET IPv6 prefix: ${bastion_subnet_cidr_ipv6}"
            vnet_prefix_args=$(echo "${vnet_address_prefixes}" | tr '\n' ' ')
            run_command_with_retries "az network vnet update --resource-group ${bastion_vnet_rg} --name ${bastion_vnet_name} --address-prefixes ${vnet_prefix_args} ${bastion_subnet_cidr_ipv6}" "3" || {
                echo "ERROR: failed to add address prefix ${bastion_subnet_cidr_ipv6} to VNET ${bastion_vnet_name}"
                exit 1
            }
            vnet_address_prefixes="${vnet_address_prefixes} ${bastion_subnet_cidr_ipv6}"
        fi
        echo "Found available IPv6 subnet: ${bastion_subnet_cidr_ipv6}"
        vnet_subnet_address_parameter="${vnet_subnet_address_parameter} ${bastion_subnet_cidr_ipv6}"
    fi
    # The NSG stays in ${bastion_rg} so it is torn down with the rest of the run, but the subnet is
    # created in ${bastion_vnet_rg}. A bare --network-security-group name is resolved in the
    # subnet's own group, so the association has to be made by resource ID once the two differ.
    bastion_nsg_ref="${bastion_nsg}"
    if [[ "${bastion_vnet_rg}" != "${bastion_rg}" ]]; then
        bastion_nsg_ref="$(az network nsg show -g "${bastion_rg}" -n "${bastion_nsg}" --query id -o tsv)"
        if [[ -z "${bastion_nsg_ref}" ]]; then
            echo "ERROR: could not resolve the resource ID of nsg '${bastion_nsg}' in '${bastion_rg}'." && exit 1
        fi
    fi
    run_command "az network vnet subnet create -g ${bastion_vnet_rg} --vnet-name ${bastion_vnet_name} -n ${bastion_subnet} ${vnet_subnet_address_parameter} --network-security-group ${bastion_nsg_ref}" || exit 2
else
    # bastion subnet and nsg already exist, create additional nsg rule
    run_command "az network nsg rule create -g ${bastion_rg} --nsg-name '${bastion_nsg}' -n '${bastion_name}-allow' --priority 1000 --access Allow --source-port-ranges '*' --destination-port-ranges ${open_port}"
fi

# Explicit ICMP from the VNET so cluster nodes can reach the bastion. The TCP
# allow rule above does not cover ICMP; do not rely only on default NSG rules.
run_command "az network nsg rule create -g ${bastion_rg} --nsg-name '${bastion_nsg}' -n '${bastion_name}-allow-icmp' --priority 1001 --access Allow --protocol Icmp --source-address-prefixes VirtualNetwork --destination-address-prefixes '*' --destination-port-ranges '*'"

echo "Create bastion vm"
if [[ "${CLUSTER_TYPE}" == "azurestack" ]]; then
    workdir=$(mktemp -d)
    bastion_vm_arm_template="${workdir}/bastion_vm.json"
    cat > "${bastion_vm_arm_template}" << EOF
{
    "\$schema": "https://schema.management.azure.com/schemas/2015-01-01/deploymentTemplate.json#",
    "contentVersion": "1.0.0.0",
    "parameters": {
        "vmName" : {
            "type" : "string",
            "minLength" : 1
        },
        "vnetName" : {
            "type" : "string",
            "minLength" : 1
        },
        "subnetName" : {
            "type" : "string",
            "minLength" : 1
        },
        "vmSize" : {
            "type" : "string",
            "minLength" : 1,
            "defaultValue" : "Standard_DS4_v2"
        },
        "vmImageId" : {
            "type" : "string",
            "minLength" : 1
        },
        "ignitionContent" : {
            "type" : "string",
            "minLength" : 1
        }
    },
    "variables": {
        "location" : "[resourceGroup().location]",
        "nicName" : "[concat(parameters('vmName'), 'VMNic')]",
        "virtualNetworkID" : "[resourceId('Microsoft.Network/virtualNetworks', parameters('vnetName'))]",
        "SubnetRef" : "[concat(variables('virtualNetworkID'), '/subnets/', parameters('subnetName'))]",
        "PublicIpAddressName" : "[concat(parameters('vmName'), 'PublicIP')]"
    },
    "resources": [
        {
            "type": "Microsoft.Network/publicIPAddresses",
            "apiVersion": "2017-10-01",
            "name": "[variables('PublicIpAddressName')]",
            "location": "[variables('location')]",
            "dependsOn": [],
            "tags": {},
            "properties": {
                "publicIPAllocationMethod": null
            }
        },
        {
            "type": "Microsoft.Network/networkInterfaces",
            "apiVersion": "2015-06-15",
            "name": "[variables('nicName')]",
            "location": "[variables('location')]",
            "dependsOn": [
                "[concat('Microsoft.Network/publicIpAddresses/', variables('PublicIpAddressName'))]"
            ],
            "tags": {},
            "properties": {
                "ipConfigurations": [
                    {
                        "name": "vmIpConfig",
                        "properties": {
                            "privateIPAllocationMethod": "Dynamic",
                            "subnet": {
                                "id": "[variables('SubnetRef')]"
                            },
                            "publicIPAddress": {
                                "id": "[resourceId('Microsoft.Network/publicIPAddresses', variables('PublicIpAddressName'))]"
                            }
                        }
                    }
                ]
            }
        },
        {
            "type": "Microsoft.Compute/virtualMachines",
            "apiVersion": "2017-12-01",
            "name": "[parameters('vmName')]",
            "location": "[variables('location')]",
            "dependsOn": [
                "[concat('Microsoft.Network/networkInterfaces/', variables('nicName'))]"
            ],
            "tags": {},
            "properties": {
                "hardwareProfile": {
                    "vmSize": "[parameters('vmSize')]"
                },
                "networkProfile": {
                    "networkInterfaces": [
                        {
                            "id": "[resourceId('Microsoft.Network/networkInterfaces', variables('nicName'))]"
                        }
                    ]
                },
                "storageProfile": {
                    "osDisk": {
                        "createOption": "fromImage",
                        "name": null,
                        "caching": "ReadWrite",
                        "managedDisk": {
                            "storageAccountType": null
                        },
                        "diskSizeGb": 99
                    },
                    "imageReference": {
                        "id": "[parameters('vmImageId')]"
                    }
                },
                "osProfile": {
                    "computerName": "[parameters('vmName')]",
                    "adminUsername": "core",
                    "adminPassword": "NotActuallyApplied!",
                    "customData" : "[parameters('ignitionContent')]"
                }
            }
        }
    ]
}
EOF
    arm_deployment_name="${bastion_name}-arm"
    echo "Creating bastion VM via ARM deployment; ignition content is omitted from logs"
    ign_b64="$(base64 -w0 < "${bastion_ignition_file}")"
    # --output none: default az JSON includes the ignition parameter
    az deployment group create \
        --resource-group "${bastion_rg}" \
        --name "${arm_deployment_name}" \
        --template-file "${bastion_vm_arm_template}" \
        --parameters "ignitionContent=${ign_b64}" \
        --parameters "vmName=${bastion_name}" \
        --parameters "vnetName=${bastion_vnet_name}" \
        --parameters "subnetName=${bastion_subnet}" \
        --parameters "vmSize=Standard_DS1_v2" \
        --parameters "vmImageId=${bastion_image_id}" \
        --output none
else
    # 'az network nic create' resolves a bare --subnet inside the group given by --resource-group,
    # so a NIC in ${bastion_rg} cannot name a subnet that lives in ${bastion_vnet_rg}. Passing the
    # subnet's resource ID is the supported way to cross groups, and --vnet-name must then be
    # omitted. Keep the name form when the two groups are the same, so nothing changes for the
    # jobs that do not set VNET_RESOURCE_GROUP.
    if [[ "${bastion_vnet_rg}" != "${bastion_rg}" ]]; then
        bastion_subnet_id="$(az network vnet subnet show -g "${bastion_vnet_rg}" --vnet-name "${bastion_vnet_name}" -n "${bastion_subnet}" --query id -o tsv)"
        if [[ -z "${bastion_subnet_id}" ]]; then
            echo "ERROR: could not resolve the resource ID of subnet '${bastion_subnet}' in vnet '${bastion_vnet_name}' (${bastion_vnet_rg})." && exit 1
        fi
        nic_subnet_args="--subnet ${bastion_subnet_id}"
    else
        nic_subnet_args="--vnet-name ${bastion_vnet_name} --subnet ${bastion_subnet}"
    fi
    run_command "az network public-ip create --resource-group ${bastion_rg} --name ${bastion_name}PublicIPv4 --sku Standard --version IPv4"
    run_command "az network nic create --resource-group ${bastion_rg} --name ${bastion_name}NIC ${nic_subnet_args} --network-security-group ${bastion_nsg} --public-ip-address ${bastion_name}PublicIPv4"
    if [[ "${IP_FAMILY}" == *"DualStack"* ]]; then
        run_command "az network public-ip create --resource-group ${bastion_rg} --name ${bastion_name}PublicIPv6 --sku Standard --version IPv6"
        run_command "az network nic ip-config create --resource-group ${bastion_rg} --name ${bastion_name}IPv6config --nic-name ${bastion_name}NIC --private-ip-address-version IPv6 ${nic_subnet_args} --public-ip-address ${bastion_name}PublicIPv6"
    fi
    run_command "az vm create --resource-group ${bastion_rg} --name ${bastion_name} --admin-username core --admin-password 'NotActuallyApplied!' --image '${bastion_image_id}' --public-ip-sku 'Standard' --os-disk-size-gb 199 --nics ${bastion_name}NIC --size ${BASTION_VM_SIZE} --debug --custom-data '${bastion_ignition_file}' | tee '${SHARED_DIR}/${bastion_name}_output.json'"
fi

# sleep for a while to wait registry/proxy image get pulled and services boot up after vm is running
sleep 180

if [ -f "${SHARED_DIR}/${bastion_name}_output.json" ]; then
    # directly get public IP from bastion vm creation output
    bastion_private_ip=$(jq -r ".privateIpAddress" "${SHARED_DIR}/${bastion_name}_output.json" | awk -F',' '{print $1}')
    bastion_public_ip=$(jq -r ".publicIpAddress" "${SHARED_DIR}/${bastion_name}_output.json" | awk -F',' '{print $1}')
    if [[ "${IP_FAMILY}" == *"DualStack"* ]]; then
        #bastion_private_ipv6=$(jq -r ".privateIpAddress" "${SHARED_DIR}/${bastion_name}_output.json" | awk -F',' '{print $2}')
        bastion_public_ipv6=$(jq -r ".publicIpAddress" "${SHARED_DIR}/${bastion_name}_output.json" | awk -F',' '{print $2}')
    fi
else
    # for azure stack hub, no ipv6 supported
    vm_ip_info_file=$(mktemp)
    run_command "az vm list-ip-addresses --name ${bastion_name} --resource-group ${bastion_rg} | tee '${vm_ip_info_file}'" || exit 2
    bastion_private_ip=$(jq -r ".[].virtualMachine.network.privateIpAddresses[]" "${vm_ip_info_file}")
    bastion_public_ip=$(jq -r ".[].virtualMachine.network.publicIpAddresses[].ipAddress" "${vm_ip_info_file}")
fi

if [ "${bastion_public_ip}" == "" ] || [ "${bastion_private_ip}" == "" ] ; then
    echo "Did not found public or internal IP!"
    exit 1
fi

#####################################
####Register mirror registry DNS#####
#####################################
if [[ "${REGISTER_MIRROR_REGISTRY_DNS}" == "yes" ]]; then
    mirror_registry_host="${bastion_name}.mirror-registry"
    mirror_registry_dns="${mirror_registry_host}.${BASE_DOMAIN}"

    echo "Adding private DNS record for mirror registry"
    private_zone="mirror-registry.${BASE_DOMAIN}"
    dns_vnet_link_name="${bastion_name}-pvz-vnet-link"
    # Same resolution rule as the NIC: --virtual-network is looked up in --resource-group, which
    # is the zone's group, so link by VNET resource ID when the VNET lives somewhere else.
    if [[ "${bastion_vnet_rg}" != "${bastion_rg}" ]]; then
        dns_link_vnet="$(az network vnet show -g "${bastion_vnet_rg}" -n "${bastion_vnet_name}" --query id -o tsv)"
        if [[ -z "${dns_link_vnet}" ]]; then
            echo "ERROR: could not resolve the resource ID of vnet '${bastion_vnet_name}' in '${bastion_vnet_rg}'." && exit 1
        fi
    else
        dns_link_vnet="${bastion_vnet_name}"
    fi
    run_command "az network private-dns zone create -g ${bastion_rg} -n ${private_zone}" &&
    run_command "az network private-dns record-set a add-record -g ${bastion_rg} -z ${private_zone} -n ${bastion_name} -a ${bastion_private_ip}" &&
    run_command "az network private-dns link vnet create --name '${dns_vnet_link_name}' --registration-enabled false --resource-group ${bastion_rg} --virtual-network ${dns_link_vnet} --zone-name ${private_zone}" || exit 2

    echo "Adding public DNS record for mirror registry"
    cmd="az network dns record-set a add-record -g ${BASE_RESOURCE_GROUP} -z ${BASE_DOMAIN} -n ${mirror_registry_host} -a ${bastion_public_ip}"
    run_command "${cmd}" &&
    echo "az network dns record-set a remove-record -g ${BASE_RESOURCE_GROUP} -z ${BASE_DOMAIN} -n ${mirror_registry_host} -a ${bastion_public_ip} || :" >>"${SHARED_DIR}/remove_resources_by_cli.sh"

#    wait_public_dns "${mirror_registry_dns}" || exit 2
    echo "Waiting for ${mirror_registry_dns} to be ready..." && sleep 120s
    # save mirror registry dns info
    echo "${mirror_registry_dns}:5000" > "${SHARED_DIR}/mirror_registry_url"
fi

#####################################
#########Save Bastion Info###########
#####################################
echo "${bastion_public_ip}" > "${SHARED_DIR}/bastion_public_address"
echo "${bastion_private_ip}" > "${SHARED_DIR}/bastion_private_address"
if [[ "${IP_FAMILY}" == *"DualStack"* ]]; then
    echo "${bastion_public_ipv6}" > "${SHARED_DIR}/bastion_ipv6_address"
fi
echo "core" > "${SHARED_DIR}/bastion_ssh_user"

proxy_credential=$(cat /var/run/vault/proxy/proxy_creds)
proxy_public_url="http://${proxy_credential}@${bastion_public_ip}:3128"
proxy_private_url="http://${proxy_credential}@${bastion_private_ip}:3128"
echo "${proxy_public_url}" > "${SHARED_DIR}/proxy_public_url"
echo "${proxy_private_url}" > "${SHARED_DIR}/proxy_private_url"

# echo proxy IP to ${SHARED_DIR}/proxyip
echo "${bastion_public_ip}" > "${SHARED_DIR}/proxyip"

echo "Sleeping 5 mins, make sure that the bastion host is fully started."
sleep 300
