#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

function wait_for_cluster_available() {
    local attempts=120
    local sleep_seconds=30
    local i

    echo "Waiting for cluster available..."
    oc get clusterversion || true

    for ((i=0; i<attempts; i++)); do
        oc wait clusterversion version --for=condition=Available=True --timeout=1s 2>/dev/null && 
        oc wait clusterversion version --for=condition=Progressing=False --timeout=1s 2>/dev/null &&
        oc wait clusterversion version --for=condition=Failing=False --timeout=1s 2>/dev/null &&
        break

        oc get clusterversion --no-headers || true
        sleep "$sleep_seconds"
    done

    if [ "$i" -ge "$attempts" ]; then
        echo "ERROR: cluster not available after 60 minutes."
        return 1
    fi

    # Ensure all cluster operators remain stable for a sustained period
    # to avoid flaky results from transient operator restarts
    oc adm wait-for-stable-cluster --minimum-stable-period=1m --timeout=105m
}

function verify_installed_operators() {
    local attempts=120
    local sleep_seconds=30
    local csvs
    local not_succeeded
    local i

    echo "Checking installed operators..."

    for ((i=0; i<attempts; i++)); do
        # Check if there are some ClusterServiceVersion resources
        if ! csvs="$(oc get csv -A --no-headers 2>/dev/null)"; then
            echo "WARN: failed to get ClusterServiceVersions, retrying..."
            sleep "$sleep_seconds"
            continue
        fi

        if [ -z "$csvs" ]; then
            echo "WARN: no ClusterServiceVersions found yet, retrying..."
            sleep "$sleep_seconds"
            continue
        fi

        not_succeeded="$(grep -v Succeeded <<<"$csvs" || true)"
        if [ -n "$not_succeeded" ]; then
            echo "CSVs not yet all Succeeded, retrying..."
            echo "$not_succeeded"
            sleep "$sleep_seconds"
            continue
        fi

        echo "Operators installed successfully!"
        return 0
    done

    echo "ERROR: some operators did not reach Succeeded state in time"
    oc get csv -A || true
    return 1
}

# The olm-operator-manifests ConfigMap, which holds the operator CRs that the
# assisted-installer-controller applies once the operators are ready, only
# exists for OpenShift 4.21 and later.
function operator_manifests_supported() {
    local version
    local major
    local minor

    if ! version="$(oc get clusterversion version -o jsonpath='{.status.desired.version}')" || [ -z "$version" ]; then
        echo "ERROR: could not read the cluster version" >&2
        return 2
    fi

    major="${version%%.*}"
    minor="${version#*.}"
    minor="${minor%%.*}"

    echo "Cluster version: ${version}"
    if (( major > 4 || (major == 4 && minor >= 21) )); then
        return 0
    fi
    return 1
}

