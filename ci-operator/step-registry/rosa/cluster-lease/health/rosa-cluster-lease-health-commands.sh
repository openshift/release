#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

log(){
    echo -e "\033[1m$(date "+%d-%m-%YT%H:%M:%S") " "${*}\033[0m" >&2
}

LEASE_NAMESPACE="${LEASE_NAMESPACE:-rosa-cluster-lease}"
LEASE_HOST_KUBECONFIG="/etc/rosa-cluster-lease-manager/kubeconfig"
OCM_LOGIN_ENV="${OCM_LOGIN_ENV:-staging}"
STALE_LEASE_HOURS="${STALE_LEASE_HOURS:-4}"

if [[ ! -f "${LEASE_HOST_KUBECONFIG}" ]]; then
    log "ERROR: Lease host kubeconfig not found at ${LEASE_HOST_KUBECONFIG}"
    exit 1
fi

lease_oc() {
    oc --kubeconfig="${LEASE_HOST_KUBECONFIG}" "$@"
}

SSO_CLIENT_ID=$(cat "${CLUSTER_PROFILE_DIR}/sso-client-id" 2>/dev/null || true)
SSO_CLIENT_SECRET=$(cat "${CLUSTER_PROFILE_DIR}/sso-client-secret" 2>/dev/null || true)
OCM_TOKEN=$(cat "${CLUSTER_PROFILE_DIR}/ocm-token" 2>/dev/null || true)

if [[ -n "${SSO_CLIENT_ID}" && -n "${SSO_CLIENT_SECRET}" ]]; then
    ocm login --url "${OCM_LOGIN_ENV}" --client-id "${SSO_CLIENT_ID}" --client-secret "${SSO_CLIENT_SECRET}"
elif [[ -n "${OCM_TOKEN}" ]]; then
    ocm login --url "${OCM_LOGIN_ENV}" --token "${OCM_TOKEN}"
else
    log "ERROR: No OCM credentials found in cluster profile"
    exit 1
fi

CURRENT_OCM_ENV="${OCM_LOGIN_ENV}"

ocm_ensure_env() {
    local target_env="$1"
    if [[ "${CURRENT_OCM_ENV}" == "${target_env}" ]]; then
        return 0
    fi
    if [[ -n "${SSO_CLIENT_ID}" && -n "${SSO_CLIENT_SECRET}" ]]; then
        ocm login --url "${target_env}" --client-id "${SSO_CLIENT_ID}" --client-secret "${SSO_CLIENT_SECRET}"
    elif [[ -n "${OCM_TOKEN}" ]]; then
        ocm login --url "${target_env}" --token "${OCM_TOKEN}"
    fi
    CURRENT_OCM_ENV="${target_env}"
}

ALL_CMS=$(lease_oc get configmap -n "${LEASE_NAMESPACE}" -l "rosa-cluster-lease/managed=true" -o json)
TOTAL=$(echo "${ALL_CMS}" | jq '.items | length')

log "Lease health check: ${TOTAL} cluster(s) in inventory"

# Summary counters:
#   HEALTHY       clusters that passed the checks below, plus in-use clusters.
#   PROVISIONING  clusters labelled provisioning, which skip the checks below
#                 and are counted apart from HEALTHY so in-flight capacity is
#                 not reported as usable. This bucket comes from the lease
#                 label alone; the controller, not this script, reconciles that
#                 label against the state OCM reports.
#   UNHEALTHY     clusters that failed a check this run, and are marked error
#                 unless they already were.
#   RECOVERED     stale leases force-released; such a cluster is re-checked
#                 afterwards as available.
# HEALTHY, PROVISIONING and UNHEALTHY partition the inventory; RECOVERED
# overlaps HEALTHY and UNHEALTHY.
HEALTHY=0
PROVISIONING=0
UNHEALTHY=0
RECOVERED=0
NOW_EPOCH=$(date +%s)
STALE_THRESHOLD=$((STALE_LEASE_HOURS * 3600))

REPORT="${ARTIFACT_DIR}/lease-health-report.txt"
echo "Lease Health Report - $(date -u)" > "${REPORT}"
echo "================================" >> "${REPORT}"

