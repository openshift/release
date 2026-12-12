#!/bin/bash
set -euxo pipefail; shopt -s inherit_errexit
#
# ACM Spoke Cluster Installation Script
#
# This script provisions one or more OpenShift spoke clusters using
# Red Hat Advanced Cluster Management (ACM) and Hive ClusterDeployment.
#
# Features:
#   - Creates multiple spoke clusters based on ACM_SPOKE_CLUSTER_COUNT
#   - Each cluster uses a separate AWS region from MANAGED_CLUSTER_LEASED_RESOURCE
#   - Generates unique cluster names using hub cluster name hash
#   - Registers clusters with ACM hub using ManagedCluster resources
#   - Extracts kubeconfig and metadata for each provisioned cluster
#
# Leasing:
#   - MANAGED_CLUSTER_LEASED_RESOURCE contains one lease (region) per cluster
#   - For 3 clusters, expect 3 space-separated regions (e.g., "us-west-2 us-east-1 eu-west-1")
#   - The number of leases must match ACM_SPOKE_CLUSTER_COUNT
#
# Output Files (per cluster):
#   - managed-cluster-name-{N}         : Cluster name
#   - managed-cluster-kubeconfig-{N}   : Admin kubeconfig
#   - managed-cluster-metadata-{N}.json: Cluster metadata
#
# Networking:
#   Each spoke gets non-overlapping pod/VPC/service CIDRs derived from its
#   1-based index (hub defaults are 10.128.0.0/14, 10.0.0.0/16, 172.30.0.0/16).
#   Batch CIDR lists are written to managed-cluster-*-network-cidrs files.
#
# Prerequisites:
#   - Hub cluster with ACM installed
#   - Valid AWS credentials in cluster profile
#   - ClusterImageSet available for target OCP version
#   - Sufficient leases acquired for the number of clusters
#
# A failed wget or curl must abort the step. The fetch is a command
# substitution, so errexit does not stop the script: a failure becomes an
# empty string, eval of that returns 0, and the step then dies at EnsureReqs
# with "command not found". The || exit 1 keeps the download error as the cause.
#

typeset _lib=""
_lib="$(
    typeset -a _fURL=()
    type -t wget 1>/dev/null && _fURL=(wget -nv -O-) || _fURL=(curl -fsSL)
    "${_fURL[@]}" https://raw.githubusercontent.com/RedHatQE/OpenShift-LP-QE--Tools/f63f1f606b1d76f6ef2a3e78b4ec1ad7362d4fac/libs/bash/common/EnsureReqs.sh
)" || exit 1
eval "${_lib}"; EnsureReqs jq yq

#=====================
# Parse leased resources into array
#=====================
# MANAGED_CLUSTER_LEASED_RESOURCE contains one AWS region per cluster lease
# Format: space-separated list of regions (e.g., "us-west-2 us-east-1 eu-west-1")
# Each cluster will be deployed to its corresponding region from this list
typeset -a clusterRegionsArr=()
if [[ -n "${MANAGED_CLUSTER_LEASED_RESOURCE:-}" ]]; then
    read -ra clusterRegionsArr <<< "${MANAGED_CLUSTER_LEASED_RESOURCE}"
else
    : "MANAGED_CLUSTER_LEASED_RESOURCE is not set or empty"
    exit 1
fi

: "Parsed ${#clusterRegionsArr[@]} region(s) from leases: ${clusterRegionsArr[*]}"

#=====================
# Validate required files
#=====================
# The metadata.json file contains hub cluster information needed
# to generate unique spoke cluster names
if [[ ! -f "${SHARED_DIR}/metadata.json" ]]; then
    : "Required file not found: ${SHARED_DIR}/metadata.json"
    exit 1
fi

#=====================
# Validate cluster count
#=====================
# Ensure cluster count is a valid positive integer
if [[ ! "${ACM_SPOKE_CLUSTER_COUNT}" =~ ^[1-9][0-9]*$ ]]; then
    : "ACM_SPOKE_CLUSTER_COUNT must be a positive integer, got: '${ACM_SPOKE_CLUSTER_COUNT}'"
    exit 1
fi

# Hive ClusterDeployment.spec.installAttemptsLimit is *int32: a positive integer
# no greater than 2147483647. Reject oversized values before jq --argjson.
if [[ ! "${ACM_SPOKE_INSTALL_ATTEMPTS_LIMIT}" =~ ^[1-9][0-9]*$ ]]; then
    : "ACM_SPOKE_INSTALL_ATTEMPTS_LIMIT must be a positive integer, got: '${ACM_SPOKE_INSTALL_ATTEMPTS_LIMIT}'"
    exit 1
