#!/bin/bash

set -euo pipefail
# Bash 4.4's "shopt -s inherit_errexit" is deliberately NOT used (the Bash version of the step image is
# not guaranteed). The JSON helpers below are called as $(helper), where errexit is not inherited, so
# each of them propagates failures of its nested $(...) calls explicitly with "|| return 1".
#
# oc commands are the exception to "any failure is fatal": while the cluster is converging, an oc call
# can fail transiently and the surrounding step must keep going (see the readiness loops below). Every
# oc call is therefore handled explicitly: either its failure is tolerated and retried, or it is fatal
# with a message. No oc failure is silenced by a blanket "|| true".

trap 'CHILDREN=$(jobs -p); if test -n "${CHILDREN}"; then kill ${CHILDREN} && wait; fi' TERM

# Development Assumptions:
# - jq, yq-v4, openshift-install are installed

##### Constants
# IBMCLOUD_HOME is both the ibmcloud CLI configuration directory and the root of everything this step
# downloads (terraform, the upstream automation). The upstream scripts/vars.sh is given it as well.
IBMCLOUD_HOME=/tmp/ibmcloud
export IBMCLOUD_HOME

AUTOMATION_DIR="${IBMCLOUD_HOME}/ocp4-upi-compute-powervs"

# Name of the PowerVS SSH key created when the workspace holds none for the cluster profile public key.
# It is the name scripts/vars.sh of the upstream automation uses as well.
SSH_KEY_NAME="cicd-key"

PATH=${PATH}:/tmp:"${IBMCLOUD_HOME}/ocp-install-dir"
export PATH

##### Functions
# die prints an error message to stderr and exits
function die() {
    echo "ERROR: $*" >&2
    exit 1
}

# parse_leased_region <lease>: prints the IBM Cloud region encoded in a Boskos lease name.
# Lease names are "<region>--<lease-type>-<slice>", for example
# "eu-gb--ibmcloud-multi-ppc64le-quota-slice-0" (see core-services/prow/02_config/_boskos.yaml). A bare
# "<region>" (what the ipi-conf-ibmcloud steps consume as LEASED_RESOURCE) is accepted as well, so the
# parser does not depend on whether ci-operator hands over the full lease name.
function parse_leased_region() {
    local lease="${1:-}" region
    if [ -z "${lease}" ]; then
        echo "ERROR: LEASED_RESOURCE is empty; expected '<region>--<lease-type>-<slice>' or '<region>'" >&2
        return 1
    fi
    region="${lease%%--*}"
    if ! [[ "${region}" =~ ^[a-z]{2}-[a-z]+$ ]]; then
        echo "ERROR: cannot derive an IBM Cloud region from LEASED_RESOURCE='${lease}'; expected '<region>--<lease-type>-<slice>' (for example eu-gb--ibmcloud-multi-ppc64le-quota-slice-0) or '<region>'" >&2
        return 1
    fi
    printf '%s\n' "${region}"
}

# get_powervs_region <vpc_region>: prints the PowerVS zone paired with an IBM Cloud region. The table
# follows the zone list of scripts/vars.sh in https://github.com/IBM/ocp4-upi-compute-powervs and is
# only a lookup: the region itself always comes from the lease. A region without an entry is used as is.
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
        (*)
            echo "WARNING: no PowerVS zone mapping for region ${region}; using it unchanged" >&2
            echo "${region}"
            ;;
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
#   tg connections GW --all-pages --output json: [ {id, name, network_id, ...} ]
#     (confirmed by rehearsal evidence: bare JSON array with id, name, network_id fields; --all-pages works)
#   is vpcs --output json          : [ {name, ...} ]
#   is vpc NAME --output json      : {name, crn, ...}
#   pi workspace ls --json         : {Payload: {workspaces: [ {name, details: {crn}} ]}}
#   pi instance ls --json          : {pvmInstances: [ {id, name, ...} ]}   (PVMInstanceReferenceV2)
#   pi ssh-key ls --json           : {sshKeys: [ {name, sshKey, ...} ]}
#   pi subnet ls --json            : {networks: [ {name, networkID, type, ...} ]}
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
# "tg connections GATEWAY_ID [--all-pages] [--limit NUMERIC_VALUE] [--output json]"; if the CI
# plugin lacks the flag the command fails loudly.
# Accepted shape: confirmed by rehearsal evidence — a bare JSON array with objects containing
# at minimum "id", "name", and "network_id". The CLI prints the bare array directly (not wrapped).
# ".connection_id" is not accepted as it only appears in route-report (overlapping_routes) contexts.
# If the real output differs, this fails loudly with the actual shape in the message.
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

