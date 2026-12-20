#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

tmp_lists=""
cleanup() {
    CHILDREN="$(jobs -p)"
    if test -n "${CHILDREN}"; then
        kill ${CHILDREN} && wait
    fi
    if [[ -n "${tmp_lists}" && -d "${tmp_lists}" ]]; then
        rm -rf "${tmp_lists}"
    fi
}
trap cleanup TERM EXIT

log(){
    echo -e "\033[1m$(date "+%d-%m-%YT%H:%M:%S") " "${*}\033[0m" >&2
}

if [[ -f "${SHARED_DIR}/proxy-conf.sh" ]]; then
    # shellcheck disable=SC1091
    source "${SHARED_DIR}/proxy-conf.sh"
fi

if [[ "${HOSTED_CP:-false}" == "true" ]]; then
    topology="hcp"
elif [[ "${CLUSTER_TOPOLOGY:-}" == "osd-gcp" ]]; then
    topology="osd-gcp"
else
    topology="classic"
fi

cluster_id=""
if [[ -f "${SHARED_DIR}/cluster-id" ]]; then
    cluster_id="$(cat "${SHARED_DIR}/cluster-id")"
fi

# Per-request bound for the opt-in HCP condition summary. It issues at most
# four namespace-scoped reads and no cluster-wide read, so this caps its added
# API latency; the step's own grace_period and timeout are unchanged. It makes
# no OCM call and fetches no credential: it either reuses the management
# kubeconfig the workflow already provisioned, or it skips.
readonly HCP_CONDITION_REQUEST_TIMEOUT="20s"
readonly HCP_CONDITION_DIR="${ARTIFACT_DIR}/hcp-conditions"

ocm_login() {
    local sso_client_id sso_client_secret rosa_token
    sso_client_id="$(cat "${CLUSTER_PROFILE_DIR}/sso-client-id" 2>/dev/null || true)"
    sso_client_secret="$(cat "${CLUSTER_PROFILE_DIR}/sso-client-secret" 2>/dev/null || true)"
    rosa_token="$(cat "${CLUSTER_PROFILE_DIR}/ocm-token" 2>/dev/null || true)"

    if [[ -n "${sso_client_id}" && -n "${sso_client_secret}" ]]; then
        log "Logging into ${OCM_LOGIN_ENV} with SSO credentials"
        ocm login --url "${OCM_LOGIN_ENV}" --client-id "${sso_client_id}" --client-secret "${sso_client_secret}"
    elif [[ -n "${rosa_token}" ]]; then
        log "Logging into ${OCM_LOGIN_ENV} with offline token"
        ocm login --url "${OCM_LOGIN_ENV}" --token "${rosa_token}"
    else
        log "ERROR: No OCM credentials found in cluster profile"
        return 1
    fi
}

resolve_hosted_kubeconfig() {
    if [[ -f "${SHARED_DIR}/kubeconfig" ]]; then
        export KUBECONFIG="${SHARED_DIR}/kubeconfig"
        log "Using cluster kubeconfig from ${SHARED_DIR}/kubeconfig"
        return 0
    fi

    if [[ -z "${cluster_id}" ]]; then
        log "ERROR: No kubeconfig in SHARED_DIR and no cluster-id to fetch credentials"
        return 1
    fi

    ocm_login
    local kubeconfig_file="${SHARED_DIR}/kubeconfig"
    log "Fetching cluster kubeconfig for cluster ${cluster_id} from OCM"
    ocm get "/api/clusters_mgmt/v1/clusters/${cluster_id}/credentials" | jq -r '.kubeconfig' > "${kubeconfig_file}"
    export KUBECONFIG="${kubeconfig_file}"
}