fi
if (( ${#ACM_SPOKE_INSTALL_ATTEMPTS_LIMIT} > 10 )) \
    || [[ "${ACM_SPOKE_INSTALL_ATTEMPTS_LIMIT}" -gt 2147483647 ]]; then
    : "ACM_SPOKE_INSTALL_ATTEMPTS_LIMIT exceeds Hive int32 maximum 2147483647, got: '${ACM_SPOKE_INSTALL_ATTEMPTS_LIMIT}'"
    exit 1
fi

if [[ ! "${ACM_SPOKE_NODES_READY_TIMEOUT_MINUTES}" =~ ^[1-9][0-9]*$ ]]; then
    : "ACM_SPOKE_NODES_READY_TIMEOUT_MINUTES must be a positive integer, got: '${ACM_SPOKE_NODES_READY_TIMEOUT_MINUTES}'"
    exit 1
fi

# Limit maximum clusters to prevent resource exhaustion
if [[ "${ACM_SPOKE_CLUSTER_COUNT}" -gt 3 ]]; then
    : "ACM_SPOKE_CLUSTER_COUNT exceeds maximum of 3, got: '${ACM_SPOKE_CLUSTER_COUNT}'"
    exit 1
fi

#=====================
# Validate lease count matches cluster count
#=====================
# Each cluster requires exactly one lease (region)
# The number of leases must match the requested cluster count
if [[ "${#clusterRegionsArr[@]}" -ne "${ACM_SPOKE_CLUSTER_COUNT}" ]]; then
    : "Lease count mismatch: got ${#clusterRegionsArr[@]} lease(s) but ACM_SPOKE_CLUSTER_COUNT=${ACM_SPOKE_CLUSTER_COUNT}"
    : "Each cluster requires exactly one lease. Ensure 'count' in leases configuration matches ACM_SPOKE_CLUSTER_COUNT"
    exit 1
fi

: "Lease validation passed: ${ACM_SPOKE_CLUSTER_COUNT} cluster(s) with ${#clusterRegionsArr[@]} lease(s)"

#=====================
# Helper functions
#=====================

# Need - Verify that a required command is available
# Arguments:
#   $1 - Command name to check
# Exits with error if command is not found
Need() {
    command -v "$1" 1>/dev/null || {
        : "'$1' not found"
        exit 1
    }
    true
}

# JsonGet - Retrieve a Kubernetes resource as JSON
# Arguments:
#   $1 - Namespace
#   $2 - Resource type
#   $3 - Resource name
# Returns: JSON representation of the resource
JsonGet() {
    oc -n "${1}" get "${2}" "${3}" -o json
    true
}

# ResolveSpokeCidrs — derive non-overlapping install-config CIDRs per spoke index.
# Hub IPI defaults (10.128.0.0/14, 10.0.0.0/16, 172.30.0.0/16) are skipped by
# offsetting each 1-based spoke index (max 3 spokes supported by this step).
# Arguments:
#   $1 - cluster_idx (1-based)
# Sets (caller-visible):
#   clusterNetworkCidr, machineNetworkCidr, serviceNetworkCidr
ResolveSpokeCidrs() {
    typeset -i clusterIdx="${1:?}"
    typeset -i clusterNetworkBaseOctet=$((128 + clusterIdx * 4))
    typeset -i serviceNetworkBaseOctet=$((30 + clusterIdx))

    clusterNetworkCidr="10.${clusterNetworkBaseOctet}.0.0/14"
    machineNetworkCidr="10.${clusterIdx}.0.0/16"
    serviceNetworkCidr="172.${serviceNetworkBaseOctet}.0.0/16"
    true
}

# Verify required CLI tools are available
Need oc
Need curl
Need base64

#=====================
# Get hub cluster name for suffix generation
#=====================
# Extract the hub cluster name from metadata.json
# This is used to generate unique spoke cluster names
typeset hubClusterName
hubClusterName="$(jq -r '.clusterName' "${SHARED_DIR}/metadata.json")"
if [[ -z "${hubClusterName}" ]]; then
    : "Could not extract hub cluster name from metadata.json"
    exit 1
fi

if [[ -z "${ACM_SPOKE_CLUSTER_NAME_PREFIX}" ]]; then
    : "ACM_SPOKE_CLUSTER_NAME_PREFIX is not set"
    exit 1
fi

#=====================
# Resolve cluster image set (once for all clusters)
#=====================
# Default: latest ACM/Hive ClusterImageSet matching ACM_SPOKE_CLUSTER_INITIAL_VERSION
# (names like img4.14.0-x86_64). When OPENSHIFT_INSTALL_EXPERIMENTAL_DISABLE_IMAGE_POLICY
# is true, install from the hub payload instead so the spoke is the same unsigned
# nightly as the hub (catalog image sets are signed GA and fail rpm-ostree rebase
# onto nightlies). The same env is also injected into ClusterDeployment
# provisioning.installerEnv so openshift-install opts out during bootstrap.
if [[ -z "${ACM_SPOKE_CLUSTER_INITIAL_VERSION}" ]]; then
    : "ACM_SPOKE_CLUSTER_INITIAL_VERSION must be set (e.g. 4.20)"
    exit 1
fi
: "Resolving cluster image set for version '${ACM_SPOKE_CLUSTER_INITIAL_VERSION}'"
typeset clusterImagesetName
typeset ocpReleaseImage=""
if [[ "${OPENSHIFT_INSTALL_EXPERIMENTAL_DISABLE_IMAGE_POLICY}" == 'true' ]]; then
    ocpReleaseImage="$(oc get clusterversion version -o jsonpath='{.status.desired.image}')"
    [[ -n "${ocpReleaseImage}" ]] || { : "Failed to fetch release image from hub clusterversion"; exit 1; }
    clusterImagesetName="img-eus-from-hub-${ACM_SPOKE_CLUSTER_INITIAL_VERSION}"
    {
        oc create -f - --dry-run=client -o json --save-config |
        jq -c \
            --arg name  "${clusterImagesetName}" \
            --arg image "${ocpReleaseImage}" \
            '
            .metadata.name     = $name  |
            .spec.releaseImage = $image
            '
    } 0<<'ocEOF' | oc apply -f -
apiVersion: hive.openshift.io/v1
kind: ClusterImageSet
metadata:
  name: placeholder
spec:
  releaseImage: placeholder
ocEOF
    : "Using hub payload ClusterImageSet ${clusterImagesetName}"
else
    # jq select avoids grep's non-zero exit on no match; sort -V preserves version ordering.
    clusterImagesetName="$(
        oc get clusterimagesets.hive.openshift.io -o json |
        jq -r --arg prefix "img${ACM_SPOKE_CLUSTER_INITIAL_VERSION}." \
            '.items[].metadata.name | select(startswith($prefix))' |
        sort -V |
        tail -n 1
    )"
    if [[ -z "${clusterImagesetName}" ]]; then
        : "No cluster image set found for version '${ACM_SPOKE_CLUSTER_INITIAL_VERSION}'"
        exit 1
    fi
    if ! oc get clusterimageset "${clusterImagesetName}" 1>/dev/null; then
        : "ClusterImageSet '${clusterImagesetName}' not found or not accessible"
        exit 1
    fi
    ocpReleaseImage="$(
        oc get clusterimageset "${clusterImagesetName}" \
            -o jsonpath='{.spec.releaseImage}' || true
    )"
fi

: "Using cluster image set: ${clusterImagesetName}"
if [[ -n "${ocpReleaseImage}" ]]; then
    : "Cluster image set release image: ${ocpReleaseImage}"
fi

#=====================
# Generate unique cluster names
#=====================
# Create a base suffix from the hub cluster name hash (first 5 chars)
# This ensures spoke cluster names are unique per hub cluster
typeset baseSuffix
baseSuffix="$(printf '%s' "${hubClusterName}" | sha1sum | cut -c1-5)"
if [[ -z "${baseSuffix}" ]]; then
    : "Failed to generate cluster name base suffix"
    exit 1
fi

# Build array of cluster names: {prefix}-{hash}-{index}
# Example: acm-spoke-a1b2c-1, acm-spoke-a1b2c-2, acm-spoke-a1b2c-3
typeset -a clusterNamesArr=()
typeset uniqueSuffix=""
typeset clusterName=""
for ((i = 1; i <= ACM_SPOKE_CLUSTER_COUNT; i++)); do
    uniqueSuffix="${baseSuffix}-${i}"
    clusterName="${ACM_SPOKE_CLUSTER_NAME_PREFIX}-${uniqueSuffix}"
    clusterNamesArr+=("${clusterName}")
done

: "Will create ${#clusterNamesArr[@]} cluster(s):"
for ((i = 0; i < ${#clusterNamesArr[@]}; i++)); do
    ResolveSpokeCidrs "$((i + 1))"
    : "  Cluster $((i+1)): ${clusterNamesArr[i]} -> Region: ${clusterRegionsArr[i]} pod=${clusterNetworkCidr} vpc=${machineNetworkCidr} svc=${serviceNetworkCidr}"
done

#=====================
# Write cluster names to individual files
#=====================
# Each cluster gets its own name file for use by subsequent steps
typeset -i clusterIndex=0
typeset clusterNameFile=""
for clusterName in "${clusterNamesArr[@]}"; do
    (( ++clusterIndex ))
    clusterNameFile="${SHARED_DIR}/managed-cluster-name-${clusterIndex}"
    printf '%s\n' "${clusterName}" > "${clusterNameFile}"
    : "Cluster ${clusterIndex} name '${clusterName}' written to ${clusterNameFile}"
done

# Also write all names to a single file (one per line) for batch processing
typeset allClusterNamesFile="${SHARED_DIR}/managed-cluster-names"
printf '%s\n' "${clusterNamesArr[@]}" > "${allClusterNamesFile}"
: "All cluster names written to ${allClusterNamesFile}"

# Write cluster regions to a file (one per line) for use by other steps
typeset allClusterRegionsFile="${SHARED_DIR}/managed-cluster-regions"
printf '%s\n' "${clusterRegionsArr[@]}" > "${allClusterRegionsFile}"
: "All cluster regions written to ${allClusterRegionsFile}"

# Write per-cluster network CIDRs (one CIDR per line, aligned with cluster index)
typeset -a clusterNetworkCidrsArr=() machineNetworkCidrsArr=() serviceNetworkCidrsArr=()
for ((i = 1; i <= ACM_SPOKE_CLUSTER_COUNT; i++)); do
    ResolveSpokeCidrs "${i}"
    clusterNetworkCidrsArr+=("${clusterNetworkCidr}")
    machineNetworkCidrsArr+=("${machineNetworkCidr}")
    serviceNetworkCidrsArr+=("${serviceNetworkCidr}")
done
printf '%s\n' "${clusterNetworkCidrsArr[@]}" > "${SHARED_DIR}/managed-cluster-cluster-network-cidrs"
printf '%s\n' "${machineNetworkCidrsArr[@]}"  > "${SHARED_DIR}/managed-cluster-machine-network-cidrs"
printf '%s\n' "${serviceNetworkCidrsArr[@]}"  > "${SHARED_DIR}/managed-cluster-service-network-cidrs"
: "Cluster network CIDRs written to ${SHARED_DIR}/managed-cluster-cluster-network-cidrs"
: "Machine network CIDRs written to ${SHARED_DIR}/managed-cluster-machine-network-cidrs"
: "Service network CIDRs written to ${SHARED_DIR}/managed-cluster-service-network-cidrs"

# Maintain backward compatibility with single-cluster workflows
printf '%s\n' "${clusterNamesArr[0]}" > "${SHARED_DIR}/managed-cluster-name"

#=====================
# Function: CreateClusterResources
#=====================
# Creates all Kubernetes resources needed to provision a spoke cluster.
# This includes namespace, secrets, and ACM/Hive resources.
#
# Arguments:
#   $1 - clusterName:   Name of the cluster to create
#   $2 - clusterIdx:    Index number of the cluster (1-based)
#   $3 - clusterRegion: AWS region for the cluster (from lease)
#
# Resources created:
#   - Namespace (same name as cluster)
#   - ManagedClusterSet (groups related clusters)
#   - ManagedClusterSetBinding (binds set to namespace)
#   - Secrets: AWS credentials, pull-secret, SSH keys, install-config
#   - ClusterDeployment (Hive resource that triggers installation)
#   - ManagedCluster (ACM resource for cluster management)
#   - KlusterletAddonConfig (enables ACM add-ons on spoke)
#
CreateClusterResources() {
    typeset clusterName="$1"
    typeset clusterIdx="$2"
    typeset clusterRegion="$3"

    : "=========================================="
    ResolveSpokeCidrs "${clusterIdx}"

    : "Creating resources for cluster ${clusterIdx}/${ACM_SPOKE_CLUSTER_COUNT}: ${clusterName}"
    : "Region: ${clusterRegion}"
    : "Pod CIDR: ${clusterNetworkCidr}  VPC CIDR: ${machineNetworkCidr}  Service CIDR: ${serviceNetworkCidr}"
    : "=========================================="

    # Create dedicated namespace for the cluster
    # All cluster-specific resources will be created in this namespace
    : "Creating namespace '${clusterName}'"
    oc create namespace "${clusterName}" --dry-run=client -o yaml --save-config | oc apply -f -

    # Create ManagedClusterSet to group this cluster
    # ManagedClusterSet is a cluster-scoped resource (no namespace)
    : "Creating ManagedClusterSet '${clusterName}-set'"
    {
        oc create -f - --dry-run=client -o json --save-config |
        jq -c --arg name "${clusterName}-set" '
            .metadata.name = $name
        '
    } 0<<'ocEOF' | oc apply -f -
apiVersion: cluster.open-cluster-management.io/v1beta2
kind: ManagedClusterSet
metadata:
  name: placeholder
spec: {}
ocEOF

    # Bind the ManagedClusterSet to the cluster's namespace
    # This allows the namespace to use the cluster set
    : "Creating ManagedClusterSetBinding '${clusterName}-set'"
    {
        oc create -f - --dry-run=client -o json --save-config |
        jq -c \
            --arg name "${clusterName}-set" \
            --arg ns   "${clusterName}" \
            '
            .metadata.name      = $name |
            .metadata.namespace = $ns   |
            .spec.clusterSet    = $name
            '
    } 0<<'ocEOF' | oc apply -f -
apiVersion: cluster.open-cluster-management.io/v1beta2
kind: ManagedClusterSetBinding
metadata:
  name: placeholder
  namespace: placeholder
spec:
  clusterSet: placeholder
ocEOF

    # Create AWS credentials secret from cluster profile
    # Uses process substitution to avoid exposing credentials in logs
    : "Creating AWS credentials secret"
    oc -n "${clusterName}" create secret generic acm-aws-secret \
        --type=Opaque \
        --from-file=aws_access_key_id=<(
            typeset _wasTracing=false
            [[ $- == *x* ]] && _wasTracing=true
            set +x
            printf '%s' "$(
                cat "${CLUSTER_PROFILE_DIR}/.awscred" |
                    sed -nE 's/^\s*aws_access_key_id\s*=\s*//p;T;q'
            )"
            [[ "${_wasTracing}" == "true" ]] && set -x
            true
        ) \
        --from-file=aws_secret_access_key=<(
            typeset _wasTracing=false
            [[ $- == *x* ]] && _wasTracing=true
            set +x
            printf '%s' "$(
                cat "${CLUSTER_PROFILE_DIR}/.awscred" |
                    sed -nE 's/^\s*aws_secret_access_key\s*=\s*//p;T;q'
            )"
            [[ "${_wasTracing}" == "true" ]] && set -x
            true
        ) \
        --dry-run=client -o yaml --save-config | oc apply -f -

    # Label the secret for ACM credential discovery
    oc label secret acm-aws-secret \
        cluster.open-cluster-management.io/type=aws \
        cluster.open-cluster-management.io/credentials="" \
        -n "${clusterName}" --overwrite

    # Create pull-secret for accessing container registries.
    # ACM_SPOKE_PULL_SECRET_FILE selects which cluster-profile credential file to use:
    #   config.json  – base OpenShift pull secret (default; works for GA/nightly images
    #                  hosted on quay.io or registry.ci.openshift.org)
    #   pull-secret  – CI-augmented pull secret; required when the spoke ClusterImageSet
    #                  points to a CI build-namespace image
    #                  (registry.build*.ci.openshift.org) so the bootstrap EC2 machines
    #                  can authenticate to that registry.
    : "Creating pull-secret from ${CLUSTER_PROFILE_DIR}/${ACM_SPOKE_PULL_SECRET_FILE}"
    oc -n "${clusterName}" create secret generic pull-secret \
        --type=kubernetes.io/dockerconfigjson \
        --from-file=.dockerconfigjson="${CLUSTER_PROFILE_DIR}/${ACM_SPOKE_PULL_SECRET_FILE}" \
        --dry-run=client -o yaml --save-config | oc apply -f -

    # Create SSH key secrets for node access
    : "Creating SSH public key secret"
    oc -n "${clusterName}" create secret generic ssh-public-key \
        --type=Opaque \
        --from-file=ssh-publickey="${CLUSTER_PROFILE_DIR}/ssh-publickey" \
        --dry-run=client -o yaml --save-config | oc apply -f -

    : "Creating SSH private key secret"
    oc -n "${clusterName}" create secret generic ssh-private-key \
        --type=Opaque \
        --from-file=ssh-privatekey="${CLUSTER_PROFILE_DIR}/ssh-privatekey" \
        --dry-run=client -o yaml --save-config | oc apply -f -

    # Generate OpenShift install-config.yaml and store it as a secret for Hive.
    # install-config is an OpenShift Installer config, NOT a Kubernetes resource,
    # so oc create --dry-run cannot process it (it would fail with "Kind is missing").
    # Build the JSON document directly with jq -cn; all shell values are injected
    # via --arg / --argjson / --rawfile so no shell expansion occurs in the filter.
    # JSON is a valid YAML superset: Hive reads install-config as YAML and accepts
    # the JSON form without any conversion step.
    # Process substitution <(...) feeds the generated config directly to oc create
    # without writing to /tmp; --rawfile keeps the SSH public key out of xtrace.
    # INTEROP-9750: tag p2p spoke install-config with expirationDate so the periodic
    # aws-deprovision-collector (aws-deprovision-collector-commands.sh:209) can select
    # leaked spoke VPCs when the workflow aborts. Without userTags the collector has
    # no signal — e.g. leaked acm-spoke-c694d-1-9vvcj from failed rehearse-88800 (cleaned
    # in INTEROP-9746). TTL 36h (date -d '36 hours' --iso=minutes --utc) covers the
    # 20h lane timeout + 30m collector grace (CLUSTER_TTL="30 minutes ago") + 4h
    # collector cron gap + buffer and exceeds the 11h step timeout and the 450m
    # provision budget (ACM_SPOKE_INSTALL_TIMEOUT_MINUTES=450, 7.5h). Format --iso=minutes --utc (e.g. 2026-11-20T16:00+00:00)
    # matches the collector's lexical cutoff (date '+%Y-%m-%dT%H:%M+0000') and the
    # ipi-conf-aws convention (ipi-conf-aws-commands.sh:33,272-274).
    typeset expirationDate
    expirationDate="$(date -d '36 hours' --iso=minutes --utc)"
    : "Creating install-config secret for region '${clusterRegion}'"
    oc -n "${clusterName}" create secret generic install-config \
        --type Opaque \
        --from-file install-config.yaml=<(
            jq -cn \
                --arg name     "${clusterName}" \
                --arg domain   "${BASE_DOMAIN}" \
                --arg arch     "${ACM_SPOKE_ARCH_TYPE}" \
                --arg cpType   "${ACM_SPOKE_CP_TYPE}" \
                --argjson cpR  "${ACM_SPOKE_CP_REPLICAS}" \
                --arg wkType   "${ACM_SPOKE_WORKER_TYPE}" \
                --argjson wkR  "${ACM_SPOKE_WORKER_REPLICAS}" \
                --arg netType  "${ACM_SPOKE_NETWORK_TYPE}" \
                --arg region   "${clusterRegion}" \
                --arg expirationDate "${expirationDate}" \
                --arg clusterNetCidr "${clusterNetworkCidr}" \
                --arg machineNetCidr "${machineNetworkCidr}" \
                --arg serviceNetCidr "${serviceNetworkCidr}" \
                --rawfile sshKey "${CLUSTER_PROFILE_DIR}/ssh-publickey" \
                '{
                    "apiVersion": "v1",
                    "metadata": {"name": $name},
                    "baseDomain": $domain,
                    "controlPlane": {
                        "architecture": $arch,
                        "hyperthreading": "Enabled",
                        "name": "master",
                        "replicas": $cpR,
                        "platform": {"aws": {"type": $cpType}}
                    },
                    "compute": [{
                        "hyperthreading": "Enabled",
                        "architecture": $arch,
                        "name": "worker",
                        "replicas": $wkR,
                        "platform": {"aws": {"type": $wkType}}
                    }],
                    "networking": {
                        "networkType": $netType,
                        "clusterNetwork": [{"cidr": $clusterNetCidr, "hostPrefix": 23}],
                        "machineNetwork": [{"cidr": $machineNetCidr}],
                        "serviceNetwork": [$serviceNetCidr]
                    },
                    "platform": {"aws": {"region": $region, "userTags": {"expirationDate": $expirationDate, "clusterName": $name}}},
                    "sshKey": ($sshKey | rtrimstr("\n"))
                }'
        ) \
        --dry-run=client -o yaml --save-config | oc apply -f -

    # Create ClusterDeployment - this is the main Hive resource
    # that triggers the actual cluster installation
    # Note: Uses the cluster-specific region from the lease
    # installAttemptsLimit: maximum number of install attempts. A limit of 3
    # permits three total attempts (one initial attempt and two retries) before
    # Hive sets ProvisionStopped=True (InstallAttemptsLimitReached). Default 3
    # matches Hive's own default and allows transient AWS errors
    # (e.g. LoadBalancerLimitExceeded) to self-heal.
    # The heredoc value is a placeholder. jq always overwrites
    # spec.installAttemptsLimit from ACM_SPOKE_INSTALL_ATTEMPTS_LIMIT.
    : "Creating ClusterDeployment '${clusterName}' in region '${clusterRegion}' (installAttemptsLimit=${ACM_SPOKE_INSTALL_ATTEMPTS_LIMIT})"
    {
        oc create -f - --dry-run=client -o json --save-config |
        jq -c \
            --arg name       "${clusterName}" \
            --arg region     "${clusterRegion}" \
            --arg domain     "${BASE_DOMAIN}" \
            --arg clusterSet "${clusterName}-set" \
            --arg imageSet   "${clusterImagesetName}" \
            --argjson attempts "${ACM_SPOKE_INSTALL_ATTEMPTS_LIMIT}" \
            --arg disableImagePolicy "${OPENSHIFT_INSTALL_EXPERIMENTAL_DISABLE_IMAGE_POLICY}" \
            '
            .metadata.name                                         = $name      |
            .metadata.namespace                                    = $name      |
            .metadata.labels.region                                = $region    |
            .metadata.labels["cluster.open-cluster-management.io/clusterset"] = $clusterSet |
            .spec.baseDomain                                       = $domain    |
            .spec.clusterName                                      = $name      |
            .spec.platform.aws.region                              = $region    |
            .spec.installAttemptsLimit                             = $attempts  |
            .spec.provisioning.imageSetRef.name                    = $imageSet  |
            # Pass the job/step env into Hive so openshift-install on the spoke
            # opts out of ClusterImagePolicy during bootstrap (unsigned nightlies).
            # Append (do not replace) so any future installerEnv entries are preserved.
            if $disableImagePolicy == "true" then
              .spec.provisioning.installerEnv =
                ((.spec.provisioning.installerEnv // [])
                  | map(select(.name != "OPENSHIFT_INSTALL_EXPERIMENTAL_DISABLE_IMAGE_POLICY"))
                  + [{
                      "name": "OPENSHIFT_INSTALL_EXPERIMENTAL_DISABLE_IMAGE_POLICY",
                      "value": "true"
                    }])
            else
              .
            end
            ' |
        yq -p json -o yaml eval .
    } 0<<'ocEOF' | oc apply -f -
apiVersion: hive.openshift.io/v1
kind: ClusterDeployment
metadata:
  name: placeholder
  namespace: placeholder
  labels:
    cloud: 'AWS'
    region: placeholder
    vendor: OpenShift
    cluster.open-cluster-management.io/clusterset: placeholder
spec:
  baseDomain: placeholder
  clusterName: placeholder
  controlPlaneConfig:
    servingCertificates: {}
  platform:
    aws:
      region: placeholder
      credentialsSecretRef:
        name: acm-aws-secret
  pullSecretRef:
    name: pull-secret
  # Placeholder. jq sets this from ACM_SPOKE_INSTALL_ATTEMPTS_LIMIT before apply.
  installAttemptsLimit: 0
  provisioning:
    installConfigSecretRef:
      name: install-config
    imageSetRef:
      name: placeholder
    # installerEnv is injected by jq when OPENSHIFT_INSTALL_EXPERIMENTAL_DISABLE_IMAGE_POLICY=true
    sshPrivateKeySecretRef:
      name: ssh-private-key
ocEOF

    # Create ManagedCluster - registers the cluster with ACM hub
    # hubAcceptsClient: true auto-approves the cluster registration
    : "Creating ManagedCluster '${clusterName}'"
    {
        oc create -f - --dry-run=client -o json --save-config |
        jq -c \
            --arg name       "${clusterName}" \
            --arg region     "${clusterRegion}" \
            --arg clusterSet "${clusterName}-set" \
            '
            .metadata.name                                         = $name      |
            .metadata.labels.name                                  = $name      |
            .metadata.labels.region                                = $region    |
            .metadata.labels["cluster.open-cluster-management.io/clusterset"] = $clusterSet
            ' |
        yq -p json -o yaml eval .
    } 0<<'ocEOF' | oc apply -f -
apiVersion: cluster.open-cluster-management.io/v1
kind: ManagedCluster
metadata:
  name: placeholder
  labels:
    name: placeholder
    cloud: Amazon
    region: placeholder
    vendor: OpenShift
    cluster.open-cluster-management.io/clusterset: placeholder
spec:
  hubAcceptsClient: true
ocEOF

    # Create KlusterletAddonConfig - enables ACM features on the spoke cluster
    # This configures which ACM add-ons are deployed to the spoke
    : "Creating KlusterletAddonConfig '${clusterName}'"
    {
        oc create -f - --dry-run=client -o json --save-config |
        jq -c \
            --arg name "${clusterName}" \
            '
            .metadata.name      = $name |
            .metadata.namespace = $name |
            .spec.clusterName      = $name |
            .spec.clusterNamespace = $name
            ' |
        yq -p json -o yaml eval .
    } 0<<'ocEOF' | oc apply -f -
apiVersion: agent.open-cluster-management.io/v1
kind: KlusterletAddonConfig
metadata:
  name: placeholder
  namespace: placeholder
spec:
  clusterName: placeholder
  clusterNamespace: placeholder
  clusterLabels:
    cloud: Amazon
    vendor: OpenShift
  applicationManager:
    enabled: true
  policyController:
    enabled: true
  searchCollector:
    enabled: true
  certPolicyController:
    enabled: true
ocEOF

    : "Resources created for cluster ${clusterName} in region ${clusterRegion}"
    true
}

#=====================
# Function: WaitForManagedClusterAvailable
#=====================
# Waits for a ManagedCluster to reach ManagedClusterConditionAvailable=True.
#
# This is a separate gate from ClusterDeployment.Provisioned=True (Hive side).
# After Hive marks a cluster Provisioned, the ACM klusterlet agent on the spoke
# must boot, connect back to the hub, and update the ManagedCluster status.
# On bare-metal worker nodes (e.g. c5n.metal) this can take significantly
# longer than on virtual instances (e.g. m8i.8xlarge) due to slower boot times.
# Without this wait, subsequent steps that query ACM for available clusters
# (e.g. acm-fetch-managed-clusters) may find no clusters and fail.
#
# Arguments:
#   $1 - clusterName: Name of the ManagedCluster to wait for
#   $2 - clusterIdx:  Index number of the cluster (1-based)
#
WaitForManagedClusterAvailable() {
    typeset clusterName="$1"
    typeset clusterIdx="$2"

    : "Waiting for ManagedCluster '${clusterName}' to reach Available=True in ACM (timeout=30m)"

    if oc wait managedcluster "${clusterName}" \
            --for='condition=ManagedClusterConditionAvailable' \
            --timeout="${ACM_MANAGED_CLUSTER_AVAILABLE_TIMEOUT_MINUTES}m"; then
        : "ManagedCluster ${clusterIdx} (${clusterName}) - Available=True"
    else
        : "Timed out waiting for ManagedCluster '${clusterName}' Available=True — current conditions:"
        # Condition text (type/status/reason) stays in the CI log. oc's stderr
        # can contain API hostnames and auth details. Capture it outside the
        # published artifact directory and move only the redacted file in, so a
        # slow or killed oc does not leave raw stderr where CI publishes it.
        typeset mcErr
        mcErr="$(mktemp -t managedcluster-conditions.XXXXXX)"
        oc get managedcluster "${clusterName}" \
            -o jsonpath='{range .status.conditions[*]}{.type}={.status} ({.reason}){"\n"}{end}' \
            2>"${mcErr}" \
            || true
        if [[ -s "${mcErr}" ]]; then
            sed -E \
                -e 's#https?://[^[:space:]"]+#<redacted-url>#g' \
                -e 's#[Bb]earer[[:space:]]+[^[:space:]]+#Bearer <redacted>#g' \
                -e 's#([Tt]oken|[Pp]assword)[=:][[:space:]]*[^[:space:]]+#\1=<redacted>#g' \
                -e 's#([A-Za-z0-9-]+\.)+[A-Za-z]{2,}(:[0-9]+)?#<redacted-host>#g' \
                -e 's#[0-9]{1,3}(\.[0-9]{1,3}){3}(:[0-9]+)?#<redacted-ip>#g' \
                "${mcErr}" > "${mcErr}.redacted"
            mv "${mcErr}.redacted" "${mcErr}"
            mv "${mcErr}" "${ARTIFACT_DIR}/managedcluster-${clusterName}-conditions.err"
        else
            rm -f "${mcErr}"
        fi
        return 1
    fi
}

#=====================
# Function: WaitForClusterProvisioned
#=====================
# Waits for a ClusterDeployment to reach Provisioned=True status.
# This indicates the cluster installation has completed successfully.
#
# Arguments:
#   $1 - clusterName: Name of the cluster to wait for
#   $2 - clusterIdx:  Index number of the cluster (1-based)
#
# Exits with error code 3 if provisioning fails or times out.
#
WaitForClusterProvisioned() {
    typeset clusterName="$1"
    typeset clusterIdx="$2"
    typeset -i pollInterval=30
    typeset -i timeoutSecs=$(( ACM_SPOKE_INSTALL_TIMEOUT_MINUTES * 60 ))

    : "Polling ClusterDeployment '${clusterName}' for Provisioned=True (timeout=${ACM_SPOKE_INSTALL_TIMEOUT_MINUTES}m, poll=${pollInterval}s)"

    # Run the poll loop in a subshell so that SECONDS=0 does not clobber the
    # parent script's elapsed-time counter. Exit codes propagate normally.
    (
        SECONDS=0
        typeset cdJson provisioned stopReason stopMessage

        while (( SECONDS < timeoutSecs )); do
            cdJson="$(JsonGet "${clusterName}" clusterdeployment "${clusterName}")" || {
                : "Failed to fetch ClusterDeployment '${clusterName}', will retry..."
                sleep "${pollInterval}"
                continue
            }

            # Check for ProvisionStopped=True first — Hive sets this when installation
            # has permanently failed, so we can fail fast without waiting for the timeout.
            stopReason="$(jq -r '
                .status.conditions[]?
                | select(.type=="ProvisionStopped" and .status=="True")
                | .reason // "N/A"
            ' <<< "${cdJson}")"
            if [[ -n "${stopReason}" ]]; then
                stopMessage="$(jq -r '
                    .status.conditions[]?
                    | select(.type=="ProvisionStopped" and .status=="True")
                    | .message // "N/A"
                ' <<< "${cdJson}")"
                : "Cluster ${clusterIdx} (${clusterName}) - ProvisionStopped=True"
                : "Reason:  ${stopReason}"
                : "Message: ${stopMessage}"
                exit 3
            fi

            # Check Provisioned=True — success path.
            provisioned="$(jq -r '
                .status.conditions[]?
                | select(.type=="Provisioned" and .status=="True")
                | .type
            ' <<< "${cdJson}")"
            if [[ "${provisioned}" == "Provisioned" ]]; then
                : "Cluster ${clusterIdx} (${clusterName}) - ClusterDeployment Provisioned=True"
                exit 0
            fi

            : "Cluster ${clusterIdx} (${clusterName}) - still provisioning (${SECONDS}/${timeoutSecs}s), retrying in ${pollInterval}s..."
            sleep "${pollInterval}"
        done

        # Timed out — log last known conditions for post-mortem
        : "Cluster ${clusterIdx} (${clusterName}) - Timed out after ${SECONDS}s waiting for Provisioned=True (limit=${ACM_SPOKE_INSTALL_TIMEOUT_MINUTES}m)"
        : "Last ClusterDeployment conditions:"
        jq -r '.status.conditions[]? | "  \(.type)=\(.status) reason=\(.reason // "N/A")"' \
            <<< "${cdJson}" >&2
        exit 3
    )
}

#=====================
# Function: DumpCancelledSpokeConditions
#=====================
# Best-effort ClusterDeployment conditions for a spoke whose wait was cancelled
# because another spoke already failed. The cancelled wait never reaches its
# own timeout or ProvisionStopped branch, so this is the post-mortem it would
# have written. type/status/reason go to the CI log and to an artifact.
#
# Arguments:
#   $1 - clusterName
#
DumpCancelledSpokeConditions() {
    typeset clusterName="$1"
    typeset cancelDiag="${ARTIFACT_DIR}/spoke-${clusterName}-cancelled-conditions.txt"

    if oc -n "${clusterName}" get clusterdeployment "${clusterName}" -o json \
        | jq -r '.status.conditions[]? | "  \(.type)=\(.status) reason=\(.reason // "N/A")"' \
        > "${cancelDiag}"; then
        if [[ -s "${cancelDiag}" ]]; then
            : "ClusterDeployment conditions for cancelled spoke '${clusterName}':"
            cat "${cancelDiag}" >&2
        else
            : "ClusterDeployment '${clusterName}' has no conditions yet"
        fi
    else
        rm -f "${cancelDiag}"
        : "Could not read ClusterDeployment conditions for cancelled spoke '${clusterName}'"
    fi
    true
}

#=====================
# Function: ReapedProvisionPid
#=====================
# wait -n returns the exit status of the next spoke but not its pid.
# wait -n -p would record the pid, and that form needs bash 5.1.
# With monitor mode on, jobs -p still lists the waits that have not been
# reaped, on bash 5.0 and 5.1. The missing pid is the one wait -n just collected.
# Sets finishedPid. Returns 1 when no pending pid is missing.
#
ReapedProvisionPid() {
    typeset -A alivePid=()
    typeset jobPid=""
    typeset pid=""
    finishedPid=""
    while IFS= read -r jobPid; do
        [[ -n "${jobPid}" ]] && alivePid["${jobPid}"]=1
    done < <(jobs -p)
    for pid in "${provisionPendingArr[@]}"; do
        if [[ -z "${alivePid[${pid}]+x}" ]]; then
            finishedPid="${pid}"
            return 0
        fi
    done
    return 1
}

#=====================
# Function: ExtractClusterCredentials
#=====================
# Extracts the admin kubeconfig and metadata from a provisioned cluster.
# These are stored in secrets created by Hive after successful provisioning.
#
# Arguments:
#   $1 - clusterName: Name of the cluster
#   $2 - clusterIdx:  Index number of the cluster (1-based)
#
# Output files:
#   - ${SHARED_DIR}/managed-cluster-kubeconfig-{N}    : Admin kubeconfig
#   - ${SHARED_DIR}/managed-cluster-metadata-{N}.json : Cluster metadata
#
ExtractClusterCredentials() {
    typeset clusterName="$1"
    typeset clusterIdx="$2"

    # Get the admin kubeconfig from the secret referenced in ClusterDeployment
    : "Extracting admin kubeconfig for cluster ${clusterIdx}: ${clusterName}"
    typeset adminKubeconfigSecretName
    adminKubeconfigSecretName="$(
        oc -n "${clusterName}" get "ClusterDeployment/${clusterName}" \
            -o jsonpath='{.spec.clusterMetadata.adminKubeconfigSecretRef.name}'
    )"

    if [[ -z "${adminKubeconfigSecretName}" ]]; then
        : "Failed to get admin kubeconfig secret name for ${clusterName}"
        exit 1
    fi

    # Decode and save the kubeconfig
    typeset kubeconfigFile="${SHARED_DIR}/managed-cluster-kubeconfig-${clusterIdx}"
    oc -n "${clusterName}" get "Secret/${adminKubeconfigSecretName}" \
        -o jsonpath='{.data.kubeconfig}' |
        base64 -d > "${kubeconfigFile}"

    : "Kubeconfig for cluster ${clusterIdx} saved to ${kubeconfigFile}"

    # Extract cluster metadata (contains infraID, clusterID, etc.)
    typeset metadataSecret
    metadataSecret="$(
        oc -n "${clusterName}" get "ClusterDeployment/${clusterName}" \
            -o jsonpath='{.spec.clusterMetadata.metadataJSONSecretRef.name}'
    )"

    if [[ -z "${metadataSecret}" ]]; then
        : "metadataJSONSecretRef is not set for ${clusterName}; metadata.json may not exist"
    else
        if oc -n "${clusterName}" get secret "${metadataSecret}" 1>/dev/null; then
            typeset metadataFile="${SHARED_DIR}/managed-cluster-metadata-${clusterIdx}.json"
            oc -n "${clusterName}" get secret "${metadataSecret}" \
                -o jsonpath='{.data.metadata\.json}' | base64 -d \
                > "${metadataFile}"
            : "Cluster ${clusterIdx} metadata extracted to ${metadataFile}"
        else
            : "Secret '${metadataSecret}' not found in namespace '${clusterName}';" \
                 "managed-cluster-metadata-${clusterIdx}.json will not be written" >&2
            exit 1
        fi
    fi
    true
}

