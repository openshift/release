#!/bin/bash

set -euo pipefail
# Bash 4.4's "shopt -s inherit_errexit" is deliberately NOT used (the Bash version of the step image is
# not guaranteed). The JSON helpers below are called as $(helper), where errexit is not inherited, so
# each of them propagates failures of its nested $(...) calls explicitly with "|| return 1".

trap 'CHILDREN=$(jobs -p); if test -n "${CHILDREN}"; then kill ${CHILDREN} && wait; fi' TERM

# Development Assumptions:
# - jq, yq-v4, openshift-install are installed

##### Constants
IBMCLOUD_HOME=/tmp/ibmcloud
export IBMCLOUD_HOME

REGION="${LEASED_RESOURCE}"
export REGION

# WORKSPACE_NAME is derived from the PowerVS (mapped) region, not the VPC region.
# get_powervs_region is defined below; call it once REGION is known.
# (Evaluated at first use in cleanup_prior/configure_automation where POWERVS_REGION is also needed.)

POWERVS_AUTOMATION_COMMIT="7a5e7809394163eb521340fa5c8466c559d0b4cd"
export POWERVS_AUTOMATION_COMMIT

PATH=${PATH}:/tmp:"${IBMCLOUD_HOME}/ocp-install-dir"
export PATH

RESOURCE_GROUP=$(yq-v4 -r '.platform.ibmcloud.resourceGroupName' "${SHARED_DIR}/install-config.yaml")
export RESOURCE_GROUP

##### Functions
# die prints an error message to stderr and exits
function die() {
    echo "ERROR: $*" >&2
    exit 1
}

function get_powervs_region() {
    local region="${1}"
    case "${region}" in
        ("us-south") echo "dal10" ;;
        ("us-east") echo "wdc06" ;;
        ("br-sao") echo "sao01" ;;
        ("ca-tor") echo "tor01" ;;
        ("ca-mon") echo "mon01" ;;
        ("eu-de") echo "eu-de-1" ;;
        ("eu-gb") echo "lon06" ;;
        ("eu-es") echo "mad02" ;;
        ("au-syd") echo "syd05" ;;
        ("jp-tok") echo "tok04" ;;
        ("jp-osa") echo "osa21" ;;
        (*) echo "${region}" ;;
    esac
}

# ---------------------------------------------------------------------------------------------
# IBM Cloud CLI JSON handling
#
# Every ibmcloud command whose stdout is parsed as JSON goes through run_ibmcloud_json, which keeps
# stdout and stderr apart (stderr is never fed to jq) and preserves the real exit status. The parsers
# below accept exactly ONE response shape per command and call jq's error() on anything else, so a
# schema mismatch is fatal instead of silently becoming "no match". No field aliases are accepted.
#
# Response shapes accepted. The plugins are installed unpinned (see setup_ibmcloud_cli, which prints
# and saves "ibmcloud plugin list" as version evidence), so these
# shapes are based on the plugin builds inspected offline (power-iaas 1.10.0, tg-cli 0.8.24) and on
# what other step-registry scripts already consume; none was captured from a live response:
#   resource groups --output json  : [ {id, name, ...} ]
#   tg gateways --output json      : [ {id, name, resource_group: {id}, ...} ]
#   tg connections GW --all-pages --output json: [ {id, name, ...} ]   (UNVERIFIED, see get_tg_connection_id)
#   is vpcs --output json          : [ {name, ...} ]
#   is vpc NAME --output json      : {name, crn, ...}
#   pi workspace ls --json         : {Payload: {workspaces: [ {name, details: {crn}} ]}}
#   pi instance ls --json          : {pvmInstances: [ {id, name, ...} ]}   (PVMInstanceReferenceV2)
#   pi ssh-key ls --json           : {sshKeys: [ {name, sshKey, ...} ]}
#   pi subnet ls --json            : {networks: [ {name, networkID, type, ...} ]}
#   pi instance get ID --json      : {networks: [ {networkID, ipAddress, macAddress, externalIP?, ...} ]}
#   pi image ls --json             : {images: [ {name, imageID, ...} ]}
# ---------------------------------------------------------------------------------------------

# Shared jq helpers. nes: non-empty (not whitespace-only) string; tok: non-empty string without
# whitespace (used for IDs); kind: describes a value for diagnostics without printing its contents.
JQ_DEFS='
def nes: type == "string" and test("\\S");
def tok: type == "string" and test("^\\S+$");
def kind: if type == "object" then "object with keys [" + (keys | join(",")) + "]" else type end;
'

# run_ibmcloud_json <description> <ibmcloud args...>
# Runs ibmcloud with stdout and stderr captured separately. A non-zero exit status is fatal and the
# diagnostics include both streams. On success stdout must be exactly one JSON document; stderr
# (informational output) is reported but never mixed into the JSON. Prints the JSON on stdout.
function run_ibmcloud_json() {
    local description="${1}"
    shift
    local out_file err_file rc=0 stdout stderr
    out_file=$(mktemp) || die "mktemp failed while trying to ${description}"
    err_file=$(mktemp) || { rm -f "${out_file}"; die "mktemp failed while trying to ${description}"; }
    ibmcloud "$@" >"${out_file}" 2>"${err_file}" || rc=$?
    stdout=$(<"${out_file}")
    stderr=$(<"${err_file}")
    rm -f "${out_file}" "${err_file}"

    if [ "${rc}" -ne 0 ]; then
        die "failed to ${description} (ibmcloud $* exited with rc=${rc}); stderr: ${stderr:0:4000}; stdout: ${stdout:0:2000}"
    fi

    local check_rc=0 check_err
    check_err=$(printf '%s' "${stdout}" | jq -s 'if length == 1 then empty else error("expected exactly one JSON document, got \(length)") end' 2>&1 >/dev/null) || check_rc=$?
    if [ "${check_rc}" -ne 0 ]; then
        die "failed to ${description}: ibmcloud $* did not write exactly one valid JSON document to stdout (jq rc=${check_rc}: ${check_err}); stderr: ${stderr:0:4000}; stdout (first 500 chars): ${stdout:0:500}"
    fi

    if [ -n "${stderr}" ]; then
        echo "NOTE: ibmcloud $* wrote to stderr (ignored, exit status 0): ${stderr:0:2000}" >&2
    fi
    printf '%s\n' "${stdout}"
}