# --- Bounded ClusterPackage condition diagnostics ---
# When the ClusterPackage check below flags a cluster, or one of its scans
# aborts so that finding nothing is not an observation, the list response it
# already fetched is projected into one JSON line per cluster. That is so
# whoever reads the run can tell *why* a package was flagged, or that the
# check could not see straight, without re-fetching anything.
#
# The artifact is published, and the list response is untrusted input, so no
# identifier it carries is ever copied into the artifact. Every identifier
# emitted is a literal from a closed vocabulary defined below, or the
# categorical fallback for a value outside it. Filtering characters and
# clipping length would not be enough: a private DNS name survives both
# unchanged, and so does a leaked token. Matching against a vocabulary makes
# that leak structurally impossible rather than merely unlikely.
#
# The one input value passed through as itself is a condition's transition
# time, and only after it is checked against the exact RFC3339 UTC format,
# which admits nothing but digits in fixed positions.
#
# The caps bound the artifact only. Nothing here feeds a health decision, so
# a truncated or skipped record never changes which clusters are marked error.
CP_DIAG_ARTIFACT="lease-clusterpackage-conditions.jsonl"
CP_DIAG_MAX_PACKAGES=20          # flagged packages recorded per cluster
CP_DIAG_MAX_CONDITIONS=8         # conditions recorded per package
CP_DIAG_MAX_INPUT_CHARS=1000000  # list response size past which it is not projected
CP_DIAG_MAX_RECORD_CHARS=65536   # record size past which it is not written

# The managed operator ClusterPackages this step knows by name. It is both the
# default expected set and the vocabulary the artifact may name a package by,
# so the two cannot drift apart.
CP_KNOWN_PACKAGES="configure-alertmanager-operator managed-node-metadata-operator managed-upgrade-operator ocm-agent-operator osd-metrics-exporter rbac-permissions-operator route-monitor-operator splunk-forwarder-operator"

