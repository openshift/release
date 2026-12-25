#!/bin/bash

shopt -s extglob

ocm_dir=$(mktemp -d -t ocm-XXXXX)
cd "$ocm_dir" || exit 1
export HOME="$ocm_dir"

logf() {
    local logfile="$1"
    shift
    local ts
    ts=$(date --iso-8601=seconds)
    echo "$ts" "$@" | tee -a "$logfile"
}

log() {
    local ts
    ts=$(date --iso-8601=seconds)
    echo "$ts" "$@" | tee -a "$log_file"
}

########################################################
## PARSE CLUSTER LIST
########################################################

# No deployment if CLUSTER_NAMES is "none".
log_file="${ARTIFACT_DIR}/deploy.log"
log "Checking for CLUSTER_NAME=none flag."
if [[ "$CLUSTER_NAMES" == "none" ]]; then
    log "CLUSTER_NAME is set to none. Exiting."
    exit 0
fi

log "INFO Installing ACM from the public ART catalog."

if [[ "$SKIP_COMPONENT_INSTALL" == "false" ]]; then
    if [[ -z "$COMPONENT_IMAGE_REF" ]]; then
        log "ERROR COMPONENT_IMAGE_REF is empty"
        exit 1
    fi

    log "Using COMPONENT_IMAGE_REF: $COMPONENT_IMAGE_REF"
else
    log "Skipping component install."
fi

# The actual clusters to deploy to.
clusters=()

# If CLUSTER_NAMES is set, convert it to an array.
if [[ -n "$CLUSTER_NAMES" ]]; then
    log "CLUSTER_NAMES is set: $CLUSTER_NAMES"
    IFS="," read -r -a clusters <<<"$CLUSTER_NAMES"
else
    log "CLUSTER_NAMES is not set. Using CLUSTER_CLAIM_FILE '$CLUSTER_CLAIM_FILE'"
    # If CLUSTER_NAMES is not provided, build it from the CLUSTER_CLAIM_FILE,
    # CLUSTER_INCLUSION_FILTER, and CLUSTER_EXCLUSION_FILTER variables.
    # variables.

    # strip suffix claims are in the form hub-1-abcde
    log "Strip suffix from cluster claim names."
    while IFS= read -r claim; do
        # strip off the -abcde suffix
        cluster=${claim%-+([[:alnum:]])}
        echo "$cluster" >>deployments
    done <"${SHARED_DIR}/${CLUSTER_CLAIM_FILE}"

    # apply inclusion filter
    if [[ -n "$CLUSTER_INCLUSION_FILTER" ]]; then
        log "Applying CLUSTER_INCLUSION_FILTER /$CLUSTER_INCLUSION_FILTER/"
        grep "$CLUSTER_INCLUSION_FILTER" deployments >deployments.bak

        if [[ $(cat deployments.bak | wc -l) == 0 ]]; then
            log "ERROR No clusters left after applying inclusion filter."
            log "Inclusion filter: $CLUSTER_INCLUSION_FILTER"
            log "Original clusters:"
            cat deployments > >(tee -a "$log_file")
            exit 1
        fi

        mv deployments.bak deployments
    fi

    # apply exclusion filter
    if [[ -n "$CLUSTER_EXCLUSION_FILTER" ]]; then
        log "Applying CLUSTER_EXCLUSION_FILTER /$CLUSTER_EXCLUSION_FILTER/"
        grep -v "$CLUSTER_EXCLUSION_FILTER" deployments >deployments.bak

        if [[ $(cat deployments.bak | wc -l) == 0 ]]; then
            log "ERROR No clusters left after applying exclusion filter."
            log "Exclusion filter: $CLUSTER_EXCLUSION_FILTER"
            log "Original clusters:"
            cat deployments > >(tee -a "$log_file")
            exit 1
        fi

        mv deployments.bak deployments
    fi

    # read one cluster name per line into the array
    readarray -t clusters <deployments
fi