# log_json_shape <label> <json>
# Prints the distinct key paths of a JSON document (array indexes collapsed to "[]", never any
# values, so nothing sensitive) to stderr and, when ARTIFACT_DIR is set, to
# ${ARTIFACT_DIR}/json-shapes.txt. Purely diagnostic: failures are ignored.
function log_json_shape() {
    local label="${1}" json="${2}" shape
    shape=$(printf '%s' "${json}" | jq -r '[paths | map(if type == "number" then "[]" else . end) | join(".")] | unique | join(", ")' 2>/dev/null) || return 0
    echo "SHAPE ${label}: ${shape}" >&2
    if [ -n "${ARTIFACT_DIR:-}" ]; then
        echo "${label}: ${shape}" >> "${ARTIFACT_DIR}/json-shapes.txt" || true
    fi
    return 0
}

# jq_checked <what> <json> <jq args...>
# Runs jq on the given JSON. Any jq failure (including the error() calls the parsers use to flag
# schema mismatches) is fatal and reports jq's own message.
function jq_checked() {
    local what="${1}" json="${2}"
    shift 2
    [ -n "${json}" ] || die "${what}: no JSON input"
    local out rc=0 err_file err
    err_file=$(mktemp) || die "mktemp failed while checking ${what}"
    out=$(printf '%s' "${json}" | jq "$@" 2>"${err_file}") || rc=$?
    err=$(<"${err_file}")
    rm -f "${err_file}"
    if [ "${rc}" -ne 0 ]; then
        die "${what}: ${err}"
    fi
    printf '%s\n' "${out}"
}

# get_resource_group_id <name>: prints the ID of the resource group with exactly this name.
function get_resource_group_id() {
    local name="${1}" json
    json=$(run_ibmcloud_json "list resource groups" resource groups --output json) || return 1
    jq_checked "resource group lookup" "${json}" -r --arg name "${name}" "${JQ_DEFS}"'
        if type != "array" then error("expected a top-level array, got " + kind) else . end
        | to_entries
        | map(.key as $i | .value
            | if type == "object" and (.name | nes) and (.id | tok) then .
              else error("resource groups[\($i)] must be an object with a non-empty \"name\" and \"id\"") end)
        | map(select(.name == $name)) as $m
        | if ($m | length) == 0 then error("resource group \($name) was not found")
          elif ($m | length) > 1 then error("resource group \($name) matched \($m | length) entries")
          else $m[0].id end'
}

# get_transit_gateway_ids <resource_group_id> <gateway_name>: prints a JSON array of the IDs of the
# gateways with exactly this name in this resource group (possibly empty).
function get_transit_gateway_ids() {
    local rg_id="${1}" name="${2}" json
    json=$(run_ibmcloud_json "list transit gateways" tg gateways --output json) || return 1
    jq_checked "transit gateway lookup" "${json}" -c --arg rg "${rg_id}" --arg name "${name}" "${JQ_DEFS}"'
        if type != "array" then error("expected a top-level array, got " + kind) else . end
        | to_entries
        | map(.key as $i | .value
            | if type == "object" and (.name | nes) then .
              else error("gateways[\($i)] must be an object with a non-empty \"name\"") end)
        | map(select(.name == $name)
            | if (.id | tok) and ((.resource_group | type) == "object") and (.resource_group.id | tok) then .
              else error("gateway \($name) must have a non-empty \"id\" and \"resource_group.id\"") end)
        | map(select(.resource_group.id == $rg) | .id)'
}

# get_vpc_names <name_prefix>: prints a JSON array of the names of the VPCs containing the prefix.
function get_vpc_names() {
    local prefix="${1}" json
    json=$(run_ibmcloud_json "list VPCs" is vpcs --output json) || return 1
    jq_checked "VPC lookup" "${json}" -c --arg prefix "${prefix}" "${JQ_DEFS}"'
        if type != "array" then error("expected a top-level array, got " + kind) else . end
        | to_entries
        | map(.key as $i | .value
            | if type == "object" and (.name | nes) then .name
              else error("vpcs[\($i)] must be an object with a non-empty \"name\"") end)
        | map(select(contains($prefix)))'
}

# get_vpc_name_and_crn <vpc_name>: prints "<name><TAB><crn>" of the VPC.
function get_vpc_name_and_crn() {
    local vpc="${1}" json
    json=$(run_ibmcloud_json "get VPC ${vpc}" is vpc "${vpc}" --output json) || return 1
    jq_checked "VPC ${vpc} details" "${json}" -r "${JQ_DEFS}"'
        if type == "object" and (.name | nes) and (.crn | tok) then [.name, .crn] | @tsv
        else error("expected an object with a non-empty \"name\" and \"crn\", got " + kind) end'
}

# get_tg_connection_id <gateway_id> <connection_name>
# Prints the ID of the single connection with exactly this name, nothing if there is none; a
# duplicate name, a malformed response or a matching entry without "id" is fatal.
# "--all-pages" is passed because "tg connections" returns one page (default limit 100) otherwise and
# a connection beyond it would be reported as "not found". tg-cli 0.8.24 advertises
# "tg connections GATEWAY_ID [--all-pages] [--limit NUMERIC_VALUE] [--output json]" (read offline
# from "tg-cli SendMetadata"); if the CI plugin lacks the flag the command fails loudly. Whether
# --all-pages keeps the bare-array output is NOT verified either. The key paths (no values) of the
# response are logged so the first CI run records the real shape.
# Accepted shape: a top-level array of connection objects with "name" and "id", mirroring what
# "ibmcloud tg gateways --output json" is already consumed as in this repository (the API wraps the
# gateways in "transit_gateways" but the CLI prints the bare array of {id, name, ...}). This is
# inferred, NOT captured: tg-cli 0.8.24 contains a "connection_id" tag only next to the route-report
# (overlapping_routes) fields, so ".connection_id" is deliberately NOT accepted. If the real output
# differs, this fails loudly with the actual shape in the message instead of reporting "not found".
function get_tg_connection_id() {
    local gw="${1}" name="${2}" json
    json=$(run_ibmcloud_json "list the connections of transit gateway ${gw}" tg connections "${gw}" --all-pages --output json) || return 1
    log_json_shape "tg connections" "${json}"
    jq_checked "transit gateway connection lookup" "${json}" -r --arg name "${name}" "${JQ_DEFS}"'
        if type != "array" then error("expected a top-level array, got " + kind) else . end
        | to_entries
        | map(.key as $i | .value
            | if type == "object" and (.name | nes) then .
              else error("connections[\($i)] must be an object with a non-empty \"name\"") end)
        | map(select(.name == $name)) as $m
        | if ($m | length) == 0 then empty
          elif ($m | length) > 1 then error("\($m | length) connections are named \($name); refusing to pick one")
          elif ($m[0].id | tok) then $m[0].id
          else error("connection \($name) has no non-empty \"id\"") end'
}