# Strict projection. It reads items[].metadata.name and, of each condition,
# only type, status, reason and lastTransitionTime. The first three and the
# package name are reported by vocabulary match, never verbatim; the
# transition time is the single field reproduced as read, and only when it
# matches the format check below. Condition messages, labels, annotations,
# specs, images, the lease name and the OCM cluster ID are never read.
#
# The condition vocabularies are grounded in public upstream source,
# github.com/package-operator/package-operator at main:
#   types   apis/core/v1alpha1/commonpackage_types.go (PackageAvailable,
#           PackageProgressing, PackageUnpacked, PackageInvalid, PackagePaused)
#   statuses  metav1.ConditionTrue/False/Unknown
#   reasons   internal/controllers/packages/unpack_reconciler.go,
#           internal/controllers/objectdeployments/objectset_reconciler.go,
#           internal/controllers/objectsets/*, internal/controllers/
#           objectsetphases/*, internal/controllers/objectdeployments/*,
#           internal/controllers/objecttemplate/template_reconciler.go,
#           internal/controllers/phase_reconciler.go, internal/packages/
#           internal/packagedeploy/deployer.go, internal/controllers/
#           hostedclusterpackages/hostedclusterpackage_controller.go
# Extend a list here, in public source, to report a new value by name.
read -r -d '' CP_DIAG_JQ <<'JQ' || true
def get($key): ((objects | .[$key]) // null);

# The one value that stands for "a string the vocabulary does not contain".
# "?" cannot occur in a Kubernetes object name or in a condition type, status
# or reason, so it can never be confused with a value read from the cluster.
def unrecognized: "?unrecognized";

def names: [splits("[ \t\r\n]+")] | map(select(length > 0));
# The vocabulary is this step's own public list and nothing widens it. The
# flagged-package names reaching the projection come from two places: the
# untrusted workload cluster's list response, and the expected set, which is
# read from the lease host. Only the first is hostile, but both are matched,
# so the artifact's contents stay grounded in public source whatever either
# side supplies. An operator who overrides expected-clusterpackages with a
# package not listed here therefore sees it reported as the fallback.
def known_packages: ($known_packages_raw | names);
def known_types: ["Available", "Invalid", "Paused", "Progressing", "Unpacked"];
def known_statuses: ["False", "True", "Unknown"];
def known_reasons: [
  "AllPackagesProgressed", "AlreadyUnpacked", "ArchivalInProgress", "Archived",
  "AtLeastOnePackagePaused", "Available", "CollisionDetected",
  "ConstraintsFailed", "EnoughPackagesAvailable", "Idle", "ImagePullBackOff",
  "InTransition", "LatestRevisionPendingSuccess", "LoadError",
  "NoPackagePaused", "NotAllPackagesProgressed", "NotEnoughPackagesAvailable",
  "ObjectSetUnready", "PartiallyPaused", "Paused", "PreflightError",
  "ProbeFailure", "Progressing", "RolloutSuccess", "SourceError",
  "TemplateError", "UnpackSuccess"
];

# null when the field is absent or not a string, the matched literal when the
# vocabulary contains it, and the fallback otherwise. The input value itself
# is never part of the result.
def allow($vocabulary): . as $value
  | if ($value | type) != "string" then null
    elif ($vocabulary | index($value)) != null then $value
    else unrecognized
    end;

# A transition time is evidence rather than an identifier, so it is kept, but
# only when it is exactly an RFC3339 UTC instant with a bounded fraction. Any
# other string, including one that merely starts like a timestamp, is dropped.
def safe_timestamp:
  if (type == "string")
     and test("\\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]{1,9})?Z\\z")
  then . else null
  end;

def conditions_of: [get("status") | get("conditions") | arrays | .[] | objects];
def available_of: [conditions_of[] | select(get("type") == "Available")] | first;
def packages_by_name:
  reduce (get("items") | arrays | .[] | objects) as $package ({};
    ($package | get("metadata") | get("name")) as $name
    | if ($name | type) == "string" then . + {($name): $package} else . end);

# inListResponse=false means no conditions were read for this package, either
# because the list response did not contain it or because the response was not
# projected at all (see .projection). It never means "present with no
# conditions": that is inListResponse=true with conditionsTotal=0.
def package_record($by_name):
  . as $name
  | ($by_name | get($name)) as $package
  | ($package | conditions_of) as $conditions
  | ($package | available_of) as $available
  | {
      name: ($name | allow(known_packages)),
      inListResponse: ($package != null),
      availablePresent: ($available != null),
      availableStatus: ($available | get("status") | allow(known_statuses)),
      conditionsTotal: ($conditions | length),
      conditions: [$conditions[] | {
          type: (get("type") | allow(known_types)),
          status: (get("status") | allow(known_statuses)),
          reason: (get("reason") | allow(known_reasons)),
          lastTransitionTime: (get("lastTransitionTime") | safe_timestamp)
        }][0:$max_conditions]
    };

packages_by_name as $by_name
| ($degraded | names) as $degraded_names
| ($missing | names) as $missing_names
| [$degraded_names[0:$max_packages][] | package_record($by_name)] as $degraded_records
| [$missing_names[0:$max_packages][] | allow(known_packages)] as $missing_records
| {
    leaseIndex: $lease_index,
    detectedAt: ($detected_at | safe_timestamp),
    projection: $projection,
    caps: {
      packages: $max_packages,
      conditionsPerPackage: $max_conditions,
      inputChars: $max_input_chars,
      recordChars: $max_record_chars
    },
    degraded: {
      total: ($degraded_names | length),
      recorded: ($degraded_records | length),
      scanComplete: $degraded_complete,
      packages: $degraded_records
    },
    missing: {
      total: ($missing_names | length),
      recorded: ($missing_records | length),
      scanComplete: $missing_complete,
      packages: $missing_records
    }
  }
JQ

# record_cp_diagnostics <lease-index> <clusterpackage-list-json> <degraded-names>
#                       <missing-names> <degraded-scan-complete> <name-scan-complete>
# Appends one record for the lease at that position in the inventory, and
# returns non-zero without writing when anything is unavailable or out of
# bounds, so every caller stays best-effort. The lease is identified by its
# position rather than by name: the report lists the inventory in the same
# order, which is enough to join the two without naming anything.
record_cp_diagnostics() {
    local lease_index="$1" cp_json="$2" degraded_names="$3"
    local missing_names="$4" degraded_complete="$5" missing_complete="$6"
    local projection="list" record=""

    [[ -n "${ARTIFACT_DIR:-}" ]] || return 1
    if [[ "${#cp_json}" -gt "${CP_DIAG_MAX_INPUT_CHARS}" ]]; then
        # Keep the projection cheap and bounded. The flagged names are still
        # recorded; .projection tells the reader why they carry no conditions.
        projection="skipped-oversized"
        cp_json='{"items":[]}'
    fi

    record=$(printf '%s' "${cp_json}" | jq -c \
        --argjson lease_index "${lease_index}" \
        --arg detected_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        --arg degraded "${degraded_names}" \
        --arg missing "${missing_names}" \
        --arg known_packages_raw "${CP_KNOWN_PACKAGES}" \
        --arg projection "${projection}" \
        --argjson degraded_complete "${degraded_complete}" \
        --argjson missing_complete "${missing_complete}" \
        --argjson max_packages "${CP_DIAG_MAX_PACKAGES}" \
        --argjson max_conditions "${CP_DIAG_MAX_CONDITIONS}" \
        --argjson max_input_chars "${CP_DIAG_MAX_INPUT_CHARS}" \
        --argjson max_record_chars "${CP_DIAG_MAX_RECORD_CHARS}" \
        "${CP_DIAG_JQ}" 2>/dev/null) || return 1
    [[ -n "${record}" && "${#record}" -le "${CP_DIAG_MAX_RECORD_CHARS}" ]] || return 1

    # stderr is redirected before the append, so a failing redirection is
    # reported by the return status rather than onto the step's log.
    printf '%s\n' "${record}" 2>/dev/null >> "${ARTIFACT_DIR}/${CP_DIAG_ARTIFACT}" || return 1
}
# --- End bounded ClusterPackage condition diagnostics ---

for i in $(seq 0 $((TOTAL - 1))); do
    CM=$(echo "${ALL_CMS}" | jq ".items[${i}]")
    CM_NAME=$(echo "${CM}" | jq -r '.metadata.name')
    CLUSTER_ID=$(echo "${CM}" | jq -r '.data["cluster-id"]')
    STATUS=$(echo "${CM}" | jq -r '.metadata.labels["rosa-cluster-lease/status"]')
    HOLDER=$(echo "${CM}" | jq -r '.metadata.annotations["rosa-cluster-lease/holder"] // ""')
    ACQUIRED_AT=$(echo "${CM}" | jq -r '.metadata.annotations["rosa-cluster-lease/acquired-at"] // ""')

    echo "" >> "${REPORT}"
    echo "Cluster: ${CM_NAME} (${CLUSTER_ID})" >> "${REPORT}"
    echo "  Status: ${STATUS}" >> "${REPORT}"

    if [[ "${STATUS}" == "in-use" && -n "${ACQUIRED_AT}" ]]; then
        ACQUIRED_EPOCH=$(date -d "${ACQUIRED_AT}" +%s 2>/dev/null || date -j -f "%Y-%m-%dT%H:%M:%SZ" "${ACQUIRED_AT}" +%s 2>/dev/null || echo "0")
        LEASE_AGE=$(( NOW_EPOCH - ACQUIRED_EPOCH ))

        if [[ ${LEASE_AGE} -gt ${STALE_THRESHOLD} ]]; then
            LEASE_HOURS=$(( LEASE_AGE / 3600 ))
            log "STALE LEASE: ${CM_NAME} held by ${HOLDER} for ${LEASE_HOURS}h (threshold: ${STALE_LEASE_HOURS}h)"
            echo "  STALE LEASE: held by ${HOLDER} for ${LEASE_HOURS}h" >> "${REPORT}"

            RELEASED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
            if lease_oc patch configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}" --type merge -p '{
                "metadata": {
                    "labels": { "rosa-cluster-lease/status": "available" },
                    "annotations": {
                        "rosa-cluster-lease/holder": "",
                        "rosa-cluster-lease/build-id": "",
                        "rosa-cluster-lease/released-at": "'"${RELEASED_AT}"'",
                        "rosa-cluster-lease/recovered-by": "health-check"
                    }
                }
            }'; then
                log "Recovered stale lease on ${CM_NAME}"
                echo "  RECOVERED: lease force-released" >> "${REPORT}"
                RECOVERED=$((RECOVERED + 1))
                STATUS="available"
            fi
        else
            log "${CM_NAME}: in-use by ${HOLDER} (${LEASE_AGE}s ago, within threshold)"
            echo "  Holder: ${HOLDER} (${LEASE_AGE}s ago)" >> "${REPORT}"
            HEALTHY=$((HEALTHY + 1))
            continue
        fi
    fi

    if [[ "${STATUS}" == "in-use" ]]; then
        HEALTHY=$((HEALTHY + 1))
        continue
    fi

    # Skip health checks for provisioning clusters
    if [[ "${STATUS}" == "provisioning" ]]; then
        PROVISIONING=$((PROVISIONING + 1))
        echo "  Provisioning (skipped)" >> "${REPORT}"
        continue
    fi

    CLUSTER_OCM_ENV=$(echo "${CM}" | jq -r '.data["ocm-env"] // "staging"')
    ocm_ensure_env "${CLUSTER_OCM_ENV}"

    OCM_STATUS=$(ocm get /api/clusters_mgmt/v1/clusters/"${CLUSTER_ID}" 2>/dev/null | jq -r '.status.state // "unknown"' 2>/dev/null || echo "unreachable")
    echo "  OCM status: ${OCM_STATUS}" >> "${REPORT}"

    if [[ "${OCM_STATUS}" != "ready" ]]; then
        log "UNHEALTHY: ${CM_NAME} OCM status is ${OCM_STATUS}"

        if [[ "${STATUS}" != "error" ]]; then
            lease_oc patch configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}" --type merge -p '{
                "metadata": {
                    "labels": { "rosa-cluster-lease/status": "error" },
                    "annotations": { "rosa-cluster-lease/error-reason": "OCM status: '"${OCM_STATUS}"'", "rosa-cluster-lease/error-at": "'"$(date -u +%Y-%m-%dT%H:%M:%SZ)"'" }
                }
            }' || true
        fi
        UNHEALTHY=$((UNHEALTHY + 1))
        continue
    fi

    # --- ClusterPackage health check ---
    # Fetch a cluster-admin kubeconfig from OCM to inspect in-cluster state.
    # If the kubeconfig fetch fails (transient OCM issue, cluster not yet
    # accessible), skip the CP check — do NOT mark the cluster as error.
    CLUSTER_KUBECONFIG=$(mktemp)
    CP_CHECK_SKIPPED=""
    RBAC_RESULT=""
    RBAC_REASON=""
    RBAC_EXIT=0
    if ! ocm get "/api/clusters_mgmt/v1/clusters/${CLUSTER_ID}/credentials" 2>/dev/null | jq -r '.kubeconfig // empty | select(length > 0)' > "${CLUSTER_KUBECONFIG}" 2>/dev/null || [[ ! -s "${CLUSTER_KUBECONFIG}" ]]; then
        log "WARNING: ${CM_NAME} could not fetch cluster kubeconfig from OCM, skipping ClusterPackage check"
        CP_CHECK_SKIPPED="true"
    fi

    if [[ -z "${CP_CHECK_SKIPPED}" ]]; then
        # Determine the expected ClusterPackage set from the lease config
        CLUSTER_TYPE=$(echo "${CM}" | jq -r '.data["cluster-type"] // "classic-sts"')
        EXPECTED_CPS=$(lease_oc get configmap rosa-cluster-lease-config -n "${LEASE_NAMESPACE}" -o jsonpath="{.data['expected-clusterpackages-${CLUSTER_TYPE}']}" 2>/dev/null || true)
        if [[ -z "${EXPECTED_CPS}" ]]; then
            EXPECTED_CPS=$(lease_oc get configmap rosa-cluster-lease-config -n "${LEASE_NAMESPACE}" -o jsonpath='{.data.expected-clusterpackages}' 2>/dev/null || true)
        fi
        if [[ -z "${EXPECTED_CPS}" ]]; then
            # Default: the 8 managed operator ClusterPackages
            EXPECTED_CPS="${CP_KNOWN_PACKAGES}"
        fi

        # Get actual ClusterPackages with the managed label from the cluster
        ACTUAL_CP_JSON=""
        ACTUAL_CP_JSON=$(oc --kubeconfig="${CLUSTER_KUBECONFIG}" get clusterpackage -l "hive.openshift.io/managed=true" --request-timeout=15s -o json 2>/dev/null) || true

        if [[ -n "${ACTUAL_CP_JSON}" ]]; then
            # Check for missing CPs (expected but not present)
            # A malformed item aborts a jq scan part-way, leaving a short list
            # that reads exactly like a clean one: present packages then look
            # missing, and degraded packages go unseen. Record whether each
            # scan ran to the end. The recovery policy is unchanged — whatever
            # names came out still drive the decision below.
            CP_NAME_SCAN_COMPLETE=true
            ACTUAL_CP_NAMES=$(echo "${ACTUAL_CP_JSON}" | jq -r '.items[].metadata.name' 2>/dev/null | sort) || CP_NAME_SCAN_COMPLETE=false
            CP_ISSUES=""
            MISSING_CPS=""
            for expected_cp in ${EXPECTED_CPS}; do
                if ! echo "${ACTUAL_CP_NAMES}" | grep -qx "${expected_cp}"; then
                    CP_ISSUES="${CP_ISSUES}missing:${expected_cp} "
                    MISSING_CPS="${MISSING_CPS}${expected_cp} "
                fi
            done

            # Check for degraded CPs (present but Available != True)
            CP_DEGRADED_SCAN_COMPLETE=true
            DEGRADED_CPS=$(echo "${ACTUAL_CP_JSON}" | jq -r '
                .items[] |
                select(any(.status.conditions[]?;
                    .type == "Available" and .status == "True") | not) |
                .metadata.name' 2>/dev/null) || CP_DEGRADED_SCAN_COMPLETE=false
            for degraded_cp in ${DEGRADED_CPS}; do
                CP_ISSUES="${CP_ISSUES}degraded:${degraded_cp} "
            done

            CP_SCANS_COMPLETE=true
            if [[ "${CP_DEGRADED_SCAN_COMPLETE}" != true || "${CP_NAME_SCAN_COMPLETE}" != true ]]; then
                # No issues found is not the same as no issues present when a
                # scan aborted, so say so instead of letting the run read
                # clean. Reporting only; the status is left exactly as found.
                CP_SCANS_COMPLETE=false
                log "WARNING: leaseIndex ${i} ClusterPackage scan incomplete, issues may be unreported"
                echo "  ClusterPackage scan incomplete: issues may be unreported" >> "${REPORT}"
            fi

            if [[ -n "${CP_ISSUES}" ]]; then
                CP_ISSUES="${CP_ISSUES% }"
                log "UNHEALTHY: ${CM_NAME} ClusterPackage issues: ${CP_ISSUES}"
                echo "  ClusterPackage issues: ${CP_ISSUES}" >> "${REPORT}"
            fi

            # Record what the check saw, from the list response already in
            # hand, whenever it has something to say. Guarded so a diagnostics
            # failure cannot affect the status patch below.
            if [[ -n "${CP_ISSUES}" || "${CP_SCANS_COMPLETE}" != true ]]; then
                # The record names no lease, so the report carries the index
                # that joins this cluster's section to its record.
                if record_cp_diagnostics "${i}" "${ACTUAL_CP_JSON}" "${DEGRADED_CPS}" \
                    "${MISSING_CPS}" "${CP_DEGRADED_SCAN_COMPLETE}" "${CP_NAME_SCAN_COMPLETE}"; then
                    echo "  ClusterPackage conditions: ${CP_DIAG_ARTIFACT} (leaseIndex ${i})" >> "${REPORT}"
                else
                    log "WARNING: leaseIndex ${i} ClusterPackage conditions not recorded"
                    echo "  ClusterPackage conditions: not recorded" >> "${REPORT}"
                fi
            fi

            if [[ -n "${CP_ISSUES}" ]]; then
                if [[ "${STATUS}" != "error" ]]; then
                    lease_oc patch configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}" --type merge -p '{
                        "metadata": {
                            "labels": { "rosa-cluster-lease/status": "error" },
                            "annotations": { "rosa-cluster-lease/error-reason": "ClusterPackage: '"${CP_ISSUES}"'", "rosa-cluster-lease/error-at": "'"$(date -u +%Y-%m-%dT%H:%M:%SZ)"'" }
                        }
                    }' || true
                fi
                rm -f "${CLUSTER_KUBECONFIG}"
                UNHEALTHY=$((UNHEALTHY + 1))
                continue
            fi
        else
            log "WARNING: ${CM_NAME} could not list ClusterPackages, skipping CP check"
        fi
    fi
    # --- End ClusterPackage health check ---

    # --- dedicated-admins RBAC verification ---
    # Only leases already in error are gated here. A lease lands in error when
    # the controller observes dedicated-admins losing their permissions, and
    # neither OCM readiness nor ClusterPackage availability reports that those
    # permissions came back — so clearing the error on those two signals alone
    # hands the cluster to a job that cannot use it. Require a live, explicitly
    # affirmative probe before recovering, and fail closed on every other
    # outcome (kubeconfig unavailable, probe failed, denied, inconclusive) by
    # keeping the error status, its annotations, and a reason in the report.
    if [[ "${STATUS}" == "error" ]]; then
        if [[ -n "${CP_CHECK_SKIPPED}" ]]; then
            RBAC_REASON="cluster kubeconfig unavailable, probe skipped"
        else
            RBAC_RESULT=$(oc auth can-i create configmaps \
                --as=dedicated-admin-check --as-group=dedicated-admins \
                -n dedicated-admin --request-timeout=30s \
                --kubeconfig="${CLUSTER_KUBECONFIG}" 2>/dev/null) || RBAC_EXIT=$?
            # oc auth can-i exits non-zero when the answer is "no", so a denial
            # has to be recognised by its output before the exit status is
            # considered, the same way the lease controller classifies this
            # probe. Never interpolate that output into the log or the report:
            # only the fixed reasons below are safe to attribute to the cluster.
            if [[ "${RBAC_RESULT}" == "no" ]]; then
                RBAC_REASON="probe denied"
            elif [[ "${RBAC_EXIT}" -ne 0 ]]; then
                RBAC_REASON="probe failed"
            elif [[ "${RBAC_RESULT}" != "yes" ]]; then
                RBAC_REASON="probe inconclusive"
            fi
        fi
        if [[ -n "${RBAC_REASON}" ]]; then
            log "UNHEALTHY: ${CM_NAME} dedicated-admins RBAC not verified (${RBAC_REASON}), retaining error status"
            echo "  RBAC: dedicated-admins permissions not verified: ${RBAC_REASON} (error retained)" >> "${REPORT}"
            rm -f "${CLUSTER_KUBECONFIG}"
            UNHEALTHY=$((UNHEALTHY + 1))
            continue
        fi
    fi
    # --- End dedicated-admins RBAC verification ---
    rm -f "${CLUSTER_KUBECONFIG}"

    if [[ "${STATUS}" == "error" ]]; then
        log "RESTORED: ${CM_NAME} is healthy again, setting to available"
        lease_oc patch configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}" --type merge -p '{
            "metadata": {
                "labels": { "rosa-cluster-lease/status": "available" },
                "annotations": { "rosa-cluster-lease/error-reason": "", "rosa-cluster-lease/error-at": "" }
            }
        }' || true
        echo "  RESTORED to available" >> "${REPORT}"
    fi

    HEALTHY=$((HEALTHY + 1))
done

echo "" >> "${REPORT}"
echo "Summary: ${HEALTHY} healthy, ${PROVISIONING} provisioning, ${UNHEALTHY} unhealthy, ${RECOVERED} recovered" >> "${REPORT}"

log "Lease health check complete: ${HEALTHY} healthy, ${PROVISIONING} provisioning, ${UNHEALTHY} unhealthy, ${RECOVERED} stale leases recovered"
cat "${REPORT}"
