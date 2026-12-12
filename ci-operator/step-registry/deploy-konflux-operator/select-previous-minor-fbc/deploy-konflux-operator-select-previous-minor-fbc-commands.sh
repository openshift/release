#!/bin/bash

set -e
set -u
set -o pipefail
set +x

# When KONFLUX_SELECT_PREVIOUS_MINOR_FBC is "true", select the Konflux FBC tag
# of the previous minor OpenShift version for each operator in
# KONFLUX_TARGET_OPERATORS and write the tags, comma separated, to
# ${KONFLUX_TARGET_FBC_TAGS_FILE}. deploy-konflux-operator then deploys them as
# explicit FBC tags instead of KONFLUX_TARGET_OPERATORS. The previous minor is
# selected whether or not the cluster's own minor version has a published tag.
# When KONFLUX_SELECT_PREVIOUS_MINOR_FBC is "false", the default, the step does
# nothing.

case "${KONFLUX_SELECT_PREVIOUS_MINOR_FBC:-false}" in
    false)
        echo "KONFLUX_SELECT_PREVIOUS_MINOR_FBC is \"false\"; previous minor FBC tags are not selected"
        exit 0
        ;;
    true) ;;
    *)
        echo "ERROR: KONFLUX_SELECT_PREVIOUS_MINOR_FBC must be \"true\" or \"false\"" >&2
        exit 1
        ;;
esac

# VALID_OPERATORS, get_fbc_tag and the file name must stay identical to their
# copies in deploy-konflux-operator-commands.sh. Step scripts cannot share
# files.
VALID_OPERATORS="sriov metallb nmstate ptp pfstatus local-storage"
KONFLUX_TARGET_FBC_TAGS_FILE="${SHARED_DIR}/konflux-target-fbc-tags"

# Helper function to get FBC tag for operator
get_fbc_tag() {
    local op=$1
    local ver=$2
    case "$op" in
        sriov) echo "ocp__${ver}__ose-sriov-network-rhel9-operator" ;;
        metallb) echo "ocp__${ver}__metallb-rhel9-operator" ;;
        nmstate) echo "ocp__${ver}__kubernetes-nmstate-rhel9-operator" ;;
        ptp) echo "ocp__${ver}__ose-ptp-rhel9-operator" ;;
        pfstatus) echo "ocp__${ver}__pf-status-relay-rhel9-operator" ;;
        local-storage) echo "ocp__${ver}__ose-local-storage-rhel9-operator" ;;
        *) echo "" ;;
    esac
}

# Parse a comma-separated operator list into PARSED_OPERATORS. Rejects empty
# entries, whitespace, unknown operators and duplicates.
parse_target_operators() {
    local input=$1
    local op
    local -A seen=()

    PARSED_OPERATORS=()
    if [[ ! "$input" =~ ^[a-z-]+(,[a-z-]+)*$ ]]; then
        echo "ERROR: KONFLUX_TARGET_OPERATORS must be a comma-separated list of operator names without spaces or empty entries" >&2
        return 1
    fi
    IFS=',' read -ra PARSED_OPERATORS <<< "$input"
    for op in "${PARSED_OPERATORS[@]}"; do
        if [[ " $VALID_OPERATORS " != *" $op "* ]]; then
            echo "ERROR: Invalid operator in KONFLUX_TARGET_OPERATORS: $op (valid operators: $VALID_OPERATORS)" >&2
            return 1
        fi
        if [[ -n "${seen[$op]:-}" ]]; then
            echo "ERROR: Duplicate operator in KONFLUX_TARGET_OPERATORS: $op" >&2
            return 1
        fi
        seen[$op]=1
    done
}

# Print MAJOR.MINOR-1 for a ClusterVersion version such as 5.2.0 or
# 5.2.0-0.nightly-2026-12-01-000000. Fails for any other format and for minor
# version 0, so the selection never crosses into the previous major version.
previous_minor_version() {
    local version=$1
    local major minor

    if [[ ! "$version" =~ ^([1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$ ]]; then
        echo "ERROR: Cluster version '$version' is not a MAJOR.MINOR.PATCH version" >&2
        return 1
    fi
    major=${BASH_REMATCH[1]}
    minor=${BASH_REMATCH[2]}
    if [[ "$minor" -eq 0 ]]; then
        echo "ERROR: Cluster version $version has minor version 0; there is no previous minor version in major version $major" >&2
        return 1
    fi
    echo "${major}.$((minor - 1))"
}

parse_target_operators "${KONFLUX_TARGET_OPERATORS:-}" || exit 1

if [[ -s "${SHARED_DIR}/proxy-conf.sh" ]]; then
    echo "Setting the proxy"
    source "${SHARED_DIR}/proxy-conf.sh"
fi

# oc errors can include the cluster API URL; keep them out of the log.
if ! cluster_version=$(oc get clusterversion version --request-timeout=60s -o jsonpath='{.status.desired.version}' 2>/dev/null); then
    echo "ERROR: Could not read status.desired.version of ClusterVersion version" >&2
    exit 1
fi
previous_version=$(previous_minor_version "$cluster_version") || exit 1
echo "Cluster version: $cluster_version; selecting FBC tags for previous minor version $previous_version"

tags=()
for op in "${PARSED_OPERATORS[@]}"; do
    tag=$(get_fbc_tag "$op" "$previous_version")
    tags+=("$tag")
    echo "Selected FBC tag for $op: $tag"
done
(IFS=','; printf '%s\n' "${tags[*]}") > "${KONFLUX_TARGET_FBC_TAGS_FILE}"

echo "WARNING: Operators built for $previous_version will be deployed on a $cluster_version cluster; compatibility is not verified"
echo "Wrote ${#tags[@]} FBC tag(s) to ${KONFLUX_TARGET_FBC_TAGS_FILE}"