ensure_management_cluster_ids() {
    if [[ -f "${SHARED_DIR}/mc-cluster-name" && -f "${SHARED_DIR}/mc-cluster-id" ]]; then
        return 0
    fi
    if [[ -z "${cluster_id}" ]]; then
        return 0
    fi
    ocm_login || return 0
    local mc_name mc_id
    mc_name="$(ocm get "/api/clusters_mgmt/v1/clusters/${cluster_id}/provision_shard" | jq -r '.management_cluster')" || return 0
    if [[ -z "${mc_name}" || "${mc_name}" == "null" ]]; then
        return 0
    fi
    echo "${mc_name}" > "${SHARED_DIR}/mc-cluster-name"
    mc_id="$(ocm get /api/clusters_mgmt/v1/clusters --parameter "search=name is '${mc_name}'" | jq -r '.items[0].id')" || return 0
    if [[ -n "${mc_id}" && "${mc_id}" != "null" ]]; then
        echo "${mc_id}" > "${SHARED_DIR}/mc-cluster-id"
    fi
}

resolve_management_kubeconfig() {
    local mc_file="${SHARED_DIR}/hs-mc.kubeconfig"
    if [[ -f "${mc_file}" ]]; then
        log "Using management kubeconfig from ${mc_file}"
        ensure_management_cluster_ids
        export KUBECONFIG="${mc_file}"
        return 0
    fi

    if [[ -z "${cluster_id}" ]]; then
        log "ERROR: No hosted cluster-id; cannot locate management cluster"
        return 1
    fi

    ocm_login || return 1
    log "Resolving management cluster for hosted cluster ${cluster_id}"
    local mc_name mc_id
    mc_name="$(ocm get "/api/clusters_mgmt/v1/clusters/${cluster_id}/provision_shard" | jq -r '.management_cluster')" || return 1
    mc_id="$(ocm get /api/clusters_mgmt/v1/clusters --parameter "search=name is '${mc_name}'" | jq -r '.items[0].id')" || return 1
    if [[ -z "${mc_id}" || "${mc_id}" == "null" ]]; then
        log "ERROR: Failed to get management cluster id for ${mc_name}"
        return 1
    fi
    echo "${mc_name}" > "${SHARED_DIR}/mc-cluster-name"
    echo "${mc_id}" > "${SHARED_DIR}/mc-cluster-id"
    log "Fetching management kubeconfig for ${mc_name} (${mc_id})"
    ocm get "/api/clusters_mgmt/v1/clusters/${mc_id}/credentials" | jq -r '.kubeconfig' > "${mc_file}" || return 1
    export KUBECONFIG="${mc_file}"
}

