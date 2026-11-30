#!/bin/bash

set +x
set -o nounset
set -o errexit
set -o pipefail

log(){
    echo -e "\033[1m$(date "+%d-%m-%YT%H:%M:%S") " "${*}\033[0m" >&2
}

ocm_login() {
    local target_env="$1" attempt exit_code
    local -a credentials
    if [[ -n "${SSO_CLIENT_ID}" && -n "${SSO_CLIENT_SECRET}" ]]; then
        credentials=(--client-id "${SSO_CLIENT_ID}" --client-secret "${SSO_CLIENT_SECRET}")
    elif [[ -n "${OCM_TOKEN}" ]]; then
        credentials=(--token "${OCM_TOKEN}")
    else
        return 1
    fi

    for attempt in 1 2 3; do
        if ocm login --url "${target_env}" "${credentials[@]}" > /dev/null 2>&1; then
            CURRENT_OCM_ENV="${target_env}"
            return 0
        else
            exit_code=$?
        fi
        if [[ "${attempt}" -eq 3 ]]; then
            return "${exit_code}"
        fi
        sleep 10
    done
}

ocm_authenticate() {
    SSO_CLIENT_ID=$(cat "${CLUSTER_PROFILE_DIR}/sso-client-id" 2>/dev/null || true)
    SSO_CLIENT_SECRET=$(cat "${CLUSTER_PROFILE_DIR}/sso-client-secret" 2>/dev/null || true)
    OCM_TOKEN=$(cat "${CLUSTER_PROFILE_DIR}/ocm-token" 2>/dev/null || true)
    CURRENT_OCM_ENV=""
    ocm_login "${OCM_LOGIN_ENV}"
}

ocm_ensure_env() {
    local target_env="$1"
    if [[ "${CURRENT_OCM_ENV}" == "${target_env}" ]]; then
        return 0
    fi
    ocm_login "${target_env}"
}

# Seconds elapsed since an RFC3339 error-at stamp, measured against the clock at
# call time. Health checking earlier in the same reconcile stamps error-at with
# the clock at that moment, which on a long run is well after NOW_EPOCH was
# captured. Ageing such a stamp against the reconciliation start time reports a
# negative age ("in error for -93m, threshold is 60m") and leaves the comparison
# below meaningless. An unparseable stamp keeps the established fall-through to
# epoch 0, which ages the cluster out immediately.
error_age_seconds() {
    local error_at="$1" error_epoch
    error_epoch=$(date -d "${error_at}" +%s 2>/dev/null || date -j -f "%Y-%m-%dT%H:%M:%SZ" "${error_at}" +%s 2>/dev/null || echo "0")
    echo "$(( $(date +%s) - error_epoch ))"
}

# Monotonic seconds since boot, for budget arithmetic that must not follow
# wall-clock jumps. The run's deadlines are stamps on this clock.
monotonic_seconds() {
    local uptime
    IFS=' ' read -r uptime _ < /proc/uptime
    printf '%s\n' "${uptime%%.*}"
}

# Seconds left before "deadline", a monotonic_seconds stamp. Returns 1 once the
# deadline has passed so callers branch on exhaustion instead of reading a
# negative number.
remaining_seconds() {
    local deadline="$1" now
    now=$(monotonic_seconds)
    # A clock that cannot be read must stop the work it budgets rather than
    # silently report an unlimited allowance.
    [[ "${now}" =~ ^[0-9]+$ ]] || return 1
    if (( now >= deadline )); then
        return 1
    fi
    printf '%s\n' "$((deadline - now))"
}

# True when at least "needed" seconds remain before "deadline". Guards every
# operation whose worst case would otherwise run past the step timeout.
budget_allows() {
    local needed="$1" deadline="$2" remaining
    remaining=$(remaining_seconds "${deadline}") || return 1
    (( remaining >= needed ))
}

# Render one documented OCM ClusterStatus boolean condition for the
# provisioning artifact, which is publicly retained. The conditions come from
# the cluster response this step already reads; their schema is
# openshift-online/ocm-api-model, model/clusters_mgmt/v1/cluster_status_type
# (DNSReady and OIDCReady, both Boolean), so no extra API, scope or credential
# is involved. Only the fixed vocabulary below is ever emitted: "true"/"false"
# for the condition itself, "unavailable" when OCM did not report it, and
# "unsupported" when it reported something this step does not model. The
# sibling status fields that carry free-form installer text -- description and
# provision_error_message -- are deliberately never read.
ocm_status_condition() {
    local cluster_json="$1" condition="$2" value
    value=$(printf '%s' "${cluster_json}" | jq -r --arg condition "${condition}" '
        ((.status // {})[$condition]) as $value
        | if $value == null then "unavailable"
          elif ($value | type) == "boolean" then ($value | tostring)
          else "unsupported" end' 2>/dev/null) || value="unavailable"
    case "${value}" in
        true|false) printf '%s\n' "${value}" ;;
        ""|unavailable) printf 'unavailable\n' ;;
        *) printf 'unsupported\n' ;;
    esac
}

# Same contract for status.configuration_mode, whose schema is the
# ClusterConfigurationMode enum of the same model (Full, ReadOnly), serialized
# as "full" and "read_only".
ocm_status_configuration_mode() {
    local cluster_json="$1" value
    value=$(printf '%s' "${cluster_json}" | jq -r '
        ((.status // {}).configuration_mode) as $value
        | if $value == null then "unavailable" else ($value | tostring) end' 2>/dev/null) || value="unavailable"
    case "${value}" in
        full|read_only) printf '%s\n' "${value}" ;;
        ""|unavailable) printf 'unavailable\n' ;;
        *) printf 'unsupported\n' ;;
    esac
}

if [[ "${BASH_SOURCE[0]:-$0}" != "$0" ]]; then
    return 0
fi

reset_provisioning_state() {
    PROVISION_STATE=unknown
    PROVISION_ATTEMPT=0
    PROVISION_LOOKUP=not_attempted
    # Whether this run got as far as writing a "provisioning" lease entry for
    # the install it submitted; a deferral reports the two cases differently.
    PROVISION_REGISTERED=false
    PROVISION_STARTED=${SECONDS}
    # Allowlisted OCM status conditions for the artifact; see
    # ocm_status_condition for the vocabulary and why it is bounded.
    PROVISION_DNS_READY=unavailable
    PROVISION_OIDC_READY=unavailable
    PROVISION_CONFIGURATION_MODE=unavailable
}
reset_provisioning_state

record_provisioning_outcome() {
    local outcome="$1"
    if [[ -n "${ARTIFACT_DIR:-}" ]]; then
        printf '{"outcome":"%s","state":"%s","attempts":%d,"elapsed_seconds":%d,"lookup":"%s","dns_ready":"%s","oidc_ready":"%s","configuration_mode":"%s"}\n' \
            "${outcome}" "${PROVISION_STATE}" "${PROVISION_ATTEMPT}" \
            "$((SECONDS - PROVISION_STARTED))" "${PROVISION_LOOKUP}" \
            "${PROVISION_DNS_READY}" "${PROVISION_OIDC_READY}" "${PROVISION_CONFIGURATION_MODE}" \
            2>/dev/null >> "${ARTIFACT_DIR}/provisioning-outcomes.jsonl" || true
    fi
}

cancel_provisioning() {
    trap '' TERM INT
    printf 'Controller cancelled; no further operations will be started.\n' >&2 || true
    record_provisioning_outcome cancelled
    exit "$1"
}

trap 'cancel_provisioning 143' TERM
trap 'cancel_provisioning 130' INT

LEASE_NAMESPACE="${LEASE_NAMESPACE:-rosa-cluster-lease}"
# Overridable so the offline test suite can point at a stub kubeconfig. The ref
# does not declare it, so ci-operator always leaves it at the mounted
# rosa-cluster-lease-manager credential.
LEASE_HOST_KUBECONFIG="${LEASE_HOST_KUBECONFIG:-/etc/rosa-cluster-lease-manager/kubeconfig}"
OCM_LOGIN_ENV="${OCM_LOGIN_ENV:-staging}"
STALE_LEASE_HOURS="${STALE_LEASE_HOURS:-1}"
ERROR_REPLACE_HOURS="${ERROR_REPLACE_HOURS:-1}"
MAX_CLUSTER_AGE_HOURS="${MAX_CLUSTER_AGE_HOURS:-0}"
REFRESH_DAY="${REFRESH_DAY:-6}"
MAX_REFRESH_PER_RUN="${MAX_REFRESH_PER_RUN:-2}"
DRY_RUN="${DRY_RUN:-false}"

# Wall-clock budget for the whole reconcile. The ref gives this step a 2h
# timeout, after which Prow sends SIGTERM: a run that waits out two serial
# 44-minute installs in phase 3 is already 88 minutes in, and waiting a third
# one out to its own attempt limit means being killed mid-wait, before the
# health, replacement, decommission and reporting phases run at all. Phase 3's
# waits, and the start of any cluster deletion, are therefore charged against
# one monotonic budget. (The ocm_login retries and the dedicated-admins RBAC
# propagation retries keep their own, much smaller, attempt allowances.)
#
#   CONTROLLER_DEADLINE_SECONDS  nothing whose wait cannot be abandoned safely
#                                is started past this point, leaving the
#                                shutdown reserve for an orderly exit.
#   PROVISION_DEADLINE_SECONDS   phase 3 starts no further install and stops
#                                polling here, leaving the finalization reserve
#                                for the health, refresh, replacement and
#                                decommission phases and the report.
#
# The finalization reserve covers those phases' own API calls, not a cluster
# deletion: a deletion must additionally fit its removal confirmation before
# the controller deadline, so a run that spends its full provisioning budget
# defers its deletions. That is not starvation -- phase 3 only waits on installs
# it creates itself, so the reconciles that follow (one every 15 minutes) skip
# straight past provisioning and have the budget to delete.
#
# Reaching a deadline is not an installer failure and never marks a cluster
# error or available: an install already submitted keeps its "provisioning"
# lease entry, and the next reconcile adopts that same install from OCM rather
# than creating a second one.
STEP_TIMEOUT_SECONDS="${STEP_TIMEOUT_SECONDS:-7200}"
CONTROLLER_SHUTDOWN_RESERVE_SECONDS="${CONTROLLER_SHUTDOWN_RESERVE_SECONDS:-300}"
CONTROLLER_FINALIZATION_RESERVE_SECONDS="${CONTROLLER_FINALIZATION_RESERVE_SECONDS:-900}"
# Budget a new install needs before it may be created: enough to submit it,
# register its lease entry and confirm it started. A create cancelled before
# register_lease leaves an install only the OCM name lookup can adopt.
PROVISION_MIN_BUDGET_SECONDS="${PROVISION_MIN_BUDGET_SECONDS:-600}"
PROVISION_POLL_INTERVAL_SECONDS="${PROVISION_POLL_INTERVAL_SECONDS:-60}"
PROVISION_MAX_POLL_ATTEMPTS="${PROVISION_MAX_POLL_ATTEMPTS:-60}"
# delete_cluster's removal confirmation for an STS cluster, and the slack the
# rest of a deletion needs (the describe retries before it, the operator-role
# and OIDC-provider cleanup after it, and the ConfigMap removal). The budget a
# deletion must have before it may be started is derived from these rather than
# hard-coded, so changing the confirmation loop cannot leave the guard stale.
DELETE_CONFIRM_MAX_ATTEMPTS="${DELETE_CONFIRM_MAX_ATTEMPTS:-60}"
DELETE_CONFIRM_INTERVAL_SECONDS="${DELETE_CONFIRM_INTERVAL_SECONDS:-60}"
DELETE_CLEANUP_SLACK_SECONDS="${DELETE_CLEANUP_SLACK_SECONDS:-300}"

# Ceiling for every run-budget setting: a year, far above any step timeout
# Prow will ever grant. Bounding the inputs is what keeps the sums and products
# below inside signed 64-bit arithmetic. Unbounded, a shutdown reserve of
# 9223372036854775700 passes a bare positive-number check and then wraps the
# reserve sum negative, so an impossible budget would be accepted.
BUDGET_SETTING_MAX_SECONDS=31536000