#=====================
# Function: WaitForSpokeNodesReady
#=====================
# After Hive Provisioned=True, wait until every spoke Node reports Ready=True.
# Provisioned alone is not enough: workers can still be NotReady / SchedulingDisabled
# during early MCP rollout, and later steps (CNV/ODF) must not start until nodes are Ready.
#
# Arguments:
#   $1 - kubeconfig: Path to spoke admin kubeconfig
#   $2 - clusterName: Spoke cluster name (logging)
#   $3 - clusterIdx:  1-based index (logging)
#
WaitForSpokeNodesReady() {
    typeset kubeconfig="${1:?}"
    typeset clusterName="${2:?}"
    typeset clusterIdx="${3:?}"
    typeset -i pollInterval=30
    typeset -i timeoutSecs=$(( ACM_SPOKE_NODES_READY_TIMEOUT_MINUTES * 60 ))
    typeset -i expectedNodes=$(( ACM_SPOKE_CP_REPLICAS + ACM_SPOKE_WORKER_REPLICAS ))

    : "Waiting for all ${expectedNodes} nodes Ready on spoke ${clusterIdx} (${clusterName}) (timeout=${ACM_SPOKE_NODES_READY_TIMEOUT_MINUTES}m)"

    # Subshell isolates SECONDS so parallel waits (if ever used) stay independent.
    (
        SECONDS=0
        typeset notReady=''
        typeset -i readyCount=0 totalCount=0
        typeset nodeSummary=''
        while (( SECONDS < timeoutSecs )); do
            nodeSummary="$(
                oc --kubeconfig="${kubeconfig}" get nodes -o json |
                jq -c '
                    def ready: ((.status.conditions // [])
                        | map(select(.type == "Ready"))
                        | first
                        | .status) == "True";
                    {
                        total: (.items | length),
                        ready: ([.items[] | select(ready)] | length),
                        notReady: ([.items[] | select(ready | not) | .metadata.name] | join(","))
                    }'
            )" || nodeSummary='{"total":0,"ready":0,"notReady":"<nodes-query-failed>"}'

            totalCount="$(jq -r '.total // 0' <<<"${nodeSummary}")"
            readyCount="$(jq -r '.ready // 0' <<<"${nodeSummary}")"
            notReady="$(jq -r '.notReady // ""' <<<"${nodeSummary}")"

            if [[ -z "${notReady}" ]] && (( readyCount >= expectedNodes && totalCount >= expectedNodes )); then
                : "Cluster ${clusterIdx} (${clusterName}) - all ${readyCount}/${expectedNodes} nodes Ready"
                exit 0
            fi

            : "Cluster ${clusterIdx} (${clusterName}) - waiting for nodes Ready: ready=${readyCount}/${expectedNodes} notReady=${notReady:-(none)} (${SECONDS}/${timeoutSecs}s)"
            sleep "${pollInterval}"
        done

        : "Cluster ${clusterIdx} (${clusterName}) - timed out waiting for all nodes Ready (${ACM_SPOKE_NODES_READY_TIMEOUT_MINUTES}m; expected=${expectedNodes})"
        oc --kubeconfig="${kubeconfig}" get nodes -o wide >&2 || true
        exit 1
    )
}