# get_workspace_crns <workspace_name>: prints a JSON array of the CRNs of the workspaces with exactly
# this name (possibly empty).
function get_workspace_crns() {
    local name="${1}" json
    json=$(run_ibmcloud_json "list PowerVS workspaces" pi workspace ls --json) || return 1
    jq_checked "PowerVS workspace lookup" "${json}" -c --arg name "${name}" "${JQ_DEFS}"'
        if type != "object" or ((.Payload | type) != "object") or ((.Payload.workspaces | type) != "array")
        then error("expected an object with a \"Payload.workspaces\" array, got " + kind) else . end
        | .Payload.workspaces
        | to_entries
        | map(.key as $i | .value
            | if type == "object" and (.name | nes) then .
              else error("Payload.workspaces[\($i)] must be an object with a non-empty \"name\"") end)
        | map(select(.name == $name)
            | if ((.details | type) == "object") and (.details.crn | tok) then .details.crn
              else error("workspace \($name) has no non-empty \"details.crn\"") end)'
}

# get_workspace_pvm_instances fetches and validates the PVM instance list for the currently targeted
# PowerVS workspace. It outputs a JSON array of objects:
# [{"id": "...", "name": "...", "is_bastion": true/false}, ...]
# The response must be {"pvmInstances": [...]} and every instance needs a non-empty "id" and "name".
# The names are required because they decide which instance is the bastion that must be preserved.
function get_workspace_pvm_instances() {
    local instance_json
    instance_json=$(run_ibmcloud_json "list PowerVS instances" pi instance ls --json) || return 1
    jq_checked "PowerVS instance list" "${instance_json}" -c "${JQ_DEFS}"'
        if type != "object" or ((.pvmInstances | type) != "array")
        then error("expected an object with a \"pvmInstances\" array, got " + kind) else . end
        | .pvmInstances
        | to_entries
        | map(.key as $i | .value
            | if type == "object" and (.id | tok) and (.name | nes)
              then {id: .id, name: .name, is_bastion: (.name | test("bastion"; "i"))}
              else error("pvmInstances[\($i)] must be an object with a non-empty \"id\" and \"name\"") end)'
}

# get_ssh_key_names <public_key>: prints a sorted JSON array of the names of the workspace SSH keys
# whose key material (type + base64 body) equals the given "<type> <body>" public key.
function get_ssh_key_names() {
    local public_key="${1}" json
    json=$(run_ibmcloud_json "list SSH keys in the PowerVS workspace" pi ssh-key ls --json) || return 1
    jq_checked "PowerVS SSH key lookup" "${json}" -c --arg pub "${public_key}" "${JQ_DEFS}"'
        def norm: gsub("^\\s+|\\s+$"; "") | [splits("\\s+")] | .[0:2] | join(" ");
        if type != "object" or ((.sshKeys | type) != "array")
        then error("expected an object with an \"sshKeys\" array, got " + kind) else . end
        | .sshKeys
        | to_entries
        | map(.key as $i | .value
            | if type == "object" and (.name | nes) and (.sshKey | nes) then .
              else error("sshKeys[\($i)] must be an object with a non-empty \"name\" and \"sshKey\"") end)
        | map(select((.sshKey | norm) == $pub) | .name)
        | unique'
}

# get_public_network_ids: prints a JSON array of the IDs of the pub-vlan networks of the workspace.
function get_public_network_ids() {
    local json
    json=$(run_ibmcloud_json "list subnets in the PowerVS workspace" pi subnet ls --json) || return 1
    jq_checked "PowerVS subnet list" "${json}" -c "${JQ_DEFS}"'
        if type != "object" or ((.networks | type) != "array")
        then error("expected an object with a \"networks\" array, got " + kind) else . end
        | .networks
        | to_entries
        | map(.key as $i | .value
            | if type == "object" and (.networkID | tok) and (.type | nes) then .
              else error("networks[\($i)] must be an object with a non-empty \"networkID\" and \"type\"") end)
        | map(select(.type == "pub-vlan") | .networkID)'
}

# get_deletable_subnet_ids: prints a JSON array of the IDs of the workspace subnets whose name does
# not contain "ocp-net".
function get_deletable_subnet_ids() {
    local json
    json=$(run_ibmcloud_json "list subnets in the PowerVS workspace" pi subnet ls --json) || return 1
    jq_checked "PowerVS subnet list" "${json}" -c "${JQ_DEFS}"'
        if type != "object" or ((.networks | type) != "array")
        then error("expected an object with a \"networks\" array, got " + kind) else . end
        | .networks
        | to_entries
        | map(.key as $i | .value
            | if type == "object" and (.networkID | tok) and (.name | nes) then .
              else error("networks[\($i)] must be an object with a non-empty \"networkID\" and \"name\"") end)
        | map(select(.name | contains("ocp-net") | not) | .networkID)'
}

# get_image_ids <image_name>: prints a JSON array of the IDs of the workspace images with this name.
function get_image_ids() {
    local name="${1}" json
    json=$(run_ibmcloud_json "list images in the PowerVS workspace" pi image ls --json) || return 1
    jq_checked "PowerVS image lookup" "${json}" -c --arg name "${name}" "${JQ_DEFS}"'
        if type != "object" or ((.images | type) != "array")
        then error("expected an object with an \"images\" array, got " + kind) else . end
        | .images
        | to_entries
        | map(.key as $i | .value
            | if type == "object" and (.name | nes) and (.imageID | tok) then .
              else error("images[\($i)] must be an object with a non-empty \"name\" and \"imageID\"") end)
        | map(select(.name == $name) | .imageID)'
}