for budget_setting in STEP_TIMEOUT_SECONDS CONTROLLER_SHUTDOWN_RESERVE_SECONDS \
    CONTROLLER_FINALIZATION_RESERVE_SECONDS PROVISION_MIN_BUDGET_SECONDS \
    PROVISION_POLL_INTERVAL_SECONDS PROVISION_MAX_POLL_ATTEMPTS \
    DELETE_CONFIRM_MAX_ATTEMPTS DELETE_CONFIRM_INTERVAL_SECONDS \
    DELETE_CLEANUP_SLACK_SECONDS; do
    budget_value="${!budget_setting}"
    # Drop leading zeros before any arithmetic reads the value: this check is
    # decimal, but every arithmetic context treats a leading zero as an octal
    # prefix, so "07200" would otherwise budget 3712 seconds and "08200" would
    # not be a number at all. Ordinary values are unchanged.
    while [[ "${budget_value}" == 0?* ]]; do
        budget_value="${budget_value#0}"
    done
    # The digit count is checked before the value reaches arithmetic, because
    # bash wraps an over-long number silently instead of rejecting it.
    if [[ ! "${!budget_setting}" =~ ^[0-9]+$ ]] \
        || (( ${#budget_value} > 9 )) \
        || (( budget_value < 1 || budget_value > BUDGET_SETTING_MAX_SECONDS )); then
        log "ERROR: Invalid run budget: ${budget_setting} must be a whole number of seconds from 1 to ${BUDGET_SETTING_MAX_SECONDS}"
        exit 2
    fi
    printf -v "${budget_setting}" '%s' "${budget_value}"
done

if (( CONTROLLER_SHUTDOWN_RESERVE_SECONDS + CONTROLLER_FINALIZATION_RESERVE_SECONDS >= STEP_TIMEOUT_SECONDS )); then
    log "ERROR: Invalid run budget: reserves must be smaller than the ${STEP_TIMEOUT_SECONDS}s step timeout"
    exit 2
fi

CONTROLLER_STARTED_SECONDS=$(monotonic_seconds)
CONTROLLER_DEADLINE_SECONDS=$((CONTROLLER_STARTED_SECONDS + STEP_TIMEOUT_SECONDS - CONTROLLER_SHUTDOWN_RESERVE_SECONDS))
PROVISION_DEADLINE_SECONDS=$((CONTROLLER_DEADLINE_SECONDS - CONTROLLER_FINALIZATION_RESERVE_SECONDS))
DELETE_STS_BUDGET_SECONDS=$((DELETE_CONFIRM_MAX_ATTEMPTS * DELETE_CONFIRM_INTERVAL_SECONDS + DELETE_CLEANUP_SLACK_SECONDS))
# An OSD deletion is a single OCM call with no confirmation loop.
DELETE_OSD_BUDGET_SECONDS="${DELETE_CLEANUP_SLACK_SECONDS}"

# Seconds a deletion of this cluster type needs before it may be started.
delete_budget_seconds() {
    local type="$1"
    if [[ "${type}" == "osd-gcp" || "${type}" == "osd-aws" ]]; then
        printf '%s\n' "${DELETE_OSD_BUDGET_SECONDS}"
    else
        printf '%s\n' "${DELETE_STS_BUDGET_SECONDS}"
    fi
}

# Succeeds, and reports the deferral, when the run cannot see a deletion
# through to its cleanup. A deletion already submitted cannot be abandoned
# without orphaning the operator roles and OIDC provider, so callers defer the
# whole operation to the next reconcile instead of starting it.
defer_without_delete_budget() {
    local name="$1" verb="$2" type="$3" needed
    needed=$(delete_budget_seconds "${type}")
    if budget_allows "${needed}" "${CONTROLLER_DEADLINE_SECONDS}"; then
        return 1
    fi
    log "DEFERRED: not enough run budget left to ${verb} ${name}, deferring to next run"
    echo "DEFERRED: ${name} (${verb} needs more run budget)" >> "${REPORT}"
}

if [[ ! -f "${LEASE_HOST_KUBECONFIG}" ]]; then
    log "ERROR: Lease host kubeconfig not found at ${LEASE_HOST_KUBECONFIG}"
    exit 1
fi

lease_oc() {
    oc --kubeconfig="${LEASE_HOST_KUBECONFIG}" "$@"
}

dry_run_guard() {
    if [[ "${DRY_RUN}" == "true" ]]; then
        log "DRY RUN: $*"
        return 0
    fi
    return 1
}

ocm_get_cluster() {
    local name="$1" response=""
    if ! response=$(ocm get /api/clusters_mgmt/v1/clusters --parameter search="name = '${name}'" 2>&1); then
        log "ERROR: OCM lookup failed"
        return 1
    fi
    echo "${response}" | jq '.items[0] // empty' 2>/dev/null
}

# Query OCM for a cluster by ID. Sets globals:
#   OCM_CHECK_RESULT: "unreachable", "not-found", or "ok"
#   OCM_CHECK_STATUS: cluster state (e.g. "ready", "installing") when result is "ok"
#   OCM_CHECK_RESPONSE: full JSON response when result is "ok"
ocm_check_cluster() {
    local cluster_id="$1" ocm_env="${2:-staging}"
    OCM_CHECK_RESULT="" OCM_CHECK_STATUS="" OCM_CHECK_RESPONSE=""
    ocm_ensure_env "${ocm_env}" || return $?
    local response rc
    if response=$(ocm get /api/clusters_mgmt/v1/clusters/"${cluster_id}" 2>&1); then
        rc=0
    else
        rc=$?
    fi
    if [[ -z "${response}" ]]; then
        OCM_CHECK_RESULT="unreachable"
        return
    fi
    local ocm_id
    ocm_id=$(echo "${response}" | jq -r '.id // ""' 2>/dev/null || true)
    if [[ "${ocm_id}" == "404" ]]; then
        OCM_CHECK_RESULT="not-found"
        return
    fi
    if (( rc != 0 )) || [[ -z "${ocm_id}" ]]; then
        OCM_CHECK_RESULT="unreachable"
        return
    fi
    OCM_CHECK_RESULT="ok"
    OCM_CHECK_STATUS=$(echo "${response}" | jq -r '.status.state // "unknown"' 2>/dev/null || echo "unknown")
    OCM_CHECK_RESPONSE="${response}"
}

register_lease() {
    local name="$1" status="$2" cluster_id="$3" type="$4" env="$5" region="$6" version="$7"
    local api_url="${8:-}" actual_version="${9:-}"
    lease_oc apply -n "${LEASE_NAMESPACE}" -f - <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: ${name}
  namespace: ${LEASE_NAMESPACE}
  labels:
    rosa-cluster-lease/managed: "true"
    rosa-cluster-lease/type: ${type}
    rosa-cluster-lease/env: ${env}
    rosa-cluster-lease/region: ${region}
    rosa-cluster-lease/version: "${version}"
    rosa-cluster-lease/status: ${status}
  annotations:
    rosa-cluster-lease/holder: ""
    rosa-cluster-lease/build-id: ""
    rosa-cluster-lease/acquired-at: ""
    rosa-cluster-lease/released-at: ""
    rosa-cluster-lease/registered-at: "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
data:
  cluster-id: "${cluster_id}"
  cluster-name: "${name}"
  api-url: "${api_url}"
  region: "${region}"
  version: "${actual_version}"
  ocm-env: "${env}"
EOF
}

# Configure cloud credentials from cluster profile
AWSCRED="${CLUSTER_PROFILE_DIR}/.awscred"
if [[ -f "${AWSCRED}" ]]; then
    export AWS_SHARED_CREDENTIALS_FILE="${AWSCRED}"
fi
export AWS_REGION="${AWS_REGION:-us-east-1}"

GCP_CREDENTIALS_FILE="${GCP_CREDENTIALS_FILE:-/etc/rosa-e2e-gcp/osd-ccs-gcp.json}"
OSD_AWS_CREDENTIALS_DIR="${OSD_AWS_CREDENTIALS_DIR:-/etc/rosa-e2e-osd-aws}"

# Resolve the latest available version for a given cloud provider and version prefix
resolve_version() {
    local type="$1" version_prefix="$2" channel="${3:-stable}"
    if [[ "${type}" == "osd-gcp" ]]; then
        ocm get /api/clusters_mgmt/v1/versions \
            --parameter search="enabled = 'true' AND raw_id like '${version_prefix}%' AND channel_group = '${channel}' AND gcp_marketplace_enabled = 'true'" \
            --parameter size=100 2>/dev/null \
            | jq -r '.items[].raw_id // empty' 2>/dev/null \
            | sort -V | tail -n1
    elif [[ "${type}" == "osd-aws" ]]; then
        ocm get /api/clusters_mgmt/v1/versions \
            --parameter search="enabled = 'true' AND raw_id like '${version_prefix}%' AND channel_group = '${channel}'" \
            --parameter size=100 2>/dev/null \
            | jq -r '.items[].raw_id // empty' 2>/dev/null \
            | sort -V | tail -n1
    else
        rosa list versions --channel-group "${channel}" -o json 2>/dev/null \
            | jq -r '.[] | select(.enabled == true) | select(.raw_id | startswith("'"${version_prefix}"'")) | .raw_id' \
            | sort -V | tail -n1
    fi
}

# Provision a cluster based on its type
provision_cluster() {
    local name="$1" type="$2" region="$3" version="$4" channel="$5"
    local compute_nodes="$6" machine_type="$7"
    local cluster_json="$8" desired_cm="$9"

    if [[ "${type}" == "osd-gcp" ]]; then
        provision_gcp_cluster "${name}" "${region}" "${version}" "${channel}" "${compute_nodes}" "${machine_type}"
    elif [[ "${type}" == "osd-aws" ]]; then
        provision_osd_aws_cluster "${name}" "${region}" "${version}" "${channel}" "${compute_nodes}" "${machine_type}"
    else
        provision_sts_cluster "${name}" "${region}" "${version}" "${channel}" "${compute_nodes}" "${machine_type}" "${cluster_json}" "${desired_cm}"
    fi
}

provision_gcp_cluster() {
    local name="$1" region="$2" version="$3" channel="$4"
    local compute_nodes="$5" machine_type="$6"

    if [[ ! -f "${GCP_CREDENTIALS_FILE}" ]]; then
        log "WARNING: GCP credentials not found at ${GCP_CREDENTIALS_FILE}. Skipping ${name}."
        return 1
    fi

    ocm create cluster "${name}" \
        --ccs \
        --provider gcp \
        --service-account-file "${GCP_CREDENTIALS_FILE}" \
        --region "${region}" \
        --version "${version}" \
        --channel-group "${channel}" \
        --compute-machine-type "${machine_type}" \
        --compute-nodes "${compute_nodes}" \
        || { log "ERROR: Failed to create GCP cluster ${name}"; return 1; }
}

provision_osd_aws_cluster() {
    local name="$1" region="$2" version="$3" channel="$4"
    local compute_nodes="$5" machine_type="$6"

    local cred_file="${OSD_AWS_CREDENTIALS_DIR}/credentials"
    if [[ ! -f "${cred_file}" ]]; then
        log "WARNING: OSD AWS CCS credentials not found at ${cred_file}. Skipping ${name}."
        return 1
    fi

    local aws_access_key_id aws_secret_access_key
    aws_access_key_id=$(grep -m1 'aws_access_key_id' "${cred_file}" | cut -d= -f2 | tr -d ' ')
    aws_secret_access_key=$(grep -m1 'aws_secret_access_key' "${cred_file}" | cut -d= -f2 | tr -d ' ')

    if [[ -z "${aws_access_key_id}" || -z "${aws_secret_access_key}" ]]; then
        log "WARNING: Could not parse AWS credentials from ${cred_file}. Skipping ${name}."
        return 1
    fi

    local aws_account_id
    aws_account_id=$(AWS_SHARED_CREDENTIALS_FILE="${cred_file}" aws sts get-caller-identity --query Account --output text 2>/dev/null || true)
    if [[ -z "${aws_account_id}" ]]; then
        log "WARNING: Cannot determine AWS account ID for osdCcsAdmin. Skipping ${name}."
        return 1
    fi

    ocm create cluster "${name}" \
        --ccs \
        --provider aws \
        --aws-account-id "${aws_account_id}" \
        --aws-access-key-id "${aws_access_key_id}" \
        --aws-secret-access-key "${aws_secret_access_key}" \
        --region "${region}" \
        --version "${version}" \
        --channel-group "${channel}" \
        --compute-machine-type "${machine_type}" \
        --compute-nodes "${compute_nodes}" \
        || { log "ERROR: Failed to create OSD AWS cluster ${name}"; return 1; }
}

provision_sts_cluster() {
    local name="$1" region="$2" version="$3" channel="$4"
    local compute_nodes="$5" machine_type="$6"
    local cluster_json="$7" desired_cm="$8"

    local oidc_config_id role_prefix aws_account_id

    oidc_config_id=$(echo "${cluster_json}" | jq -r '.["oidc-config-id"] // empty')
    if [[ -z "${oidc_config_id}" ]]; then
        oidc_config_id=$(echo "${desired_cm}" | jq -r '.data["oidc-config-id"] // empty')
    fi
    if [[ -z "${oidc_config_id}" ]]; then
        log "WARNING: No oidc-config-id for ${name}. Skipping."
        return 1
    fi

    role_prefix=$(echo "${cluster_json}" | jq -r '.["account-role-prefix"] // empty')
    if [[ -z "${role_prefix}" ]]; then
        role_prefix=$(echo "${desired_cm}" | jq -r '.data["account-role-prefix"] // "rosa-lease"')
    fi

    aws_account_id=$(aws sts get-caller-identity --query Account --output text 2>/dev/null || true)
    if [[ -z "${aws_account_id}" ]]; then
        log "WARNING: Cannot determine AWS account ID. Skipping ${name}."
        return 1
    fi

    if ! rosa delete operator-roles --prefix "${name}" -y --mode auto; then
        log "ERROR: Failed to delete stale operator roles for ${name}. Skipping cluster creation."
        return 1
    fi

    rosa create cluster -y \
        --cluster-name "${name}" \
        --sts \
        --mode auto \
        --region "${region}" \
        --version "${version}" \
        --channel-group "${channel}" \
        --compute-nodes "${compute_nodes}" \
        --compute-machine-type "${machine_type}" \
        --role-arn "arn:aws:iam::${aws_account_id}:role/${role_prefix}-Installer-Role" \
        --support-role-arn "arn:aws:iam::${aws_account_id}:role/${role_prefix}-Support-Role" \
        --worker-iam-role "arn:aws:iam::${aws_account_id}:role/${role_prefix}-Worker-Role" \
        --controlplane-iam-role "arn:aws:iam::${aws_account_id}:role/${role_prefix}-ControlPlane-Role" \
        --oidc-config-id "${oidc_config_id}" \
        --operator-roles-prefix "${name}" \
        --tags "rosa-cluster-lease:true,lease-managed:true" \
        || { log "ERROR: Failed to create cluster ${name}"; return 1; }
}

# Delete a cluster based on its type
delete_cluster() {
    local cluster_id="$1" type="$2"
    if [[ "${type}" == "osd-gcp" || "${type}" == "osd-aws" ]]; then
        ocm delete "/api/clusters_mgmt/v1/clusters/${cluster_id}"
    else
        local cluster_desc roles_prefix oidc_config_id describe_attempt
        for describe_attempt in $(seq 1 5); do
            if [[ "${describe_attempt}" -lt 5 ]]; then
                cluster_desc=$(rosa describe cluster -c "${cluster_id}" -o json 2>/dev/null || true)
            else
                local describe_err="/tmp/rosa-describe-err.$$"
                cluster_desc=$(rosa describe cluster -c "${cluster_id}" -o json 2>"${describe_err}" || true)
                if [[ -z "${cluster_desc}" && -s "${describe_err}" ]]; then
                    log "DEBUG: rosa describe cluster stderr: $(cat "${describe_err}")"
                fi
                rm -f "${describe_err}"
            fi
            if [[ -n "${cluster_desc}" ]]; then
                break
            fi
            log "WARNING: Failed to describe cluster ${cluster_id} (attempt ${describe_attempt}/5)"
            sleep 10
        done
        if [[ -z "${cluster_desc}" ]]; then
            log "ERROR: Failed to describe cluster ${cluster_id} after 5 attempts, skipping deletion"
            return 1
        fi
        roles_prefix=$(echo "${cluster_desc}" | jq -r '.aws.sts.operator_role_prefix // empty' 2>/dev/null || true)
        oidc_config_id=$(echo "${cluster_desc}" | jq -r '.aws.sts.oidc_config.id // empty' 2>/dev/null || true)

        rosa delete cluster -c "${cluster_id}" -y
        log "Waiting for cluster ${cluster_id} to be fully removed before cleaning up IAM resources..."
        local wait_attempt
        for wait_attempt in $(seq 1 "${DELETE_CONFIRM_MAX_ATTEMPTS}"); do
            ocm_check_cluster "${cluster_id}" "${CURRENT_OCM_ENV}"
            if [[ "${OCM_CHECK_RESULT}" == "not-found" ]]; then
                log "Cluster ${cluster_id} fully removed"
                break
            fi
            if [[ "${OCM_CHECK_RESULT}" == "unreachable" ]]; then
                log "WARNING: Unable to confirm removal of cluster ${cluster_id} (attempt ${wait_attempt}/${DELETE_CONFIRM_MAX_ATTEMPTS})"
            else
                log "  Cluster ${cluster_id} still being removed (attempt ${wait_attempt}/${DELETE_CONFIRM_MAX_ATTEMPTS})"
            fi
            sleep "${DELETE_CONFIRM_INTERVAL_SECONDS}"
        done
        if [[ "${OCM_CHECK_RESULT}" != "not-found" ]]; then
            log "ERROR: Cluster ${cluster_id} removal was not confirmed after ${DELETE_CONFIRM_MAX_ATTEMPTS} attempts, skipping IAM cleanup"
            return 1
        fi
        if [[ -n "${roles_prefix}" ]]; then
            rosa delete operator-roles --prefix "${roles_prefix}" -y --mode auto || true
        fi
        if [[ -n "${oidc_config_id}" ]]; then
            rosa delete oidc-provider --oidc-config-id "${oidc_config_id}" -y --mode auto || true
        fi
    fi
}

# List available upgrades for a cluster
list_upgrades() {
    local cluster_id="$1" type="$2" desired_version="$3"
    if [[ "${type}" == "osd-gcp" || "${type}" == "osd-aws" ]]; then
        ocm get "/api/clusters_mgmt/v1/clusters/${cluster_id}" 2>/dev/null \
            | jq -r --arg desired "${desired_version}" \
              '.version.available_upgrades[] | select(startswith($desired))' 2>/dev/null \
            | sort -V | tail -n1
    else
        rosa list upgrades -c "${cluster_id}" -o json 2>/dev/null \
            | jq -r --arg desired "${desired_version}" \
              '.[] | select(.version | startswith($desired)) | .version' 2>/dev/null \
            | sort -V | tail -n1
    fi
}

# Schedule an upgrade for a cluster
schedule_upgrade() {
    local cluster_id="$1" type="$2" target_version="$3"
    local next_run
    next_run=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    if [[ "${type}" == "osd-gcp" || "${type}" == "osd-aws" ]]; then
        echo "{\"version\": \"${target_version}\", \"schedule_type\": \"manual\", \"next_run\": \"${next_run}\"}" \
            | ocm post "/api/clusters_mgmt/v1/clusters/${cluster_id}/upgrade_policies"
    else
        rosa upgrade cluster -c "${cluster_id}" \
            --version "${target_version}" \
            --schedule-date "$(date -u +%Y-%m-%d)" \
            --schedule-time "$(date -u +%H:%M)" \
            -y
    fi
}

ocm_authenticate || exit $?

# Reconciliation start time. Deliberately fixed for stamps written outside this
# run (acquired-at, operators, registered-at), so every cluster in one pass is
# judged against the same clock. Stamps this run may write itself, such as
# error-at, must use error_age_seconds instead.
NOW_EPOCH=$(date +%s)
STALE_THRESHOLD=$((STALE_LEASE_HOURS * 3600))
ERROR_THRESHOLD=$((ERROR_REPLACE_HOURS * 3600))
REPORT="${ARTIFACT_DIR}/controller-report.txt"
echo "Lease Controller Report - $(date -u)" > "${REPORT}"
echo "======================================" >> "${REPORT}"

# ---------------------------------------------------------------
# Phase 1: Read desired state
# ---------------------------------------------------------------
log "Phase 1: Reading desired state"

DESIRED_CM=$(lease_oc get configmap rosa-cluster-lease-config -n "${LEASE_NAMESPACE}" -o json 2>/dev/null || echo "")
if [[ -z "${DESIRED_CM}" ]]; then
    log "ERROR: rosa-cluster-lease-config ConfigMap not found in ${LEASE_NAMESPACE}"
    log "Create it with a 'desired-clusters' data key containing YAML cluster definitions"
    exit 1
fi

if ! DESIRED_YAML=$(echo "${DESIRED_CM}" | jq -er '.data["desired-clusters"]'); then
    log "ERROR: desired-clusters key missing from rosa-cluster-lease-config"
    exit 1
fi

if ! DESIRED_NAMES=$(echo "${DESIRED_YAML}" | python3 -c "
import sys, json, re

def parse_yaml_list(text):
    clusters, current = [], {}
    for line in text.strip().split('\n'):
        m = re.match(r'\s*-\s+([\w][\w-]*):\s*(.*)', line)
        if m:
            if current: clusters.append(current)
            current = {m.group(1): m.group(2).strip().strip('\"')}
            continue
        m = re.match(r'\s+([\w][\w-]*):\s*(.*)', line)
        if m:
            current[m.group(1)] = m.group(2).strip().strip('\"')
        elif line.strip() and not line.lstrip().startswith('#'):
            raise ValueError(f'Unexpected line: {line!r}')
    if current: clusters.append(current)
    return clusters

for c in parse_yaml_list(sys.stdin.read()):
    print(json.dumps(c))
"); then
    log "ERROR: Failed to parse desired-clusters YAML"
    exit 1
fi

DESIRED_COUNT=$(echo "${DESIRED_NAMES}" | grep -c '{' || echo "0")
if [[ "${DESIRED_COUNT}" -eq 0 ]]; then
    log "ERROR: desired-clusters is empty, refusing to reconcile (would decommission all clusters)"
    exit 1
fi
log "Desired clusters: ${DESIRED_COUNT}"

# ---------------------------------------------------------------
# Phase 2: Read actual state
# ---------------------------------------------------------------
log "Phase 2: Reading actual state"

ACTUAL_CMS=$(lease_oc get configmap -n "${LEASE_NAMESPACE}" -l "rosa-cluster-lease/managed=true" -o json 2>/dev/null || echo '{"items":[]}')
ACTUAL_COUNT=$(echo "${ACTUAL_CMS}" | jq '.items | length')
log "Actual clusters: ${ACTUAL_COUNT}"

# ---------------------------------------------------------------
# Phase 3: Provision missing clusters
# ---------------------------------------------------------------
log "Phase 3: Checking for missing clusters"

while IFS= read -r cluster_json; do
    [[ -z "${cluster_json}" ]] && continue

    reset_provisioning_state

    NAME=$(echo "${cluster_json}" | jq -r '.name')
    ENV=$(echo "${cluster_json}" | jq -r '.env // "staging"')
    REGION=$(echo "${cluster_json}" | jq -r '.region // "us-east-1"')
    TYPE=$(echo "${cluster_json}" | jq -r '.type // "classic-sts"')
    VERSION=$(echo "${cluster_json}" | jq -r '.version // "4.22"')
    CHANNEL=$(echo "${cluster_json}" | jq -r '.["channel-group"] // "stable"')
    COMPUTE_NODES=$(echo "${cluster_json}" | jq -r '.["compute-nodes"] // "2"')
    MACHINE_TYPE=$(echo "${cluster_json}" | jq -r '.["machine-type"] // "m5.xlarge"')

    # Check if cluster already tracked in lease inventory
    EXISTING=$(echo "${ACTUAL_CMS}" | jq -r ".items[] | select(.metadata.name == \"${NAME}\") | .metadata.name" 2>/dev/null || true)
    if [[ -n "${EXISTING}" ]]; then
        continue
    fi

    # Log in to the right OCM environment for this cluster
    ocm_ensure_env "${ENV}"

    # Check if cluster already exists in OCM (e.g. previous run timed out before registering)
    if ! OCM_CLUSTER_JSON=$(ocm_get_cluster "${NAME}"); then
        log "WARNING: OCM lookup failed for ${NAME}, skipping to avoid duplicate provisioning"
        continue
    fi
    OCM_CLUSTER_ID=$(echo "${OCM_CLUSTER_JSON}" | jq -r '.id // empty' 2>/dev/null || true)

    if [[ -n "${OCM_CLUSTER_ID}" ]]; then
        OCM_STATE=$(echo "${OCM_CLUSTER_JSON}" | jq -r '.status.state // "unknown"' 2>/dev/null || echo "unknown")
        log "FOUND: ${NAME} already exists in OCM (id=${OCM_CLUSTER_ID}, state=${OCM_STATE})"

        if [[ "${OCM_STATE}" == "ready" ]]; then
            API_URL=$(echo "${OCM_CLUSTER_JSON}" | jq -r '.api.url // ""')
            ACTUAL_VERSION=$(echo "${OCM_CLUSTER_JSON}" | jq -r '.openshift_version // ""')
            VERSION_LABEL=$(echo "${ACTUAL_VERSION}" | cut -d. -f1,2)
            CLUSTER_HREF=$(echo "${OCM_CLUSTER_JSON}" | jq -r '.href // empty')
            log "REGISTER: ${NAME} is ready, registering in lease inventory"
            if ! dry_run_guard "Would register ${NAME}"; then
                register_lease "${NAME}" "available" "${OCM_CLUSTER_ID}" "${TYPE}" "${ENV}" "${REGION}" "${VERSION_LABEL}" "${API_URL}" "${ACTUAL_VERSION}"
                log "Registered ${NAME} (${OCM_CLUSTER_ID}) in lease inventory"
                # Set expiration to +28 days to prevent OCM auto-deletion
                if [[ -n "${CLUSTER_HREF}" ]]; then
                    EXPIRATION=$(date -u -d "+28 days" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -v+28d '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || true)
                    if [[ -n "${EXPIRATION}" ]]; then
                        if echo "{\"expiration_timestamp\": \"${EXPIRATION}\"}" | ocm patch "${CLUSTER_HREF}" 2>/dev/null; then
                            log "Set expiration for ${NAME} to ${EXPIRATION}"
                        else
                            log "WARNING: Failed to set expiration for ${NAME} (org may need bypass_max_expiration capability)"
                        fi
                    fi
                fi
            fi
            echo "REGISTERED: ${NAME} (already ready in OCM)" >> "${REPORT}"
        elif [[ "${OCM_STATE}" == "installing" || "${OCM_STATE}" == "pending" || "${OCM_STATE}" == "waiting" ]]; then
            log "WAITING: ${NAME} is ${OCM_STATE}, registering as provisioning"
            if ! dry_run_guard "Would register ${NAME} as provisioning"; then
                register_lease "${NAME}" "provisioning" "${OCM_CLUSTER_ID}" "${TYPE}" "${ENV}" "${REGION}" "${VERSION}"
            fi
            echo "PROVISIONING: ${NAME} (already ${OCM_STATE} in OCM)" >> "${REPORT}"
        elif [[ "${OCM_STATE}" == "error" || "${OCM_STATE}" == "uninstalling" ]]; then
            log "ERROR: ${NAME} is in ${OCM_STATE} state, registering as error for replacement"
            if ! dry_run_guard "Would register ${NAME} as error"; then
                register_lease "${NAME}" "error" "${OCM_CLUSTER_ID}" "${TYPE}" "${ENV}" "${REGION}" "${VERSION}"
            fi
            echo "ERROR: ${NAME} state=${OCM_STATE}" >> "${REPORT}"
        else
            log "WARNING: ${NAME} exists in OCM with unexpected state ${OCM_STATE}"
            echo "UNEXPECTED: ${NAME} state=${OCM_STATE}" >> "${REPORT}"
        fi
        continue
    fi

    # Creating a cluster is the least reversible thing this run does: for an
    # STS cluster it first deletes the stale operator roles for ${NAME}, then
    # submits an install that outlives this process. Start one only while the
    # run can still register it and begin waiting on it; otherwise leave it for
    # the next reconcile. Clusters already present in OCM are still adopted
    # above, so deferring here never loses provisioning already in flight.
    # Guarded before the PROVISION report line, so that line is not written at
    # all for a cluster this run never attempts.
    if ! budget_allows "${PROVISION_MIN_BUDGET_SECONDS}" "${PROVISION_DEADLINE_SECONDS}"; then
        log "DEFERRED: not enough run budget left to start provisioning ${NAME}; the next reconcile will provision it"
        PROVISION_STATE=not_started
        # The OCM lookup above is how this run knows the cluster is missing.
        PROVISION_LOOKUP=ok
        record_provisioning_outcome deferred
        echo "DEFERRED: ${NAME} (insufficient run budget to start provisioning)" >> "${REPORT}"
        continue
    fi

    log "PROVISION: ${NAME} (${TYPE}, ${ENV}, ${REGION}, ${VERSION})"
    echo "PROVISION: ${NAME} env=${ENV} region=${REGION} version=${VERSION} type=${TYPE}" >> "${REPORT}"

    if dry_run_guard "Would provision ${NAME}"; then
        continue
    fi

    FULL_VERSION=$(resolve_version "${TYPE}" "${VERSION}" "${CHANNEL}")
    if [[ -z "${FULL_VERSION}" ]]; then
        log "WARNING: No available version matching ${VERSION} in ${CHANNEL} for ${TYPE}. Skipping ${NAME}."
        continue
    fi
    log "Resolved version: ${FULL_VERSION}"

    # resolve_version runs its own OCM or rosa lookup, so the budget that
    # admitted this create is rechecked immediately before the first mutation:
    # for an STS cluster provision_cluster deletes the stale operator roles for
    # ${NAME} before it submits anything. Nothing has been touched yet at this
    # point, so the deferral is as clean as the one above.
    if ! budget_allows "${PROVISION_MIN_BUDGET_SECONDS}" "${PROVISION_DEADLINE_SECONDS}"; then
        log "DEFERRED: run budget ran out resolving the version for ${NAME}; nothing was submitted and the next reconcile will provision it"
        PROVISION_STATE=not_started
        PROVISION_LOOKUP=ok
        record_provisioning_outcome deferred
        echo "DEFERRED: ${NAME} (run budget reached before the install was submitted)" >> "${REPORT}"
        continue
    fi

    if ! provision_cluster "${NAME}" "${TYPE}" "${REGION}" "${FULL_VERSION}" "${CHANNEL}" \
        "${COMPUTE_NODES}" "${MACHINE_TYPE}" "${cluster_json}" "${DESIRED_CM}"; then
        continue
    fi

    # Register immediately as provisioning. A create that OCM has accepted but
    # cannot yet be looked up by name leaves no lease entry at all, which the
    # deferral below has to report differently: there is nothing for the next
    # reconcile to resume from, only an install to adopt by name.
    PROVISION_REGISTERED=false
    CLUSTER_ID=$(ocm_get_cluster "${NAME}" | jq -r '.id // empty' 2>/dev/null || true)
    if [[ -n "${CLUSTER_ID}" ]]; then
        register_lease "${NAME}" "provisioning" "${CLUSTER_ID}" "${TYPE}" "${ENV}" "${REGION}" "${VERSION}"
        PROVISION_REGISTERED=true
    else
        log "WARNING: ${NAME} was submitted but OCM returned no cluster ID for it, so no lease entry was registered"
    fi

    # Wait for cluster to be ready (up to PROVISION_MAX_POLL_ATTEMPTS polls, and
    # never past the provisioning deadline)
    log "Waiting for ${NAME} to be ready..."
    PROVISION_STARTED=${SECONDS}
    PROVISION_DEADLINE_REACHED=false
    # Carries the verdict of the loop below, and must not be inherited from an
    # earlier cluster if the loop body never runs.
    STATE=unknown
    for attempt in $(seq 1 "${PROVISION_MAX_POLL_ATTEMPTS}"); do
        # No lookup is started at or past the deadline, including the first one
        # after a create that took longer than its minimum budget: the deadline
        # is what the later phases and the report are paid out of.
        if ! remaining_seconds "${PROVISION_DEADLINE_SECONDS}" > /dev/null; then
            PROVISION_DEADLINE_REACHED=true
            break
        fi
        PROVISION_ATTEMPT=${attempt}
        if POLL_CLUSTER_JSON=$(ocm_get_cluster "${NAME}"); then
            PROVISION_LOOKUP=ok
            STATE=$(echo "${POLL_CLUSTER_JSON}" | jq -r '.status.state // "unknown"' 2>/dev/null || echo "unknown")
            PROVISION_DNS_READY=$(ocm_status_condition "${POLL_CLUSTER_JSON}" dns_ready)
            PROVISION_OIDC_READY=$(ocm_status_condition "${POLL_CLUSTER_JSON}" oidc_ready)
            PROVISION_CONFIGURATION_MODE=$(ocm_status_configuration_mode "${POLL_CLUSTER_JSON}")
        else
            PROVISION_LOOKUP=failed
            STATE=unknown
            # Nothing was observed this attempt: do not report the previous
            # attempt's conditions as current.
            PROVISION_DNS_READY=unavailable
            PROVISION_OIDC_READY=unavailable
            PROVISION_CONFIGURATION_MODE=unavailable
        fi
        case "${STATE}" in
            ready|error|installing|pending|waiting|uninstalling) ;;
            *) STATE=unknown ;;
        esac
        PROVISION_STATE=${STATE}
        if [[ "${STATE}" == "ready" ]]; then
            break
        fi
        if [[ "${STATE}" == "error" ]]; then
            log "ERROR: Cluster ${NAME} entered error state during provisioning"
            break
        fi
        log "  ${NAME}: state=${STATE} (attempt ${attempt}/${PROVISION_MAX_POLL_ATTEMPTS})"
        # The attempt limit decides the outcome on the last permitted poll:
        # there is no further lookup left to defer, so this is exhaustion
        # whatever the budget says.
        if (( attempt >= PROVISION_MAX_POLL_ATTEMPTS )); then
            break
        fi
        # Stop polling rather than be killed mid-wait: the remaining phases, and
        # the report they write, need the rest of the budget.
        if ! budget_allows "${PROVISION_POLL_INTERVAL_SECONDS}" "${PROVISION_DEADLINE_SECONDS}"; then
            PROVISION_DEADLINE_REACHED=true
            break
        fi
        sleep "${PROVISION_POLL_INTERVAL_SECONDS}"
    done

    if [[ "${STATE}" != "ready" ]]; then
        if [[ "${PROVISION_DEADLINE_REACHED}" == "true" ]]; then
            # The install is still running. Either its lease entry stays
            # "provisioning" and the next reconcile resumes watching this same
            # install, or registration never happened and that reconcile has to
            # adopt the install from OCM by name. Neither creates a second one.
            record_provisioning_outcome deferred
            if [[ "${PROVISION_REGISTERED}" == "true" ]]; then
                log "DEFERRED: ${NAME} was still ${STATE} when the run budget ran out; its lease entry stays provisioning for the next reconcile"
            else
                log "DEFERRED: ${NAME} was still ${STATE} when the run budget ran out; no lease entry was registered, so the next reconcile adopts the install from OCM by name"
            fi
            echo "DEFERRED: ${NAME} (run budget reached while provisioning)" >> "${REPORT}"
        else
            if [[ "${STATE}" == "error" ]]; then
                record_provisioning_outcome error
            else
                record_provisioning_outcome exhausted
            fi
            log "WARNING: ${NAME} not ready after ${PROVISION_ATTEMPT} attempt(s) (state: ${STATE}). Will retry next reconcile."
        fi
        continue
    fi

    # Update lease to available with full cluster details
    if ! CLUSTER_JSON=$(ocm_get_cluster "${NAME}"); then
        log "WARNING: OCM lookup failed after cluster became ready. Will retry next reconcile."
        continue
    fi
    CLUSTER_ID=$(echo "${CLUSTER_JSON}" | jq -r '.id // empty')
    API_URL=$(echo "${CLUSTER_JSON}" | jq -r '.api.url // empty')
    ACTUAL_VERSION=$(echo "${CLUSTER_JSON}" | jq -r '.openshift_version // empty')
    VERSION_LABEL=$(echo "${ACTUAL_VERSION}" | cut -d. -f1,2)

    if [[ -z "${CLUSTER_ID}" || -z "${API_URL}" || -z "${ACTUAL_VERSION}" ]]; then
        log "WARNING: Incomplete cluster data for ${NAME} (id=${CLUSTER_ID}, api=${API_URL}, version=${ACTUAL_VERSION}). Will retry."
        continue
    fi

    register_lease "${NAME}" "available" "${CLUSTER_ID}" "${TYPE}" "${ENV}" "${REGION}" "${VERSION_LABEL}" "${API_URL}" "${ACTUAL_VERSION}"
    log "Registered ${NAME} (${CLUSTER_ID}) in lease inventory"

    # Set expiration to +28 days to prevent OCM auto-deletion
    CLUSTER_HREF=$(echo "${CLUSTER_JSON}" | jq -r '.href // empty')
    if [[ -n "${CLUSTER_HREF}" ]]; then
        EXPIRATION=$(date -u -d "+28 days" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -v+28d '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || true)
        if [[ -n "${EXPIRATION}" ]]; then
            if echo "{\"expiration_timestamp\": \"${EXPIRATION}\"}" | ocm patch "${CLUSTER_HREF}" 2>/dev/null; then
                log "Set expiration for ${NAME} to ${EXPIRATION}"
            else
                log "WARNING: Failed to set expiration for ${NAME} (org may need bypass_max_expiration capability)"
            fi
        fi
    fi
done < <(echo "${DESIRED_NAMES}")

# ---------------------------------------------------------------
# Phase 4: Health check existing clusters
# ---------------------------------------------------------------
log "Phase 4: Health checking existing clusters"

# Re-read actual state (may have changed from provisioning)
ACTUAL_CMS=$(lease_oc get configmap -n "${LEASE_NAMESPACE}" -l "rosa-cluster-lease/managed=true" -o json 2>/dev/null || echo '{"items":[]}')
ACTUAL_COUNT=$(echo "${ACTUAL_CMS}" | jq '.items | length')

# Summary counters:
#   HEALTHY       clusters the run leaves usable: available ones that passed
#                 every check below, in-use ones OCM reports ready, clusters
#                 that finished installing during the run, and clusters
#                 restored from error. Also maintenance clusters (upgrading or
#                 being refreshed), unconditionally: they are not leasable, but
#                 folding them into HEALTHY is pre-existing behaviour this
#                 change does not alter.
#   PROVISIONING  clusters OCM is still building (pending/installing/waiting),
#                 counted apart from HEALTHY so in-flight capacity is not
#                 reported as usable.
#   UNHEALTHY     clusters the run found or left unusable: the ones it marks
#                 error, in-use ones with a bad OCM status (reported only, no
#                 action while a job holds them), provisioning ones that are
#                 gone from OCM, and clusters already in error whose restore
#                 this run defers.
#   RECOVERED     stale leases released back to the pool.
# Clusters left for the next reconcile are counted in none of these -- OCM
# unreachable, an unexpected OCM state, or a ready cluster whose data was
# incomplete or whose patch failed -- so the totals may be lower than the
# inventory.
HEALTHY=0
PROVISIONING=0
UNHEALTHY=0
RECOVERED=0
# Retry sleeps the whole run may spend waiting for dedicated-admins RBAC to
# propagate, shared by every cluster below. One propagation window is 12 probes
# 15s apart, so 11 sleeps, and the run gets one window in total rather than one
# per cluster -- that is what keeps the run inside its 15m cron period however
# many clusters are lagging. Every sleep is charged here whatever the cluster
# goes on to answer, so one that recovers on its last attempt costs the run as
# much as one that stays broken. What is left over carries forward: a later
# cluster retries only while the allowance holds out, getting a full window
# while it is untouched, fewer attempts once an earlier cluster has partly
# spent it, and a single probe once it is exhausted. A cluster that answers
# "yes" on its first probe never sleeps and so never charges the budget.
RBAC_RETRY_BUDGET_REMAINING=11

for i in $(seq 0 $((ACTUAL_COUNT - 1))); do
    CM=$(echo "${ACTUAL_CMS}" | jq ".items[${i}]")
    CM_NAME=$(echo "${CM}" | jq -r '.metadata.name')
    CLUSTER_ID=$(echo "${CM}" | jq -r '.data["cluster-id"]')
    STATUS=$(echo "${CM}" | jq -r '.metadata.labels["rosa-cluster-lease/status"]')
    HOLDER=$(echo "${CM}" | jq -r '.metadata.annotations["rosa-cluster-lease/holder"] // ""')
    ACQUIRED_AT=$(echo "${CM}" | jq -r '.metadata.annotations["rosa-cluster-lease/acquired-at"] // ""')

    # Stale lease recovery (per-operator and legacy)
    if [[ "${STATUS}" == "in-use" ]]; then
        OPERATORS_ANNOTATION=$(echo "${CM}" | jq -r '.metadata.annotations["rosa-cluster-lease/operators"] // ""')

        if [[ -n "${OPERATORS_ANNOTATION}" ]]; then
            # Per-operator mode: check each operator's timestamp for staleness
            STALE_OPS=""
            LIVE_OPS=""
            IFS=',' read -ra OP_LIST <<< "${OPERATORS_ANNOTATION}"
            for op_entry in "${OP_LIST[@]}"; do
                [[ -z "${op_entry}" ]] && continue
                OP_NAME=$(echo "${op_entry}" | cut -d: -f1)
                OP_EPOCH=$(echo "${op_entry}" | cut -d: -f2)
                OP_AGE=$(( NOW_EPOCH - OP_EPOCH ))
                if [[ ${OP_AGE} -gt ${STALE_THRESHOLD} ]]; then
                    OP_HOURS=$(( OP_AGE / 3600 ))
                    log "STALE OPERATOR: ${OP_NAME} on ${CM_NAME} for ${OP_HOURS}h"
                    STALE_OPS="${STALE_OPS:+${STALE_OPS},}${OP_NAME}"
                else
                    LIVE_OPS="${LIVE_OPS:+${LIVE_OPS},}${op_entry}"
                fi
            done

            if [[ -n "${STALE_OPS}" ]]; then
                if [[ -z "${LIVE_OPS}" ]]; then
                    # All operators stale, release the whole cluster
                    if ! dry_run_guard "Would release all stale operators on ${CM_NAME}"; then
                        RECOVERED_CM=$(echo "${CM}" | jq '
                            .metadata.labels["rosa-cluster-lease/status"] = "available" |
                            .metadata.annotations["rosa-cluster-lease/operators"] = "" |
                            .metadata.annotations["rosa-cluster-lease/holder"] = "" |
                            .metadata.annotations["rosa-cluster-lease/build-id"] = "" |
                            .metadata.annotations["rosa-cluster-lease/released-at"] = "'"$(date -u +%Y-%m-%dT%H:%M:%SZ)"'" |
                            .metadata.annotations["rosa-cluster-lease/recovered-by"] = "controller"
                        ')
                        echo "${RECOVERED_CM}" | lease_oc replace -n "${LEASE_NAMESPACE}" -f - || true
                    fi
                    echo "RECOVERED: ${CM_NAME} (all operators stale: ${STALE_OPS})" >> "${REPORT}"
                else
                    # Some operators stale, remove just those
                    if ! dry_run_guard "Would remove stale operators ${STALE_OPS} from ${CM_NAME}"; then
                        RECOVERED_CM=$(echo "${CM}" | jq '
                            .metadata.annotations["rosa-cluster-lease/operators"] = "'"${LIVE_OPS}"'" |
                            .metadata.annotations["rosa-cluster-lease/released-at"] = "'"$(date -u +%Y-%m-%dT%H:%M:%SZ)"'" |
                            .metadata.annotations["rosa-cluster-lease/recovered-by"] = "controller"
                        ')
                        echo "${RECOVERED_CM}" | lease_oc replace -n "${LEASE_NAMESPACE}" -f - || true
                    fi
                    echo "RECOVERED: ${CM_NAME} (stale operators: ${STALE_OPS}, remaining: ${LIVE_OPS})" >> "${REPORT}"
                fi
                RECOVERED=$((RECOVERED + 1))
                continue
            fi
        elif [[ -n "${ACQUIRED_AT}" ]]; then
            # Legacy exclusive mode: check acquired-at timestamp
            ACQUIRED_EPOCH=$(date -d "${ACQUIRED_AT}" +%s 2>/dev/null || date -j -f "%Y-%m-%dT%H:%M:%SZ" "${ACQUIRED_AT}" +%s 2>/dev/null || echo "0")
            LEASE_AGE=$(( NOW_EPOCH - ACQUIRED_EPOCH ))

            if [[ ${LEASE_AGE} -gt ${STALE_THRESHOLD} ]]; then
                LEASE_HOURS=$(( LEASE_AGE / 3600 ))
                log "STALE LEASE: ${CM_NAME} held by ${HOLDER} for ${LEASE_HOURS}h"

                if ! dry_run_guard "Would release stale lease on ${CM_NAME}"; then
                    lease_oc patch configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}" --type merge -p '{
                        "metadata": {
                            "labels": { "rosa-cluster-lease/status": "available" },
                            "annotations": {
                                "rosa-cluster-lease/holder": "",
                                "rosa-cluster-lease/build-id": "",
                                "rosa-cluster-lease/released-at": "'"$(date -u +%Y-%m-%dT%H:%M:%SZ)"'",
                                "rosa-cluster-lease/recovered-by": "controller"
                            }
                        }
                    }' || true
                fi
                RECOVERED=$((RECOVERED + 1))
                echo "RECOVERED: ${CM_NAME} (stale ${LEASE_HOURS}h)" >> "${REPORT}"
                continue
            fi
        fi
    fi

    # Check OCM health for in-use clusters (report only, no action while job is running)
    if [[ "${STATUS}" == "in-use" ]]; then
        ocm_check_cluster "${CLUSTER_ID}" "$(echo "${CM}" | jq -r '.data["ocm-env"] // "staging"')"
        if [[ "${OCM_CHECK_RESULT}" == "unreachable" ]]; then
            echo "IN-USE: ${CM_NAME} by ${HOLDER} (OCM unreachable)" >> "${REPORT}"
        elif [[ "${OCM_CHECK_RESULT}" == "not-found" || "${OCM_CHECK_STATUS}" != "ready" ]]; then
            log "WARNING: ${CM_NAME} in-use by ${HOLDER} but OCM status is ${OCM_CHECK_RESULT}/${OCM_CHECK_STATUS}"
            UNHEALTHY=$((UNHEALTHY + 1))
            echo "IN-USE WARNING: ${CM_NAME} by ${HOLDER} (OCM: ${OCM_CHECK_STATUS:-${OCM_CHECK_RESULT}})" >> "${REPORT}"
        else
            HEALTHY=$((HEALTHY + 1))
            echo "IN-USE: ${CM_NAME} by ${HOLDER} (OCM: ${OCM_CHECK_STATUS})" >> "${REPORT}"
        fi
        continue
    fi

    # Reconcile provisioning clusters from their current OCM state
    if [[ "${STATUS}" == "provisioning" ]]; then
        ocm_check_cluster "${CLUSTER_ID}" "$(echo "${CM}" | jq -r '.data["ocm-env"] // "staging"')"
        if [[ "${OCM_CHECK_RESULT}" == "unreachable" ]]; then
            log "WARNING: ${CM_NAME} OCM unreachable, skipping provisioning check"
            echo "SKIPPED: ${CM_NAME} (OCM unreachable)" >> "${REPORT}"
        elif [[ "${OCM_CHECK_RESULT}" == "not-found" ]]; then
            log "STALE PROVISIONING: ${CM_NAME} no longer exists in OCM, removing ConfigMap"
            if dry_run_guard "Would delete stale provisioning ConfigMap ${CM_NAME}"; then
                echo "DRY RUN: ${CM_NAME} (stale provisioning, would remove)" >> "${REPORT}"
            elif lease_oc delete configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}"; then
                echo "STALE PROVISIONING: ${CM_NAME} (removed, will reprovision next run)" >> "${REPORT}"
            else
                log "WARNING: Failed to delete stale ConfigMap ${CM_NAME}"
                echo "STALE PROVISIONING: ${CM_NAME} (delete failed)" >> "${REPORT}"
            fi
            UNHEALTHY=$((UNHEALTHY + 1))
        elif [[ "${OCM_CHECK_STATUS}" == "ready" ]]; then
            API_URL=$(echo "${OCM_CHECK_RESPONSE}" | jq -r '.api.url // empty')
            ACTUAL_VERSION=$(echo "${OCM_CHECK_RESPONSE}" | jq -r '.openshift_version // empty')
            VERSION_LABEL=$(echo "${ACTUAL_VERSION}" | cut -d. -f1,2)
            if [[ -z "${API_URL}" || -z "${ACTUAL_VERSION}" ]]; then
                log "WARNING: Incomplete cluster data for ${CM_NAME}, leaving provisioning for retry"
                echo "SKIPPED: ${CM_NAME} (ready, incomplete cluster data)" >> "${REPORT}"
                continue
            fi
            if dry_run_guard "Would mark ${CM_NAME} as available"; then
                echo "DRY RUN: ${CM_NAME} (ready, would mark available)" >> "${REPORT}"
            elif lease_oc patch configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}" --type merge -p "$(jq -n \
                --arg api_url "${API_URL}" --arg version "${ACTUAL_VERSION}" --arg version_label "${VERSION_LABEL}" '{
                    metadata: {labels: {"rosa-cluster-lease/status": "available", "rosa-cluster-lease/version": $version_label}},
                    data: {"api-url": $api_url, version: $version}
                }')"; then
                log "PROVISIONED: ${CM_NAME} is ready, restored to available"
                echo "PROVISIONED: ${CM_NAME} (available)" >> "${REPORT}"
            else
                log "WARNING: Failed to mark ${CM_NAME} as available"
                echo "SKIPPED: ${CM_NAME} (ready, patch failed)" >> "${REPORT}"
                continue
            fi
            HEALTHY=$((HEALTHY + 1))
        elif [[ "${OCM_CHECK_STATUS}" == "error" || "${OCM_CHECK_STATUS}" == "uninstalling" ]]; then
            log "UNHEALTHY: ${CM_NAME} OCM status is ${OCM_CHECK_STATUS}"
            if dry_run_guard "Would mark ${CM_NAME} as error"; then
                echo "DRY RUN: ${CM_NAME} (OCM: ${OCM_CHECK_STATUS}, would mark error)" >> "${REPORT}"
            elif lease_oc patch configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}" --type merge -p "$(jq -n \
                --arg reason "OCM status: ${OCM_CHECK_STATUS}" --arg error_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{
                    metadata: {
                        labels: {"rosa-cluster-lease/status": "error"},
                        annotations: {"rosa-cluster-lease/error-reason": $reason, "rosa-cluster-lease/error-at": $error_at}
                    }
                }')"; then
                echo "UNHEALTHY: ${CM_NAME} (OCM: ${OCM_CHECK_STATUS})" >> "${REPORT}"
            else
                log "WARNING: Failed to mark ${CM_NAME} as error"
                echo "UNHEALTHY: ${CM_NAME} (OCM: ${OCM_CHECK_STATUS}, patch failed)" >> "${REPORT}"
            fi
            UNHEALTHY=$((UNHEALTHY + 1))
        elif [[ "${OCM_CHECK_STATUS}" == "pending" || "${OCM_CHECK_STATUS}" == "installing" || "${OCM_CHECK_STATUS}" == "waiting" ]]; then
            # Still building in OCM: not an error, but not usable capacity either.
            echo "PROVISIONING: ${CM_NAME} (OCM: ${OCM_CHECK_STATUS})" >> "${REPORT}"
            PROVISIONING=$((PROVISIONING + 1))
        else
            log "WARNING: ${CM_NAME} has unexpected OCM state ${OCM_CHECK_STATUS}, leaving provisioning for retry"
            echo "SKIPPED: ${CM_NAME} (unexpected OCM state: ${OCM_CHECK_STATUS})" >> "${REPORT}"
        fi
        continue
    fi

    # Check if maintenance (upgrade) has completed
    if [[ "${STATUS}" == "maintenance" ]]; then
        UPGRADE_TARGET=$(echo "${CM}" | jq -r '.metadata.annotations["rosa-cluster-lease/upgrade-target"] // ""')
        ocm_check_cluster "${CLUSTER_ID}" "$(echo "${CM}" | jq -r '.data["ocm-env"] // "staging"')"
        CURRENT_VERSION=$(echo "${OCM_CHECK_RESPONSE}" | jq -r '.openshift_version // ""' 2>/dev/null || true)

        if [[ "${OCM_CHECK_STATUS}" == "ready" && -n "${UPGRADE_TARGET}" && "${CURRENT_VERSION}" == "${UPGRADE_TARGET}" ]]; then
            log "UPGRADE COMPLETE: ${CM_NAME} upgraded to ${CURRENT_VERSION}"
            VERSION_LABEL=$(echo "${CURRENT_VERSION}" | cut -d. -f1,2)
            if ! dry_run_guard "Would restore ${CM_NAME} to available"; then
                lease_oc patch configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}" --type merge -p '{
                    "metadata": {
                        "labels": { "rosa-cluster-lease/status": "available", "rosa-cluster-lease/version": "'"${VERSION_LABEL}"'" },
                        "annotations": { "rosa-cluster-lease/upgrade-target": "" }
                    },
                    "data": { "version": "'"${CURRENT_VERSION}"'" }
                }' || true
            fi
            echo "UPGRADE COMPLETE: ${CM_NAME} -> ${CURRENT_VERSION}" >> "${REPORT}"
        elif [[ "${OCM_CHECK_STATUS}" == "ready" && -z "${UPGRADE_TARGET}" ]]; then
            log "REFRESH RECOVERY: ${CM_NAME} is ready in OCM but stuck in maintenance (no upgrade target), restoring to available"
            CURRENT_VERSION=$(echo "${OCM_CHECK_RESPONSE}" | jq -r '.openshift_version // ""' 2>/dev/null || true)
            VERSION_LABEL=$(echo "${CURRENT_VERSION}" | cut -d. -f1,2)
            if ! dry_run_guard "Would restore ${CM_NAME} to available"; then
                if lease_oc patch configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}" --type merge -p '{
                    "metadata": {
                        "labels": { "rosa-cluster-lease/status": "available", "rosa-cluster-lease/version": "'"${VERSION_LABEL}"'" }
                    },
                    "data": { "version": "'"${CURRENT_VERSION}"'" }
                }'; then
                    echo "REFRESH RECOVERY: ${CM_NAME} (restored to available)" >> "${REPORT}"
                else
                    log "ERROR: Failed to restore ${CM_NAME} to available after refresh recovery"
                fi
            else
                echo "REFRESH RECOVERY: ${CM_NAME} (would restore to available, dry-run)" >> "${REPORT}"
            fi
        fi
        HEALTHY=$((HEALTHY + 1))
        continue
    fi

    # Check OCM cluster status (available/error clusters)
    ocm_check_cluster "${CLUSTER_ID}" "$(echo "${CM}" | jq -r '.data["ocm-env"] // "staging"')"

    if [[ "${OCM_CHECK_RESULT}" == "unreachable" ]]; then
        log "WARNING: ${CM_NAME} OCM unreachable (connectivity issue), skipping health check"
        echo "SKIPPED: ${CM_NAME} (OCM unreachable)" >> "${REPORT}"
        continue
    fi

    if [[ "${OCM_CHECK_RESULT}" == "not-found" ]]; then
        log "UNHEALTHY: ${CM_NAME} no longer exists in OCM (deleted or expired)"
        if [[ "${STATUS}" != "error" ]] && ! dry_run_guard "Would mark ${CM_NAME} as error"; then
            lease_oc patch configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}" --type merge -p '{
                "metadata": {
                    "labels": { "rosa-cluster-lease/status": "error" },
                    "annotations": { "rosa-cluster-lease/error-reason": "Cluster deleted from OCM", "rosa-cluster-lease/error-at": "'"$(date -u +%Y-%m-%dT%H:%M:%SZ)"'" }
                }
            }' || true
        fi
        UNHEALTHY=$((UNHEALTHY + 1))
        echo "UNHEALTHY: ${CM_NAME} (deleted from OCM)" >> "${REPORT}"
        continue
    fi

    if [[ "${OCM_CHECK_STATUS}" != "ready" ]]; then
        log "UNHEALTHY: ${CM_NAME} OCM status is ${OCM_CHECK_STATUS}"
        if [[ "${STATUS}" != "error" ]] && ! dry_run_guard "Would mark ${CM_NAME} as error"; then
            lease_oc patch configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}" --type merge -p '{
                "metadata": {
                    "labels": { "rosa-cluster-lease/status": "error" },
                    "annotations": { "rosa-cluster-lease/error-reason": "OCM status: '"${OCM_CHECK_STATUS}"'", "rosa-cluster-lease/error-at": "'"$(date -u +%Y-%m-%dT%H:%M:%SZ)"'" }
                }
            }' || true
        fi
        UNHEALTHY=$((UNHEALTHY + 1))
        echo "UNHEALTHY: ${CM_NAME} (OCM: ${OCM_CHECK_STATUS})" >> "${REPORT}"
        continue
    fi

    # RBAC smoke test: verify dedicated-admins group permissions are propagated.
    # This catches broken rbac-permissions-operator before clusters are leased,
    # preventing e2e test timeouts waiting for permissions that never arrive.
    #
    # A freshly provisioned cluster can reach OCM "ready" before the SyncSet that
    # carries the dedicated-admins RBAC has landed, so a single "no" does not
    # prove the cluster is broken. Re-probe over the same propagation window the
    # rosa-cluster-validate-rbac step uses (12 attempts, 15s apart) before
    # classifying the cluster. A single probe is enough when the cluster is
    # already labelled error -- it is classified, so waiting buys the run
    # nothing, and one that recovered answers "yes" on the first probe.
    # Otherwise the cluster retries for as long as the run's shared sleep
    # allowance lasts, which is one more attempt than the sleeps still left in
    # it, down to a single probe once it is exhausted.
    RBAC_RETRY_INTERVAL=15
    if [[ "${STATUS}" == "error" ]]; then
        RBAC_MAX_ATTEMPTS=1
    else
        RBAC_MAX_ATTEMPTS=$((RBAC_RETRY_BUDGET_REMAINING + 1))
    fi
    RBAC_KUBECONFIG=$(mktemp)
    trap 'rm -f "${RBAC_KUBECONFIG}"' EXIT
    RBAC_CHECK_FAILED=false
    if ocm get "/api/clusters_mgmt/v1/clusters/${CLUSTER_ID}/credentials" 2>/dev/null \
        | jq -r '.kubeconfig // empty' > "${RBAC_KUBECONFIG}" 2>/dev/null \
        && [[ -s "${RBAC_KUBECONFIG}" ]]; then
        RBAC_ATTEMPT=0
        RBAC_STARTED=${SECONDS}
        while true; do
            RBAC_ATTEMPT=$((RBAC_ATTEMPT + 1))
            RBAC_RESULT=$(oc auth can-i create configmaps \
                --as=dedicated-admin-check --as-group=dedicated-admins \
                -n dedicated-admin \
                --request-timeout=30s \
                --kubeconfig="${RBAC_KUBECONFIG}" 2>&1) || true
            if [[ "${RBAC_RESULT}" == "yes" ]]; then
                break
            fi
            if [[ "${RBAC_RESULT}" != "no" ]]; then
                log "WARNING: ${CM_NAME} RBAC check inconclusive (connectivity issue?), skipping"
                break
            fi
            if [[ "${RBAC_ATTEMPT}" -ge "${RBAC_MAX_ATTEMPTS}" ]]; then
                log "UNHEALTHY: ${CM_NAME} RBAC check failed - dedicated-admins cannot create configmaps after ${RBAC_ATTEMPT} attempt(s) over $((SECONDS - RBAC_STARTED))s"
                RBAC_CHECK_FAILED=true
                break
            fi
            log "${CM_NAME} RBAC check returned 'no' (attempt ${RBAC_ATTEMPT}/${RBAC_MAX_ATTEMPTS}), dedicated-admins RBAC may still be propagating, retrying in ${RBAC_RETRY_INTERVAL}s"
            RBAC_RETRY_BUDGET_REMAINING=$((RBAC_RETRY_BUDGET_REMAINING - 1))
            sleep "${RBAC_RETRY_INTERVAL}"
        done
    else
        log "WARNING: ${CM_NAME} could not retrieve cluster kubeconfig for RBAC check, skipping"
    fi
    rm -f "${RBAC_KUBECONFIG}"
    trap - EXIT

    if [[ "${RBAC_CHECK_FAILED}" == "true" ]]; then
        if [[ "${STATUS}" != "error" ]] && ! dry_run_guard "Would mark ${CM_NAME} as error (RBAC)"; then
            lease_oc patch configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}" --type merge -p '{
                "metadata": {
                    "labels": { "rosa-cluster-lease/status": "error" },
                    "annotations": { "rosa-cluster-lease/error-reason": "RBAC: dedicated-admins permissions not functional", "rosa-cluster-lease/error-at": "'"$(date -u +%Y-%m-%dT%H:%M:%SZ)"'" }
                }
            }'
        fi
        UNHEALTHY=$((UNHEALTHY + 1))
        echo "UNHEALTHY: ${CM_NAME} (RBAC: dedicated-admins broken)" >> "${REPORT}"
        continue
    fi

    # PKO health check: detect ClusterPackages stuck on "refusing adoption"
    # and repair CRD ownership labels so PKO can re-adopt.
    PKO_KUBECONFIG=$(mktemp)
    trap 'rm -f "${PKO_KUBECONFIG}"' EXIT
    PKO_CHECK_FAILED=false
    if ocm get "/api/clusters_mgmt/v1/clusters/${CLUSTER_ID}/credentials" 2>/dev/null \
        | jq -r '.kubeconfig // empty' > "${PKO_KUBECONFIG}" 2>/dev/null \
        && [[ -s "${PKO_KUBECONFIG}" ]]; then
        STUCK_PKGS=$(oc get clusterpackage -l "hive.openshift.io/managed=true" \
            -o json --kubeconfig="${PKO_KUBECONFIG}" 2>/dev/null \
            | jq -r '.items[] | select(.status.conditions[]? | select(.type=="Progressing" and (.message // "" | contains("refusing adoption")))) | .metadata.name + "|" + (.status.conditions[] | select(.type=="Progressing") | .message)' 2>/dev/null) || true
        if [[ -n "${STUCK_PKGS}" ]]; then
            while IFS='|' read -r PKG_NAME PKG_MSG; do
                [[ -z "${PKG_NAME}" ]] && continue
                # Parse CRD name from message format: "object /<crd-name> kind:CustomResourceDefinition"
                CRD_NAME=$(echo "${PKG_MSG}" | sed -n 's|.*object /\([^ ]*\) kind:CustomResourceDefinition.*|\1|p')
                if [[ -z "${CRD_NAME}" ]]; then
                    log "WARNING: ${CM_NAME} could not parse CRD name from PKO error: ${PKG_MSG}"
                    continue
                fi
                # Check the CRD's instance label
                CRD_INSTANCE=$(oc get crd "${CRD_NAME}" \
                    -o jsonpath='{.metadata.labels.package-operator\.run/instance}' \
                    --kubeconfig="${PKO_KUBECONFIG}" 2>/dev/null || true)
                if [[ "${CRD_INSTANCE}" != "${PKG_NAME}" ]]; then
                    log "Repairing CRD ${CRD_NAME} ownership: instance=${CRD_INSTANCE:-<empty>} -> ${PKG_NAME}"
                    if dry_run_guard "Would repair CRD ${CRD_NAME} ownership for ${PKG_NAME}"; then continue; fi
                    if ! oc patch crd "${CRD_NAME}" --type merge \
                        -p '{"metadata":{"ownerReferences":[],"labels":{"package-operator.run/instance":"'"${PKG_NAME}"'"}}}' \
                        --kubeconfig="${PKO_KUBECONFIG}" 2>/dev/null; then
                        log "UNHEALTHY: ${CM_NAME} PKO CRD repair failed for ${CRD_NAME}"
                        PKO_CHECK_FAILED=true
                    else
                        log "Repaired CRD ${CRD_NAME} for ClusterPackage ${PKG_NAME}"
                    fi
                fi
            done <<< "${STUCK_PKGS}"
        fi

        # ClusterPackage Available check: detect any ClusterPackage with Available != True.
        # This catches degraded CPs that the "refusing adoption" check above does not cover,
        # matching the health check's ClusterPackage backstop stamp format.
        if [[ "${PKO_CHECK_FAILED}" != "true" ]]; then
            DEGRADED_CP=$(oc get clusterpackage -l "hive.openshift.io/managed=true" \
                -o json --kubeconfig="${PKO_KUBECONFIG}" 2>/dev/null \
                | jq -r '.items[] |
                    select(any(.status.conditions[]?;
                        .type == "Available" and .status == "True") | not) |
                    .metadata.name' 2>/dev/null | head -n1) || true
            if [[ -n "${DEGRADED_CP}" ]]; then
                log "UNHEALTHY: ${CM_NAME} ClusterPackage ${DEGRADED_CP} has Available != True"
                if [[ "${STATUS}" != "error" ]] && ! dry_run_guard "Would mark ${CM_NAME} as error (ClusterPackage degraded)"; then
                    lease_oc patch configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}" --type merge -p '{
                        "metadata": {
                            "labels": { "rosa-cluster-lease/status": "error" },
                            "annotations": { "rosa-cluster-lease/error-reason": "ClusterPackage: degraded:'"${DEGRADED_CP}"'", "rosa-cluster-lease/error-at": "'"$(date -u +%Y-%m-%dT%H:%M:%SZ)"'" }
                        }
                    }'
                fi
                rm -f "${PKO_KUBECONFIG}"
                trap - EXIT
                UNHEALTHY=$((UNHEALTHY + 1))
                echo "UNHEALTHY: ${CM_NAME} (ClusterPackage: degraded:${DEGRADED_CP})" >> "${REPORT}"
                continue
            fi
        fi
    else
        log "WARNING: ${CM_NAME} could not retrieve cluster kubeconfig for PKO check, skipping"
    fi
    rm -f "${PKO_KUBECONFIG}"
    trap - EXIT

    if [[ "${PKO_CHECK_FAILED}" == "true" ]]; then
        if [[ "${STATUS}" != "error" ]] && ! dry_run_guard "Would mark ${CM_NAME} as error (PKO)"; then
            lease_oc patch configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}" --type merge -p '{
                "metadata": {
                    "labels": { "rosa-cluster-lease/status": "error" },
                    "annotations": { "rosa-cluster-lease/error-reason": "PKO: CRD ownership repair failed", "rosa-cluster-lease/error-at": "'"$(date -u +%Y-%m-%dT%H:%M:%SZ)"'" }
                }
            }'
        fi
        UNHEALTHY=$((UNHEALTHY + 1))
        echo "UNHEALTHY: ${CM_NAME} (PKO: CRD ownership repair failed)" >> "${REPORT}"
        continue
    fi

    # Restore clusters that recovered from error
    if [[ "${STATUS}" == "error" ]]; then
        ERROR_REASON=$(echo "${CM}" | jq -r '.metadata.annotations["rosa-cluster-lease/error-reason"] // ""')
        if [[ "${ERROR_REASON}" == ClusterPackage:* ]]; then
            log "SKIPPING RESTORE: ${CM_NAME} has health-check ClusterPackage error-reason, deferring to health check for recovery"
            echo "SKIPPED RESTORE: ${CM_NAME} (error-reason: ${ERROR_REASON})" >> "${REPORT}"
            UNHEALTHY=$((UNHEALTHY + 1))
            continue
        else
            log "RESTORED: ${CM_NAME} is healthy again"
            if ! dry_run_guard "Would restore ${CM_NAME} to available"; then
                lease_oc patch configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}" --type merge -p '{
                    "metadata": {
                        "labels": { "rosa-cluster-lease/status": "available" },
                        "annotations": { "rosa-cluster-lease/error-reason": "", "rosa-cluster-lease/error-at": "" }
                    }
                }' || true
            fi
            echo "RESTORED: ${CM_NAME}" >> "${REPORT}"
        fi
    fi

    HEALTHY=$((HEALTHY + 1))