# Polls until every MachineConfigPool on the spoke is fully synchronized:
#   - status.configuration.name == spec.configuration.name
#   - Updated condition is True
# Fails closed if the deadline is exceeded.
# Args: <kubeconfig> <clusterName> [<timeoutSeconds=1200>]
WaitMcpFullSync() {
    typeset kubeconfig="${1:?}"; (($#)) && shift
    typeset clusterName="${1:?}"; (($#)) && shift
    typeset -i syncTimeout="${1:-1200}"; (($#)) && shift

    # Subshell isolates the SECONDS reset from the caller.
    ( SECONDS=0
    typeset -i syncInterval=30 pendingCnt=0
    while ((SECONDS < syncTimeout)); do
        pendingCnt=$(
            oc --kubeconfig="${kubeconfig}" get machineconfigpool -o json |
            jq '[.items[] | select(
                .spec.configuration.name != .status.configuration.name or
                ([.status.conditions[]? |
                    select(.type == "Updated" and .status == "True")
                ] | length == 0)
            )] | length'
        )
        ((pendingCnt == 0)) && break
        sleep "${syncInterval}"
    done
    if ((pendingCnt != 0)); then
        : "FATAL: Spoke ${clusterName}: ${pendingCnt} MCPs not fully synchronized within ${syncTimeout}s"
        exit 1
    fi
    true )

    true
}

# Ensures the 'openshift' ClusterImagePolicy does not enforce Sigstore signatures
# for openshift-release-dev images on the spoke (unsigned nightlies, OCPBUGS-114622).
#
# At OCP 4.20 install time the CIP does not yet exist (introduced in 4.21).
# The CVO override MUST be set pre-emptively so that CVO does not create the
# 'openshift' CIP when the cluster is later upgraded to 4.21.  Without it,
# MCO bakes Sigstore enforcement into every node's /etc/containers/policy.json
# during the 4.21 hop, causing unsigned nightly OS images to be rejected when
# paused workers are finally unpaused and try to pull the 4.22 node OS image.
#
# If the CIP already exists (e.g. called post-upgrade), it is deleted after
# the override so MCO re-renders all pools with the corrected policy.json.
DisableClusterImagePolicySignatureEnforcement() {
    typeset kubeconfig="${1:?}"; (($#)) && shift
    typeset clusterName="${1:?}"; (($#)) && shift
    typeset cipJson='' currentOverrides='' newOverrides='' patchPayload=''

    # Set the CVO override FIRST — unconditionally, even when the CIP does not
    # yet exist.  This prevents CVO from creating the 'openshift' CIP on upgrade
    # to 4.21+.  The hub step (acm-interop-p2p-disable-cluster-image-policy) does
    # the same pre-emptive override; this function must match that behaviour.
    : "Spoke ${clusterName}: ensuring ClusterImagePolicy is marked unmanaged in CVO overrides"
    currentOverrides="$(oc --kubeconfig="${kubeconfig}" get clusterversion version -o json |
        jq -c '.spec.overrides // []')"
    if jq -e '.[] | select(
            .group=="config.openshift.io" and
            .kind=="ClusterImagePolicy" and
            .name=="openshift" and
            .namespace=="" and
            .unmanaged==true)' \
            <<<"${currentOverrides}" >/dev/null; then
        : "ClusterImagePolicy already unmanaged on ${clusterName}"
    else
        newOverrides="$(jq -c \
            '[.[] | select(
                .group!="config.openshift.io" or
                .kind!="ClusterImagePolicy" or
                .name!="openshift" or
                .namespace!=""
            )] + [{"group":"config.openshift.io","kind":"ClusterImagePolicy","name":"openshift","namespace":"","unmanaged":true}]' \
        <<<"${currentOverrides}")"
        patchPayload="$(jq -cn --argjson overrides "${newOverrides}" \
            '{"spec":{"overrides":$overrides}}')"
        oc --kubeconfig="${kubeconfig}" patch clusterversion version --type merge \
            -p "${patchPayload}" 1>/dev/null
        if ! jq -e '.spec.overrides[] | select(
                .group=="config.openshift.io" and
                .kind=="ClusterImagePolicy" and
                .name=="openshift" and
                .namespace=="" and
                .unmanaged==true)' \
                <<<"$(oc --kubeconfig="${kubeconfig}" get clusterversion version -o json)" \
                >/dev/null; then
            : "Failed to verify CVO override for ClusterImagePolicy on spoke ${clusterName}"
            return 1
        fi
        : "CVO override set: openshift ClusterImagePolicy → unmanaged"
    fi

    # Delete the CIP only if it already exists and enforces openshift-release-dev.
    # At 4.20 install time there is nothing to delete; the override above is enough.
    cipJson="$(oc --kubeconfig="${kubeconfig}" get clusterimagepolicy openshift \
        --ignore-not-found -o json)"
    if [[ -z "${cipJson}" ]]; then
        : "Spoke ${clusterName}: no openshift ClusterImagePolicy present — CVO override is sufficient"
        return 0
    fi
    if ! jq -e '.spec.scopes[]? | select(contains("openshift-release-dev"))' \
            <<<"${cipJson}" >/dev/null; then
        : "Spoke ${clusterName}: ClusterImagePolicy does not enforce openshift-release-dev — skipping deletion"
        return 0
    fi

    # CIP exists and enforces openshift-release-dev.
    # Snapshot each MCP spec.configuration.name BEFORE deleting the CIP.
    # After deletion MCO re-renders every pool; we must wait for ALL pools
    # to pick up the new rendered config before proceeding, otherwise nodes
    # still carrying the old policy.json will reject unsigned images.
    typeset -A preRenderedArr=()
    typeset mcpName='' mcpRendered=''
    while IFS='=' read -r mcpName mcpRendered; do
        [[ -n "${mcpName}" ]] && preRenderedArr["${mcpName}"]="${mcpRendered}"
    done < <(
        oc --kubeconfig="${kubeconfig}" get machineconfigpool \
            -o jsonpath='{range .items[*]}{.metadata.name}={.spec.configuration.name}{"\n"}{end}'
    )
    if ((${#preRenderedArr[@]} == 0)); then
        : "FATAL: Spoke ${clusterName}: failed to snapshot MCP rendered configs"
        return 1
    fi

    # CVO no longer manages the CIP — delete it so MCO removes the signature
    # requirement from each node's /etc/containers/policy.json.
    oc --kubeconfig="${kubeconfig}" delete clusterimagepolicy openshift \
        --ignore-not-found 1>/dev/null

    # Wait for MCO to re-render EVERY pool. Isolated in a subshell so
    # the SECONDS reset does not leak into the caller.
    typeset -i snapshotCnt=${#preRenderedArr[@]}
    ( SECONDS=0
    typeset -i mcpWaitMax=300 mcpWaitInt=15 readCnt=0
    typeset isAllChanged='false'
    while ((SECONDS < mcpWaitMax)); do
        isAllChanged='true'
        readCnt=0
        while IFS='=' read -r mcpName mcpRendered; do
            [[ -n "${mcpName}" ]] || continue
            ((++readCnt))
            if [[ "${preRenderedArr[${mcpName}]:-}" == "${mcpRendered}" ]]; then
                isAllChanged='false'
                break
            fi
        done < <(
            oc --kubeconfig="${kubeconfig}" get machineconfigpool \
                -o jsonpath='{range .items[*]}{.metadata.name}={.spec.configuration.name}{"\n"}{end}'
        )
        # An empty or incomplete read must not pass as "all changed".
        if ((readCnt < snapshotCnt)); then
            isAllChanged='false'
        fi
        "${isAllChanged}" && break
        sleep "${mcpWaitInt}"
    done
    if ! "${isAllChanged}"; then
        : "FATAL: Spoke ${clusterName}: not all MCPs re-rendered within ${mcpWaitMax}s — failing closed"
        exit 1
    fi
    true )

    # All pools have a new spec. Wait for full rollout: every pool's
    # status.configuration.name must equal spec.configuration.name and
    # the Updated condition must be True.
    WaitMcpFullSync "${kubeconfig}" "${clusterName}"

    : "ClusterImagePolicy signature enforcement disabled on spoke ${clusterName}"
    true
}

#=====================
# Main execution: Create all clusters
#=====================
# The installation process has three phases:
# 1. Create resources - Sets up all K8s resources for each cluster
# 2. Wait for provisioning - Monitors ClusterDeployment status
# 3. Extract credentials - Retrieves kubeconfig and metadata

: "=========================================="
: "Starting creation of ${ACM_SPOKE_CLUSTER_COUNT} spoke cluster(s)"
: "Regions: ${clusterRegionsArr[*]}"
: "=========================================="

# Declare loop index variable once for all phases
typeset -i idx=0

# Phase 1: Create all cluster resources
# This initiates the provisioning process for all clusters in parallel
# Each cluster is deployed to its corresponding region from the lease
for ((i = 0; i < ${#clusterNamesArr[@]}; i++)); do
    idx=$((i + 1))
    CreateClusterResources "${clusterNamesArr[i]}" "${idx}" "${clusterRegionsArr[i]}"
done

: "All cluster resources created. Waiting for provisioning..."

# Phase 2: Wait for all clusters concurrently. Each wait keeps its own
# ACM_SPOKE_INSTALL_TIMEOUT_MINUTES budget, and the budgets overlap.
# Each cluster typically takes 30-45 minutes to provision.
# Job control stays on until these waits are collected. Each wait gets its own
# process group, so the first failure can signal that group, including the poll
# subshell. jobs -p then shows which spoke wait -n reaped, without wait -n -p.
typeset -a provisionPendingArr=()
typeset -A provisionNameByPid=()
set -m
for ((i = 0; i < ${#clusterNamesArr[@]}; i++)); do
    idx=$((i + 1))
    # PS4 tags this wait's xtrace lines with the spoke name. The three waits
    # share stdout, so the default trace prefix cannot tell them apart.
    ( PS4="+[${clusterNamesArr[i]}] "; WaitForClusterProvisioned "${clusterNamesArr[i]}" "${idx}" ) &
    provisionPendingArr+=("$!")
    provisionNameByPid[$!]="${clusterNamesArr[i]}"
done

typeset -i provisionFailedCount=0
typeset -i waitRc=0
typeset finishedPid=""
typeset -a stillPendingArr=()
while (( ${#provisionPendingArr[@]} > 0 )); do
    finishedPid=""
    stillPendingArr=()
    if wait -n; then
        waitRc=0
    else
        waitRc=$?
    fi
    ReapedProvisionPid || true
    if [[ -z "${finishedPid}" ]]; then
        : "wait -n finished a spoke, but jobs -p could not identify which one"
        exit 3
    fi
    if (( waitRc == 0 )); then
        for pid in "${provisionPendingArr[@]}"; do
            if [[ "${pid}" != "${finishedPid}" ]]; then
                stillPendingArr+=("${pid}")
            fi
        done
        provisionPendingArr=("${stillPendingArr[@]}")
        continue
    fi
    : "Provisioning failed for cluster '${provisionNameByPid[${finishedPid}]}'"
    (( provisionFailedCount++ )) || true
    # Monitor mode has already identified the failed pid. Turn it off before
    # the kill so the shell does not print a job-control "Terminated" line.
    set +m
    for pid in "${provisionPendingArr[@]}"; do
        if [[ "${pid}" == "${finishedPid}" ]]; then
            continue
        fi
        # Record conditions before the kill. The cancelled wait will not reach
        # its own timeout or ProvisionStopped diagnostics.
        DumpCancelledSpokeConditions "${provisionNameByPid[${pid}]}"
        # The wait may already have exited. A missing process is not another failure.
        kill -- "-${pid}" || true
    done
    for pid in "${provisionPendingArr[@]}"; do
        if [[ "${pid}" == "${finishedPid}" ]]; then
            continue
        fi
        # Reap the cancelled wait. Its status must not add to provisionFailedCount.
        wait "${pid}" || true
    done
    break
done
set +m
if (( provisionFailedCount > 0 )); then
    : "${provisionFailedCount} cluster(s) failed to provision"
    exit 3
fi

: "All clusters provisioned. Extracting credentials..."

# Phase 3: Extract credentials for all provisioned clusters
for ((i = 0; i < ${#clusterNamesArr[@]}; i++)); do
    idx=$((i + 1))
    ExtractClusterCredentials "${clusterNamesArr[i]}" "${idx}"
done

: "All credentials extracted. Waiting for all spoke nodes Ready..."

# Phase 4: All Nodes Ready=True on each spoke (via extracted admin kubeconfig).
# Hive Provisioned=True is not sufficient: workers may still be joining or
# NotReady/SchedulingDisabled. Do not report install success until every node
# is Ready.
for ((i = 0; i < ${#clusterNamesArr[@]}; i++)); do
    idx=$((i + 1))
    WaitForSpokeNodesReady \
        "${SHARED_DIR}/managed-cluster-kubeconfig-${idx}" \
        "${clusterNamesArr[i]}" \
        "${idx}"
done

: "All spoke nodes Ready. Waiting for ACM klusterlet agents to become Available..."

# Phase 5: Wait for each ManagedCluster to show Available=True in ACM.
# ClusterDeployment.Provisioned=True (Phase 2) only confirms the OCP bootstrap
# completed. The ACM klusterlet agent on the spoke still needs to boot and
# connect back to the hub. On bare-metal workers this can take significantly
# longer than on virtual instances, so steps that query ACM availability
# (e.g. acm-fetch-managed-clusters) must not run until this gate passes.
for ((i = 0; i < ${#clusterNamesArr[@]}; i++)); do
    idx=$((i + 1))
    WaitForManagedClusterAvailable "${clusterNamesArr[i]}" "${idx}"
done

# Phase 6: Disable ClusterImagePolicy signature enforcement on spokes.
# DisableClusterImagePolicySignatureEnforcement marks the 'openshift' CIP unmanaged in the
# CVO and deletes it, so CRI-O falls back to the permissive /etc/containers/policy.json
# and unsigned nightly images can be pulled.
# Only needed when installing from unsigned nightly images.
if [[ "${OPENSHIFT_INSTALL_EXPERIMENTAL_DISABLE_IMAGE_POLICY}" == 'true' ]]; then
    for ((i = 0; i < ${#clusterNamesArr[@]}; i++)); do
        idx=$((i + 1))
        DisableClusterImagePolicySignatureEnforcement \
            "${SHARED_DIR}/managed-cluster-kubeconfig-${idx}" \
            "${clusterNamesArr[i]}"
    done
fi

# Create symlinks for backward compatibility with single-cluster workflows
# This allows existing steps that expect 'managed-cluster-kubeconfig' to work
ln -sf "managed-cluster-kubeconfig-1" "${SHARED_DIR}/managed-cluster-kubeconfig"
ln -sf "managed-cluster-metadata-1.json" "${SHARED_DIR}/managed-cluster-metadata.json"

# Print summary of created resources
: "=========================================="
: "All ${ACM_SPOKE_CLUSTER_COUNT} spoke cluster(s) provisioned, nodes Ready, and registered with ACM"
: "=========================================="
for ((i = 0; i < ${#clusterNamesArr[@]}; i++)); do
    idx=$((i + 1))
    : "Cluster ${idx}: ${clusterNamesArr[i]} (Region: ${clusterRegionsArr[i]})"
done
: "=========================================="
: "Cluster names file: ${SHARED_DIR}/managed-cluster-names"
: "Cluster regions file: ${SHARED_DIR}/managed-cluster-regions"
: "Individual cluster name files: ${SHARED_DIR}/managed-cluster-name-1 .. managed-cluster-name-${ACM_SPOKE_CLUSTER_COUNT}"
: "Kubeconfig files: ${SHARED_DIR}/managed-cluster-kubeconfig-1 .. managed-cluster-kubeconfig-${ACM_SPOKE_CLUSTER_COUNT}"
true