# get_bastion_network_details <instance_json> <public_network_ids_json>
# Reads a "pi instance get --json" response ({"networks": [...]}) and prints
# "<private network ID><TAB><private MAC><TAB><public IP>". The bastion must have exactly one
# private network (a network that is not in the public list) with a MAC address, and a public IP
# (the ipAddress on a public network, else any externalIP).
function get_bastion_network_details() {
    local instance_json="${1}" public_ids="${2}"
    jq_checked "PowerVS instance details" "${instance_json}" -r --argjson pub "${public_ids}" "${JQ_DEFS}"'
        if type != "object" or ((.networks | type) != "array")
        then error("expected an object with a \"networks\" array, got " + kind) else . end
        | .networks
        | to_entries
        | map(.key as $i | .value
            | if type == "object" and (.networkID | tok) then .
              else error("networks[\($i)] must be an object with a non-empty \"networkID\"") end) as $nets
        | ($nets | map(select(.networkID as $n | $pub | any(. == $n) | not))) as $priv
        | ($nets | map(select(.networkID as $n | $pub | any(. == $n)))) as $pubnets
        | if ($priv | length) != 1 then error("expected exactly one private network, found \($priv | length)") else . end
        | if ($priv[0].macAddress | nes) | not then error("the private network has no non-empty \"macAddress\"") else . end
        | ([$pubnets[].ipAddress] + [$nets[].externalIP] | map(select(nes))) as $ips
        | if ($ips | length) == 0 then error("no public IP (public network ipAddress or externalIP) found") else . end
        | [$priv[0].networkID, $priv[0].macAddress, $ips[0]] | @tsv'
}

# setup ibmcloud cli and the necessary plugins
function setup_ibmcloud_cli() {
    if [ -z "$(command -v ibmcloud)" ]
    then
        echo "ibmcloud CLI doesn't exist, installing"
        curl -fsSL https://clis.cloud.ibm.com/install/linux | sh
    fi

    ibmcloud config --check-version=false
    ibmcloud version

    # Services/Plugins installed are for PowerVS, Transit Gateway, VPC, CIS
    ibmcloud plugin install -f power-iaas tg-cli vpc-infrastructure cis

    # Record which (unpinned) plugin versions this run actually received.
    ibmcloud plugin list
    if [ -n "${ARTIFACT_DIR:-}" ]; then
        ibmcloud plugin list > "${ARTIFACT_DIR}/ibmcloud-plugin-list.txt" 2>&1 || true
    fi
}

# login to the ibmcloud
function login_ibmcloud() {
    echo "IC: Logging into the cloud"
    ibmcloud login --apikey "@${CLUSTER_PROFILE_DIR}/ibmcloud-api-key" -g "${RESOURCE_GROUP}" -r "${REGION}"
}

# Download automation code at pinned immutable SHA
function download_automation_code() {
    mkdir -p "${IBMCLOUD_HOME}/ocp4-upi-compute-powervs"
    echo "Downloading ocp4-upi-compute-powervs at commit ${POWERVS_AUTOMATION_COMMIT}"
    curl -L "https://github.com/IBM/ocp4-upi-compute-powervs/archive/${POWERVS_AUTOMATION_COMMIT}.tar.gz" -o "${IBMCLOUD_HOME}/ocp-automation.tar.gz"
    tar -xzf "${IBMCLOUD_HOME}/ocp-automation.tar.gz" -C "${IBMCLOUD_HOME}/ocp4-upi-compute-powervs" --strip-components=1

    # The pinned scripts/post.sh hardcodes POWER_COUNT=2; make it accept the requested worker count
    # (defaulting to 2) and fail if the pinned script no longer matches.
    local post_script="${IBMCLOUD_HOME}/ocp4-upi-compute-powervs/scripts/post.sh"
    sed -i 's/^POWER_COUNT=2$/POWER_COUNT="${1:-2}"/' "${post_script}"
    grep -qxF 'POWER_COUNT="${1:-2}"' "${post_script}" || die "unable to patch POWER_COUNT in ${post_script}"
    echo "Successfully downloaded and extracted ocp4-upi-compute-powervs"
}

# Downloads the terraform binary and puts into the path
function download_terraform_binary() {
    local install_dir="${IBMCLOUD_HOME}/ocp-install-dir"
    local archive="${install_dir}/terraform.zip"
    local url="https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/terraform_${TERRAFORM_VERSION}_linux_amd64.zip"

    mkdir -p "${install_dir}"
    echo "Attempting to install terraform ${TERRAFORM_VERSION} from a zip archive"
    # The release archive is a ZIP; since terraform 1.6 it also holds LICENSE.txt, so gunzip cannot be used.
    curl -fsSL -o "${archive}" "${url}" || die "unable to download terraform from ${url}"
    unzip -o -q "${archive}" terraform -d "${install_dir}" || die "unable to extract terraform from ${archive}"
    rm -f "${archive}"
    [[ -f "${install_dir}/terraform" ]] || die "terraform binary not found at ${install_dir}/terraform after extraction"
    chmod +x "${install_dir}/terraform"
    echo "Terraform installed. expect to see version"
    "${install_dir}/terraform" version -no-color
}