done

# ---------------------------------------------------------------
# Phase 4.5: Cluster Refresh (age-based rotation)
# ---------------------------------------------------------------
if [[ "${MAX_CLUSTER_AGE_HOURS}" -eq 0 ]]; then
    log "Phase 4.5: Cluster refresh skipped (MAX_CLUSTER_AGE_HOURS=0)"
else
    log "Phase 4.5: Checking for clusters to refresh (max age: ${MAX_CLUSTER_AGE_HOURS}h)"

    CURRENT_DAY=$(date +%u)
    if [[ "${CURRENT_DAY}" != "${REFRESH_DAY}" ]]; then
        log "Phase 4.5: Skipping refresh (today=${CURRENT_DAY}, refresh day=${REFRESH_DAY})"
    else
        log "Phase 4.5: Refresh day matched (day=${CURRENT_DAY}), scanning available clusters"

        REFRESH_COUNT=0
        REFRESH_REMAINING=0

        AVAILABLE_CMS=$(lease_oc get configmaps -n "${LEASE_NAMESPACE}" -l "rosa-cluster-lease/managed=true,rosa-cluster-lease/status=available" -o json 2>/dev/null || echo '{"items":[]}')
        AVAILABLE_COUNT=$(echo "${AVAILABLE_CMS}" | jq '.items | length')

        for i in $(seq 0 $((AVAILABLE_COUNT - 1))); do
            CM=$(echo "${AVAILABLE_CMS}" | jq ".items[${i}]")
            CM_NAME=$(echo "${CM}" | jq -r '.metadata.name')
            CLUSTER_ID=$(echo "${CM}" | jq -r '.data["cluster-id"]')
            REGISTERED_AT=$(echo "${CM}" | jq -r '.metadata.annotations["rosa-cluster-lease/registered-at"] // ""')

            if [[ -z "${REGISTERED_AT}" ]]; then
                log "WARNING: ${CM_NAME} has no registered-at annotation, skipping refresh check"
                continue
            fi

            REGISTERED_EPOCH=$(date -d "${REGISTERED_AT}" +%s 2>/dev/null || date -j -f "%Y-%m-%dT%H:%M:%SZ" "${REGISTERED_AT}" +%s 2>/dev/null || true)
            if [[ -z "${REGISTERED_EPOCH}" || "${REGISTERED_EPOCH}" == "0" ]]; then
                log "WARNING: ${CM_NAME} has unparseable registered-at '${REGISTERED_AT}', skipping refresh check"
                continue
            fi
            AGE_SECONDS=$(( NOW_EPOCH - REGISTERED_EPOCH ))
            AGE_HOURS=$(( AGE_SECONDS / 3600 ))

            if [[ ${AGE_HOURS} -gt ${MAX_CLUSTER_AGE_HOURS} ]]; then
                if [[ ${REFRESH_COUNT} -ge ${MAX_REFRESH_PER_RUN} ]]; then
                    log "Stagger limit reached (${MAX_REFRESH_PER_RUN}), deferring remaining refreshes to next run"
                    REFRESH_REMAINING=$((REFRESH_REMAINING + 1))
                    continue
                fi

                CLUSTER_OCM_ENV=$(echo "${CM}" | jq -r '.data["ocm-env"] // "staging"')
                CLUSTER_TYPE=$(echo "${CM}" | jq -r '.metadata.labels["rosa-cluster-lease/type"] // "classic-sts"')

                # A refresh takes a healthy cluster out of the pool before
                # deleting it, so it is only worth starting when the whole
                # deletion still fits in the budget. An age-based refresh has no
                # deadline of its own: deferring it costs the run nothing.
                if defer_without_delete_budget "${CM_NAME}" refresh "${CLUSTER_TYPE}"; then
                    REFRESH_REMAINING=$((REFRESH_REMAINING + 1))
                    continue
                fi

                log "REFRESH: Cluster ${CM_NAME} is ${AGE_HOURS}h old (max: ${MAX_CLUSTER_AGE_HOURS}), marking for replacement"
                echo "REFRESH: ${CM_NAME} (age: ${AGE_HOURS}h, max: ${MAX_CLUSTER_AGE_HOURS}h)" >> "${REPORT}"

                if dry_run_guard "Would refresh ${CM_NAME}"; then
                    REFRESH_COUNT=$((REFRESH_COUNT + 1))
                    continue
                fi

                ocm_ensure_env "${CLUSTER_OCM_ENV}"

                lease_oc patch configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}" --type merge -p '{
                    "metadata": { "labels": { "rosa-cluster-lease/status": "maintenance" } }
                }'
                if ! delete_cluster "${CLUSTER_ID}" "${CLUSTER_TYPE}"; then
                    log "WARNING: delete_cluster failed for ${CM_NAME}, restoring to available"
                    if ! lease_oc patch configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}" --type merge -p '{
                        "metadata": { "labels": { "rosa-cluster-lease/status": "available" } }
                    }'; then
                        log "ERROR: Failed to restore ${CM_NAME} to available after delete failure"
                    fi
                    continue
                fi
                lease_oc delete configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}"

                REFRESH_COUNT=$((REFRESH_COUNT + 1))
                log "Deleted ${CM_NAME} for refresh. Replacement will be provisioned on next reconcile."
            fi
        done

        log "Refreshed ${REFRESH_COUNT} clusters, ${REFRESH_REMAINING} remaining for next run"
    fi