# Print the manifest file names listed under "manifests:" in an operator
# <name>.metadata.yaml entry.
function metadata_manifest_files() {
    awk '
        /^manifests:/ { in_list = 1; next }
        /^[^ -]/ { in_list = 0 }
        in_list && /^- / { sub(/^- */, ""); gsub(/["\r]/, ""); print }
    '
}

# Print "<apiVersion> <kind> <name> [<namespace>]" for every document in a
# manifest. Only metadata.name and metadata.namespace are read, so a "name"
# field elsewhere in the object is not mistaken for the object name.
function manifest_identities() {
    awk '
        function emit() {
            if (kind != "" || name != "") print api, kind, name, ns
            api = ""; kind = ""; name = ""; ns = ""; in_meta = 0
        }
        { gsub(/["\r]/, "") }
        /^---/ { emit(); next }
        /^apiVersion:/ { api = $2 }
        /^kind:/ { kind = $2 }
        /^metadata:/ { in_meta = 1; next }
        /^[^ ]/ { in_meta = 0 }
        in_meta && /^  name:/ { name = $2 }
        in_meta && /^  namespace:/ { ns = $2 }
        END { emit() }
    '
}

# Load the expected objects from the olm-operator-manifests ConfigMap into the
# expected_manifests array, one "<apiVersion> <kind> <name> [<namespace>]"
# entry per object.
function load_expected_manifests() {
    local cm_json
    local metadata_keys
    local metadata_key
    local manifest_file
    local manifest_yaml
    local identities
    local api kind name ns

    expected_manifests=()

    if ! cm_json="$(oc get configmap olm-operator-manifests -n assisted-installer -o json 2>&1)"; then
        echo "WARN: could not read the olm-operator-manifests ConfigMap: ${cm_json}"
        return 1
    fi

    metadata_keys="$(jq -r '.data // {} | keys[] | select(endswith(".metadata.yaml"))' <<<"$cm_json")"
    if [ -z "$metadata_keys" ]; then
        echo "ERROR: the olm-operator-manifests ConfigMap has no <operator>.metadata.yaml entries"
        return 2
    fi

    for metadata_key in $metadata_keys; do
        echo "Operator ${metadata_key%.metadata.yaml}:"
        for manifest_file in $(jq -r --arg k "$metadata_key" '.data[$k]' <<<"$cm_json" | metadata_manifest_files); do
            if ! manifest_yaml="$(jq -er --arg k "$manifest_file" '.data[$k]' <<<"$cm_json" | base64 -d)"; then
                echo "ERROR: ${manifest_file} is listed in ${metadata_key} but could not be decoded from the ConfigMap"
                return 2
            fi

            identities="$(manifest_identities <<<"$manifest_yaml")"
            if [ -z "$identities" ]; then
                echo "ERROR: could not read apiVersion, kind and name from ${manifest_file}"
                return 2
            fi

            while read -r api kind name ns; do
                if [ -z "$api" ] || [ -z "$kind" ] || [ -z "$name" ]; then
                    echo "ERROR: could not read apiVersion, kind and name from ${manifest_file}"
                    return 2
                fi
                echo "  ${manifest_file}: ${kind}/${name}${ns:+ (namespace ${ns})}"
                expected_manifests+=("${api} ${kind} ${name} ${ns}")
            done <<<"$identities"
        done
    done
}

# Check that one expected object exists. On failure the reason is printed.
function manifest_applied() {
    local api="$1"
    local kind="$2"
    local name="$3"
    local ns="$4"
    local resource
    local output

    # Use kind.version.group so a kind name shared by two API groups cannot
    # match the wrong resource.
    if [[ "$api" == */* ]]; then
        resource="${kind}.${api#*/}.${api%%/*}"
    else
        resource="${kind}.${api}"
    fi

    if [ -n "$ns" ]; then
        if output="$(oc get "$resource" "$name" -n "$ns" -o name 2>&1)"; then
            return 0
        fi
    else
        # A manifest without a namespace is either cluster scoped or was
        # applied into the controller's default namespace, so search every
        # namespace for an exact name match.
        if output="$(oc get "$resource" "$name" -o name 2>&1)"; then
            return 0
        fi
        if output="$(oc get "$resource" -A -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>&1)"; then
            if grep -qxF "$name" <<<"$output"; then
                return 0
            fi
            output="not found in any namespace"
        fi
    fi

    if grep -q "doesn't have a resource type" <<<"$output"; then
        echo "resource type ${resource} is not available, so the operator CRD was never registered"
    else
        echo "$output" | head -1
    fi
    return 1
}

# Verify that every operator CR in the olm-operator-manifests ConfigMap was
# applied to the cluster by the assisted-installer-controller. A CSV can reach
# Succeeded while the controller still fails to apply the CRs, which leaves the
# operator installed but unusable.
function verify_operator_manifests() {
    local attempts=20
    local sleep_seconds=30
    local entry
    local reason
    local missing
    local rc
    local api kind name ns
    local i

    echo "Checking operator manifests..."

    operator_manifests_supported || rc=$?
    case "${rc:-0}" in
        0) ;;
        1) echo "Operator manifest validation requires OpenShift 4.21 or later, skipping."; return 0 ;;
        *) return 1 ;;
    esac

    for ((i=0; i<attempts; i++)); do
        rc=0
        load_expected_manifests || rc=$?
        if [ "$rc" -eq 0 ]; then
            break
        fi
        if [ "$rc" -ne 1 ]; then
            return 1
        fi
        sleep "$sleep_seconds"
    done
    if [ "$i" -ge "$attempts" ]; then
        echo "ERROR: the olm-operator-manifests ConfigMap was not found in the assisted-installer namespace"
        return 1
    fi

    # The controller applies the CRs asynchronously once the CSVs succeed,
    # so give it time to catch up before reporting a failure.
    for ((i=0; i<attempts; i++)); do
        missing=()
        for entry in "${expected_manifests[@]}"; do
            read -r api kind name ns <<<"$entry"
            if ! reason="$(manifest_applied "$api" "$kind" "$name" "${ns:-}")"; then
                missing+=("${kind}/${name}${ns:+ -n ${ns}}: ${reason}")
            fi
        done

        if [ ${#missing[@]} -eq 0 ]; then
            echo "All ${#expected_manifests[@]} operator manifests are applied!"
            return 0
        fi

        echo "${#missing[@]} of ${#expected_manifests[@]} operator manifests not applied yet, retrying..."
        sleep "$sleep_seconds"
    done

    echo "ERROR: the following operator manifests were not applied:"
    printf '  - %s\n' "${missing[@]}"
    oc get csv -A || true
    oc get subscriptions.operators.coreos.com -A || true
    return 1
}

function rendered_mc_fips() {
    local pool="$1"
    local rendered
    local fips

    if ! rendered="$(oc get mcp "$pool" -o jsonpath='{.status.configuration.name}' 2>/dev/null)" || [ -z "$rendered" ]; then
        echo "ERROR: ${pool} MachineConfigPool has no rendered configuration" >&2
        return 1
    fi

    if ! fips="$(oc get mc "$rendered" -o jsonpath='{.spec.fips}' 2>/dev/null)"; then
        echo "ERROR: failed to read rendered MachineConfig ${rendered} for the ${pool} pool" >&2
        return 1
    fi

    echo "${fips:-false}"
}

function verify_fips() {
    local expected="${FIPS_MODE:-false}"
    local install_config
    local requested
    local pool
    local actual

    echo "Checking FIPS state (job requested FIPS: ${expected})..."

    # An unreadable install-config is an error rather than a missing fips
    # setting, which would let a FIPS cluster pass unverified.
    if ! install_config="$(oc get cm -n kube-system cluster-config-v1 -o jsonpath='{.data.install-config}' 2>/dev/null)" ||
        [ -z "$install_config" ]; then
        echo "ERROR: could not read install-config from the cluster-config-v1 ConfigMap"
        return 1
    fi

    # install-config omits fips entirely when it is false.
    if grep -qE '^[[:space:]]*"?fips"?:[[:space:]]*true' <<<"$install_config"; then
        requested=true
    else
        requested=false
    fi

    if [ "$requested" != "$expected" ]; then
        echo "ERROR: the job requested FIPS=${expected} but the cluster was installed with fips=${requested}"
        echo "The FIPS setting did not reach install-config."
        return 1
    fi

    # Rendered MachineConfig per pool, the same check openshift/installer#10348
    # performs after an agent install.
    for pool in master worker; do
        if ! actual="$(rendered_mc_fips "$pool")"; then
            return 1
        fi

        if [ "$actual" != "$expected" ]; then
            echo "ERROR: rendered MachineConfig for the ${pool} pool has fips=${actual}, expected ${expected}"
            return 1
        fi

        echo "  ${pool} pool: fips=${actual}"
    done

    echo "FIPS state matches the job configuration!"
}

if ! command -v oc >/dev/null 2>&1 && [ -x /cli/oc ]; then
  export PATH="/cli:${PATH}"
fi

wait_for_cluster_available
verify_installed_operators
verify_operator_manifests
verify_fips

echo "Cluster and operators installed successfully!"