# Cleans up the failed prior jobs
function cleanup_prior() {

    # Use the mapped PowerVS region name for the workspace lookup (not the VPC region).
    # WORKSPACE_NAME must match the scheme used in configure_automation.
    local POWERVS_REGION
    POWERVS_REGION=$(get_powervs_region "${REGION}")
    local CLEANUP_WORKSPACE_NAME="multi-arch-x-px-${POWERVS_REGION}-1"

    # Delete the current TGW VPC Connection from the static transit gateway
    echo "Clean up transit gateway - VPC connection"
    local RESOURCE_GROUP_ID
    RESOURCE_GROUP_ID=$(get_resource_group_id "${RESOURCE_GROUP}")
    echo ":started searching for gateway... output expected:"
    local GW_IDS GW VPC_NAME VPC_NAMES VPC_NAME_PREFIX
    GW_IDS=$(get_transit_gateway_ids "${RESOURCE_GROUP_ID}" "multi-arch-x-px-${POWERVS_REGION}-1-tg")
    # The lists are read on dedicated file descriptors so that commands in the loop bodies
    # (ibmcloud, sleep, ...) cannot consume them through stdin.
    while IFS= read -r GW <&3
    do
        echo ":gateway: ${GW}"
        VPC_NAME_PREFIX=$(yq-v4 -r '.metadata.name' "${SHARED_DIR}/install-config.yaml")
        VPC_NAMES=$(get_vpc_names "${VPC_NAME_PREFIX}")
        while IFS= read -r VPC_NAME <&4
        do
            echo ":VPC: ${VPC_NAME}"
            # Zero matches -> nothing to delete. A duplicate name, a malformed response or a match
            # without an "id" is fatal inside get_tg_connection_id.
            local VPC_CONN_ID
            VPC_CONN_ID=$(get_tg_connection_id "${GW}" "${VPC_NAME}-vpc")
            if [ -z "${VPC_CONN_ID}" ]
            then
                echo "GW VPC Connection not found for ${VPC_NAME}-vpc. VPC Cleanup not needed."
                continue
            fi

            echo "deleting VPC connection ${VPC_CONN_ID}"
            local DELETE_OUT DELETE_RC
            DELETE_RC=0
            DELETE_OUT=$(ibmcloud tg connection-delete "${GW}" "${VPC_CONN_ID}" --force 2>&1) || DELETE_RC=$?
            if [ "${DELETE_RC}" -ne 0 ]
            then
                # Tolerate only a confirmed not-found / already-deleted response.
                if printf '%s' "${DELETE_OUT}" | grep -qiE '(not found|does not exist|404)'
                then
                    echo "VPC connection ${VPC_CONN_ID} was already deleted; continuing."
                else
                    die "connection-delete failed (rc=${DELETE_RC}): ${DELETE_OUT}"
                fi
            fi
            sleep 120
            echo "Done Cleaning up GW VPC Connection"
        done 4< <(jq -r '.[]' <<< "${VPC_NAMES}")
    done 3< <(jq -r '.[]' <<< "${GW_IDS}")

    # Use the PowerVS-region-derived workspace name. The bastion required by append_required_tfvars
    # must be preserved. Detect multiple bastions explicitly rather than silently skipping all of them.
    echo "Cleaning up workspaces for ${CLEANUP_WORKSPACE_NAME}"
    local CRNS_JSON
    CRNS_JSON=$(get_workspace_crns "${CLEANUP_WORKSPACE_NAME}")
    if [ "$(jq 'length' <<< "${CRNS_JSON}")" -eq 0 ]; then
        echo "No workspace matching ${CLEANUP_WORKSPACE_NAME} found; skipping PowerVS resource cleanup"
    fi

    local CRN
    while IFS= read -r CRN <&5
    do
        echo "Targeting power cloud instance: ${CRN}"
        if ! ibmcloud pi workspace target "${CRN}"; then
            die "failed to target PowerVS workspace ${CRN}"
        fi

        echo "Deleting non-bastion PVM Instances"
        local instances_json
        instances_json=$(get_workspace_pvm_instances)

        local bastion_count
        bastion_count=$(printf '%s' "${instances_json}" | jq '[.[] | select(.is_bastion)] | length')

        if [ "${bastion_count}" -eq 0 ]; then
            echo "WARNING: no bastion instance found in workspace ${CRN}; cleanup continues but append_required_tfvars will fail later"
        elif [ "${bastion_count}" -gt 1 ]; then
            die "expected at most one bastion in workspace ${CRN}, found ${bastion_count}; refusing to delete anything"
        fi

        local instance_tsv
        instance_tsv=$(printf '%s' "${instances_json}" | jq -r '.[] | [.id, .name, (.is_bastion | tostring)] | @tsv')

        local inst_id inst_name is_bastion
        while IFS=$'\t' read -r inst_id inst_name is_bastion
        do
            [ -n "${inst_id}" ] || continue
            if [ "${is_bastion}" = "true" ]; then
                echo "Skipping bastion instance ${inst_name} (${inst_id})"
                continue
            fi
            echo "Deleting PVM Instance ${inst_name} (${inst_id})"
            ibmcloud pi instance delete "${inst_id}" --delete-data-volumes
            sleep 60
        done <<< "${instance_tsv}"

        if [ -n "$(ibmcloud pi network ls 2>/dev/null | grep DHCP || true)" ]
        then
            curl -L -o /tmp/pvsadm "https://github.com/ppc64le-cloud/pvsadm/releases/download/v0.1.12/pvsadm-linux-amd64"
            chmod +x /tmp/pvsadm
            local POWERVS_SERVICE_INSTANCE_ID
            POWERVS_SERVICE_INSTANCE_ID=$(echo "${CRN}" | sed 's|:| |g' | awk '{print $NF}')
            local NET_ID
            NET_ID=$(IC_API_KEY="@${CLUSTER_PROFILE_DIR}/ibmcloud-api-key" /tmp/pvsadm dhcpserver list --instance-id "${POWERVS_SERVICE_INSTANCE_ID}" --skip_headers --one_output | awk '{print $2}' | grep -v ID | grep -v '|' | sed '/^$/d' || true)
            IC_API_KEY="@${CLUSTER_PROFILE_DIR}/ibmcloud-api-key" /tmp/pvsadm dhcpserver delete --instance-id "${POWERVS_SERVICE_INSTANCE_ID}" --id "${NET_ID}" || true
            sleep 60
        fi

        echo "Delete network non-'ocp-net' on PowerVS region"
        local SUBNETS_JSON SUBNET_ID
        SUBNETS_JSON=$(get_deletable_subnet_ids)
        while IFS= read -r SUBNET_ID <&6
        do
            ibmcloud pi subnet delete "${SUBNET_ID}" || true
        done 6< <(jq -r '.[]' <<< "${SUBNETS_JSON}")
        echo "Done deleting non-'ocp-net' on PowerVS"
    done 5< <(jq -r '.[]' <<< "${CRNS_JSON}")

    echo "Done cleaning up prior runs"
}