fi

# ---------------------------------------------------------------
# Phase 5: Replace unhealthy clusters
# ---------------------------------------------------------------
log "Phase 5: Checking for clusters to replace"

ACTUAL_CMS=$(lease_oc get configmap -n "${LEASE_NAMESPACE}" -l "rosa-cluster-lease/managed=true,rosa-cluster-lease/status=error" -o json 2>/dev/null || echo '{"items":[]}')
ERROR_COUNT=$(echo "${ACTUAL_CMS}" | jq '.items | length')

for i in $(seq 0 $((ERROR_COUNT - 1))); do
    CM=$(echo "${ACTUAL_CMS}" | jq ".items[${i}]")
    CM_NAME=$(echo "${CM}" | jq -r '.metadata.name')
    CLUSTER_ID=$(echo "${CM}" | jq -r '.data["cluster-id"]')
    ERROR_AT=$(echo "${CM}" | jq -r '(.metadata.annotations["rosa-cluster-lease/error-at"] | select(. != "")) // .metadata.creationTimestamp // ""')

    if [[ -z "${ERROR_AT}" ]]; then
        continue
    fi

    ERROR_AGE=$(error_age_seconds "${ERROR_AT}")

    if [[ ${ERROR_AGE} -lt ${ERROR_THRESHOLD} ]]; then
        log "${CM_NAME}: in error for $((ERROR_AGE / 60))m, threshold is $((ERROR_THRESHOLD / 60))m. Waiting."
        continue
    fi

    CLUSTER_OCM_ENV=$(echo "${CM}" | jq -r '.data["ocm-env"] // "staging"')
    CLUSTER_TYPE=$(echo "${CM}" | jq -r '.metadata.labels["rosa-cluster-lease/type"] // "classic-sts"')

    # Same worst case as a refresh, and the cluster is already labelled error:
    # the next reconcile replaces it with its error stamp untouched.
    if defer_without_delete_budget "${CM_NAME}" replacement "${CLUSTER_TYPE}"; then
        continue
    fi

    log "REPLACE: ${CM_NAME} has been in error for $((ERROR_AGE / 3600))h, deleting"
    echo "REPLACE: ${CM_NAME} (error for $((ERROR_AGE / 3600))h)" >> "${REPORT}"

    if dry_run_guard "Would delete and replace ${CM_NAME}"; then
        continue
    fi

    ocm_ensure_env "${CLUSTER_OCM_ENV}"

    ocm_check_cluster "${CLUSTER_ID}" "${CLUSTER_OCM_ENV}"
    if [[ "${OCM_CHECK_RESULT}" == "not-found" ]]; then
        log "${CM_NAME}: cluster already deleted from OCM, skipping delete_cluster"
    else
        if ! delete_cluster "${CLUSTER_ID}" "${CLUSTER_TYPE}"; then
            log "WARNING: delete_cluster failed for ${CM_NAME}, preserving ConfigMap"
            continue
        fi
    fi

    # Remove the ConfigMap (next reconcile will provision a replacement)
    lease_oc delete configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}"
    log "Deleted ${CM_NAME}. Replacement will be provisioned on next reconcile."