# Exact allowlist of condition types, transcribed verbatim from the public
# HyperShift API constants in openshift/hypershift:
#   api/hypershift/v1beta1/hostedcluster_conditions.go
#   api/hypershift/v1beta1/nodepool_conditions.go
# A value that is not one of these literals is replaced with "Unlisted"; the
# observed string is never published. A pattern match cannot give that
# guarantee, because a condition type or reason is a free-form API string and
# a token-shaped value can still carry a cluster name or an account id.
readonly HCP_CONDITION_TYPE_ALLOWLIST='Available
Progressing
Degraded
InfrastructureReady
KubeAPIServerAvailable
EtcdAvailable
ValidHostedControlPlaneConfiguration
CloudResourcesDestroyed
HostedClusterDestroyed
ExternalDNSReachable
ValidReleaseInfo
ClusterVersionSucceeding
ClusterVersionUpgradeable
ClusterVersionFailing
ClusterVersionProgressing
ClusterVersionAvailable
ClusterVersionReleaseAccepted
ClusterVersionRetrievedUpdates
UnmanagedEtcdAvailable
IgnitionEndpointAvailable
IgnitionServerValidReleaseInfo
ValidConfiguration
SupportedHostedCluster
ValidOIDCConfiguration
ValidProxyConfiguration
ValidIDPConfiguration
ValidReleaseImage
ValidKubeVirtInfraNetworkMTU
ValidKubeVirtInfraNetworkPolicyRBAC
KubeVirtNodesLiveMigratable
ValidAWSIdentityProvider
ValidAWSKMSConfig
ValidAzureKMSConfig
ValidGCPCredentials
ValidGCPWorkloadIdentity
AWSDefaultSecurityGroupCreated
AWSDefaultSecurityGroupDeleted
GCPFirewallRulesReady
PlatformCredentialsFound
IngressCredentialsFound
ReconciliationActive
ReconciliationSucceeded
ConfigOperatorReconciliationSucceeded
EtcdRecoveryActive
EtcdBackupSucceeded
HostedClusterRestoredFromBackup
DataPlaneConnectionAvailable
ControlPlaneConnectionAvailable
AutoNodeEnabled
PublicEndpointExposed
HostedClusterConfigurationDeprecated
IngressDefaultCertificateSynced
ManagementClusterResourcePressure
AWSManagedDNSAvailable
EtcdDataEncryptionUpToDate
DeterministicLBIPSupported
ClusterSizeComputed
ClusterSizeTransitionPending
ClusterSizeTransitionRequired
ValidGeneratedPayload
ValidPlatformImage
ValidMachineConfig
ValidTuningConfig
SupportedVersionSkew
ValidPlatformConfig
UpdateManagementEnabled
AutoscalingEnabled
AutorepairEnabled
UpdatingVersion
UpdatingConfig
UpdatingPlatformMachineTemplate
Ready
AllMachinesReady
AllNodesHealthy
ReachedIgnitionEndpoint
AWSSecurityGroupAvailable
ValidMachineTemplate
ClusterNetworkCIDRConflict
AWSResourceTagConflict
ConfigUpdatePending'

# Exact allowlist of condition reasons, from the same two upstream files.
readonly HCP_CONDITION_REASON_ALLOWLIST='AsExpected
StatusUnknown
NotFound
WaitingForAvailable
SecretNotFound
WaitingForGracePeriod
Blocked
UnsupportedControlPlaneOperator
WaitingOnInfrastructureReady
EtcdWaitingForQuorum
StatefulSetNotFound
UnmanagedEtcdMisconfigured
UnmanagedEtcdAsExpected
FromClusterVersion
InvalidConfiguration
KubeconfigWaitingForCreate
UnsupportedHostedCluster
InsufficientClusterCapabilities
OIDCConfigurationInvalid
ProxyCABundleInvalid
PlatformCredentialsNotFound
IngressServiceAccountNotFound
InvalidImage
InvalidIdentityProvider
PayloadArchNotFound
InfraClusterNetworkPolicyCreateFailed
InvalidIAMRole
InvalidAzureCredentials
AzureError
PrivateKeyVaultValidationPending
ExternalDNSHostNotReachable
KASLoadBalancerNotReachable
MissingReleaseImages
InvalidPausedUntilValue
KubeVirtSuboptimalMTUDetected
KubeVirtNodesNotLiveMigratable
RecoveryFinished
ReconcileError
InvalidCertificateSecret
PlatformNotSupported
CloudResourcesCleanupSkipped
CloudResourcesDeletionTimedOut
KonnectivityAgentPodsNotFound
LogsAccessFailed
NoWorkerNodesAvailable
KASAccessFailed
ConnectionCheckStale
ConfigMapNotFound
ComponentsNotAvailable
AutoNodeEvaluationFailed
GCPFirewallInsufficientPermissions
GCPFirewallWaitingForCredentials
GCPFirewallWaitingForInfra
GCPFirewallOwnershipConflict
GCPFirewallInvalidConfiguration
ReadOnlyRolloutInProgress
ReEncryptionWaitingForKASConvergence
ControlPlanePodStatusUnavailable
DeprecatedConfigurationInUse
SharedIngressConfigured
ManagedDNSSuccess
NSDelegationPending
ManagedDNSError
ValidationFailed
InplaceUpgradeFailed
FailedToGet
IgnitionEndpointMissing
IgnitionCACertMissing
DefaultSGNotReady
CIDRConflict
UnsupportedSkew
TagConflictDetected
NoTagConflict
ManagementConfigDrift
InfrastructureFailure
QuorumAvailable
NoPressure
CrashLoopBackOff
ImagePullBackOff
ReconciliationPaused
PodSchedulingFailed
RouteNotAdmitted
InfraStatusFailure
InfraClusterNetworkReadFailed
EtcdRecoveryJobFailed
ConvergenceInProgress
ReEncryptionInProgress
ReEncryptionCompleted
ReEncryptionFailed
WritePromotionInProgress
AutoNodeProgressing
AutoNodeNotConfigured
TopologyPrivate'