# configure the automation
function configure_automation() {
    # Saving the OCP VERSION so we can use in a subsequent deprovision
    echo "${OCP_VERSION}" > "${SHARED_DIR}"/OCP_VERSION

    export INSTALL_CONFIG_FILE="${SHARED_DIR}/install-config.yaml"
    # Resource Group:
    RESOURCE_GROUP=$(yq-v4 -r '.platform.ibmcloud.resourceGroupName' "${SHARED_DIR}/install-config.yaml")
    echo "${RESOURCE_GROUP}" > "${SHARED_DIR}"/RESOURCE_GROUP

    # create workspace for powervs from cli
    echo "Display all the variable values:"
    POWERVS_REGION=$(get_powervs_region "${REGION}")
    echo "${POWERVS_REGION}" > "${SHARED_DIR}"/POWERVS_REGION

    echo "VPC Region is ${REGION}"
    echo "PowerVS region is ${POWERVS_REGION}"
    echo "Resource Group is ${RESOURCE_GROUP}"

    # Use existing pvs workspace.
    # Process the CRN into a variable
    # Exactly one workspace must match: none is a missing prerequisite, several are ambiguous.
    local WS_NAME="multi-arch-x-px-${POWERVS_REGION}-1" WS_CRNS_JSON WS_COUNT
    WS_CRNS_JSON=$(get_workspace_crns "${WS_NAME}")
    WS_COUNT=$(jq 'length' <<< "${WS_CRNS_JSON}")
    [ "${WS_COUNT}" -ne 0 ] || die "workspace ${WS_NAME} was not found"
    [ "${WS_COUNT}" -eq 1 ] || die "workspace ${WS_NAME} is ambiguous: ${WS_COUNT} workspaces matched: ${WS_CRNS_JSON}"
    CRN=$(jq -r '.[0]' <<< "${WS_CRNS_JSON}")
    export CRN
    echo "${CRN}" > "${SHARED_DIR}"/POWERVS_SERVICE_CRN

    # Set the values to be used for generating var.tfvars
    POWERVS_SERVICE_INSTANCE_ID=$(echo "${CRN}" | sed 's|:| |g' | awk '{print $NF}')
    export POWERVS_SERVICE_INSTANCE_ID
    echo "PowerVS Service CRN: ${CRN}"
    echo "PowerVS Service Instance ID: ${POWERVS_SERVICE_INSTANCE_ID}"

    IC_API_KEY="$(< "${CLUSTER_PROFILE_DIR}/ibmcloud-api-key")"
    export IC_API_KEY

    export PRIVATE_KEY_FILE="${CLUSTER_PROFILE_DIR}"/ssh-privatekey
    export PUBLIC_KEY_FILE="${CLUSTER_PROFILE_DIR}"/ssh-publickey
    
    export KUBECONFIG="${SHARED_DIR}/kubeconfig"
    mkdir -p /root/.kube && cp "${KUBECONFIG}" /root/.kube/config 2>/dev/null || true

    RHEL_IMAGE_NAME="CentOS-Stream-9"
    export RHEL_IMAGE_NAME

    echo "Target the PowerVS Workspace"
    ibmcloud pi workspace target "${CRN}"

    # Create the VPC to fixed transit gateway Connection for the TG
    local GW_IDS GW VPC_NAMES VPC_NAME VPC_DETAILS VPC_CONN_NAME VPC_NW_ID
    RESOURCE_GROUP_ID=$(get_resource_group_id "${RESOURCE_GROUP}")
    echo ":started searching for gateway... output expected:"
    GW_IDS=$(get_transit_gateway_ids "${RESOURCE_GROUP_ID}" "multi-arch-x-px-${POWERVS_REGION}-1-tg")
    # The lists are read on dedicated file descriptors so that the ibmcloud calls in the loop bodies
    # cannot consume them through stdin.
    while IFS= read -r GW <&3
    do
        echo ":gateway: ${GW}"
        VPC_NAME_PREFIX=$(yq-v4 -r '.metadata.name' "${SHARED_DIR}/install-config.yaml")
        VPC_NAMES=$(get_vpc_names "${VPC_NAME_PREFIX}")
        while IFS= read -r VPC_NAME <&4
        do
            echo ":VPC: ${VPC_NAME}"
            VPC_DETAILS=$(get_vpc_name_and_crn "${VPC_NAME}")
            VPC_CONN_NAME=$(cut -f1 <<< "${VPC_DETAILS}")
            VPC_NW_ID=$(cut -f2 <<< "${VPC_DETAILS}")
            echo "Creating new VPC connection for gateway now."
            ibmcloud tg cc "${GW}" --name "${VPC_CONN_NAME}-vpc" --network-id "${VPC_NW_ID}" --network-type vpc || true
        done 4< <(jq -r '.[]' <<< "${VPC_NAMES}")
    done 3< <(jq -r '.[]' <<< "${GW_IDS}")
}

# append_tfvar appends '<name> = <json-string-encoded-value>' to the tfvars file unless the automation
# already defined it.
# Fix 3: Use jq -Rn to produce a valid JSON/HCL string literal so that quotes, backslashes, ${...},
# and %{...} are all safely encoded without manual escaping.
function append_tfvar() {
    local name="${1}"
    local value="${2}"
    local tfvars="${3}"

    if grep -Eq "^[[:space:]]*${name}[[:space:]]*=" "${tfvars}"
    then
        echo "${name} is already defined in $(basename "${tfvars}"), keeping the existing value"
        return 0
    fi
    # jq -Rn reads the value as a raw string and outputs a valid JSON string literal (quoted and escaped).
    local encoded
    encoded=$(printf '%s' "${value}" | jq -Rn 'input')
    printf '%s = %s\n' "${name}" "${encoded}" >> "${tfvars}"
}