done

# ---------------------------------------------------------------
# Phase 6: Version upgrades
# ---------------------------------------------------------------
log "Phase 6: Checking for version upgrades"

while IFS= read -r cluster_json; do
    [[ -z "${cluster_json}" ]] && continue

    NAME=$(echo "${cluster_json}" | jq -r '.name')
    DESIRED_VERSION=$(echo "${cluster_json}" | jq -r '.version // ""')
    CHANNEL=$(echo "${cluster_json}" | jq -r '.["channel-group"] // "stable"')

    [[ -z "${DESIRED_VERSION}" ]] && continue

    # Get actual cluster info
    ACTUAL_CM=$(lease_oc get configmap "${NAME}" -n "${LEASE_NAMESPACE}" -o json 2>/dev/null || echo "")
    [[ -z "${ACTUAL_CM}" ]] && continue

    ACTUAL_VERSION=$(echo "${ACTUAL_CM}" | jq -r '.data.version // ""')
    STATUS=$(echo "${ACTUAL_CM}" | jq -r '.metadata.labels["rosa-cluster-lease/status"]')
    CLUSTER_ID=$(echo "${ACTUAL_CM}" | jq -r '.data["cluster-id"]')

    [[ -z "${ACTUAL_VERSION}" ]] && continue

    # Only upgrade available clusters
    if [[ "${STATUS}" != "available" ]]; then
        continue
    fi

    # Check if actual version is older than desired
    ACTUAL_MINOR=$(echo "${ACTUAL_VERSION}" | cut -d. -f1,2)
    if [[ "${ACTUAL_MINOR}" == "${DESIRED_VERSION}" ]]; then
        continue
    fi

    # Resolve target version
    CLUSTER_OCM_ENV=$(echo "${ACTUAL_CM}" | jq -r '.data["ocm-env"] // "staging"')
    ocm_ensure_env "${CLUSTER_OCM_ENV}"

    CLUSTER_TYPE=$(echo "${ACTUAL_CM}" | jq -r '.metadata.labels["rosa-cluster-lease/type"] // "classic-sts"')
    TARGET_VERSION=$(list_upgrades "${CLUSTER_ID}" "${CLUSTER_TYPE}" "${DESIRED_VERSION}")

    if [[ -z "${TARGET_VERSION}" ]]; then
        continue
    fi

    log "UPGRADE: ${NAME} from ${ACTUAL_VERSION} to ${TARGET_VERSION}"
    echo "UPGRADE: ${NAME} ${ACTUAL_VERSION} -> ${TARGET_VERSION}" >> "${REPORT}"

    if dry_run_guard "Would upgrade ${NAME} to ${TARGET_VERSION}"; then
        continue
    fi

    # Mark as maintenance during upgrade
    lease_oc patch configmap "${NAME}" -n "${LEASE_NAMESPACE}" --type merge -p '{
        "metadata": {
            "labels": { "rosa-cluster-lease/status": "maintenance" },
            "annotations": { "rosa-cluster-lease/upgrade-target": "'"${TARGET_VERSION}"'" }
        }
    }' || true

    schedule_upgrade "${CLUSTER_ID}" "${CLUSTER_TYPE}" "${TARGET_VERSION}" 2>/dev/null || {
            log "WARNING: Failed to schedule upgrade for ${NAME}"
            lease_oc patch configmap "${NAME}" -n "${LEASE_NAMESPACE}" --type merge -p '{
                "metadata": { "labels": { "rosa-cluster-lease/status": "available" } }
            }' || true
        }