if [[ ${#clusters[@]} == 0 ]]; then
    log "ERROR Cluster list is empty."
    exit 1
fi

########################################################
## PARSE CREDENTIALS AND RELEASE METADATA
########################################################

# Verify all clusters have kubeconfig files.
log "Verify that all clusters have kubeconfig files."
for cluster in "${clusters[@]}"; do
    kc_file="${SHARED_DIR}/${cluster}.kc"
    if [[ ! -f "$kc_file" ]]; then
        log "ERROR kubeconfig file not found for $cluster: $kc_file"
        log "Contents of shared directory ${SHARED_DIR}"
        ls "${SHARED_DIR}" > >(tee -a "$log_file")
        exit 1
    fi
done

# Set up git credentials.
log "Setting up git credentials."
if [[ ! -r "${GITHUB_TOKEN_FILE}" ]]; then
    log "ERROR GitHub token file missing or not readable: $GITHUB_TOKEN_FILE"
    exit 1
fi
GITHUB_TOKEN=$(cat "$GITHUB_TOKEN_FILE")
COMPONENT_REPO="github.com/${REPO_OWNER}/${REPO_NAME}"
{
    echo "https://${GITHUB_USER}:${GITHUB_TOKEN}@${RELEASE_REPO}.git"
    echo "https://${GITHUB_USER}:${GITHUB_TOKEN}@${COMPONENT_REPO}.git"
} >>ghcreds
chmod 600 ghcreds
git config --global credential.helper 'store --file=ghcreds'

# Set up repo URLs.
release_url="https://${RELEASE_REPO}.git"
component_url="https://${COMPONENT_REPO}.git"

# Get release branch. PULL_BASE_REF is a Prow variable as described here:
# https://github.com/kubernetes/test-infra/blob/master/prow/jobs.md#job-environment-variables
acm_release=${ACM_RELEASE_VERSION:-"${PULL_BASE_REF}"}
log "INFO This PR's base branch is ${acm_release}"

# See if we need to get release from the release repo.
if [[ "${acm_release}" == "main" || "${acm_release}" == "master" ]]; then
    log "INFO Current PR is against the ${acm_release} branch."
    log "INFO Need to get current release version from release repo at $release_url"
    release_dir="${ocm_dir}/release"
    git clone "$release_url" "$release_dir" || {
        log "ERROR Could not clone release repo $release_url"
        exit 1
    }
    if [[ "${PRODUCT_PREFIX}" == "release" ]]; then
        acm_release=$(cat "${release_dir}/CURRENT_RELEASE")
    else
        acm_release="$(git -C "${release_dir}" remote show origin | grep -o "${PRODUCT_PREFIX}-[0-9]\+\.[0-9]\+" | sort -V | tail -1)"
    fi
    log "INFO Branch from CURRENT_RELEASE is ${acm_release}"
fi

# Validate release branch. We can only run on release-x.y branches.
if [[ ! "${acm_release}" =~ ^${PRODUCT_PREFIX}-[0-9]+\.[0-9]+$ ]]; then
    log "ERROR Branch (${acm_release}) is not a release branch."
    log "Base branch of PR must match ${PRODUCT_PREFIX}-x.y"
    exit 1
fi

# Trim "release-" prefix. This X.Y is the default ART catalog version.
acm_release=${acm_release#"${PRODUCT_PREFIX}-"}
mce_release=${acm_release}
# Handle differing y-streams versions for ACM <v2.17
if [[ ${mce_release} =~ ^2\.[0-9]+$ ]]; then
    y_stream=${mce_release#*.}
    if [[ ${y_stream} -lt 17 ]]; then
        y_stream=$((y_stream - 5))
    fi
    mce_release=${mce_release%.*}.${y_stream}
fi

# See if COMPONENT_NAME was provided.
log "Checking COMPONENT_NAME"
if [[ "$SKIP_COMPONENT_INSTALL" == "false" ]]; then
    if [[ -z "$COMPONENT_NAME" ]]; then
        # It wasn't provided, so get it from the COMPONENT_NAME file in the COMPONENT_REPO

        # Clone the COMPONENT_REPO
        log ">>> COMPONENT_NAME not provided. Getting it from $COMPONENT_REPO"
        component_dir="${ocm_dir}/component"
        git clone -b "${PULL_BASE_REF}" "$component_url" "$component_dir" || {
            log "ERROR Could not clone branch ${PULL_BASE_REF} of component repo $component_url"
            exit 1
        }

        # Verify COMPONENT_NAME file exists
        component_name_file="${component_dir}/COMPONENT_NAME"
        if [[ ! -r "$component_name_file" ]]; then
            log "ERROR COMPONENT_NAME file does not exist in branch ${PULL_BASE_REF} of component repo $component_url"
            exit 1
        fi

        # Get COMPONENT_NAME
        COMPONENT_NAME=$(cat "$component_name_file")
        if [[ -z "$COMPONENT_NAME" ]]; then
            log "ERROR COMPONENT_NAME file was empty in branch ${PULL_BASE_REF} of component repo $component_url"
            exit 1
        fi
    fi

    log ">>> Using COMPONENT_NAME: $COMPONENT_NAME"
    # Operand image key: hyphens become underscores, then the name is lowercased.
    COMPONENT_IMAGE_KEY=${COMPONENT_NAME,,}
    COMPONENT_IMAGE_KEY=${COMPONENT_IMAGE_KEY//-/_}
    log ">>> Using COMPONENT_IMAGE_KEY: $COMPONENT_IMAGE_KEY"
else
    log ">>> Skipping since we're not installing a component."
fi

CATALOG_IMAGE=quay.io/redhat-user-workloads/ocp-art-tenant/art-fbc
log "INFO ACM release ${acm_release} will be installed from ${CATALOG_IMAGE} with MCE release ${mce_release}"

# Set up additional deploy variables
NAMESPACE=open-cluster-management
CATALOG_NAMESPACE=openshift-marketplace

########################################################
## HELPER FUNCTIONS
########################################################

# Reject values that would break the generated manifests or be read as oc flags.
is_safe_name() {
    [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._:/-]*$ ]]
}

# clusterversion desired.version is 4.22.5 or 4.22.0-0.nightly-...; the catalog
# tag wants the y-stream as v4.22.
ocp_ystream_from_version() {
    local _ver="${1#v}"
    if [[ "${_ver}" =~ ^([0-9]+)\.([0-9]+) ]]; then
        printf 'v%s.%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
        return 0
    fi
    return 1
}

# An X.Y tag becomes <product>-<X.Y>__<ocp y-stream>__<operator>.
# Any other tag is returned unchanged.
build_catalog_tag() {
    local _product="$1"
    local _tag="$2"
    local _ocp_ystream="$3"
    local _operator="$4"
    if [[ "${_tag}" =~ ^[0-9]+\.[0-9]+$ ]]; then
        if [[ ! "${_ocp_ystream}" =~ ^v[0-9]+\.[0-9]+$ ]]; then
            return 1
        fi
        printf '%s-%s__%s__%s\n' "${_product}" "${_tag}" "${_ocp_ystream}" "${_operator}"
        return 0
    fi
    printf '%s\n' "${_tag}"
}

build_acm_catalog_tag() {
    local _tag="$1"
    local _ocp_ystream="$2"
    build_catalog_tag "acm" "${_tag}" "${_ocp_ystream}" "multiclusterhub-rhel9"
}

build_mce_catalog_tag() {
    local _tag="$1"
    local _ocp_ystream="$2"
    build_catalog_tag "mce" "${_tag}" "${_ocp_ystream}" "backplane-rhel9-operator"
}

# Print X.Y from an X.Y tag or from acm-X.Y__...
acm_version_from_tag() {
    local _tag="$1"
    if [[ "${_tag}" =~ ^([0-9]+\.[0-9]+)$ ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
        return 0
    fi
    if [[ "${_tag}" =~ ^acm-([0-9]+\.[0-9]+)__ ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
        return 0
    fi
    return 1
}

# stable-X.Y when the ACM major is 5 or newer, otherwise release-X.Y.
derive_acm_channel() {
    local _ver="$1"
    local _major="${_ver%%.*}"
    if [[ ! "${_major}" =~ ^[0-9]+$ ]]; then
        return 1
    fi
    if [[ "${_major}" -ge 5 ]]; then
        printf 'stable-%s\n' "${_ver}"
    else
        printf 'release-%s\n' "${_ver}"
    fi
}

# Build stage-registry mirror set.
write_mirror_manifest() {
    local _path="$1"
    local _repo _ocp

    # ACM registry namespaces
    local _repos=(
        rhacm2
        rhacm5
        multicluster-engine
        gatekeeper
    )
    # ACM external Openshift images
    local _ocp_repos=(
        ose-aws-cluster-api-controllers-rhel9
        ose-baremetal-cluster-api-controllers-rhel9
        ose-cli-artifacts-rhel9
        ose-cli-rhel9
        ose-cluster-api-rhel9
        ose-configmap-reloader-rhel9
        ose-kube-rbac-proxy-rhel9
        ose-oauth-proxy
        ose-oauth-proxy-rhel9
    )
    for _repo in "${_ocp_repos[@]}"; do
        for _ocp in 4 5; do
            _repos+=("openshift${_ocp}/${_repo}")
        done
    done

    cat >"${_path}" <<'EOF'
apiVersion: config.openshift.io/v1
kind: ImageDigestMirrorSet
metadata:
  name: image-mirror-rhacm-stage
spec:
  imageDigestMirrors:
EOF
    for _repo in "${_repos[@]}"; do
        cat >>"${_path}" <<EOF
  - source: registry.redhat.io/${_repo}
    mirrors:
      - registry.stage.redhat.io/${_repo}
EOF
    done
}

# Confirm a public catalog tag exists. These tags are manifest lists, so select one OS.
preflight_catalog_image() {
    local _cluster="$1"
    local _log="$2"
    local _tag="$3"
    local _label="$4"
    local _out
    _out=$(mktemp)
    if ! env -u KUBECONFIG oc image info --filter-by-os=linux/amd64 "${CATALOG_IMAGE}:${_tag}" >"${_out}" 2>&1; then
        logf "${_log}" "ERROR Deploy ${_cluster}: ${_label} catalog image ${CATALOG_IMAGE}:${_tag} not found"
        cat "${_out}" > >(tee -a "${_log}")
        rm -f "${_out}"
        return 1
    fi
    logf "${_log}" "Deploy ${_cluster}: ${_label} catalog image ${CATALOG_IMAGE}:${_tag} is available"
    rm -f "${_out}"
    return 0
}

# Apply a manifest, retrying so a brief API failure does not abandon the claim.
retry_oc_apply() {
    local _cluster="$1"
    local _log="$2"
    local _status="$3"
    local _marker="$4"
    local _kc="$5"
    local _file="$6"
    local _timeout="${7:-120}"
    local _elapsed="" _step=10

    echo "${_marker}" >"${_status}"
    while true; do
        if [[ -z "${_elapsed}" ]]; then
            _elapsed=0
        else
            sleep "${_step}"
            _elapsed=$((_elapsed + _step))
        fi

        if KUBECONFIG="${_kc}" oc apply -f "${_file}" > >(tee -a "${_log}") 2>&1; then
            logf "${_log}" "Deploy ${_cluster}: Applied ${_marker} after ${_elapsed}s"
            return 0
        fi

        if ((_elapsed > _timeout)); then
            logf "${_log}" "ERROR Deploy ${_cluster}: Timeout (${_timeout}s) applying ${_marker}"
            echo "ERROR ${_marker}" >"${_status}"
            return 1
        fi

        logf "${_log}" "WARN Deploy ${_cluster}: Apply ${_marker} failed. Will retry (${_elapsed}/${_timeout}s)"
    done
}

wait_oc() {
    local _cluster="$1"
    local _log="$2"
    local _status="$3"
    local _marker="$4"
    local _kc="$5"
    shift 5

    echo "${_marker}" >"${_status}"
    logf "${_log}" "Deploy ${_cluster}: Waiting (${_marker})"
    if ! KUBECONFIG="${_kc}" oc wait "$@" > >(tee -a "${_log}") 2>&1; then
        logf "${_log}" "ERROR Deploy ${_cluster}: Timed out or failed during ${_marker}"
        echo "ERROR ${_marker}" >"${_status}"
        return 1
    fi
    logf "${_log}" "Deploy ${_cluster}: ${_marker} complete"
    return 0
}

# Poll one CSV until Succeeded. Writes the object to ./csv.json.
wait_csv_succeeded() {
    local _cluster="$1"
    local _log="$2"
    local _status="$3"
    local _marker="$4"
    local _kc="$5"
    local _csv="$6"
    local _timeout="$7"
    local _elapsed="" _step=15 _phase _reason _msg

    echo "${_marker}" >"${_status}"
    logf "${_log}" "Deploy ${_cluster}: Waiting up to ${_timeout}s for CSV ${_csv} to be Succeeded"
    while true; do
        if [[ -z "${_elapsed}" ]]; then
            _elapsed=0
        else
            sleep "${_step}"
            _elapsed=$((_elapsed + _step))
        fi

        if ((_elapsed > _timeout)); then
            logf "${_log}" "ERROR Deploy ${_cluster}: Timeout (${_timeout}s) waiting for CSV ${_csv}"
            if [[ -s csv.json ]]; then
                _phase=$(jq -r '.status.phase // empty' csv.json 2>/dev/null || true)
                _reason=$(jq -r '.status.reason // empty' csv.json 2>/dev/null || true)
                _msg=$(jq -r '.status.message // empty' csv.json 2>/dev/null || true)
                logf "${_log}" "ERROR Deploy ${_cluster}: Last CSV phase=${_phase:-unknown} reason=${_reason:-unknown}: ${_msg}"
                logf "${_log}" "ERROR Deploy ${_cluster}: Full CSV"
                jq . csv.json > >(tee -a "${_log}") 2>&1 || true
            fi
            echo "ERROR ${_marker}" >"${_status}"
            return 1
        fi

        if ! KUBECONFIG="${_kc}" oc -n "${NAMESPACE}" get csv "${_csv}" -o json >csv.json 2> >(tee -a "${_log}"); then
            logf "${_log}" "WARN Deploy ${_cluster}: Error getting CSV ${_csv}. Will retry (${_elapsed}/${_timeout}s)"
            continue
        fi

        _phase=$(jq -r '.status.phase // empty' csv.json 2>/dev/null || true)
        case "${_phase}" in
        Failed)
            _reason=$(jq -r '.status.reason // empty' csv.json 2>/dev/null || true)
            _msg=$(jq -r '.status.message // empty' csv.json 2>/dev/null || true)
            # InstallCheckFailed is a post-install deployment health check. A
            # subsequent reconcile could succeed if the Deployment comes
            # available.
            if [[ "${_reason}" == "InstallCheckFailed" ]]; then
                logf "${_log}" "WARN Deploy ${_cluster}: CSV ${_csv} phase is Failed (${_reason}): ${_msg}. Will retry (${_elapsed}/${_timeout}s)"
                continue
            fi
            logf "${_log}" "ERROR Deploy ${_cluster}: CSV ${_csv} failed after ${_elapsed}s (${_reason:-unknown})"
            logf "${_log}" "ERROR Deploy ${_cluster}: Error message: ${_msg}"
            logf "${_log}" "ERROR Deploy ${_cluster}: Full CSV"
            jq . csv.json > >(tee -a "${_log}") 2>&1 || true
            echo "ERROR ${_marker}" >"${_status}"
            return 1
            ;;
        Succeeded)
            logf "${_log}" "Deploy ${_cluster}: CSV ${_csv} is Succeeded after ${_elapsed}s"
            return 0
            ;;
        esac

        logf "${_log}" "WARN Deploy ${_cluster}: CSV ${_csv} phase is ${_phase:-unknown}. Will retry (${_elapsed}/${_timeout}s)"
    done
}

# Record spec.configuration.name for every MachineConfigPool.
# Call this before applying the mirror. A snapshot taken after a single-node
# reboot is already the new rendered name and looks like no rollout.
# Writes name=spec.configuration.name, one pool per line, to _file.
snapshot_machineconfigpools() {
    local _cluster="$1"
    local _log="$2"
    local _status="$3"
    local _kc="$4"
    local _file="$5"
    local _timeout=60 _step=10 _elapsed="" _out="" _err="" _invalid=""

    echo "MCP_BASELINE" >"${_status}"
    logf "${_log}" "Deploy ${_cluster}: Recording MachineConfigPool configuration names"
    while true; do
        if [[ -z "${_elapsed}" ]]; then
            _elapsed=0
        else
            sleep "${_step}"
            _elapsed=$((_elapsed + _step))
        fi

        _err=$(mktemp) || return 1
        if _out=$(KUBECONFIG="${_kc}" oc get mcp --request-timeout=30s \
            -o jsonpath='{range .items[*]}{.metadata.name}={.spec.configuration.name}{"\n"}{end}' \
            2>"${_err}"); then
            rm -f "${_err}"
            _invalid=$(grep -Ev '^[^=[:space:]]+=' <<<"${_out}" || true)
            if [[ -n "${_out}" && -z "${_invalid}" ]]; then
                printf '%s\n' "${_out}" >"${_file}"
                logf "${_log}" "Deploy ${_cluster}: MachineConfigPool baseline:"
                cat "${_file}" > >(tee -a "${_log}")
                return 0
            fi
            logf "${_log}" "WARN Deploy ${_cluster}: No usable MachineConfigPool list. Will retry (${_elapsed}/${_timeout}s)"
        else
            if [[ -s "${_err}" ]]; then
                tee -a "${_log}" >&2 <"${_err}"
            fi
            rm -f "${_err}"
            logf "${_log}" "WARN Deploy ${_cluster}: Error reading MachineConfigPools. Will retry (${_elapsed}/${_timeout}s)"
        fi

        if ((_elapsed > _timeout)); then
            logf "${_log}" "ERROR Deploy ${_cluster}: Timeout (${_timeout}s) recording MachineConfigPool configuration names"
            echo "ERROR MCP_BASELINE" >"${_status}"
            return 1
        fi
    done
}

# Wait until the stage mirror is in the rendered config on every pool.
# oc wait is not used: a master rollout drops the watch before --timeout.
# A pool is in sync when spec.configuration.name equals status.configuration.name,
# Updated=True, and Updating is not True. That means its nodes have booted with
# the new registries.conf. There is no separate node Ready wait.
# When the mirror changed, every pool's spec name must also differ from the
# pre-apply snapshot. On a single node the reboot takes the API down for the
# whole Updating=True window, so that condition is often never observed. The
# new rendered name is still there when the API returns.
# An unchanged mirror returns as soon as every snapshotted pool is in sync.
# _baseline_file is name=spec.configuration.name, one pool per line.
wait_machineconfigpools() {
    local _cluster="$1"
    local _log="$2"
    local _status="$3"
    local _kc="$4"
    local _expect_rollout="${5:-true}"
    local _baseline_file="$6"
    # A single-node reboot is usually under 20 minutes. 45 minutes also covers
    # a small multi-node rollout, and fails here instead of at DEPLOY_TIMEOUT.
    local _timeout=2700
    local _step=15
    local _start=${SECONDS}
    local _elapsed=0
    local _err="" _json="" _line="" _state="" _summary="" _baseline_json=""
    # shellcheck disable=SC2016 # $ names in this string are jq variables
    local _mcp_filter='
def st($c; $t):
  ($c | map(select(.type == $t)) | .[0].status // "Unknown");
def base($name):
  ($baseline | map(select(.name == $name)) | .[0].spec // "");
if (.items | length) == 0 then
  "pending\nnone"
else
  [.items[] | {
    name: .metadata.name,
    spec: (.spec.configuration.name // ""),
    have: (.status.configuration.name // ""),
    updated: st(.status.conditions // []; "Updated"),
    updating: st(.status.conditions // []; "Updating")
  }] as $pools
  | [ $baseline[].name as $n | select(any($pools[]; .name == $n) | not) | $n ] as $missing
  | ($pools | map(
      "\(.name) spec=\(.spec) status=\(.have) Updated=\(.updated) Updating=\(.updating)"
    ) | join("; ")) as $summary
  | (if ($missing | length) > 0 then
      $summary + "; missing=" + ($missing | join(","))
    else
      $summary
    end) as $summary
  | ($pools | all(
      .spec != "" and
      .spec == .have and
      .updated == "True" and
      .updating != "True"
    )) as $synced
  | ($pools | all(.spec != "" and .spec != base(.name))) as $rolled
  | if $synced and ($missing | length) == 0 and (($expect == "false") or $rolled) then
      "done\n\($summary)"
    else
      "pending\n\($summary)"
    end
end
'

    echo "WAIT_MCP" >"${_status}"
    if [[ ! -s "${_baseline_file}" ]]; then
        logf "${_log}" "ERROR Deploy ${_cluster}: MachineConfigPool baseline is missing"
        echo "ERROR WAIT_MCP" >"${_status}"
        return 1
    fi
    if ! _baseline_json=$(jq -Rnc \
        '[inputs | select(length > 0) | select(test("^[^=]+=")) | split("=") | {name: .[0], spec: (.[1:] | join("="))} | select(.name != "")]' \
        "${_baseline_file}"); then
        logf "${_log}" "ERROR Deploy ${_cluster}: Could not parse the MachineConfigPool baseline"
        echo "ERROR WAIT_MCP" >"${_status}"
        return 1
    fi
    if [[ "${_baseline_json}" == "[]" ]]; then
        logf "${_log}" "ERROR Deploy ${_cluster}: MachineConfigPool baseline is empty"
        echo "ERROR WAIT_MCP" >"${_status}"
        return 1
    fi
    if [[ "${_expect_rollout}" == false ]]; then
        logf "${_log}" "Deploy ${_cluster}: Mirror is unchanged. Waiting up to ${_timeout}s until MachineConfigPools are in sync"
    else
        logf "${_log}" "Deploy ${_cluster}: Waiting up to ${_timeout}s for MachineConfigPools to render and sync the stage mirror"
    fi

    while true; do
        _err=$(mktemp) || return 1
        _line=""
        if ! _json=$(KUBECONFIG="${_kc}" oc get mcp --request-timeout=30s -o json 2>"${_err}"); then
            if [[ -s "${_err}" ]]; then
                tee -a "${_log}" >&2 <"${_err}"
            fi
            rm -f "${_err}"
            _json=""
        else
            rm -f "${_err}"
            _line=$(jq -r \
                --arg expect "${_expect_rollout}" \
                --argjson baseline "${_baseline_json}" \
                "${_mcp_filter}" <<<"${_json}" 2>/dev/null || true)
        fi

        _elapsed=$((SECONDS - _start))
        if [[ -z "${_json}" ]]; then
            logf "${_log}" "WARN Deploy ${_cluster}: Error reading MachineConfigPools. Will retry (${_elapsed}s)"
        elif [[ -z "${_line}" ]]; then
            logf "${_log}" "WARN Deploy ${_cluster}: Could not parse MachineConfigPools. Will retry (${_elapsed}s)"
        else
            _state="${_line%%$'\n'*}"
            _summary="${_line#*$'\n'}"
            if [[ "${_state}" == "done" ]]; then
                if [[ "${_expect_rollout}" == false ]]; then
                    logf "${_log}" "Deploy ${_cluster}: MachineConfigPools are already in sync (${_summary})"
                else
                    logf "${_log}" "Deploy ${_cluster}: MachineConfigPools are in sync after ${_elapsed}s (${_summary})"
                fi
                return 0
            fi
            logf "${_log}" "Deploy ${_cluster}: MachineConfigPools ${_summary}. Will retry (${_elapsed}s)"
        fi

        if ((_elapsed >= _timeout)); then
            logf "${_log}" "ERROR Deploy ${_cluster}: Timeout (${_timeout}s) waiting for MachineConfigPools${_summary:+ (${_summary})}"
            logf "${_log}" "Deploy ${_cluster}: MachineConfigPool details follow"
            KUBECONFIG="${_kc}" oc get mcp --request-timeout=30s > >(tee -a "${_log}") 2>&1 || true
            KUBECONFIG="${_kc}" oc describe mcp --request-timeout=60s > >(tee -a "${_log}") 2>&1 || true
            echo "ERROR WAIT_MCP" >"${_status}"
            return 1
        fi

        sleep "${_step}"
    done
}

# One-element image-override manifest for the MCH operator. It joins the
# fields as <image-remote>/<image-name>@<image-digest>, or :<image-tag> when
# the pullspec has no digest. Writes the JSON array to stdout.
component_image_override_manifest() {
    local _ref="$1"
    local _digest="" _name="" _remote="" _path=""

    # Fail if the image has no digest
    if [[ "${_ref}" != *@* ]]; then
        log "ERROR Image ${_ref} has no digest"
        return 1
    fi

    # Extract and strip the digest around @
    _digest="${_ref##*@}"
    _ref="${_ref%@*}"

    # Parse the registry and repo
    _remote="${_ref%/*}"
    _name="${_ref##*/}"

    jq -nc \
        --arg key "${COMPONENT_IMAGE_KEY}" \
        --arg remote "${_remote}" \
        --arg name "${_name}" \
        --arg digest "${_digest}" \
        '[{
            "image-key": $key,
            "image-remote": $remote,
            "image-name": $name,
            "image-digest": $digest
          }]'
}

# ConfigMap the MCH operator reads when
# installer.open-cluster-management.io/image-overrides-configmap is set.
# The ConfigMap must already exist in the MCH namespace before the hub is created.
apply_component_image_override() {
    local _cluster="$1"
    local _log="$2"
    local _status="$3"
    local _kc="$4"
    local _work="$5"
    local _cm="$6"
    local _manifest=""

    echo "IMAGE_OVERRIDE" >"${_status}"
    if ! _manifest=$(component_image_override_manifest "${COMPONENT_IMAGE_REF}" 2>>"${_log}"); then
        logf "${_log}" "ERROR Deploy ${_cluster}: Could not build an image override for ${COMPONENT_NAME}"
        echo "ERROR IMAGE_OVERRIDE" >"${_status}"
        return 1
    fi
    logf "${_log}" "Deploy ${_cluster}: Image override key ${COMPONENT_IMAGE_KEY} in ConfigMap ${_cm}"
    if ! jq -n \
        --arg ns "${NAMESPACE}" \
        --arg name "${_cm}" \
        --arg manifest "${_manifest}" \
        '{
            apiVersion: "v1",
            kind: "ConfigMap",
            metadata: {name: $name, namespace: $ns},
            data: {"overrides.json": $manifest}
        }' >"${_work}/image-overrides.json"; then
        logf "${_log}" "ERROR Deploy ${_cluster}: Failed to write image override ConfigMap"
        echo "ERROR IMAGE_OVERRIDE" >"${_status}"
        return 1
    fi
    if ! KUBECONFIG="${_kc}" oc apply -f "${_work}/image-overrides.json" > >(tee -a "${_log}") 2>&1; then
        logf "${_log}" "ERROR Deploy ${_cluster}: Failed to apply image override ConfigMap ${_cm}"
        echo "ERROR IMAGE_OVERRIDE" >"${_status}"
        return 1
    fi
}

# Image keys from the operator container, one per line. OPERAND_IMAGE_* is
# used when any of those variables are set. Otherwise RELATED_IMAGE_* is used.
# The suffix is lowercased, matching the operator.
operator_image_keys() {
    jq -r '
        (.spec.template.spec.containers[0].env // [])
        | map(select((.value // "") != "") | .name // empty | select(. != "")) as $names
        | [ $names[] | select(startswith("OPERAND_IMAGE_")) ] as $operand
        | [ $names[] | select(startswith("RELATED_IMAGE_")) ] as $related
        | (if ($operand | length) > 0 then $operand else $related end)[]
        | sub("^(OPERAND_IMAGE_|RELATED_IMAGE_)"; "")
        | ascii_downcase
        | select(. != "")
    '
}

# Fail unless the image key is one the installed ACM operator will render.
# The ACM CSV has one deployment.
verify_component_image_key() {
    local _cluster="$1"
    local _log="$2"
    local _status="$3"
    local _kc="$4"
    local _work="$5"
    local _csv="$6"
    local _dep=""

    echo "IMAGE_KEY" >"${_status}"
    logf "${_log}" "Deploy ${_cluster}: Checking image key ${COMPONENT_IMAGE_KEY} in CSV ${_csv}"
    if ! _dep=$(jq -r '.spec.install.spec.deployments[0].name // empty' "${_work}/csv.json" 2>>"${_log}"); then
        logf "${_log}" "ERROR Deploy ${_cluster}: Could not read the deployment from CSV ${_csv}"
        echo "ERROR IMAGE_KEY" >"${_status}"
        return 1
    fi
    if [[ -z "${_dep}" ]]; then
        logf "${_log}" "ERROR Deploy ${_cluster}: CSV ${_csv} has no deployment"
        echo "ERROR IMAGE_KEY" >"${_status}"
        return 1
    fi
    if [[ ! "${_dep}" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]]; then
        logf "${_log}" "ERROR Deploy ${_cluster}: Unexpected deployment name in CSV ${_csv}"
        echo "ERROR IMAGE_KEY" >"${_status}"
        return 1
    fi
    if ! KUBECONFIG="${_kc}" oc -n "${NAMESPACE}" get deploy "${_dep}" -o json >"${_work}/deploy.json" 2> >(tee -a "${_log}"); then
        logf "${_log}" "ERROR Deploy ${_cluster}: Could not read deployment ${_dep} from CSV ${_csv}"
        echo "ERROR IMAGE_KEY" >"${_status}"
        return 1
    fi
    if ! operator_image_keys <"${_work}/deploy.json" >"${_work}/image-keys.txt"; then
        logf "${_log}" "ERROR Deploy ${_cluster}: Could not read image env from deployment ${_dep}"
        echo "ERROR IMAGE_KEY" >"${_status}"
        return 1
    fi
    if [[ ! -s "${_work}/image-keys.txt" ]]; then
        logf "${_log}" "ERROR Deploy ${_cluster}: Deployment ${_dep} has no OPERAND_IMAGE_ or RELATED_IMAGE_ values"
        echo "ERROR IMAGE_KEY" >"${_status}"
        return 1
    fi
    if grep -Fxq -- "${COMPONENT_IMAGE_KEY}" "${_work}/image-keys.txt"; then
        logf "${_log}" "Deploy ${_cluster}: Image key ${COMPONENT_IMAGE_KEY} found on ${_dep}"
        return 0
    fi
    logf "${_log}" "ERROR Deploy ${_cluster}: Image key ${COMPONENT_IMAGE_KEY} from COMPONENT_NAME ${COMPONENT_NAME} is not in CSV ${_csv}"
    logf "${_log}" "ERROR Deploy ${_cluster}: Operator image keys:"
    sort -u "${_work}/image-keys.txt" > >(tee -a "${_log}")
    echo "ERROR IMAGE_KEY" >"${_status}"
    return 1
}

# The operator copies its merged image map to mch-image-manifest-<version>.
# Require our key's value to be the override pullspec. A value that does not
# match yet is retried until the timeout, because the ConfigMap may still hold
# the bundle pullspec. Membership in the operator env is what proves the
# key replaces a bundle image.
verify_applied_image_override() {
    local _cluster="$1"
    local _log="$2"
    local _status="$3"
    local _kc="$4"
    local _work="$5"
    local _want="" _values=""
    local _elapsed="" _step=5 _timeout=60 _count=0

    echo "IMAGE_MANIFEST" >"${_status}"
    _want="${COMPONENT_IMAGE_REF}"
    logf "${_log}" "Deploy ${_cluster}: Waiting for the image manifest ConfigMap to record ${COMPONENT_IMAGE_KEY} as ${_want}"

    while true; do
        if [[ -z "${_elapsed}" ]]; then
            _elapsed=0
        else
            sleep "${_step}"
            _elapsed=$((_elapsed + _step))
        fi

        if ((_elapsed > _timeout)); then
            if [[ -n "${_values}" ]]; then
                logf "${_log}" "ERROR Deploy ${_cluster}: Timeout (${_timeout}s) waiting for the image manifest ConfigMap to record ${COMPONENT_IMAGE_KEY} as ${_want}; last saw ${_values//$'\n'/, }"
            else
                logf "${_log}" "ERROR Deploy ${_cluster}: Timeout (${_timeout}s) waiting for the image manifest ConfigMap to record ${COMPONENT_IMAGE_KEY} as ${_want}"
            fi
            if [[ -s "${_work}/image-manifests.json" ]]; then
                jq -r '.items[] | "\(.metadata.name): \(((.data // {}) | keys | join(" ")))"' "${_work}/image-manifests.json" > >(tee -a "${_log}") || true
            fi
            echo "ERROR IMAGE_MANIFEST" >"${_status}"
            return 1
        fi

        if ! KUBECONFIG="${_kc}" oc -n "${NAMESPACE}" get configmap -l ocm-configmap-type=image-manifest -o json >"${_work}/image-manifests.json" 2> >(tee -a "${_log}"); then
            logf "${_log}" "WARN Deploy ${_cluster}: Could not list image manifest ConfigMaps. Will retry (${_elapsed}/${_timeout}s)"
            continue
        fi

        _count=$(jq '.items | length' "${_work}/image-manifests.json" 2>/dev/null || echo 0)
        if [[ "${_count}" -eq 0 ]]; then
            logf "${_log}" "WARN Deploy ${_cluster}: Image manifest ConfigMap is not created yet. Will retry (${_elapsed}/${_timeout}s)"
            continue
        fi

        if ! _values=$(jq -r --arg key "${COMPONENT_IMAGE_KEY}" '[.items[].data[$key] // empty | select(. != "")] | unique | .[]' "${_work}/image-manifests.json" 2>>"${_log}"); then
            logf "${_log}" "ERROR Deploy ${_cluster}: Could not read image key ${COMPONENT_IMAGE_KEY} from the image manifest ConfigMap"
            echo "ERROR IMAGE_MANIFEST" >"${_status}"
            return 1
        fi
        if [[ -z "${_values}" ]]; then
            logf "${_log}" "WARN Deploy ${_cluster}: Image key ${COMPONENT_IMAGE_KEY} is not in the image manifest ConfigMap yet. Will retry (${_elapsed}/${_timeout}s)"
            continue
        fi
        if printf '%s\n' "${_values}" | awk -v want="${_want}" '$0 == want { found = 1 } END { exit !found }'; then
            logf "${_log}" "Deploy ${_cluster}: Image manifest records ${COMPONENT_IMAGE_KEY} as ${_want}"
            return 0
        fi

        logf "${_log}" "WARN Deploy ${_cluster}: Image manifest has ${COMPONENT_IMAGE_KEY} as ${_values//$'\n'/, }, expected ${_want}. Will retry (${_elapsed}/${_timeout}s)"
    done
}

# Function to deploy ACM to a cluster.
# The first parameter is the cluster name without the suffix.
deploy() {
    local _cluster="$1"
    local _log="${ARTIFACT_DIR}/deploy-${_cluster}.log"
    local _status="${ARTIFACT_DIR}/deploy-${_cluster}.status"
    local _kc="${SHARED_DIR}/${_cluster}.kc"
    local _work="${ocm_dir}/deploy-${_cluster}"
    local _ocp_full="" _ocp_ystream="" _acm_tag="" _mce_tag="" _channel="" _ver=""
    local _acm_csv="" _preflight_rc=0 _value=""

    echo "START" >"${_status}"
    mkdir -p "${_work}" || {
        logf "${_log}" "ERROR Deploy ${_cluster}: Could not create work directory"
        echo "ERROR WORKDIR" >"${_status}"
        return 1
    }
    chmod 700 "${_work}" || true
    cd "${_work}" || {
        logf "${_log}" "ERROR Deploy ${_cluster}: Could not enter work directory"
        echo "ERROR WORKDIR" >"${_status}"
        return 1
    }

    ########################################################
    ## CONNECT TO CLUSTER
    ########################################################
    logf "$_log" "Deploy $_cluster: Waiting up to 2 minutes to connect to cluster"
    echo "WAIT_CONNECT" >"${_status}"
    local _timeout=120 _elapsed='' _step=10
    while true; do
        # Wait for _step seconds, except for first iteration.
        if [[ -z "$_elapsed" ]]; then
            _elapsed=0
        else
            sleep $_step
            _elapsed=$((_elapsed + _step))
        fi

        KUBECONFIG="$_kc" oc project > >(tee -a "$_log") 2>&1 && {
            logf "$_log" "Deploy $_cluster: Connected to cluster after ${_elapsed}s"
            break
        }

        # Check timeout
        if ((_elapsed > _timeout)); then
            logf "$_log" "ERROR Deploy $_cluster: Timeout (${_timeout}s) connecting to cluster"
            echo "ERROR WAIT_CONNECT" >"${_status}"
            return 1
        fi

        logf "$_log" "WARN Deploy $_cluster: Could not connect to cluster. Will retry (${_elapsed}/${_timeout}s)"
    done

    ########################################################
    ## PARSE FBC IMAGE TAGS
    ########################################################
    echo "CATALOG_TAGS" >"${_status}"
    _ocp_full=$(KUBECONFIG="${_kc}" oc get clusterversion version -o jsonpath='{.status.desired.version}' 2> >(tee -a "${_log}") || true)
    if [[ -z "${_ocp_full}" ]]; then
        _ocp_full=$(KUBECONFIG="${_kc}" oc get clusterversion version -o jsonpath='{.status.history[0].version}' 2> >(tee -a "${_log}") || true)
    fi
    _ocp_ystream=$(ocp_ystream_from_version "${_ocp_full}") || {
        logf "${_log}" "ERROR Deploy ${_cluster}: Unexpected OCP version from clusterversion: ${_ocp_full:-<empty>}"
        echo "ERROR CATALOG_TAGS" >"${_status}"
        return 1
    }
    _acm_tag=$(build_acm_catalog_tag "${acm_release}" "${_ocp_ystream}") || {
        logf "${_log}" "ERROR Deploy ${_cluster}: Could not build ACM catalog tag from ${acm_release} and ${_ocp_ystream}"
        echo "ERROR CATALOG_TAGS" >"${_status}"
        return 1
    }
    if [[ "${_acm_tag}" =~ ^acm-([0-9]+\.[0-9]+)__(v[0-9]+\.[0-9]+)__(multiclusterhub-rhel[0-9]+)$ ]]; then
        if [[ "${BASH_REMATCH[2]}" != "${_ocp_ystream}" ]]; then
            logf "${_log}" "WARN Deploy ${_cluster}: OCP y-stream ${_ocp_ystream} does not match catalog tag ${_acm_tag}"
        fi
    else
        logf "${_log}" "WARN Deploy ${_cluster}: ACM catalog tag ${_acm_tag} is not in the form acm-X.Y__vX.Y__multiclusterhub-rhelN"
    fi
    _mce_tag=$(build_mce_catalog_tag "${mce_release}" "${_ocp_ystream}") || {
        logf "${_log}" "ERROR Deploy ${_cluster}: Could not build MCE catalog tag from ${mce_release} and ${_ocp_ystream}"
        echo "ERROR CATALOG_TAGS" >"${_status}"
        return 1
    }
    _ver=$(acm_version_from_tag "${_acm_tag}" || true)
    if [[ -z "${_ver}" ]]; then
        _ver="${acm_release}"
    fi
    _channel=$(derive_acm_channel "${_ver}") || {
        logf "${_log}" "ERROR Deploy ${_cluster}: Could not derive ACM channel from ${_ver}"
        echo "ERROR CATALOG_TAGS" >"${_status}"
        return 1
    }
    for _value in "${_acm_tag}" "${_mce_tag}" "${_channel}"; do
        if ! is_safe_name "${_value}"; then
            if [[ "${_value}" != *$'\n'* && ${#_value} -lt 300 ]]; then
                logf "${_log}" "ERROR Deploy ${_cluster}: Refusing catalog setting with unsupported characters: ${_value}"
            else
                logf "${_log}" "ERROR Deploy ${_cluster}: Refusing catalog setting with unsupported characters"
            fi
            echo "ERROR CATALOG_TAGS" >"${_status}"
            return 1
        fi
    done
    logf "${_log}" "Deploy ${_cluster}: OCP y-stream ${_ocp_ystream} from clusterversion ${_ocp_full}"
    logf "${_log}" "Deploy ${_cluster}: ACM_CATALOG_TAG=${_acm_tag}"
    logf "${_log}" "Deploy ${_cluster}: MCE_CATALOG_TAG=${_mce_tag}"
    logf "${_log}" "Deploy ${_cluster}: ACM_CHANNEL=${_channel}"

    ########################################################
    ## CREATE ImageDigestMirrorSet
    ########################################################
    echo "PREFLIGHT" >"${_status}"
    preflight_catalog_image "${_cluster}" "${_log}" "${_acm_tag}" "ACM" || _preflight_rc=1
    preflight_catalog_image "${_cluster}" "${_log}" "${_mce_tag}" "MCE" || _preflight_rc=1
    if ((_preflight_rc != 0)); then
        echo "ERROR PREFLIGHT" >"${_status}"
        return 1
    fi

    echo "MIRRORS" >"${_status}"
    write_mirror_manifest "${_work}/image-mirror.yaml"
    cat "${_work}/image-mirror.yaml" > >(tee -a "${_log}")
    snapshot_machineconfigpools "${_cluster}" "${_log}" "${_status}" "${_kc}" "${_work}/mcp-baseline.txt" || return 1
    echo "MIRRORS" >"${_status}"
    local _mirror_out="" _mirror_rc=0 _mirror_changed=true
    _mirror_out=$(KUBECONFIG="${_kc}" oc apply -f "${_work}/image-mirror.yaml" 2>&1) || _mirror_rc=$?
    tee -a "${_log}" <<<"${_mirror_out}"
    if ((_mirror_rc != 0)); then
        logf "${_log}" "ERROR Deploy ${_cluster}: Failed to apply image mirror"
        echo "ERROR MIRRORS" >"${_status}"
        return 1
    fi
    # An unchanged object will not make the MCO render a new MachineConfig.
    if grep -Eq '(created|configured)[[:space:]]*$' <<<"${_mirror_out}"; then
        _mirror_changed=true
    elif grep -Eq 'unchanged[[:space:]]*$' <<<"${_mirror_out}"; then
        _mirror_changed=false
    fi

    wait_machineconfigpools "${_cluster}" "${_log}" "${_status}" "${_kc}" "${_mirror_changed}" "${_work}/mcp-baseline.txt" || return 1

    ########################################################
    ## CREATE OLM DEPLOYMENT OBJECTS
    ########################################################
    cat >"${_work}/catalogs.yaml" <<EOF
apiVersion: operators.coreos.com/v1alpha1
kind: CatalogSource
metadata:
  name: acm-dev-catalog
  namespace: ${CATALOG_NAMESPACE}
  labels:
    startrhacm: "true"
spec:
  displayName: "acm-dev-catalog:${_acm_tag}"
  image: "${CATALOG_IMAGE}:${_acm_tag}"
  priority: 10
  publisher: grpc
  sourceType: grpc
  updateStrategy:
    registryPoll:
      interval: 10m
---
apiVersion: operators.coreos.com/v1alpha1
kind: CatalogSource
metadata:
  name: mce-dev-catalog
  namespace: ${CATALOG_NAMESPACE}
spec:
  displayName: "mce-dev-catalog:${_mce_tag}"
  image: "${CATALOG_IMAGE}:${_mce_tag}"
  priority: 10
  publisher: grpc
  sourceType: grpc
  updateStrategy:
    registryPoll:
      interval: 10m
EOF
    retry_oc_apply "${_cluster}" "${_log}" "${_status}" "CATALOG" "${_kc}" "${_work}/catalogs.yaml" 120 || return 1
    if ! wait_oc "${_cluster}" "${_log}" "${_status}" "WAIT_CATALOG_ACM" "${_kc}" \
        --for=jsonpath='{.status.connectionState.lastObservedState}'=READY \
        "catalogsource/acm-dev-catalog" -n "${CATALOG_NAMESPACE}" --timeout=10m; then
        KUBECONFIG="${_kc}" oc describe catalogsource acm-dev-catalog -n "${CATALOG_NAMESPACE}" > >(tee -a "${_log}") 2>&1 || true
        return 1
    fi
    if ! wait_oc "${_cluster}" "${_log}" "${_status}" "WAIT_CATALOG_MCE" "${_kc}" \
        --for=jsonpath='{.status.connectionState.lastObservedState}'=READY \
        "catalogsource/mce-dev-catalog" -n "${CATALOG_NAMESPACE}" --timeout=10m; then
        KUBECONFIG="${_kc}" oc describe catalogsource mce-dev-catalog -n "${CATALOG_NAMESPACE}" > >(tee -a "${_log}") 2>&1 || true
        return 1
    fi

    cat >"${_work}/namespace.yaml" <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: ${NAMESPACE}
EOF
    retry_oc_apply "${_cluster}" "${_log}" "${_status}" "NAMESPACE" "${_kc}" "${_work}/namespace.yaml" 120 || return 1
    if ! wait_oc "${_cluster}" "${_log}" "${_status}" "WAIT_NAMESPACE" "${_kc}" \
        --for=jsonpath='{.status.phase}'=Active "namespace/${NAMESPACE}" --timeout=2m; then
        return 1
    fi

    cat >"${_work}/operator.yaml" <<EOF
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: default
  namespace: ${NAMESPACE}
spec:
  targetNamespaces:
  - ${NAMESPACE}
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: acm-operator-subscription
  namespace: ${NAMESPACE}
spec:
  channel: "${_channel}"
  installPlanApproval: Automatic
  name: advanced-cluster-management
  source: acm-dev-catalog
  sourceNamespace: ${CATALOG_NAMESPACE}
EOF
    retry_oc_apply "${_cluster}" "${_log}" "${_status}" "SUBSCRIPTION" "${_kc}" "${_work}/operator.yaml" 120 || return 1
    if ! wait_oc "${_cluster}" "${_log}" "${_status}" "WAIT_SUBSCRIPTION" "${_kc}" \
        --for=jsonpath='{.status.state}'=AtLatestKnown \
        "subscription/acm-operator-subscription" -n "${NAMESPACE}" --timeout=10m; then
        KUBECONFIG="${_kc}" oc describe subscription acm-operator-subscription -n "${NAMESPACE}" > >(tee -a "${_log}") 2>&1 || true
        return 1
    fi
    _acm_csv=$(KUBECONFIG="${_kc}" oc -n "${NAMESPACE}" get subscription acm-operator-subscription -o jsonpath='{.status.currentCSV}' 2> >(tee -a "${_log}") || true)
    if [[ -z "${_acm_csv}" ]]; then
        logf "${_log}" "ERROR Deploy ${_cluster}: Subscription acm-operator-subscription has no currentCSV"
        echo "ERROR WAIT_SUBSCRIPTION" >"${_status}"
        return 1
    fi
    logf "${_log}" "Deploy ${_cluster}: ACM CSV is ${_acm_csv}"
    wait_csv_succeeded "${_cluster}" "${_log}" "${_status}" "WAIT_CSV_1" "${_kc}" "${_acm_csv}" 600 || return 1

    # Apply YAML files in DEPLOY_HUB_ADDITIONAL_YAML environment variable
    logf "$_log" "Deploy $_cluster: Checking DEPLOY_HUB_ADDITIONAL_YAML environment variable"
    echo "CHECK_ADDITIONAL_YAML" >"${_status}"
    if [[ -z "$DEPLOY_HUB_ADDITIONAL_YAML" ]]; then
        logf "$_log" "Deploy $_cluster: .... DEPLOY_HUB_ADDITIONAL_YAML is empty."
    else
        logf "$_log" "Deploy $_cluster: .... decoding DEPLOY_HUB_ADDITIONAL_YAML"
        echo "DECODE_ADDITIONAL_YAML" >"${_status}"
        cat <<<"$DEPLOY_HUB_ADDITIONAL_YAML" | base64 -d >additional.yaml 2> >(tee -a "$_log") || {
            logf "$_log" "ERROR Deploy $_cluster: Unable to decode contents of DEPLOY_HUB_ADDITIONAL_YAML variable"
            echo "ERROR DECODE_ADDITIONAL_YAML" >"${_status}"
            return 1
        }
        logf "$_log" "Deploy $_cluster: Wait up to 5 minutes to apply YAML files from DEPLOY_HUB_ADDITIONAL_YAML environment variable"
        echo "WAIT_APPLY_ADDITIONAL_YAML" >"${_status}"
        local _timeout=300 _elapsed='' _step=15
        while true; do
            # Wait for _step seconds, except for first iteration.
            if [[ -z "$_elapsed" ]]; then
                _elapsed=0
            else
                sleep $_step
                _elapsed=$((_elapsed + _step))
            fi

            KUBECONFIG="$_kc" oc -n $NAMESPACE apply -f additional.yaml \
                > >(tee -a "$_log") 2>&1 && {
                logf "$_log" "Deploy $_cluster: Additional YAML files applied after ${_elapsed}s"
                break
            }

            # Check timeout
            if ((_elapsed > _timeout)); then
                logf "$_log" "ERROR Deploy $_cluster: Timeout (${_timeout}s) waiting to apply additional YAML files"
                echo "ERROR WAIT_APPLY_ADDITIONAL_YAML" >"${_status}"
                return 1
            fi

            logf "$_log" "WARN Deploy $_cluster: Unable to apply additional YAML files. Will retry (${_elapsed}/${_timeout}s)"
        done
    fi

    ########################################################
    ## CREATE MCH AND IMAGE OVERRIDE CONFIGMAP
    ########################################################
    # The override ConfigMap has to exist before the MCH is created. The
    # operator reads it on each reconcile, so a later OLM CSV refresh does
    # not drop the PR image.
    local _image_override_cm="acm-image-overrides"
    local _mch_annotations="  annotations:
    installer.open-cluster-management.io/mce-subscription-spec: >-
      {\"source\":\"mce-dev-catalog\",\"sourceNamespace\":\"openshift-marketplace\"}"
    if [[ "$SKIP_COMPONENT_INSTALL" == "false" ]]; then
        verify_component_image_key "${_cluster}" "${_log}" "${_status}" "${_kc}" "${_work}" "${_acm_csv}" || return 1
        apply_component_image_override "${_cluster}" "${_log}" "${_status}" "${_kc}" "${_work}" "${_image_override_cm}" || return 1
        _mch_annotations="${_mch_annotations}
    installer.open-cluster-management.io/image-overrides-configmap: ${_image_override_cm}
"
    else
        logf "$_log" "Deploy $_cluster: Skipping component image override"
    fi

    cat >"${_work}/mch.yaml" <<EOF
apiVersion: operator.open-cluster-management.io/v1
kind: MultiClusterHub
metadata:
  name: multiclusterhub
  namespace: ${NAMESPACE}
${_mch_annotations}
spec:
  availabilityConfig: Basic
  localClusterName: local-cluster
EOF
    logf "${_log}" "Deploy ${_cluster}: Creating MultiClusterHub multiclusterhub"
    echo "WAIT_MCH" >"${_status}"
    local _step=15 _mch_status='' _mch_applied=false _mch_msg=''
    local _mch_start=${SECONDS} _elapsed=0
    # Apply until the object exists, then only poll. Re-applying a minimal spec
    # would wipe fields the operator writes while the hub is starting.
    # deploy_with_timeout cancels this wait.
    while true; do
        _elapsed=$((SECONDS - _mch_start))

        if [[ "${_mch_applied}" == false ]]; then
            if ! KUBECONFIG="${_kc}" oc apply -f "${_work}/mch.yaml" > >(tee -a "${_log}") 2>&1; then
                logf "${_log}" "WARN Deploy ${_cluster}: Error applying MultiClusterHub. Will retry (${_elapsed}s)"
            else
                _mch_applied=true
            fi
        fi

        if [[ "${_mch_applied}" == true ]]; then
            if ! _mch_status=$(KUBECONFIG="${_kc}" oc -n "${NAMESPACE}" get multiclusterhub multiclusterhub -o jsonpath='{.status.phase}' 2>"${_work}/mch-get.err"); then
                cat "${_work}/mch-get.err" > >(tee -a "${_log}")
                if grep -q NotFound "${_work}/mch-get.err"; then
                    _mch_applied=false
                fi
                logf "${_log}" "WARN Deploy ${_cluster}: MultiClusterHub is not readable yet. Will retry (${_elapsed}s)"
            elif [[ "${_mch_status}" == "Running" ]]; then
                logf "${_log}" "Deploy ${_cluster}: MCH CR is ready after ${_elapsed}s"
                break
            else
                logf "${_log}" "WARN Deploy ${_cluster}: Current MCH status is ${_mch_status:-empty}. Will retry (${_elapsed}s)"
            fi
        fi

        sleep "${_step}"
    done

    if [[ "$SKIP_COMPONENT_INSTALL" == "false" ]]; then
        verify_applied_image_override "${_cluster}" "${_log}" "${_status}" "${_kc}" "${_work}" || return 1
    fi

    # Done
    logf "$_log" "Deploy $_cluster: Deployment complete."
    echo "OK" >"${_status}"
    return 0
}

# Function to start an ACM deployment in parallel. The first argument is the
# timeout in seconds to wait. The second parameter is the name of the cluster.
#
# This function uses mostly shell built-ins to minimize forking processes.
# Based on this Stack Overflow comment:
# https://stackoverflow.com/a/50436152/1437822
#
deploy_with_timeout() {
    # Store the timeout and cluster name.
    local _timeout=$1
    local _cluster=$2
    local _step=5
    # Execute the command in the background.
    deploy "$_cluster" &
    # Store the PID of the command in the background.
    local _pid=$!
    # Start the elapsed count.
    local _elapsed=0
    # Check if the command is still running.
    # kill -0 $_pid returns
    #   exit code 0 if the command is running, but does not affect the command
    #   exit code 1 if the command is not running
    while kill -0 $_pid >/dev/null 2>&1; do
        # command is still running. wait _step seconds
        sleep $_step
        # increment elapsed time
        _elapsed=$((_elapsed + _step))
        # Check if timeout has been reached.
        if ((_elapsed >= _timeout)); then
            # A worker that finished during the sleep keeps its result.
            if ! kill -0 $_pid >/dev/null 2>&1; then
                break
            fi
            log "Deploy $_cluster: Killing pid $_pid due to timeout (${_elapsed}/${_timeout}s)"
            _kill_tree "${_pid}"
            # wait for the command to finish to ensure the TIMEOUT status write persists
            wait "${_pid}" >/dev/null 2>&1 || true
            echo "TIMEOUT at $(date --iso-8601=seconds)" >"${ARTIFACT_DIR}/deploy-${_cluster}.status"
            break
        fi
    done
    log "Deploy $_cluster: Deployment pid $_pid exited (${_elapsed}/${_timeout}s)"
}

# Kill a process after its descendants. Once a shell exits, its children are
# reparented and no longer show up in `pgrep -P`, so collect them first.
_kill_tree() {
    local _pid=$1
    local _kids _kid
    [[ -z "${_pid}" || "${_pid}" == "$$" || "${_pid}" == "1" ]] && return 0
    kill -STOP "${_pid}" >/dev/null 2>&1 || true
    _kids=$(pgrep -P "${_pid}" || true)
    while IFS= read -r _kid; do
        [[ -z "${_kid}" ]] && continue
        _kill_tree "${_kid}"
    done <<<"${_kids}"
    kill -KILL "${_pid}" >/dev/null 2>&1 || true
}

# Function to gracefully terminate deployments if main script exits
_exit() {
    log "TERMINATE Main script caught an exit signal."
    log "Stopping all deployments."
    local _pid
    for _pid in "${waitgroup[@]}"; do
        _kill_tree "${_pid}"
        wait "${_pid}" >/dev/null 2>&1 || true
    done
}

########################################################
## DEPLOY ACM
########################################################

# Array to store PIDs of deploy processes.
waitgroup=()

if [[ ! "${DEPLOY_TIMEOUT}" =~ ^[1-9][0-9]*$ ]]; then
    log "ERROR DEPLOY_TIMEOUT must be a positive integer: ${DEPLOY_TIMEOUT:-<empty>}"
    exit 1
fi

# Start a deployment for each cluster
for cluster in "${clusters[@]}"; do
    log "Deploy $cluster: Starting deployment."
    deploy_with_timeout "$DEPLOY_TIMEOUT" "$cluster" &
    pid=$!
    waitgroup+=("$pid")
    log "Deploy $cluster: Started with pid $pid"
done

# Enable trap on EXIT to stop deployments.
trap _exit EXIT

# Wait for deployments to finish.
wait "${waitgroup[@]}"

# Done waiting. Disable EXIT trap.
trap - EXIT

# Check status of all deployments.
log "Deployments done. Checking status."
err=0
for cluster in "${clusters[@]}"; do
    status="${ARTIFACT_DIR}/deploy-$cluster.status"
    if [[ ! -r "$status" ]]; then
        log "Cluster $cluster: ERROR No status file: $status"
        log "Cluster $cluster: See cluster deploy log file (deploy-$cluster.log) for more details."
        err=$((err + 1))
        continue
    fi

    status=$(cat "$status")
    if [[ "$status" != OK ]]; then
        log "Cluster $cluster: ERROR Failed with status: $status"
        log "Cluster $cluster: See cluster deploy log file (deploy-$cluster.log) for more details."
        err=$((err + 1))
    fi
done

# Throw error if any deployments failed.
if [[ $err -gt 0 ]]; then
    log "ERROR One or more failed deployments."
    exit 1
fi

log "Deployments complete."