# Projection of a resource's status conditions. Nothing outside this filter can
# reach ARTIFACT_DIR. Condition type and reason are emitted only when the
# observed string is exactly one of the public literals above, so every
# published value is one this script already contains; status is coerced to the
# three API-defined values; and the transition timestamp is emitted only when it
# is a well-formed RFC3339 UTC instant, which is positional digits and cannot
# carry anything else. Freeform condition messages, object names, namespaces,
# specs and every other field are dropped.
readonly CONDITION_PROJECTION='
def allowlisted($set):
  if type != "string" then "Unlisted"
  elif ($set[.] // false) then .
  else "Unlisted" end;
def safe_reason:
  if type != "string" or length == 0 then null else allowlisted($reasonset) end;
def safe_status:
  if . == "True" or . == "False" or . == "Unknown" then . else "Unknown" end;
def safe_timestamp:
  if type == "string" and test("\\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\\z")
  then . else null end;
def conditions:
  [ (.status.conditions // [])[]
    | {
        type: (.type | allowlisted($typeset)),
        status: (.status | safe_status),
        reason: (.reason | safe_reason),
        lastTransitionTime: (.lastTransitionTime | safe_timestamp)
      }
  ];
'

# Writes the opt-in collection status. Only fixed, enumerated strings are
# published here so that no command output or identifier can leak.
condition_summary_status() {
    printf '%s\n' "$1" > "${HCP_CONDITION_DIR}/collection-status.txt"
}

# Reads one namespaced resource from the management cluster with a bounded
# request timeout, using the kubeconfig the workflow already provisioned.
# stderr is discarded so raw API errors never reach the artifacts, and
# KUBECONFIG is passed per call so the snapshot path's environment is untouched.
mc_get_json() {
    oc --kubeconfig="${HCP_CONDITION_MC_KUBECONFIG}" get "$@" \
        -o json --request-timeout="${HCP_CONDITION_REQUEST_TIMEOUT}" 2>/dev/null
}

# Opt-in, HCP-only capture of HostedCluster, HostedControlPlane and NodePool
# condition summaries from the management cluster. It runs in the workflow post
# phase before deprovision, where these resources still exist; the broad
# rosa-gather-hcp-cr-status collector runs after deprovision and can no longer
# observe them.
#
# Scope and access are deliberately narrow:
#   - It reuses ${SHARED_DIR}/hs-mc.kubeconfig, which this workflow's
#     rosa-cluster-credentials-hypershift-mgmt pre step already provisioned. It
#     performs no OCM login, fetches no credential, and adds no privilege. When
#     that kubeconfig is absent or empty it skips with a fixed status rather
#     than reaching for access of its own.
#   - The namespace is derived from trusted job metadata only, the same way the
#     rosa-gap-analysis-cluster-install-delete-metrics step derives it:
#     HostedCluster namespace = ocm-<OCM_LOGIN_ENV>-<cluster-id>. Every read is
#     scoped to that namespace or to the control plane namespace underneath it,
#     so the step never lists across namespaces and never reads, stages or
#     publishes anything belonging to another cluster on the shared management
#     cluster.
# It is also independent of the hosted/guest kubeconfig and of hosted cluster
# health, is best effort, and fails closed.
capture_hcp_condition_summary() {
    # This capture is best effort: it must never abort the step before the
    # hosted/guest snapshot below, which is the step's primary output.
    mkdir -p "${HCP_CONDITION_DIR}" || return 0

    local job_cluster_id
    job_cluster_id="$(tr -d '[:space:]' <<< "${cluster_id}")"
    if [[ -z "${job_cluster_id}" ]]; then
        log "WARNING: HCP condition summary skipped; no cluster-id for this job"
        condition_summary_status "skipped: no cluster-id for this job"
        return 0
    fi
    if [[ -z "${OCM_LOGIN_ENV:-}" ]]; then
        log "WARNING: HCP condition summary skipped; no OCM environment to scope the namespace"
        condition_summary_status "skipped: no OCM environment for namespace scope"
        return 0
    fi

    # Require the already-provisioned management kubeconfig. A missing or empty
    # file must not fall through to the pod's in-cluster service account, which
    # would point these reads at the CI build cluster.
    HCP_CONDITION_MC_KUBECONFIG="${SHARED_DIR}/hs-mc.kubeconfig"
    if [[ ! -s "${HCP_CONDITION_MC_KUBECONFIG}" ]]; then
        log "WARNING: HCP condition summary skipped; no approved management cluster access"
        condition_summary_status "skipped: management cluster access unavailable"
        return 0
    fi
    if ! oc --kubeconfig="${HCP_CONDITION_MC_KUBECONFIG}" whoami \
         --request-timeout="${HCP_CONDITION_REQUEST_TIMEOUT}" &>/dev/null; then
        log "WARNING: HCP condition summary skipped; management kubeconfig is not usable"
        condition_summary_status "skipped: management cluster identity unavailable"
        return 0
    fi

    # The only namespace this job owns on the management cluster.
    local hc_ns="ocm-${OCM_LOGIN_ENV}-${job_cluster_id}"
    log "Capturing HCP condition summary from this job's own namespace on the management cluster"

    local hc_json hcp_json np_json
    local hc_read="true" hcp_read="true" np_read="true"

    hc_json="$(mc_get_json hostedclusters.hypershift.openshift.io -n "${hc_ns}")" || hc_read="false"
    if [[ "${hc_read}" != "true" ]]; then
        log "WARNING: HCP condition summary skipped; this job's namespace is not readable"
        condition_summary_status "skipped: job namespace not readable"
        return 0
    fi

    # HyperShift places the control plane of HostedCluster <ns>/<name> in the
    # namespace <ns>-<name>. The name comes from the object just read out of
    # this job's own namespace, so the control plane namespace is derived from
    # job-owned data rather than discovered.
    local hc_count hc_name
    hc_count="$(jq -r '(.items // []) | length' <<< "${hc_json}" 2>/dev/null)" || hc_count=""
    if [[ "${hc_count}" != "1" ]]; then
        log "WARNING: HCP condition summary skipped; this job's namespace does not hold exactly one HostedCluster"
        condition_summary_status "skipped: ambiguous HostedCluster target"
        return 0
    fi
    hc_name="$(jq -r '.items[0].metadata.name // ""' <<< "${hc_json}" 2>/dev/null)" || hc_name=""
    if [[ -z "${hc_name}" ]]; then
        log "WARNING: HCP condition summary skipped; HostedCluster has no name"
        condition_summary_status "skipped: incomplete HostedCluster target"
        return 0
    fi
    local cp_ns="${hc_ns}-${hc_name}"

    hcp_json="$(mc_get_json hostedcontrolplanes.hypershift.openshift.io -n "${cp_ns}")" || hcp_read="false"
    np_json="$(mc_get_json nodepools.hypershift.openshift.io -n "${hc_ns}")" || np_read="false"
    [[ "${hcp_read}" == "true" ]] || hcp_json='{"items":[]}'
    [[ "${np_read}" == "true" ]] || np_json='{"items":[]}'

    # Turn the newline-separated allowlists into jq lookup sets once.
    local typeset_json reasonset_json
    if ! typeset_json="$(jq -Rn --rawfile l /dev/stdin \
            '($l | split("\n") | map(select(length > 0) | {key: ., value: true}) | from_entries)' \
            <<< "${HCP_CONDITION_TYPE_ALLOWLIST}")" ||
       ! reasonset_json="$(jq -Rn --rawfile l /dev/stdin \
            '($l | split("\n") | map(select(length > 0) | {key: ., value: true}) | from_entries)' \
            <<< "${HCP_CONDITION_REASON_ALLOWLIST}")"; then
        log "WARNING: HCP condition summary skipped; condition allowlists unavailable"
        condition_summary_status "skipped: condition allowlist unavailable"
        return 0
    fi

    if ! jq -n \
        --argjson typeset "${typeset_json}" \
        --argjson reasonset "${reasonset_json}" \
        --argjson hc "${hc_json}" \
        --argjson hcp "${hcp_json}" \
        --argjson np "${np_json}" \
        --arg captured_at "$(date -u +"%Y-%m-%dT%H:%M:%SZ")" \
        --arg job_name "${JOB_NAME:-}" \
        --arg build_id "${BUILD_ID:-}" \
        --arg hcp_read "${hcp_read}" \
        --arg np_read "${np_read}" \
        "${CONDITION_PROJECTION}"'
        {
          schema_version: 1,
          phase: "pre-deprovision",
          captured_at: $captured_at,
          job_name: $job_name,
          build_id: $build_id,
          reads: {
            hosted_cluster: true,
            hosted_control_plane: ($hcp_read == "true"),
            node_pools: ($np_read == "true")
          },
          hosted_clusters: [ ($hc.items // [])[] | { conditions: conditions } ],
          hosted_control_planes: [ ($hcp.items // [])[] | { conditions: conditions } ],
          node_pools: [
            ($np.items // [])
            | sort_by(.metadata.name // "")
            | to_entries[]
            | { index: .key, conditions: (.value | conditions) }
          ]
        }
    ' > "${HCP_CONDITION_DIR}/conditions.json" 2>/dev/null; then
        rm -f "${HCP_CONDITION_DIR}/conditions.json"
        log "WARNING: HCP condition summary skipped; condition projection failed"
        condition_summary_status "skipped: condition projection failed"
        return 0
    fi

    if [[ "${hcp_read}" == "true" && "${np_read}" == "true" ]]; then
        # Says what was read, not what was found: a scoped read can legitimately
        # return no HostedControlPlane or no NodePool. Consumers read the
        # per-collection lengths in conditions.json for that.
        condition_summary_status "complete: all scoped condition reads succeeded"
    else
        condition_summary_status "partial: hosted_control_plane=${hcp_read} node_pools=${np_read}"
    fi
    log "HCP condition summary written to ${HCP_CONDITION_DIR}/conditions.json"
}


capture_api_resources_and_crd() {
    local cluster_role="$1"
    local snapshot_dir="$2"
    mkdir -p "${snapshot_dir}"

    if ! oc whoami --request-timeout=30s &>/dev/null; then
        log "ERROR: ${cluster_role} kubeconfig is not usable (oc whoami failed)"
        return 1
    fi

    local cluster_version=""
    cluster_version="$(oc get clusterversion version -o jsonpath='{.status.desired.version}' --request-timeout=30s 2>/dev/null || true)"
    local mgmt_name="" mgmt_id=""
    if [[ -f "${SHARED_DIR}/mc-cluster-name" ]]; then
        mgmt_name="$(cat "${SHARED_DIR}/mc-cluster-name")"
    fi
    if [[ -f "${SHARED_DIR}/mc-cluster-id" ]]; then
        mgmt_id="$(cat "${SHARED_DIR}/mc-cluster-id")"
    fi

    local snapshot_cluster_id snapshot_openshift_version
    snapshot_cluster_id="${cluster_id}"
    snapshot_openshift_version="${OPENSHIFT_VERSION:-}"
    if [[ "${cluster_role}" == "management" ]]; then
        snapshot_cluster_id="${mgmt_id:-${cluster_id}}"
        if [[ "${cluster_version}" =~ ^([0-9]+\.[0-9]+) ]]; then
            snapshot_openshift_version="${BASH_REMATCH[1]}"
        fi
    fi

    log "Writing API Resources and CRD snapshot role=${cluster_role} topology=${topology} version=${snapshot_openshift_version:-unknown} cluster_id=${snapshot_cluster_id} to ${snapshot_dir}"

    if [[ -n "${tmp_lists}" && -d "${tmp_lists}" ]]; then
        rm -rf "${tmp_lists}"
    fi
    tmp_lists="$(mktemp -d /tmp/rosa-gap-api.XXXXXX)"

    if ! oc get --raw /api --request-timeout=30s > "${tmp_lists}/core-api.json"; then
        log "ERROR: ${cluster_role}: failed to fetch /api"
        return 1
    fi
    if ! oc get --raw /api/v1 --request-timeout=30s > "${tmp_lists}/core-v1.json"; then
        log "ERROR: ${cluster_role}: failed to fetch /api/v1"
        return 1
    fi
    if ! oc get --raw /apis --request-timeout=30s > "${tmp_lists}/api-groups.json"; then
        log "ERROR: ${cluster_role}: failed to fetch /apis"
        return 1
    fi

    jq -c '
      (.resources // [])
      | map(select((.name | contains("/")) | not))
      | map({
          group: "",
          version: "v1",
          kind: .kind,
          name: .name,
          namespaced: .namespaced,
          preferred: true,
          verbs: (.verbs // []),
          categories: (.categories // []),
          shortNames: (.shortNames // [])
        })
    ' "${tmp_lists}/core-v1.json" > "${tmp_lists}/000-core.json"

    local idx=1 group version preferred raw_file
    while IFS=$'\t' read -r group version preferred; do
        [[ -z "${group}" || -z "${version}" ]] && continue
        raw_file="${tmp_lists}/${idx}.raw"
        if ! oc get --raw "/apis/${group}/${version}" --request-timeout=20s > "${raw_file}" 2>/dev/null; then
            log "WARNING: ${cluster_role}: skipping ${group}/${version} (not served)"
            rm -f "${raw_file}"
            continue
        fi
        if ! jq -c --arg g "${group}" --arg pref "${preferred}" '
          (.groupVersion | split("/") | last) as $ver
          | (.resources // [])
          | map(select((.name | contains("/")) | not))
          | map({
              group: $g,
              version: $ver,
              kind: .kind,
              name: .name,
              namespaced: .namespaced,
              preferred: ($ver == $pref),
              verbs: (.verbs // []),
              categories: (.categories // []),
              shortNames: (.shortNames // [])
            })
        ' "${raw_file}" > "${tmp_lists}/${idx}.json"; then
            log "WARNING: ${cluster_role}: failed to parse ${group}/${version}"
            rm -f "${raw_file}" "${tmp_lists}/${idx}.json"
            continue
        fi
        rm -f "${raw_file}"
        idx=$((idx + 1))
    done < <(jq -r '.groups[] | .name as $g | .preferredVersion.version as $p | .versions[] | [$g, .version, $p] | @tsv' "${tmp_lists}/api-groups.json")

    jq -s '{resources: (flatten)}' "${tmp_lists}"/*.json > "${snapshot_dir}/api-resources.json"

    if ! oc get crd -o json --request-timeout=120s \
        | jq '{
            items: [.items[] | {
              name: .metadata.name,
              group: .spec.group,
              scope: .spec.scope,
              names: .spec.names,
              versions: [.spec.versions[] | {
                name: .name,
                served: .served,
                storage: .storage,
                deprecated: (.deprecated // false),
                deprecationWarning: (.deprecationWarning // "")
              }]
            }]
          }' > "${snapshot_dir}/crds.json"; then
        log "ERROR: ${cluster_role}: failed to write CRD snapshot"
        return 1
    fi

    oc get apiservices -o json --request-timeout=60s \
        | jq 'del(.items[].metadata.managedFields)' > "${tmp_lists}/apiservices.json" || true

    jq -n \
        --arg topology "${topology}" \
        --arg cluster_role "${cluster_role}" \
        --arg openshift_version "${snapshot_openshift_version}" \
        --arg channel_group "${CHANNEL_GROUP:-}" \
        --arg cluster_id "${snapshot_cluster_id}" \
        --arg hosted_cluster_id "${cluster_id}" \
        --arg cluster_version "${cluster_version}" \
        --arg management_cluster_name "${mgmt_name}" \
        --arg management_cluster_id "${mgmt_id}" \
        --arg job_name "${JOB_NAME:-}" \
        --arg build_id "${BUILD_ID:-}" \
        --arg captured_at "$(date -u +"%Y-%m-%dT%H:%M:%SZ")" \
        --slurpfile api_resources "${snapshot_dir}/api-resources.json" \
        --slurpfile crds "${snapshot_dir}/crds.json" \
        '{
          topology: $topology,
          cluster_role: $cluster_role,
          openshift_version: $openshift_version,
          channel_group: $channel_group,
          cluster_id: $cluster_id,
          hosted_cluster_id: $hosted_cluster_id,
          cluster_version: $cluster_version,
          management_cluster_name: $management_cluster_name,
          management_cluster_id: $management_cluster_id,
          job_name: $job_name,
          build_id: $build_id,
          captured_at: $captured_at,
          api_resource_count: (($api_resources[0].resources // []) | length),
          crd_count: (($crds[0].items // []) | length)
        }' > "${snapshot_dir}/metadata.json"

    log "API Resources and CRD snapshot complete (${cluster_role}):"
    log "  metadata:     ${snapshot_dir}/metadata.json"
    log "  api-resources:${snapshot_dir}/api-resources.json ($(jq '.api_resource_count' "${snapshot_dir}/metadata.json") resources)"
    log "  crds:         ${snapshot_dir}/crds.json ($(jq '.crd_count' "${snapshot_dir}/metadata.json") CRDs)"
}

primary_role="${topology}"
if [[ "${topology}" == "hcp" ]]; then
    primary_role="hosted"
fi

# Opt-in HCP condition summary. It runs before the hosted/guest kubeconfig is
# resolved so that a missing or unusable guest kubeconfig, which aborts the
# snapshot below, cannot suppress it. It touches no shared state: it reads only
# ${SHARED_DIR}/hs-mc.kubeconfig, passes that kubeconfig per oc call rather than
# exporting KUBECONFIG, and makes no OCM call, so when it is off or on the rest
# of this step behaves identically.
if [[ "${CAPTURE_HCP_CONDITION_SUMMARY:-false}" == "true" && "${topology}" == "hcp" ]]; then
    capture_hcp_condition_summary
fi

resolve_hosted_kubeconfig
capture_api_resources_and_crd "${primary_role}" "${ARTIFACT_DIR}"

# Management-cluster capture is HCP-only. Classic and OSD GCP are
# single-cluster topologies and must keep writing only root ARTIFACT_DIR files.
if [[ "${topology}" == "hcp" ]]; then
    if resolve_management_kubeconfig; then
        if ! capture_api_resources_and_crd "management" "${ARTIFACT_DIR}/management"; then
            log "WARNING: management-cluster API Resources and CRD snapshot failed; hosted snapshot is still available"
        fi
    else
        log "WARNING: management kubeconfig not available; hosted/guest snapshot only"
    fi
fi