done < <(echo "${DESIRED_NAMES}")

# ---------------------------------------------------------------
# Phase 7: Decommission unwanted clusters
# ---------------------------------------------------------------
log "Phase 7: Checking for clusters to decommission"

ACTUAL_CMS=$(lease_oc get configmap -n "${LEASE_NAMESPACE}" -l "rosa-cluster-lease/managed=true" -o json 2>/dev/null || echo '{"items":[]}')
ACTUAL_COUNT=$(echo "${ACTUAL_CMS}" | jq '.items | length')

for i in $(seq 0 $((ACTUAL_COUNT - 1))); do
    CM_NAME=$(echo "${ACTUAL_CMS}" | jq -r ".items[${i}].metadata.name")
    STATUS=$(echo "${ACTUAL_CMS}" | jq -r ".items[${i}].metadata.labels[\"rosa-cluster-lease/status\"]")

    # Check if this cluster is still desired
    IS_DESIRED=$(echo "${DESIRED_NAMES}" | jq -r "select(.name == \"${CM_NAME}\") | .name" 2>/dev/null || true)
    if [[ -n "${IS_DESIRED}" ]]; then
        continue
    fi

    # Only decommission available clusters (wait for in-use to finish)
    if [[ "${STATUS}" != "available" && "${STATUS}" != "error" ]]; then
        log "${CM_NAME}: not in desired state but status is ${STATUS}, waiting"
        continue
    fi

    CLUSTER_OCM_ENV=$(echo "${ACTUAL_CMS}" | jq -r ".items[${i}].data[\"ocm-env\"] // \"staging\"")
    CLUSTER_TYPE=$(echo "${ACTUAL_CMS}" | jq -r ".items[${i}].metadata.labels[\"rosa-cluster-lease/type\"] // \"classic-sts\"")

    # Decommissioning deletes the cluster and its IAM resources; an undesired
    # cluster can wait for a run that can see the deletion through.
    if defer_without_delete_budget "${CM_NAME}" decommission "${CLUSTER_TYPE}"; then
        continue
    fi

    CLUSTER_ID=$(echo "${ACTUAL_CMS}" | jq -r ".items[${i}].data[\"cluster-id\"]")
    log "DECOMMISSION: ${CM_NAME} (${CLUSTER_ID}) no longer in desired state"
    echo "DECOMMISSION: ${CM_NAME}" >> "${REPORT}"

    if dry_run_guard "Would decommission ${CM_NAME}"; then
        continue
    fi

    ocm_ensure_env "${CLUSTER_OCM_ENV}"

    delete_cluster "${CLUSTER_ID}" "${CLUSTER_TYPE}" || true
    lease_oc delete configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}" || true
    log "Decommissioned ${CM_NAME}"