# get_workspace_worker_instances <name_prefix>: prints a JSON array of {id, name} of the PVM
# instances of the currently targeted PowerVS workspace that are worker nodes belonging to the
# cluster identified by <name_prefix>, i.e. whose name matches exactly "<name_prefix>-worker-<N>"
# (the name the upstream Terraform gives them). Every other instance of the shared workspace,
# including workers belonging to other concurrent CI jobs, is excluded.
# The response must be {"pvmInstances": [...]} and every instance needs a non-empty "id" and "name".
function get_workspace_worker_instances() {
    local name_prefix="${1}"
    [ -n "${name_prefix}" ] || { echo "ERROR: get_workspace_worker_instances requires a name_prefix" >&2; return 1; }
    local instance_json
    instance_json=$(run_ibmcloud_json "list PowerVS instances" pi instance ls --json) || return 1
    jq_checked "PowerVS instance list" "${instance_json}" -c --arg prefix "${name_prefix}" "${JQ_DEFS}"'
        if type != "object" or ((.pvmInstances | type) != "array")
        then error("expected an object with a \"pvmInstances\" array, got " + kind) else . end
        | .pvmInstances
        | to_entries
        | map(.key as $i | .value
            | if type == "object" and (.id | tok) and (.name | nes) then {id: .id, name: .name}
              else error("pvmInstances[\($i)] must be an object with a non-empty \"id\" and \"name\"") end)
        | map(select(.name | test("^" + $prefix + "-worker-[0-9]+$")))'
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

# get_private_networks: prints a JSON array of {id, name} of the networks of the workspace that are not
# public (type other than "pub-vlan"); the workers attach to the private one.
function get_private_networks() {
    local json
    json=$(run_ibmcloud_json "list subnets in the PowerVS workspace" pi subnet ls --json) || return 1
    jq_checked "PowerVS subnet list" "${json}" -c "${JQ_DEFS}"'
        if type != "object" or ((.networks | type) != "array")
        then error("expected an object with a \"networks\" array, got " + kind) else . end
        | .networks
        | to_entries
        | map(.key as $i | .value
            | if type == "object" and (.networkID | tok) and (.name | nes) and (.type | nes) then .
              else error("networks[\($i)] must be an object with a non-empty \"networkID\", \"name\" and \"type\"") end)
        | map(select(.type != "pub-vlan") | {id: .networkID, name: .name})'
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

# ensure_ssh_key <public_key_file>: prints the name of the PowerVS SSH key to use for the instances.
# 1. A key of the workspace that carries the key material of <public_key_file> is reused. Several
#    records may carry the same material under different names; the first sorted name is used so the
#    choice is stable between runs.
# 2. Only when there is none, the key is created as ${SSH_KEY_NAME} and looked up again.
# Failure to list or to create is fatal with the output of ibmcloud. Progress goes to stderr.
function ensure_ssh_key() {
    local pub_file="${1}" public_key names_json count key_name
    [ -s "${pub_file}" ] || die "the public key file ${pub_file} is missing or empty"
    public_key=$(awk 'NR==1 {print $1 " " $2}' "${pub_file}")
    [ -n "${public_key// /}" ] || die "could not read a public key from ${pub_file}"

    # errexit is off inside a command substitution (this function runs in one), so failures are explicit.
    names_json=$(get_ssh_key_names "${public_key}") || exit 1
    count=$(jq 'length' <<< "${names_json}") || exit 1

    if [ "${count}" -eq 0 ]; then
        echo "No SSH key matching ${pub_file} in the PowerVS workspace ${POWERVS_SERVICE_INSTANCE_ID:-}; creating ${SSH_KEY_NAME}" >&2
        local create_out create_rc=0
        create_out=$(ibmcloud pi ssh-key create "${SSH_KEY_NAME}" --key "$(<"${pub_file}")" 2>&1) || create_rc=$?
        if [ "${create_rc}" -ne 0 ]; then
            die "no SSH key matching ${pub_file} found in the PowerVS workspace ${POWERVS_SERVICE_INSTANCE_ID:-} and creating ${SSH_KEY_NAME} failed (rc=${create_rc}): ${create_out:0:2000}"
        fi
        names_json=$(get_ssh_key_names "${public_key}") || exit 1
        count=$(jq 'length' <<< "${names_json}") || exit 1
        [ "${count}" -ne 0 ] || die "created the SSH key ${SSH_KEY_NAME} but no key matching ${pub_file} is listed in the PowerVS workspace ${POWERVS_SERVICE_INSTANCE_ID:-}"
    fi

    key_name=$(jq -r '.[0]' <<< "${names_json}")
    if [ "${count}" -gt 1 ]; then
        echo "INFO: ${count} SSH keys with identical key material match ${pub_file} in the PowerVS workspace ${POWERVS_SERVICE_INSTANCE_ID:-}; selecting the first sorted name: ${key_name}" >&2
    fi
    printf '%s\n' "${key_name}"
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

# Download the automation code from the main branch of the upstream repository. The archive holds a
# single top-level directory (ocp4-upi-compute-powervs-main) whose content is placed directly into
# ${AUTOMATION_DIR}, which is where scripts/pre.sh, vars.sh and post.sh, the Terraform files and data/
# are expected.
function download_automation_code() {
    local archive="${IBMCLOUD_HOME}/ocp-main.tar.gz"
    local url="https://github.com/IBM/ocp4-upi-compute-powervs/archive/refs/heads/main.tar.gz"

    mkdir -p "${AUTOMATION_DIR}"
    echo "Downloading the main branch of ocp4-upi-compute-powervs"
    curl -fsSL -o "${archive}" "${url}" || die "unable to download ${url}"
    tar -xzf "${archive}" -C "${AUTOMATION_DIR}" --strip-components=1 || die "unable to extract ${archive} into ${AUTOMATION_DIR}"
    rm -f "${archive}"

    local required
    for required in main.tf variables.tf scripts/pre.sh scripts/vars.sh scripts/post.sh templates/worker.ign; do
        [ -f "${AUTOMATION_DIR}/${required}" ] || die "${required} is missing from the downloaded automation in ${AUTOMATION_DIR}"
    done
    mkdir -p "${AUTOMATION_DIR}/data"

    patch_post_script_worker_count "${AUTOMATION_DIR}/scripts/post.sh"
    echo "Successfully downloaded and extracted ocp4-upi-compute-powervs"
}

# patch_post_script_worker_count <post.sh>: upstream scripts/post.sh hardcodes POWER_COUNT=2. Make it
# take the worker count as its first argument, defaulting to 2. Upstream main is not pinned, so the
# line may change: that is only fatal when a count other than 2 is requested, because then the
# unpatched script would wait for two nodes.
function patch_post_script_worker_count() {
    local post_script="${1}"
    sed -i 's/^POWER_COUNT=2$/POWER_COUNT="${1:-2}"/' "${post_script}"
    if grep -qxF 'POWER_COUNT="${1:-2}"' "${post_script}"; then
        return 0
    fi
    if [ "${ADDITIONAL_WORKERS}" -eq 2 ]; then
        echo "WARNING: could not find 'POWER_COUNT=2' in ${post_script}; upstream changed, the default worker count of 2 matches the request" >&2
        return 0
    fi
    die "unable to make POWER_COUNT in ${post_script} follow ADDITIONAL_WORKERS=${ADDITIONAL_WORKERS}; the upstream script changed"
}

# Downloads the terraform binary and puts into the path
function download_terraform_binary() {
    local install_dir="${IBMCLOUD_HOME}/ocp-install-dir"
    local archive="${install_dir}/terraform.zip"
    local url="https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/terraform_${TERRAFORM_VERSION}_linux_amd64.zip"

    mkdir -p "${install_dir}"
    echo "Attempting to install terraform ${TERRAFORM_VERSION} from a zip archive"
    # The release archive is a ZIP; since terraform 1.6 it also holds LICENSE.txt, so a gzip tool cannot be used.
    curl -fsSL -o "${archive}" "${url}" || die "unable to download terraform from ${url}"
    unzip -o -q "${archive}" terraform -d "${install_dir}" || die "unable to extract terraform from ${archive}"
    rm -f "${archive}"
    [[ -f "${install_dir}/terraform" ]] || die "terraform binary not found at ${install_dir}/terraform after extraction"
    chmod +x "${install_dir}/terraform"
    echo "Terraform installed. expect to see version"
    "${install_dir}/terraform" version -no-color
}

# Cleans up the leftovers of failed prior jobs: the transit gateway connection of the cluster VPC and
# the worker instances of the shared workspace. The workspace, its networks and its bastion are shared
# and long-lived and are left alone.
function cleanup_prior() {
    # Delete the current TGW VPC Connection from the static transit gateway
    echo "Clean up transit gateway - VPC connection"
    local RESOURCE_GROUP_ID
    RESOURCE_GROUP_ID=$(get_resource_group_id "${RESOURCE_GROUP}")
    echo ":started searching for gateway... output expected:"
    local GW_IDS GW VPC_NAME VPC_NAMES VPC_NAME_PREFIX
    GW_IDS=$(get_transit_gateway_ids "${RESOURCE_GROUP_ID}" "${TRANSIT_GATEWAY_NAME}")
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

    echo "Cleaning up the worker instances of the workspace ${WORKSPACE_NAME}"
    local CRNS_JSON
    CRNS_JSON=$(get_workspace_crns "${WORKSPACE_NAME}")
    if [ "$(jq 'length' <<< "${CRNS_JSON}")" -eq 0 ]; then
        echo "No workspace matching ${WORKSPACE_NAME} found; skipping PowerVS resource cleanup"
    fi

    # C7: Derive the cluster name prefix from install-config so that only workers belonging to
    # THIS cluster are deleted, not workers from other concurrent CI jobs sharing the workspace.
    local CLEANUP_PREFIX
    CLEANUP_PREFIX=$(yq-v4 -r '.metadata.name' "${SHARED_DIR}/install-config.yaml" | cut -c1-32)
    [ -n "${CLEANUP_PREFIX}" ] && [ "${CLEANUP_PREFIX}" != "null" ] \
        || die "metadata.name is missing in ${SHARED_DIR}/install-config.yaml; refusing worker cleanup to protect other jobs"
    echo "Cleaning up only workers matching prefix: ${CLEANUP_PREFIX}"

    local CRN
    while IFS= read -r CRN <&5
    do
        echo "Targeting power cloud instance: ${CRN}"
        if ! ibmcloud pi workspace target "${CRN}"; then
            die "failed to target PowerVS workspace ${CRN}"
        fi

        local workers_json workers_tsv inst_id inst_name
        workers_json=$(get_workspace_worker_instances "${CLEANUP_PREFIX}")
        workers_tsv=$(jq -r '.[] | [.id, .name] | @tsv' <<< "${workers_json}")
        while IFS=$'\t' read -r inst_id inst_name
        do
            [ -n "${inst_id}" ] || continue
            echo "Deleting PVM Instance ${inst_name} (${inst_id})"
            ibmcloud pi instance delete "${inst_id}" --delete-data-volumes
            sleep 60
        done <<< "${workers_tsv}"
    done 5< <(jq -r '.[]' <<< "${CRNS_JSON}")

    echo "Done cleaning up prior runs"
}

# attach_vpc_to_transit_gateway <gateway_id> <vpc_name>: idempotently connects the VPC to the gateway.
# An existing connection named "<vpc>-vpc" is kept. A creation failure is fatal unless ibmcloud
# reports an HTTP 409 (Conflict) indicating that the connection already exists.
function attach_vpc_to_transit_gateway() {
    local gw="${1}" vpc="${2}" details conn_name conn_crn existing_id
    details=$(get_vpc_name_and_crn "${vpc}")
    conn_name=$(cut -f1 <<< "${details}")
    conn_crn=$(cut -f2 <<< "${details}")

    existing_id=$(get_tg_connection_id "${gw}" "${conn_name}-vpc")
    if [ -n "${existing_id}" ]; then
        echo "VPC ${vpc} is already connected to gateway ${gw} (connection ${existing_id}); nothing to do"
        return 0
    fi

    echo "Creating new VPC connection for gateway now."
    local out rc=0
    out=$(ibmcloud tg cc "${gw}" --name "${conn_name}-vpc" --network-id "${conn_crn}" --network-type vpc 2>&1) || rc=$?
    if [ "${rc}" -ne 0 ]; then
        # Match only explicit HTTP 409 Conflict responses, not arbitrary strings that happen to
        # contain "409" (e.g. CRNs like "crn:v1:...:dd409abc...").
        if printf '%s' "${out}" | grep -qiE '(HTTP 409|status code: 409|status_code: 409|Response code: 409)'; then
            echo "VPC connection ${conn_name}-vpc already exists on gateway ${gw} (HTTP 409); continuing."
            return 0
        fi
        die "failed to connect VPC ${vpc} to transit gateway ${gw} (rc=${rc}): ${out:0:2000}"
    fi
}

# configure the automation
function configure_automation() {
    # Saving the OCP VERSION so we can use in a subsequent deprovision
    echo "${OCP_VERSION}" > "${SHARED_DIR}"/OCP_VERSION

    export INSTALL_CONFIG_FILE="${SHARED_DIR}/install-config.yaml"
    echo "${RESOURCE_GROUP}" > "${SHARED_DIR}"/RESOURCE_GROUP
    echo "${POWERVS_REGION}" > "${SHARED_DIR}"/POWERVS_REGION

    echo "Display all the variable values:"
    echo "Lease is ${LEASED_RESOURCE}"
    echo "VPC Region is ${REGION}"
    echo "PowerVS region is ${POWERVS_REGION}"
    echo "PowerVS workspace is ${WORKSPACE_NAME}"
    echo "Resource Group is ${RESOURCE_GROUP}"

    # Use the existing pvs workspace of the lease.
    # Exactly one workspace must match: none is a missing prerequisite, several are ambiguous.
    local WS_CRNS_JSON WS_COUNT
    WS_CRNS_JSON=$(get_workspace_crns "${WORKSPACE_NAME}")
    WS_COUNT=$(jq 'length' <<< "${WS_CRNS_JSON}")
    [ "${WS_COUNT}" -ne 0 ] || die "workspace ${WORKSPACE_NAME} was not found"
    [ "${WS_COUNT}" -eq 1 ] || die "workspace ${WORKSPACE_NAME} is ambiguous: ${WS_COUNT} workspaces matched: ${WS_CRNS_JSON}"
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
    # Copy kubeconfig to /root/.kube/config so that tools which ignore KUBECONFIG still work.
    # A missing or unreadable kubeconfig is a genuine failure: fail loudly rather than silently.
    mkdir -p /root/.kube || die "unable to create /root/.kube"
    cp "${KUBECONFIG}" /root/.kube/config || die "unable to copy ${KUBECONFIG} to /root/.kube/config; check that the ipi-install step succeeded"

    RHEL_IMAGE_NAME="CentOS-Stream-9"
    export RHEL_IMAGE_NAME

    echo "Target the PowerVS Workspace"
    ibmcloud pi workspace target "${CRN}"

    # Connect the cluster VPC to the fixed transit gateway of the workspace
    local GW_IDS GW VPC_NAMES VPC_NAME VPC_NAME_PREFIX RESOURCE_GROUP_ID
    RESOURCE_GROUP_ID=$(get_resource_group_id "${RESOURCE_GROUP}")
    echo ":started searching for gateway... output expected:"
    GW_IDS=$(get_transit_gateway_ids "${RESOURCE_GROUP_ID}" "${TRANSIT_GATEWAY_NAME}")
    [ "$(jq 'length' <<< "${GW_IDS}")" -ne 0 ] || die "transit gateway ${TRANSIT_GATEWAY_NAME} was not found in resource group ${RESOURCE_GROUP}"
    VPC_NAME_PREFIX=$(yq-v4 -r '.metadata.name' "${SHARED_DIR}/install-config.yaml")
    VPC_NAMES=$(get_vpc_names "${VPC_NAME_PREFIX}")
    [ "$(jq 'length' <<< "${VPC_NAMES}")" -ne 0 ] || die "no VPC whose name contains ${VPC_NAME_PREFIX} was found"
    # The lists are read on dedicated file descriptors so that the ibmcloud calls in the loop bodies
    # cannot consume them through stdin.
    while IFS= read -r GW <&3
    do
        echo ":gateway: ${GW}"
        while IFS= read -r VPC_NAME <&4
        do
            echo ":VPC: ${VPC_NAME}"
            attach_vpc_to_transit_gateway "${GW}" "${VPC_NAME}"
        done 4< <(jq -r '.[]' <<< "${VPC_NAMES}")
    done 3< <(jq -r '.[]' <<< "${GW_IDS}")
}

# append_tfvar appends '<name> = <json-string-encoded-value>' to the tfvars file unless the automation
# already defined it.
# jq -Rn produces a valid JSON/HCL string literal so that quotes, backslashes, ${...} and %{...} are
# all safely encoded without manual escaping.
function append_tfvar() {
    local name="${1}"
    local value="${2}"
    local tfvars="${3}"

    if grep -Eq "^[[:space:]]*${name}[[:space:]]*=" "${tfvars}"
    then
        echo "${name} is already defined in $(basename "${tfvars}"), keeping the existing value"
        return 0
    fi
    local encoded
    encoded=$(jq -n --arg v "${value}" '$v') || die "unable to encode the value of ${name} as JSON"
    printf '%s = %s\n' "${name}" "${encoded}" >> "${tfvars}"
}

# append_required_tfvars adds the Terraform inputs that scripts/vars.sh of the upstream automation does
# not generate. Every value is read from the PowerVS workspace that configure_automation targeted;
# a missing or ambiguous resource is fatal.
#   key_name            the SSH key of the workspace (ensure_ssh_key)
#   name_prefix         the cluster name
#   powervs_network_id  the single private network of the workspace
#   rhcos_image_id      the image selected by vars.sh (rhcos_image_name)
# The bastion is not looked up. The upstream variables.tf still declares powervs_bastion_name,
# ignition_mac and bastion_public_ip without a default, which makes Terraform insist on a value, but
# its main.tf does not reference them; they are set to the empty string.
function append_required_tfvars() {
    local tfvars="${1}"

    echo "Deriving the additional Terraform variables from the PowerVS workspace"

    local key_name
    key_name=$(ensure_ssh_key "${PUBLIC_KEY_FILE:-}")

    # name_prefix: the cluster name from the install-config (the variable allows 32 characters at most)
    local name_prefix
    name_prefix=$(yq-v4 -r '.metadata.name' "${SHARED_DIR}/install-config.yaml" | cut -c1-32)
    [ -n "${name_prefix}" ] && [ "${name_prefix}" != "null" ] || die "metadata.name is missing in ${SHARED_DIR}/install-config.yaml"

    # powervs_network_id: the workers join the one private network of the workspace
    local networks_json network_count network_id
    networks_json=$(get_private_networks)
    network_count=$(jq 'length' <<< "${networks_json}")
    [ "${network_count}" -ne 0 ] || die "no private network found in the PowerVS workspace ${POWERVS_SERVICE_INSTANCE_ID}"
    [ "${network_count}" -eq 1 ] || die "ambiguous private network in the PowerVS workspace ${POWERVS_SERVICE_INSTANCE_ID}: ${network_count} candidates: ${networks_json}"
    network_id=$(jq -r '.[0].id' <<< "${networks_json}")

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
    append_tfvar rhcos_image_id "${rhcos_image_id}" "${tfvars}"
    # Required by variables.tf, unused by main.tf
    append_tfvar powervs_bastion_name "" "${tfvars}"
    append_tfvar ignition_mac "" "${tfvars}"
    append_tfvar bastion_public_ip "" "${tfvars}"
}

# run_automation executes the terraform based on automation
function run_automation() {
    echo "Running terraform init"
    "${IBMCLOUD_HOME}"/ocp-install-dir/terraform -chdir="${AUTOMATION_DIR}"/ init -no-color
    echo "Running terraform plan"
    "${IBMCLOUD_HOME}"/ocp-install-dir/terraform -chdir="${AUTOMATION_DIR}"/ plan -var-file=data/var.tfvars -no-color
    echo "Running terraform apply"
    "${IBMCLOUD_HOME}"/ocp-install-dir/terraform -chdir="${AUTOMATION_DIR}"/ apply -var-file=data/var.tfvars -auto-approve -no-color -state="${SHARED_DIR}"/terraform.tfstate
    echo "Finished Running"
}

# wait_for_additional_nodes_readiness loops until the number of Ready worker nodes is the desired one.
# A failing "oc get nodes" (the API server can be briefly unreachable while the new workers join) is an
# expected, transient condition: it is reported, counts as "not ready yet" and the loop retries after
# the usual delay. Only running out of retries is an error.
function wait_for_additional_nodes_readiness() {
    local expected_nodes=${1}
    local MAX_RETRIES=10

    echo "Wait for the nodes to become ready..."
    local i
    for i in $(seq 1 "${MAX_RETRIES}") max
    do
        local nodes rc=0 COUNT_NODES
        nodes=$(oc get nodes -lnode-role.kubernetes.io/worker= -Lkubernetes.io/arch --no-headers 2>&1) || rc=$?
        if [ "${rc}" -ne 0 ]; then
            echo "[WARNING] 'oc get nodes' failed (rc=${rc}), will retry: ${nodes:0:500}"
            COUNT_NODES="unknown"
        else
            echo "Node details:"
            echo "${nodes}"
            echo ""
            # NAME STATUS ROLES AGE VERSION ARCH: STATUS is "Ready" or "Ready,SchedulingDisabled" for a
            # ready node and "NotReady[,...]" for one that is not.
            COUNT_NODES=$(awk '$2 ~ /^Ready(,|$)/ {count++} END {print count+0}' <<< "${nodes}")
        fi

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

# waits for the worker machines to be available. A failing "oc get node" is retried like a missing node.
function wait_for_worker_machines() {
    local INTERVAL=10
    local CNT=180

    while [ "${CNT}" -gt 0 ]; do
        local READY=false nodes rc=0 name status
        nodes=$(oc get node --no-headers -l node-role.kubernetes.io/worker 2>&1) || rc=$?
        if [ "${rc}" -ne 0 ]; then
            echo "[WARNING] 'oc get node' failed (rc=${rc}), will retry: ${nodes:0:500}"
        else
            while read -r name status _
            do
                [ -n "${name}" ] || continue
                if [[ "${status}" == "Ready" ]]; then
                    echo "Worker ${name} is ready"
                    READY=true
                else
                    echo "Waiting for the worker ${name} to be ready"
                fi
            done <<< "$(grep -v master <<< "${nodes}" || true)"
        fi

        if [[ ${READY} == "true" ]]; then
            echo "Worker is ready"
            return 0
        fi

        CNT=$((CNT - 1))
        if [[ ${CNT} -eq 0 ]]; then
            echo "Timed out waiting for worker to be ready"
            oc get node || true
            return 1
        fi
        sleep "${INTERVAL}"
    done
}

# Scales up the intel workers
function scale_up_intel_workers {
    echo "Image Status: "
    # Listing VPC images is informational only; a failure does not block the installation.
    local images_rc=0
    ibmcloud is images --owner-type user --output json --resource-group-name "${RESOURCE_GROUP}" || images_rc=$?
    if [ "${images_rc}" -ne 0 ]; then
        echo "WARNING: unable to list VPC images (rc=${images_rc}); continuing"
    fi

    # Not being able to list the machine sets is a genuine failure; having none named "worker" is not
    # (the scale-up is skipped and the readiness wait decides).
    local machinesets worker_machinesets WORKER_MACHINESET
    machinesets=$(oc get machinesets.machine.openshift.io -n openshift-machine-api --no-headers 2>&1) \
        || die "unable to list the machine sets: ${machinesets:0:2000}"
    worker_machinesets=$(awk 'count < 2 && $1 ~ /worker/ {print $1; count++}' <<< "${machinesets}")
    if [ -z "${worker_machinesets}" ]; then
        echo "WARNING: no worker machine set found; nothing to scale"
    fi

    echo "Scaling the MachineSet for 2 of the workers/zones"
    for WORKER_MACHINESET in ${worker_machinesets}
    do
        echo "[Worker MachineSet]: Scaling up worker to 1 for '${WORKER_MACHINESET}'"
        # oc scale is best-effort: the target machine set may not be healthy yet while the cluster
        # is converging. A failure here is tolerated; wait_for_worker_machines decides readiness.
        local scale_rc=0
        oc scale --replicas=1 machinesets.machine.openshift.io "${WORKER_MACHINESET}" -n openshift-machine-api || scale_rc=$?
        if [ "${scale_rc}" -ne 0 ]; then
            echo "WARNING: 'oc scale' for ${WORKER_MACHINESET} failed (rc=${scale_rc}); will wait for workers anyway"
        fi
    done

    echo "Start waiting for Workers to be ready"
    wait_for_worker_machines

    echo "Disable mastersSchedulable since we now have a dedicated worker node"
    # oc patch Scheduler is best-effort: the Scheduler object may not be fully reconciled yet.
    # A failure does not indicate a provisioning problem; the step continues.
    local patch_rc=0
    oc patch Scheduler cluster --type=merge --patch '{ "spec": { "mastersSchedulable": false } }' || patch_rc=$?
    if [ "${patch_rc}" -ne 0 ]; then
        echo "WARNING: 'oc patch Scheduler' failed (rc=${patch_rc}); mastersSchedulable may remain true"
    fi
    sleep 10
}

## Main Execution Path

# Normalize ADDITIONAL_WORKERS: unset or empty is the default of 2; the value must be a non-negative
# decimal integer and is stored without leading zeros ("00" is zero, "08" is eight).
ADDITIONAL_WORKERS="${ADDITIONAL_WORKERS:-2}"
if ! [[ "${ADDITIONAL_WORKERS}" =~ ^[0-9]+$ ]]; then
    echo "ERROR: ADDITIONAL_WORKERS must be a non-negative integer, got '${ADDITIONAL_WORKERS}'" >&2
    exit 1
fi
ADDITIONAL_WORKERS=$((10#${ADDITIONAL_WORKERS}))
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

# Everything below is derived from the Boskos lease of this job.
REGION=$(parse_leased_region "${LEASED_RESOURCE:-}")
export REGION
POWERVS_REGION=$(get_powervs_region "${REGION}")
export POWERVS_REGION
WORKSPACE_NAME="multi-arch-x-px-${POWERVS_REGION}-1"
export WORKSPACE_NAME
TRANSIT_GATEWAY_NAME="${WORKSPACE_NAME}-tg"
export TRANSIT_GATEWAY_NAME

RESOURCE_GROUP=$(yq-v4 -r '.platform.ibmcloud.resourceGroupName' "${SHARED_DIR}/install-config.yaml")
export RESOURCE_GROUP

setup_ibmcloud_cli
login_ibmcloud
scale_up_intel_workers
download_terraform_binary
download_automation_code

# cleanup_prior and configure_automation derive the cluster name_prefix from install-config.yaml.
NAME_PREFIX=$(yq-v4 -r '.metadata.name' "${SHARED_DIR}/install-config.yaml" | cut -c1-32)
[ -n "${NAME_PREFIX}" ] && [ "${NAME_PREFIX}" != "null" ] \
    || die "metadata.name is missing in ${SHARED_DIR}/install-config.yaml"
export NAME_PREFIX
cleanup_prior
configure_automation

# Step 1: Run scripts/pre.sh
# pre.sh does not set -e internally, so its final command returning success does not guarantee
# that every required earlier operation succeeded. We validate the required postconditions here.
echo "=== Step 1: Running scripts/pre.sh ==="
# C4: pre.sh failure masking — capture the exit code explicitly so that a non-zero exit
# (possible if bash propagates it from the last command) is visible. The postcondition checks
# below catch failures that set -e inside pre.sh would not catch.
pre_rc=0
(cd "${AUTOMATION_DIR}" && bash scripts/pre.sh) || pre_rc=$?
if [ "${pre_rc}" -ne 0 ]; then
    die "scripts/pre.sh exited with rc=${pre_rc}; aborting"
fi

# C4 postconditions: validate that pre.sh actually wrote the ignition file and that the
# openshift-cluster-csi-drivers namespace has the required node-selector annotation.
echo "=== Validating pre.sh postconditions ==="

# C2 + C4: worker.ign must exist and be non-empty.
# ARCHITECTURAL NOTE (C2): The upstream Terraform worker template references:
#   http://<cidrhost(machine_cidr,3)>:8080/ignition/worker.ign
# This endpoint must be served by an HTTP server in the PowerVS network reachable from the workers.
# The upstream ocp4-upi-compute-powervs automation expects a bastion to run this server on port 8080.
# In this bastion-less architecture (x-px workflow), no HTTP server is provisioned: workers will
# NOT be able to fetch the ignition file via the template URL unless the Terraform template is
# overridden or a serving mechanism is introduced.
# BLOCKER: Until an HTTP server is provisioned at cidrhost(machine_cidr,3):8080 in the PowerVS
# private network, workers cannot receive their ignition configuration. This step verifies that
# worker.ign exists after pre.sh so that the missing-file case is caught early, but the missing
# HTTP-serving infrastructure remains a known gap. See MULTIARCH-6023 for follow-up.
if [ ! -s "${AUTOMATION_DIR}/tmp/worker.ign" ]; then
    # Also check /tmp/worker.ign (some versions of pre.sh write there)
    if [ ! -s /tmp/worker.ign ]; then
        die "worker.ign was not written by scripts/pre.sh (checked ${AUTOMATION_DIR}/tmp/worker.ign and /tmp/worker.ign); aborting"
    fi
    echo "INFO: worker.ign found at /tmp/worker.ign"
else
    echo "INFO: worker.ign found at ${AUTOMATION_DIR}/tmp/worker.ign"
fi

# C4: Verify the openshift-cluster-csi-drivers namespace has the expected node-selector annotation,
# which pre.sh sets to allow CSI drivers to run on the new PowerVS worker nodes.
CSI_ANNOTATION=$(oc get namespace openshift-cluster-csi-drivers \
    -o jsonpath='{.metadata.annotations.openshift\.io/node-selector}' 2>&1) || {
    echo "WARNING: unable to read openshift-cluster-csi-drivers namespace annotation (oc failed); continuing"
    CSI_ANNOTATION=""
}
if [ -z "${CSI_ANNOTATION}" ]; then
    echo "WARNING: openshift-cluster-csi-drivers namespace is missing the openshift.io/node-selector annotation; pre.sh may not have completed its annotation step"
fi

# Step 2: Run scripts/vars.sh to generate data/var.tfvars
echo "=== Step 2: Running scripts/vars.sh ==="
cd "${AUTOMATION_DIR}" && bash scripts/vars.sh "${IBMCLOUD_HOME}" "${ADDITIONAL_WORKERS}" "x-px"
if [ ! -f "${AUTOMATION_DIR}/data/var.tfvars" ]; then
    echo "ERROR: Expected data/var.tfvars was not generated by scripts/vars.sh"
    exit 1
fi
append_required_tfvars "${AUTOMATION_DIR}/data/var.tfvars"
cp "${AUTOMATION_DIR}/data/var.tfvars" "${SHARED_DIR}/var.tfvars"

# Step 3: Run Terraform init and apply
echo "=== Step 3: Running Terraform ==="
run_automation

# Step 4: Run scripts/post.sh (approves the CSRs, removes the taints, sets up RMC).
# C6: Capture the post.sh exit code explicitly. The upstream post.sh's final command is
# "oc get mcp worker", which is informational and can fail when the API server is momentarily
# unreachable even though the workers are already ready. A non-zero exit of post.sh is logged as a
# warning and worker readiness is determined by wait_for_additional_nodes_readiness below.
# A genuine provisioning failure (e.g. CSR approval loop timed out) is surfaced because
# wait_for_additional_nodes_readiness will also fail in that case.
echo "=== Step 4: Running scripts/post.sh ==="
post_rc=0
(cd "${AUTOMATION_DIR}" && bash scripts/post.sh "${ADDITIONAL_WORKERS}") || post_rc=$?
if [ "${post_rc}" -ne 0 ]; then
    echo "WARNING: scripts/post.sh exited with rc=${post_rc}; this may be caused by the informational 'oc get mcp worker' command failing. Checking worker readiness independently..."
fi

wait_for_additional_nodes_readiness "$((2 + ADDITIONAL_WORKERS))"

exit 0