# append_required_tfvars adds the Terraform inputs that the pinned scripts/vars.sh does not generate
# (key_name, name_prefix, powervs_network_id, powervs_bastion_name, rhcos_image_id, ignition_mac,
# bastion_public_ip). Every value is read from the resources of the PowerVS workspace that is
# already targeted by configure_automation. Any missing or ambiguous resource is fatal.
function append_required_tfvars() {
    local tfvars="${1}"

    [ -n "${PUBLIC_KEY_FILE:-}" ] && [ -s "${PUBLIC_KEY_FILE}" ] || die "PUBLIC_KEY_FILE is not set or the file is empty"

    echo "Deriving the additional Terraform variables from the PowerVS workspace"

    # key_name: the PowerVS SSH key that holds the public key used by the automation. At least one
    # key of the workspace must carry this key material. The shared workspace may hold several records
    # with the same key material under different names (get_ssh_key_names only returns names whose
    # key type and body equal the cluster-profile public key), so the first sorted name is used.
    local public_key key_name key_names_json key_count
    public_key=$(awk 'NR==1 {print $1 " " $2}' "${PUBLIC_KEY_FILE}")
    [ -n "${public_key// /}" ] || die "could not read a public key from ${PUBLIC_KEY_FILE}"
    key_names_json=$(get_ssh_key_names "${public_key}")
    key_count=$(jq 'length' <<< "${key_names_json}")
    [ "${key_count}" -ne 0 ] || die "no SSH key matching ${PUBLIC_KEY_FILE} found in the PowerVS workspace ${POWERVS_SERVICE_INSTANCE_ID}"
    key_name=$(jq -r '.[0]' <<< "${key_names_json}")
    if [ "${key_count}" -gt 1 ]; then
        echo "INFO: ${key_count} SSH keys with identical key material match ${PUBLIC_KEY_FILE} in the PowerVS workspace ${POWERVS_SERVICE_INSTANCE_ID}; selecting the first sorted name: ${key_name}"
    fi

    # name_prefix: the cluster name from the install-config (the variable allows 32 characters at most)
    local name_prefix
    name_prefix=$(yq-v4 -r '.metadata.name' "${SHARED_DIR}/install-config.yaml" | cut -c1-32)
    [ -n "${name_prefix}" ] && [ "${name_prefix}" != "null" ] || die "metadata.name is missing in ${SHARED_DIR}/install-config.yaml"

    # powervs_bastion_name: the single bastion instance of the workspace
    local instances_json bastions bastion_count bastion_id bastion_name
    instances_json=$(get_workspace_pvm_instances)
    bastions=$(printf '%s' "${instances_json}" | jq -c '[.[] | select(.is_bastion)]')
    bastion_count=$(printf '%s' "${bastions}" | jq 'length')
    [ "${bastion_count}" -eq 1 ] || die "expected exactly one bastion instance in the PowerVS workspace ${POWERVS_SERVICE_INSTANCE_ID}, found ${bastion_count}: ${bastions}"
    bastion_id=$(printf '%s' "${bastions}" | jq -r '.[0].id')
    bastion_name=$(printf '%s' "${bastions}" | jq -r '.[0].name')

    # The public networks of the workspace; every other network of the bastion is private
    local public_network_ids bastion_json
    public_network_ids=$(get_public_network_ids)
    bastion_json=$(run_ibmcloud_json "get the details of bastion ${bastion_name} (${bastion_id})" pi instance get "${bastion_id}" --json)

    # powervs_network_id and ignition_mac: the private network of the bastion and its MAC address;
    # bastion_public_ip: the address on the public network of the bastion, or its external IP
    local network_details network_id ignition_mac bastion_public_ip
    network_details=$(get_bastion_network_details "${bastion_json}" "${public_network_ids}") \
        || die "bastion ${bastion_name} (${bastion_id}): could not determine its network settings"
    IFS=$'\t' read -r network_id ignition_mac bastion_public_ip <<< "${network_details}"
    [ -n "${network_id}" ] && [ -n "${ignition_mac}" ] && [ -n "${bastion_public_ip}" ] \
        || die "bastion ${bastion_name} (${bastion_id}): incomplete network settings: ${network_details}"

    # rhcos_image_id: the image selected by scripts/vars.sh (rhcos_image_name) in the workspace
    local rhcos_image_name rhcos_image_id image_ids_json image_count
    rhcos_image_name=$(sed -nE 's/^[[:space:]]*rhcos_image_name[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "${tfvars}")
    [ -n "${rhcos_image_name}" ] || die "rhcos_image_name is not defined in ${tfvars}"
    image_ids_json=$(get_image_ids "${rhcos_image_name}")
    image_count=$(jq 'length' <<< "${image_ids_json}")
    [ "${image_count}" -ne 0 ] || die "image ${rhcos_image_name} was not found in the PowerVS workspace ${POWERVS_SERVICE_INSTANCE_ID}"
    [ "${image_count}" -eq 1 ] || die "ambiguous image lookup in the PowerVS workspace ${POWERVS_SERVICE_INSTANCE_ID}: ${image_count} images named ${rhcos_image_name}: ${image_ids_json}"
    rhcos_image_id=$(jq -r '.[0]' <<< "${image_ids_json}")

    append_tfvar key_name "${key_name}" "${tfvars}"
    append_tfvar name_prefix "${name_prefix}" "${tfvars}"
    append_tfvar powervs_network_id "${network_id}" "${tfvars}"
    append_tfvar powervs_bastion_name "${bastion_name}" "${tfvars}"
    append_tfvar rhcos_image_id "${rhcos_image_id}" "${tfvars}"
    append_tfvar ignition_mac "${ignition_mac}" "${tfvars}"
    append_tfvar bastion_public_ip "${bastion_public_ip}" "${tfvars}"
}

# run_automation executes the terraform based on automation
function run_automation() {
    echo "Running terraform init"
    "${IBMCLOUD_HOME}"/ocp-install-dir/terraform -chdir="${IBMCLOUD_HOME}"/ocp4-upi-compute-powervs/ init -no-color
    echo "Running terraform plan"
    "${IBMCLOUD_HOME}"/ocp-install-dir/terraform -chdir="${IBMCLOUD_HOME}"/ocp4-upi-compute-powervs/ plan -var-file=data/var.tfvars -no-color
    echo "Running terraform apply"
    "${IBMCLOUD_HOME}"/ocp-install-dir/terraform -chdir="${IBMCLOUD_HOME}"/ocp4-upi-compute-powervs/ apply -var-file=data/var.tfvars -auto-approve -no-color -state="${SHARED_DIR}"/terraform.tfstate
    echo "Finished Running"
}

# wait_for_nodes_readiness loops until the number of ready nodes objects is equal to the desired one
function wait_for_additional_nodes_readiness() {
    local expected_nodes=${1}
    local MAX_RETRIES=10

    echo "Wait for the nodes to become ready..."
    for i in $(seq 1 "${MAX_RETRIES}") max
    do
        echo "Node details:"
        oc get nodes -lnode-role.kubernetes.io/worker= -Lkubernetes.io/arch --no-headers
        echo ""

        # Fix 6: grep -c 'Ready' also counts 'NotReady' lines. Use awk to match the status field
        # exactly. The --no-headers output format is: NAME STATUS ROLES AGE VERSION [ARCH]
        # The status is the second whitespace-separated field.
        # Also: do NOT let a zero-match result (awk exit 1 / grep exit 1) terminate the script
        # before the retry loop can try again; capture the count with || true.
        local COUNT_NODES
        COUNT_NODES=$(oc get nodes -lnode-role.kubernetes.io/worker= -Lkubernetes.io/arch --no-headers \
            | awk '$2 == "Ready" {count++} END {print count+0}')
        if [ "${i}" == "max" ]
        then
            echo "[ERROR] Timeout reached. ${expected_nodes} ready nodes expected, found ${COUNT_NODES}... Failing."
            return 1
        fi

        if [ "${COUNT_NODES}" == "${expected_nodes}" ]
        then
            echo "[INFO] Found ${COUNT_NODES}/${expected_nodes} ready nodes, continuing..."
            return 0
        fi

        echo "[INFO] - ${expected_nodes} ready nodes expected, found ${COUNT_NODES}..." \
            "Waiting 3min before retrying..."
        sleep "3m"
    done
}

# waits for the worker machines to be available
function wait_for_worker_machines() {
    INTERVAL=10
    CNT=180

    while [ $((CNT)) -gt 0 ]; do
        READY=false
        while read -r i
        do
            name=$(echo "${i}" | awk '{print $1}')
            status=$(echo "${i}" | awk '{print $2}')
            if [[ "${status}" == "Ready" ]]; then
                echo "Worker ${name} is ready"
                READY=true
            else
                echo "Waiting for the worker to be ready"
            fi
        done <<< "$(oc get node --no-headers -l node-role.kubernetes.io/worker | grep -v master)"

        if [[ ${READY} == "true" ]]; then
            echo "Worker is ready"
            return 0
        else
            sleep "${INTERVAL}"
            CNT=$((CNT))-1
        fi

        if [[ $((CNT)) -eq 0 ]]; then
            echo "Timed out waiting for worker to be ready"
            oc get node
            return 1
        fi
    done
}

# Scales up the intel workers
function scale_up_intel_workers {
    echo "Importing the rhcos image again"

    # 1. Find the VPC prefix from the install-config.
    VPC_PREFIX=$(yq-v4 -r '.metadata.name' "${SHARED_DIR}/install-config.yaml")
    export VPC_PREFIX

    # 2. Get the VPC Name
    VPC_NAME=$(ibmcloud is vpcs | grep "${VPC_PREFIX}" | awk '{print $2}')
    export VPC_NAME

    echo "Image Status: "
    ibmcloud is images --owner-type user --output json --resource-group-name "${RESOURCE_GROUP}"

    echo "Scaling the MachineSet for 2 of the workers/zones"
    for WORKER_MACHINESET in $(oc get machinesets.machine.openshift.io -n openshift-machine-api | grep worker | awk '{print $1}' | head -n 2)
    do
        echo "[Worker MachineSet]: Scaling up worker to 1 for '${WORKER_MACHINESET}'"
        oc scale --replicas=1 machinesets.machine.openshift.io "${WORKER_MACHINESET}" -n openshift-machine-api
    done

    echo "Start waiting for Workers to be ready"
    wait_for_worker_machines

    echo "Disable mastersSchedulable since we now have a dedicated worker node"
    oc patch Scheduler cluster --type=merge --patch '{ "spec": { "mastersSchedulable": false } }'
    sleep 10
}

## Main Execution Path

# Fix 5: Normalize ADDITIONAL_WORKERS — treat unset or empty as the default of 2, then validate.
ADDITIONAL_WORKERS="${ADDITIONAL_WORKERS:-2}"
if [ -z "${ADDITIONAL_WORKERS}" ]; then
    ADDITIONAL_WORKERS=2
fi
if ! [[ "${ADDITIONAL_WORKERS}" =~ ^[0-9]+$ ]]; then
    echo "ERROR: ADDITIONAL_WORKERS must be a non-negative integer, got '${ADDITIONAL_WORKERS}'" >&2
    exit 1
fi
export ADDITIONAL_WORKERS

if [ "${ADDITIONAL_WORKERS}" == "0" ]
then
    echo "No additional workers requested"
    exit 0
fi

if [ "${CLUSTER_TYPE}" != "ibmcloud-multi-ppc64le" ]
then
    echo "Adding workers with a different ISA for jobs using the cluster type ${CLUSTER_TYPE} is not implemented yet..."
    exit 4
fi

if [ "${ADDITIONAL_WORKER_ARCHITECTURE}" != "ppc64le" ]
then
    echo "only runs with ppc64le"
    exit 64
fi

setup_ibmcloud_cli
login_ibmcloud
scale_up_intel_workers
download_terraform_binary
download_automation_code
cleanup_prior
configure_automation

# Step 1: Run scripts/pre.sh
echo "=== Step 1: Running scripts/pre.sh ==="
cd "${IBMCLOUD_HOME}/ocp4-upi-compute-powervs" && bash scripts/pre.sh

# Step 2: Run scripts/vars.sh to generate data/var.tfvars
echo "=== Step 2: Running scripts/vars.sh ==="
cd "${IBMCLOUD_HOME}/ocp4-upi-compute-powervs" && bash scripts/vars.sh "${IBMCLOUD_HOME}" "${ADDITIONAL_WORKERS}" "x-px"
if [ ! -f "${IBMCLOUD_HOME}/ocp4-upi-compute-powervs/data/var.tfvars" ]; then
    echo "ERROR: Expected data/var.tfvars was not generated by scripts/vars.sh"
    exit 1
fi
append_required_tfvars "${IBMCLOUD_HOME}/ocp4-upi-compute-powervs/data/var.tfvars"
cp "${IBMCLOUD_HOME}/ocp4-upi-compute-powervs/data/var.tfvars" "${SHARED_DIR}/var.tfvars"

# Step 3: Run Terraform init and apply
echo "=== Step 3: Running Terraform ==="
run_automation

# Step 4: Run scripts/post.sh and verify worker readiness
echo "=== Step 4: Running scripts/post.sh ==="
cd "${IBMCLOUD_HOME}/ocp4-upi-compute-powervs" && bash scripts/post.sh "${ADDITIONAL_WORKERS}"
wait_for_additional_nodes_readiness "$((2 + ADDITIONAL_WORKERS))"

exit 0