done

# ---------------------------------------------------------------
# Summary
# ---------------------------------------------------------------
echo "" >> "${REPORT}"
echo "=== Cluster Inventory ===" >> "${REPORT}"
FINAL_CMS=$(lease_oc get configmap -n "${LEASE_NAMESPACE}" -l "rosa-cluster-lease/managed=true" -o json 2>/dev/null || echo '{"items":[]}')
FINAL_COUNT=$(echo "${FINAL_CMS}" | jq '.items | length')
for i in $(seq 0 $((FINAL_COUNT - 1))); do
    F_CM=$(echo "${FINAL_CMS}" | jq ".items[${i}]")
    F_NAME=$(echo "${F_CM}" | jq -r '.metadata.name')
    F_STATUS=$(echo "${F_CM}" | jq -r '.metadata.labels["rosa-cluster-lease/status"] // "unknown"')
    F_ENV=$(echo "${F_CM}" | jq -r '.metadata.labels["rosa-cluster-lease/env"] // ""')
    F_TYPE=$(echo "${F_CM}" | jq -r '.metadata.labels["rosa-cluster-lease/type"] // ""')
    F_OPS=$(echo "${F_CM}" | jq -r '.metadata.annotations["rosa-cluster-lease/operators"] // ""')
    F_HOLDER=$(echo "${F_CM}" | jq -r '.metadata.annotations["rosa-cluster-lease/holder"] // ""')
    F_BUILD=$(echo "${F_CM}" | jq -r '.metadata.annotations["rosa-cluster-lease/build-id"] // ""')
    F_ACQ=$(echo "${F_CM}" | jq -r '.metadata.annotations["rosa-cluster-lease/acquired-at"] // ""')
    printf "  %-40s status=%-12s env=%-10s type=%s\n" "${F_NAME}" "${F_STATUS}" "${F_ENV}" "${F_TYPE}" >> "${REPORT}"
    [[ -n "${F_OPS}" ]] && echo "    operators: ${F_OPS}" >> "${REPORT}"
    [[ -n "${F_HOLDER}" ]] && echo "    holder: ${F_HOLDER} build=${F_BUILD} acquired=${F_ACQ}" >> "${REPORT}"
done

echo "" >> "${REPORT}"
echo "Summary: ${HEALTHY} healthy, ${PROVISIONING} provisioning, ${UNHEALTHY} unhealthy, ${RECOVERED} recovered" >> "${REPORT}"

log "Controller reconcile complete: ${HEALTHY} healthy, ${PROVISIONING} provisioning, ${UNHEALTHY} unhealthy, ${RECOVERED} recovered"
cat "${REPORT}"
