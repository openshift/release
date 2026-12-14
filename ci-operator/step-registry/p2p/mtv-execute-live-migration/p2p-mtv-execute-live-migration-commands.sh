#!/bin/bash
#
# Execute MTV cross-cluster live migration (CCLM) forward leg: spoke-1 → spoke-2.
#
# Direction and plan names are controlled entirely by env vars set in the ref.yaml:
#   MTV__SOURCE_PROVIDER=spoke-1, MTV__DESTINATION_PROVIDER=spoke-2
#   MTV__SOURCE_SPOKE_INDEX=1, MTV__DEST__SPOKE_INDEX=2
#
# Logic is identical to p2p-mtv-execute-live-migration-return-commands.sh;
# direction is controlled entirely by env vars set in the ref.yaml.
#
set -euxo pipefail; shopt -s inherit_errexit

eval "$(
    typeset -a _fURL=()
    type -t wget 1>/dev/null && _fURL=(wget -nv -O-) || _fURL=(curl -fsSL)
    "${_fURL[@]}" https://raw.githubusercontent.com/RedHatQE/OpenShift-LP-QE--Tools/refs/heads/main/libs/bash/common/EnsureReqs.sh
)"; EnsureReqs jq

if [[ -n "${SHARED_DIR}" && -s "${SHARED_DIR}/proxy-conf.sh" ]]; then
    # Disable xtrace: proxy-conf.sh may set HTTP_PROXY with embedded credentials.
    typeset _wasTracing=''
    [[ $- == *x* ]] && _wasTracing=true || _wasTracing=false
    set +x
    # shellcheck disable=SC1090
    source "${SHARED_DIR}/proxy-conf.sh"
    [[ "${_wasTracing}" == "true" ]] && set -x
fi

[[ -n "${KUBECONFIG}" ]]
[[ -r "${KUBECONFIG}" ]]

typeset -i migrationPollInterval="${MTV__MIGRATION_POLL_INTERVAL_SECONDS}"
typeset -i sourceSpokeIndex="${MTV__SOURCE_SPOKE_INDEX}"
typeset -i destSpokeIndex="${MTV__DEST__SPOKE_INDEX}"
typeset -i syncStuckMinutes="${MTV__SYNC_STUCK_MINUTES}"
typeset -i syncPhaseStartedAt=0
typeset -i vmCount="${MTV__TEST_VM_COUNT}"
typeset cclmDebugMode="${P2P__CCLM__DEBUG_MODE}"
typeset vmSshVerify="${MTV__VM_SSH_VERIFY}"
# Suffix applied to all artifact names (status file, diag dir, JUnit XML, JUnit suite name).
# Empty string for the forward leg; "-return" for the return leg.
typeset migrationSuffix="${MTV__MIGRATION_SUFFIX}"
# When true, clean up stale VM/DV/PVC on the destination before Plan creation.
# Required for the return leg (destination may still hold the pre-forward-migration VM).
typeset cleanupDestBeforeMigration="${MTV__CLEANUP_DEST_BEFORE_MIGRATION}"

(( vmCount >= 1 )) \
    || { printf 'ERROR: MTV__TEST_VM_COUNT must be a positive integer (got: %s)\n' "${MTV__TEST_VM_COUNT}" >&2; false; }

# Temp file accumulating tab-separated JUnit records (PASS/FAIL/WARN\tname\telapsed\t[msg]).
typeset -r junitFile="${TMPDIR:-/tmp}/cclm${migrationSuffix}-junit-$$.tsv"

typeset sourceKubeconfig="${MTV__SOURCE_SPOKE_KUBECONFIG}"
typeset destKubeconfig="${MTV__DEST__SPOKE_KUBECONFIG}"
typeset targetNs="${MTV__TEST_VM_TARGET_NAMESPACE}"
typeset diagDir=""
typeset sourceProvider="${MTV__SOURCE_PROVIDER}"
typeset destinationProvider="${MTV__DESTINATION_PROVIDER}"

# RedactOutput — mask URLs, IPv4 addresses, AWS node hostnames (ip-A-B-C-D.*), and
# remaining dotted hostnames (api.cluster.example) in oc/ssh error text and artifacts.
# Bare hostnames must be last: URL/IP substitutions run first so they are not
# double-matched. Example: "lookup api.ci.l2s4.p1.openshiftapps.com on 172.30.0.10:53"
# becomes "lookup <REDACTED-HOST> on <REDACTED-IP>:53".
function RedactOutput () {
    sed -E -e 's#https?://[^[:space:]]+#<REDACTED-URL>#g' \
        -e 's#ip-[0-9]+-[0-9]+-[0-9]+-[0-9]+[.a-z0-9-]*#<REDACTED-NODE>#g' \
        -e 's#[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+#<REDACTED-IP>#g' \
        -e 's#([a-z0-9]([a-z0-9-]*[a-z0-9])?\.){2,}[a-z]+#<REDACTED-HOST>#g'
}

# OcWithRedactedStderr — run a command with stdout unchanged and stderr passed through
# RedactOutput. Always uses /tmp (never TMPDIR/ARTIFACT_DIR) so unredacted oc errors
# cannot be collected as CI artifacts. xtrace is disabled so kubeconfig paths and
# command lines are not logged. A temp file is used instead of 2> >(RedactOutput >&2)
# because process substitution races under command substitution ($(...)).
function OcWithRedactedStderr () {
    typeset _wasTracing=''
    [[ $- == *x* ]] && _wasTracing=true || _wasTracing=false
    set +x

    typeset _errFile
    _errFile="$(mktemp /tmp/oc-stderr.XXXXXX)"
    typeset -i _rc=0
    "$@" 2>"${_errFile}" || _rc=$?
    if [[ -s "${_errFile}" ]]; then
        RedactOutput < "${_errFile}" >&2 || true
    fi
    rm -f "${_errFile}"

    if [[ "${_wasTracing}" == "true" ]]; then
        set -x
    fi
    return "${_rc}"
}

# VmName — return the VM name for a 1-based index.
# When vmCount=1 returns MTV__TEST_VM_NAME unchanged (backward compat).
function VmName () {
    typeset -i idx="${1:?}"; (($#)) && shift
    if (( vmCount == 1 )); then
        printf '%s' "${MTV__TEST_VM_NAME}"
    else
        printf '%s-%d' "${P2P__HS__SPOKE_VM_PREFIX:-test-vm}" "${idx}"
    fi
    true
}

# HubOc — run oc against the ACM hub.
function HubOc () {
    oc --kubeconfig="${KUBECONFIG}" "$@"
}

# planKubeconfig — identity used for Plan/Migration create under the ACM MTV Plan
# admission webhook. Installer kubeconfig is usually system:admin (client-cert /
# system:masters + credential-id extras); Constrained Impersonation then makes the
# webhook's UserPermission check fail. Prefer an OAuth-style identity (kube:admin).
typeset planKubeconfig="${MTV__PLAN_KUBECONFIG:-${KUBECONFIG}}"

# PlanHubOc — hub oc as the Plan-admission identity (may differ from HubOc).
function PlanHubOc () {
    oc --kubeconfig="${planKubeconfig}" "$@"
}

# SourceOc — run oc against the source spoke.
function SourceOc () {
    oc --kubeconfig="${sourceKubeconfig}" "$@"
}

# DestOc — run oc against the destination spoke.
function DestOc () {
    oc --kubeconfig="${destKubeconfig}" "$@"
}

# EnsureMtvPlanWebhookImpersonationRbac — ACM mtv-integrations-manager must be able to
# impersonate-on UserPermission GETs under Constrained Impersonation (k8s >= 1.36).
# Without these verbs every Plan create fails with "Authorization check for cluster access failed".
function EnsureMtvPlanWebhookImpersonationRbac () {
    typeset roleName="${MTV__INTEGRATIONS_MANAGER_CLUSTERROLE:-mtv-integrations-manager-role}"
    typeset rulesJson haveImpersonateOn

    rulesJson="$(HubOc get "clusterrole/${roleName}" -o json)"
    haveImpersonateOn="$(jq -r '
        [.rules[]?
         | select((.apiGroups // []) | index("clusterview.open-cluster-management.io"))
         | select((.resources // []) | index("userpermissions"))
         | .verbs[]?]
        | any(startswith("impersonate-on:"))
        ' <<<"${rulesJson}")"
    if [[ "${haveImpersonateOn}" == "true" ]]; then
        return 0
    fi

    : "Patching ${roleName} with Constrained Impersonation verbs for UserPermission GETs"
    HubOc patch "clusterrole/${roleName}" --type=json -p='[
      {
        "op": "add",
        "path": "/rules/-",
        "value": {
          "apiGroups": ["clusterview.open-cluster-management.io"],
          "resources": ["userpermissions", "kubevirtprojects", "managedclusters"],
          "verbs": [
            "impersonate-on:user-info:get",
            "impersonate-on:user-info:list",
            "impersonate-on:user-info:watch"
          ]
        }
      },
      {
        "op": "add",
        "path": "/rules/-",
        "value": {
          "apiGroups": ["authentication.k8s.io"],
          "resources": ["userextras/scopes.authorization.openshift.io"],
          "verbs": ["impersonate"]
        }
      }
    ]'
    true
}

# EnsureSupportedPlanIdentity — switch Plan/Migration create off system:admin when needed.
# Uses SHARED_DIR/kubeadmin-password + hub API to mint an OAuth kube:admin kubeconfig
# (no credential-id / not in system:masters). Idempotent: reuses SHARED_DIR file when present.
function EnsureSupportedPlanIdentity () {
    typeset whoami apiUrl passwordFile oauthKc

    if [[ -n "${MTV__PLAN_KUBECONFIG}" && -r "${MTV__PLAN_KUBECONFIG}" ]]; then
        planKubeconfig="${MTV__PLAN_KUBECONFIG}"
        whoami="$(PlanHubOc whoami)"
        : "Using MTV__PLAN_KUBECONFIG identity ${whoami}"
        [[ "${whoami}" != "system:admin" ]] || {
            printf 'ERROR: MTV__PLAN_KUBECONFIG is still system:admin; Plan webhook will deny\n' >&2
            return 1
        }
        return 0
    fi

    whoami="$(HubOc whoami)"
    if [[ "${whoami}" != "system:admin" ]]; then
        planKubeconfig="${KUBECONFIG}"
        : "Hub KUBECONFIG identity ${whoami} is usable for Plan create"
        return 0
    fi

    [[ "${MTV__PLAN_USE_KUBEADMIN_OAUTH}" == "true" ]] || {
        printf 'ERROR: hub identity is system:admin and MTV__PLAN_USE_KUBEADMIN_OAUTH!=true; ' >&2
        printf 'ACM MTV Plan webhook cannot authorize installer kubeconfig under Constrained Impersonation\n' >&2
        return 1
    }

    [[ -n "${SHARED_DIR}" ]]
    passwordFile="${SHARED_DIR}/kubeadmin-password"
    [[ -s "${passwordFile}" ]] || {
        printf 'ERROR: %s missing; cannot mint kube:admin OAuth kubeconfig for Plan create\n' \
            "${passwordFile}" >&2
        return 1
    }

    oauthKc="${SHARED_DIR}/kubeconfig-kubeadmin-oauth"
    apiUrl="$(HubOc config view --minify -o jsonpath='{.clusters[0].cluster.server}')"
    [[ -n "${apiUrl}" ]]

    if [[ -s "${oauthKc}" ]]; then
        whoami="$(OcWithRedactedStderr oc --kubeconfig="${oauthKc}" whoami || true)"
        if [[ "${whoami}" == "kube:admin" ]]; then
            planKubeconfig="${oauthKc}"
            : "Reusing ${oauthKc} as Plan identity kube:admin"
            return 0
        fi
    fi

    : "Minting OAuth kube:admin kubeconfig for Plan admission (${oauthKc})"
    # Disable xtrace while password is on the command line.
    typeset _wasTracing=''
    [[ $- == *x* ]] && _wasTracing=true || _wasTracing=false
    set +x
    # Local hubs often use installer-signed APIs; CI shared kubeconfigs may already trust CA.
    if ! KUBECONFIG="${oauthKc}" oc login "${apiUrl}" -u kubeadmin -p "$(tr -d '[:space:]' < "${passwordFile}")" \
            --insecure-skip-tls-verify=true </dev/null; then
        [[ "${_wasTracing}" == "true" ]] && set -x
        printf 'ERROR: oc login as kubeadmin failed for Plan identity\n' >&2
        return 1
    fi
    [[ "${_wasTracing}" == "true" ]] && set -x

    whoami="$(oc --kubeconfig="${oauthKc}" whoami)"
    [[ "${whoami}" == "kube:admin" ]] || {
        printf 'ERROR: expected kube:admin after oauth login, got %s\n' "${whoami}" >&2
        return 1
    }
    planKubeconfig="${oauthKc}"
    true
}

# BuildPlanJson — Plan CR JSON for name $1 (same shape as ApplyPlan).
function BuildPlanJson () {
    typeset planName="${1:?}"
    typeset -i i
    typeset vmsJson="[]"

    for (( i = 1; i <= vmCount; i++ )); do
        vmsJson="$(jq -cn \
            --argjson vms "${vmsJson}" \
            --arg name "$(VmName "${i}")" \
            --arg ns "${MTV__TEST_VM_NAMESPACE}" \
            '$vms + [{"name": $name, "namespace": $ns}]')"
    done

    jq -cn \
        --arg planName "${planName}" \
        --arg ns "${MTV__PROVIDER_NAMESPACE}" \
        --arg srcProvider "${sourceProvider}" \
        --arg dstProvider "${destinationProvider}" \
        --arg tgtNs "${targetNs}" \
        --arg netMap "${MTV__NETWORK_MAP_NAME}" \
        --arg storMap "${MTV__STORAGE_MAP_NAME}" \
        --argjson vms "${vmsJson}" \
        --arg planType "${MTV__PLAN_TYPE}" \
        '{
            "apiVersion": "forklift.konveyor.io/v1beta1",
            "kind": "Plan",
            "metadata": {"name": $planName, "namespace": $ns},
            "spec": {
                "provider": {
                    "source": {"name": $srcProvider, "namespace": $ns},
                    "destination": {"name": $dstProvider, "namespace": $ns}
                },
                "targetNamespace": $tgtNs,
                "map": {
                    "network": {"name": $netMap, "namespace": $ns},
                    "storage": {"name": $storMap, "namespace": $ns}
                },
                "vms": $vms,
                "type": $planType
            }
        }'
}

# AssertPlanWebhookPresent — TC-B5: do not green the job by deleting/disabling the webhook.
function AssertPlanWebhookPresent () {
    typeset whName="${MTV__PLAN_WEBHOOK_CONFIG_NAME:-mtv-plan-webhook-validating-configuration}"

    HubOc get "validatingwebhookconfiguration/${whName}" 1>/dev/null || {
        printf 'ERROR: %s missing; Plan admission webhook must stay enabled\n' "${whName}" >&2
        return 1
    }
    true
}

# ProbePlanCreateAsSystemAdmin — installer system:admin Plan create under validate.mtv.plan.
# ACM-52415 hard-fail: if system:admin is denied (Constrained Impersonation /
# Authorization check for cluster access failed), abort immediately — no kube:admin
# workaround. If admission allows system:admin, return 0 and continue. Skip when identity
# is not system:admin unless MTV__PLAN_REQUIRE_SYSTEM_ADMIN_DENY=true.
function ProbePlanCreateAsSystemAdmin () {
    typeset whoami probeName planJson errFile outFile
    typeset -i rc=0

    [[ "${MTV__PLAN_WEBHOOK_IDENTITY_TEST}" == "true" ]] || {
        : "MTV__PLAN_WEBHOOK_IDENTITY_TEST!=true; skipping system:admin Plan admission probe"
        return 0
    }

    whoami="$(HubOc whoami)"
    if [[ "${whoami}" != "system:admin" ]]; then
        if [[ "${MTV__PLAN_REQUIRE_SYSTEM_ADMIN_DENY}" == "true" ]]; then
            printf 'ERROR: hub whoami=%s but MTV__PLAN_REQUIRE_SYSTEM_ADMIN_DENY=true\n' "${whoami}" >&2
            exit 1
        fi
        : "Hub whoami=${whoami}; skip system:admin Plan webhook probe"
        return 0
    fi

    probeName="${MTV__PLAN_NAME}-webhook-deny-probe"
    planJson="$(BuildPlanJson "${probeName}")"
    errFile="$(mktemp)"
    outFile="$(mktemp)"
    # dry-run=server still hits validating admission; leaves no Plan object behind.
    set +e
    printf '%s\n' "${planJson}" | HubOc create -f - --dry-run=server >"${outFile}" 2>"${errFile}"
    rc=$?
    set -e

    if [[ -n "${ARTIFACT_DIR}" ]]; then
        mkdir -p "${ARTIFACT_DIR}/plan-webhook-identity"
        {
            printf 'whoami=%s\nrc=%d\n' "${whoami}" "${rc}"
            printf '--- stderr ---\n'
            cat "${errFile}"
            printf '\n--- stdout ---\n'
            cat "${outFile}"
        } > "${ARTIFACT_DIR}/plan-webhook-identity/system-admin-plan-probe${migrationSuffix}.txt"
    fi

    if (( rc == 0 )); then
        : "Plan create as system:admin allowed by validate.mtv.plan"
        rm -f "${errFile}" "${outFile}"
        return 0
    fi

    if grep -qE 'validate\.mtv\.plan|Authorization check for cluster access failed' "${errFile}"; then
        printf 'ERROR: ACM-52415 — ACM MTV Plan admission denied system:admin ' >&2
        printf '(validate.mtv.plan / Constrained Impersonation; Authorization check for cluster access failed). Hard-fail; no kube:admin workaround.\n' >&2
        cat "${errFile}" >&2
        rm -f "${errFile}" "${outFile}"
        return 1
    fi

    printf 'ERROR: system:admin Plan create failed with unexpected error:\n' >&2
    cat "${errFile}" >&2
    rm -f "${errFile}" "${outFile}"
    return 1
}

# AssertPlanWebhookAllowsPlanIdentity — after workaround, PlanHubOc must pass admission
# (dry-run=server) before the real ApplyPlan.
function AssertPlanWebhookAllowsPlanIdentity () {
    typeset whoami probeName planJson errFile outFile
    typeset -i rc=0

    [[ "${MTV__PLAN_WEBHOOK_IDENTITY_TEST}" == "true" ]] || return 0

    whoami="$(PlanHubOc whoami)"
    [[ "${whoami}" != "system:admin" ]] || {
        printf 'ERROR: Plan identity is still system:admin after EnsureSupportedPlanIdentity\n' >&2
        return 1
    }

    probeName="${MTV__PLAN_NAME}-webhook-allow-probe"
    planJson="$(BuildPlanJson "${probeName}")"
    errFile="$(mktemp)"
    outFile="$(mktemp)"
    set +e
    printf '%s\n' "${planJson}" | PlanHubOc create -f - --dry-run=server >"${outFile}" 2>"${errFile}"
    rc=$?
    set -e

    if [[ -n "${ARTIFACT_DIR}" ]]; then
        mkdir -p "${ARTIFACT_DIR}/plan-webhook-identity"
        {
            printf 'whoami=%s\nrc=%d\n' "${whoami}" "${rc}"
            printf '--- stderr ---\n'
            cat "${errFile}"
            printf '\n--- stdout ---\n'
            cat "${outFile}"
        } > "${ARTIFACT_DIR}/plan-webhook-identity/plan-identity-allow${migrationSuffix}.txt"
    fi

    if (( rc != 0 )); then
        printf 'ERROR: Plan create as %s denied by webhook (workaround failed):\n' "${whoami}" >&2
        cat "${errFile}" >&2
        rm -f "${errFile}" "${outFile}"
        return 1
    fi

    : "Plan webhook allowed identity ${whoami}"
    rm -f "${errFile}" "${outFile}"
    true
}

# ResolveSpokeKubeconfigs — source and destination spoke admin kubeconfigs.
function ResolveSpokeKubeconfigs () {
    [[ -n "${SHARED_DIR}" ]]

    if [[ -z "${sourceKubeconfig}" ]]; then
        if [[ -r "${SHARED_DIR}/managed-cluster-kubeconfig-${sourceSpokeIndex}" ]]; then
            sourceKubeconfig="${SHARED_DIR}/managed-cluster-kubeconfig-${sourceSpokeIndex}"
        elif (( sourceSpokeIndex == 1 )) && [[ -r "${SHARED_DIR}/managed-cluster-kubeconfig" ]]; then
            sourceKubeconfig="${SHARED_DIR}/managed-cluster-kubeconfig"
        else
            printf 'ERROR: Source spoke kubeconfig not found for index %d\n' "${sourceSpokeIndex}" >&2
            false
        fi
    fi
    [[ -r "${sourceKubeconfig}" ]]

    if [[ -z "${destKubeconfig}" ]]; then
        if [[ -r "${SHARED_DIR}/managed-cluster-kubeconfig-${destSpokeIndex}" ]]; then
            destKubeconfig="${SHARED_DIR}/managed-cluster-kubeconfig-${destSpokeIndex}"
        elif (( destSpokeIndex == 1 )) && [[ -r "${SHARED_DIR}/managed-cluster-kubeconfig" ]]; then
            destKubeconfig="${SHARED_DIR}/managed-cluster-kubeconfig"
        else
            printf 'ERROR: Destination spoke kubeconfig not found for index %d\n' "${destSpokeIndex}" >&2
            false
        fi
    fi
    [[ -r "${destKubeconfig}" ]]
}

# ResolveProviderName — read a provider name resolved by p2p-mtv-wait-acm-providers from
# SHARED_DIR/mtv-acm-provider-name-<spokeIndex> when the caller did not pin an explicit name.
function ResolveProviderName () {
    typeset -n _out="${1:?}"; (($#)) && shift
    typeset spokeIndex="${1:?}"; (($#)) && shift
    typeset sharedFile="${SHARED_DIR}/mtv-acm-provider-name-${spokeIndex}"

    [[ -n "${_out}" ]] && return 0
    [[ -s "${sharedFile}" ]] || {
        printf 'ERROR: no provider name for spoke index %s (set MTV__SOURCE_PROVIDER/' "${spokeIndex}" >&2
        printf 'MTV__DESTINATION_PROVIDER, or run p2p-mtv-wait-acm-providers first)\n' >&2
        return 1
    }
    _out="$(tr -d '[:space:]' < "${sharedFile}")"
}

# ResolveProviderNames — fill in sourceProvider/destinationProvider from ACM discovery
# (p2p-mtv-wait-acm-providers), keyed by the same spoke index used for kubeconfig resolution,
# unless MTV__SOURCE_PROVIDER/MTV__DESTINATION_PROVIDER pinned them explicitly.
function ResolveProviderNames () {
    ResolveProviderName sourceProvider "${sourceSpokeIndex}"
    ResolveProviderName destinationProvider "${destSpokeIndex}"
}

# DumpDiagnostics — write MTV and VM state to ARTIFACT_DIR on failure.
function DumpDiagnostics () {
    [[ -n "${ARTIFACT_DIR}" ]] || return 0
    diagDir="${ARTIFACT_DIR}/mtv-live-migration${migrationSuffix}-diagnostics"
    mkdir -p "${diagDir}"
    HubOc get plan,migration,networkmap,storagemap,provider -n "${MTV__PROVIDER_NAMESPACE}" \
        > "${diagDir}/hub-mtv-resources.txt" 2>&1 || true
    HubOc describe "plan/${MTV__PLAN_NAME}" -n "${MTV__PROVIDER_NAMESPACE}" \
        > "${diagDir}/plan-describe.txt" 2>&1 || true
    HubOc describe "migration/${MTV__MIGRATION_NAME}" -n "${MTV__PROVIDER_NAMESPACE}" \
        > "${diagDir}/migration-describe.txt" 2>&1 || true
    HubOc get events -n "${MTV__PROVIDER_NAMESPACE}" --sort-by='.lastTimestamp' \
        > "${diagDir}/hub-mtv-events.txt" 2>&1 || true

    typeset -i k
    for (( k = 1; k <= vmCount; k++ )); do
        typeset vn
        vn="$(VmName "${k}")"
        SourceOc get "virtualmachine/${vn}" "virtualmachineinstance/${vn}" \
            -n "${MTV__TEST_VM_NAMESPACE}" -o wide > "${diagDir}/source-vm-${vn}.txt" 2>&1 || true
        DestOc get "virtualmachine/${vn}" "virtualmachineinstance/${vn}" \
            -n "${targetNs}" -o wide > "${diagDir}/dest-vm-${vn}.txt" 2>&1 || true
        OcWithRedactedStderr SourceOc get vmim -n "${MTV__TEST_VM_NAMESPACE}" -o json \
            | jq 'del(.items[].metadata.annotations,
                      .items[].metadata.managedFields)' \
            > "${diagDir}/source-vmim-${vn}.yaml" || true
        OcWithRedactedStderr DestOc get vmim -n "${targetNs}" -o json \
            | jq 'del(.items[].metadata.annotations,
                      .items[].metadata.managedFields)' \
            > "${diagDir}/dest-vmim-${vn}.yaml" || true
    done
    DestOc get datavolume,pvc,pods -n "${targetNs}" \
        > "${diagDir}/dest-storage.txt" 2>&1 || true
    SourceOc get pods -n "${MTV__CNV_NAMESPACE}" -o wide \
        > "${diagDir}/source-cnv-pods.txt" 2>&1 || true
    DestOc get pods -n "${MTV__CNV_NAMESPACE}" -o wide \
        > "${diagDir}/dest-cnv-pods.txt" 2>&1 || true
    SourceOc logs -n "${MTV__CNV_NAMESPACE}" \
        -l kubevirt.io=virt-controller --tail=100 \
        > "${diagDir}/source-virt-controller.log" 2>&1 || true
    DestOc logs -n "${MTV__CNV_NAMESPACE}" \
        -l kubevirt.io=virt-controller --tail=100 \
        > "${diagDir}/dest-virt-controller.log" 2>&1 || true
}

# WaitProviderReady — gate until MTV Provider is Ready.
function WaitProviderReady () {
    typeset providerName="${1:?}"; (($#)) && shift
    HubOc wait "provider/${providerName}" -n "${MTV__PROVIDER_NAMESPACE}" \
        --for=condition=Ready --timeout="${MTV__PLAN_READY_TIMEOUT}"
}

# WaitMapReady — gate until NetworkMap or StorageMap is Ready.
function WaitMapReady () {
    typeset kind="${1:?}"; (($#)) && shift
    typeset name="${1:?}"; (($#)) && shift
    HubOc wait "${kind}/${name}" -n "${MTV__PROVIDER_NAMESPACE}" \
        --for=condition=Ready --timeout="${MTV__PLAN_READY_TIMEOUT}"
}

# PreflightSourceVm — all source VMs must exist and be Running (live plan).
function PreflightSourceVm () {
    typeset -i i
    typeset vmName phase

    for (( i = 1; i <= vmCount; i++ )); do
        vmName="$(VmName "${i}")"
        SourceOc get "virtualmachine/${vmName}" -n "${MTV__TEST_VM_NAMESPACE}"

        phase="$(SourceOc get "virtualmachineinstance/${vmName}" -n "${MTV__TEST_VM_NAMESPACE}" \
            -o jsonpath='{.status.phase}' || true)"

        if [[ "${MTV__PLAN_TYPE}" == "live" ]]; then
            [[ "${phase}" == "Running" ]] \
                || { : "VMI ${vmName} not Running on source (phase=${phase})"; false; }
        fi
    done
}

# GetVmRootDiskStorageClass — resolve root disk StorageClass from source VM.
function GetVmRootDiskStorageClass () {
    typeset vmName="${1:?}"; (($#)) && shift
    typeset dvName pvcName scName

    dvName="$(SourceOc get "virtualmachine/${vmName}" -n "${MTV__TEST_VM_NAMESPACE}" \
        -o json |
        jq -r 'first(.spec.template.spec.volumes[]?.dataVolume.name // empty) // ""')"
    [[ -z "${dvName}" ]] && dvName="${vmName}-rootdisk"

    pvcName="$(SourceOc get "datavolume/${dvName}" -n "${MTV__TEST_VM_NAMESPACE}" \
        -o jsonpath='{.status.claimName}' || true)"
    [[ -z "${pvcName}" ]] && pvcName="${dvName}"

    scName="$(SourceOc get "persistentvolumeclaim/${pvcName}" -n "${MTV__TEST_VM_NAMESPACE}" \
        -o jsonpath='{.spec.storageClassName}' || true)"
    [[ -n "${scName}" ]] && printf '%s' "${scName}" && return 0

    SourceOc get pvc -n "${MTV__TEST_VM_NAMESPACE}" -o json |
        jq -r --arg pvc "${pvcName}" '
            (first(.items[] | select(.metadata.name == $pvc) | .spec.storageClassName) //
             first(.items[].spec.storageClassName) //
             "") // ""
        '
}

# PreflightVmStorageMapped — all source VM root disks must appear in StorageMap.
function PreflightVmStorageMapped () {
    typeset -i i
    typeset vmName vmSc scUid mapJson mapped

    mapJson="$(HubOc get "storagemap/${MTV__STORAGE_MAP_NAME}" -n "${MTV__PROVIDER_NAMESPACE}" -o json)"

    for (( i = 1; i <= vmCount; i++ )); do
        vmName="$(VmName "${i}")"
        vmSc="$(GetVmRootDiskStorageClass "${vmName}")"
        [[ -n "${vmSc}" ]] || { : "No StorageClass found for ${vmName}"; false; }

        scUid="$(SourceOc get "storageclass/${vmSc}" -o jsonpath='{.metadata.uid}' || true)"
        mapped="$(jq -r --arg sc "${vmSc}" --arg uid "${scUid}" \
            '[.spec.map[]? | select(.source.name == $sc or (.source.id != null and .source.id == $uid))] | length > 0' \
            <<<"${mapJson}")"
        [[ "${mapped}" == "true" ]] \
            || { : "VM ${vmName} root disk StorageClass ${vmSc} not mapped in ${MTV__STORAGE_MAP_NAME}"; false; }
    done
}

# PreflightHub — providers and maps must be Ready before Plan creation.
function PreflightHub () {
    WaitProviderReady "${sourceProvider}"
    WaitProviderReady "${destinationProvider}"
    WaitMapReady networkmap "${MTV__NETWORK_MAP_NAME}"
    WaitMapReady storagemap "${MTV__STORAGE_MAP_NAME}"
}

# HasDecentralizedLiveMigrationGate — KubeVirt must list DecentralizedLiveMigration.
function HasDecentralizedLiveMigrationGate () {
    typeset kc="${1:?}"; (($#)) && shift

    oc --kubeconfig="${kc}" get kubevirt "${MTV__KUBEVIRT_NAME}" -n "${MTV__CNV_NAMESPACE}" -o json \
        | jq -e '.spec.configuration.developerConfiguration.featureGates // [] | contains(["DecentralizedLiveMigration"])' \
        1>&2
}

# EnsureDecentralizedLiveMigrationGate — enable CCLM via HCO featureGates.
function EnsureDecentralizedLiveMigrationGate () {
    typeset kc="${1:?}"; (($#)) && shift
    typeset hcoGate

    HasDecentralizedLiveMigrationGate "${kc}" && return 0

    hcoGate="$(oc --kubeconfig="${kc}" get hyperconverged "${MTV__HCO_NAME}" -n "${MTV__CNV_NAMESPACE}" \
        -o jsonpath='{.spec.featureGates.decentralizedLiveMigration}' || true)"
    if [[ "${hcoGate}" != "true" ]]; then
        oc --kubeconfig="${kc}" patch hyperconverged "${MTV__HCO_NAME}" -n "${MTV__CNV_NAMESPACE}" \
            --type merge -p '{"spec":{"featureGates":{"decentralizedLiveMigration":true}}}'
    fi

    WaitForDecentralizedLiveMigrationGate "${kc}" && return 0

    oc --kubeconfig="${kc}" patch kubevirt "${MTV__KUBEVIRT_NAME}" -n "${MTV__CNV_NAMESPACE}" \
        --type merge -p '{"spec":{"configuration":{"developerConfiguration":{"featureGates":["DecentralizedLiveMigration"]}}}}'

    WaitForDecentralizedLiveMigrationGate "${kc}"
}

# WaitForDecentralizedLiveMigrationGate — poll KubeVirt until gate appears.
function WaitForDecentralizedLiveMigrationGate () {
    typeset kc="${1:?}"; (($#)) && shift
    typeset -i deadline=$((SECONDS + 600))

    while (( SECONDS < deadline )); do
        HasDecentralizedLiveMigrationGate "${kc}" && return 0
        sleep 10
    done
    false
}

# MaybeEnsureDecentralizedLiveMigration — enable CCLM gate on both spokes.
function MaybeEnsureDecentralizedLiveMigration () {
    [[ "${MTV__PLAN_TYPE}" != "live" ]] && return 0
    [[ "${MTV__ENSURE_DECENTRALIZED_LIVE_MIGRATION}" != "true" ]] && return 0

    EnsureDecentralizedLiveMigrationGate "${sourceKubeconfig}"
    EnsureDecentralizedLiveMigrationGate "${destKubeconfig}"
}

# PreflightCclm — verify MTV controller and KubeVirt gates.
function PreflightCclm () {
    typeset fcGate envVal

    [[ "${MTV__PLAN_TYPE}" != "live" ]] && return 0

    fcGate="$(HubOc get "forkliftcontroller/${MTV__FORKLIFT_CONTROLLER_NAME}" -n "${MTV__NAMESPACE}" \
        -o jsonpath='{.spec.feature_ocp_live_migration}' || true)"
    [[ "${fcGate}" == "true" ]]

    envVal="$(HubOc get "deployment/${MTV__FORKLIFT_CONTROLLER_NAME}" -n "${MTV__NAMESPACE}" \
        -o jsonpath='{.spec.template.spec.containers[*].env[?(@.name=="FEATURE_OCP_LIVE_MIGRATION")].value}' \
        || true)"
    [[ "${envVal}" == "true" ]]

    HasDecentralizedLiveMigrationGate "${sourceKubeconfig}"
    HasDecentralizedLiveMigrationGate "${destKubeconfig}"
}

# WaitForSyncControllerReady — CCLM requires sync controller on both spokes.
function WaitForSyncControllerReady () {
    typeset kc="${1:?}"; (($#)) && shift

    oc --kubeconfig="${kc}" wait deployment/virt-synchronization-controller \
        -n "${MTV__CNV_NAMESPACE}" --for=condition=Available --timeout="${MTV__SYNC_CONTROLLER_WAIT}"
}

# MaybeWaitForSyncControllers — wait for sync controller deployments on both spokes.
function MaybeWaitForSyncControllers () {
    [[ "${MTV__PLAN_TYPE}" != "live" ]] && return 0

    WaitForSyncControllerReady "${sourceKubeconfig}"
    WaitForSyncControllerReady "${destKubeconfig}"
}

# PreflightSubmarinerNoGlobalnet — Globalnet breaks pod IP CCLM sync routing.
function PreflightSubmarinerNoGlobalnet () {
    typeset kc="${1:?}"; (($#)) && shift

    ! oc --kubeconfig="${kc}" get daemonset submariner-globalnet \
        -n submariner-operator
}

# MaybePreflightSubmarinerNoGlobalnet — both spokes must not run Globalnet.
function MaybePreflightSubmarinerNoGlobalnet () {
    [[ "${MTV__PLAN_TYPE}" != "live" ]] && return 0

    PreflightSubmarinerNoGlobalnet "${sourceKubeconfig}"
    PreflightSubmarinerNoGlobalnet "${destKubeconfig}"
}

# MigrationPipelinePhase — read one pipeline step phase for a VM from Migration status.
function MigrationPipelinePhase () {
    typeset vmName="${1:?}"; (($#)) && shift
    typeset stepName="${1:?}"; (($#)) && shift
    typeset migJson phase

    migJson="$(HubOc get "migration/${MTV__MIGRATION_NAME}" -n "${MTV__PROVIDER_NAMESPACE}" -o json || true)"
    [[ -n "${migJson}" ]] || return 0

    phase="$(jq -r --arg vm "${vmName}" --arg step "${stepName}" \
        'first(.status.vms[]? | select(.name == $vm) | .pipeline[]? | select(.name == $step) | .phase)' \
        <<<"${migJson}")"
    [[ -n "${phase}" && "${phase}" != "null" ]] && printf '%s' "${phase}"
    true
}

# VmimPhase — read VirtualMachineInstanceMigration phase for a specific VM on a spoke.
# Filters by the vmim's vmi name label to handle multi-VM migration plans correctly.
function VmimPhase () {
    typeset kc="${1:?}"; (($#)) && shift
    typeset ns="${1:?}"; (($#)) && shift
    typeset vmName="${1:?}"; (($#)) && shift

    oc --kubeconfig="${kc}" get vmim -n "${ns}" -o json \
        | jq -r --arg vm "${vmName}" \
            'first(.items[] | select(.spec.vmiName == $vm) | .status.phase) // ""'
}

# CheckSyncStuck — fail early when any VM's Synchronization does not progress.
# Checks ALL VMs every poll; shared timer starts when the first VM enters Running
# and resets when no VM is in Running sync (i.e., all have advanced past it).
function CheckSyncStuck () {
    typeset -i i anyRunning=0
    typeset syncPhase vmName

    [[ "${MTV__PLAN_TYPE}" != "live" ]] && return 0
    (( syncStuckMinutes > 0 )) || return 0

    for (( i = 1; i <= vmCount; i++ )); do
        vmName="$(VmName "${i}")"
        syncPhase="$(MigrationPipelinePhase "${vmName}" "Synchronization")"
        [[ "${syncPhase}" == "Running" ]] || continue

        (( anyRunning++ )) || true
        (( syncPhaseStartedAt )) || syncPhaseStartedAt="${SECONDS}"

        if (( SECONDS - syncPhaseStartedAt >= syncStuckMinutes * 60 )); then
            typeset srcVmimPhase destVmimPhase
            srcVmimPhase="$(VmimPhase "${sourceKubeconfig}" "${MTV__TEST_VM_NAMESPACE}" "${vmName}")"
            destVmimPhase="$(VmimPhase "${destKubeconfig}" "${targetNs}" "${vmName}")"

            if [[ "${srcVmimPhase}" == "Synchronizing" && "${destVmimPhase}" == "WaitingForSync" ]]; then
                printf 'ERROR: Synchronization stuck >%dm on %s (source=%s, dest=%s)\n' \
                    "${syncStuckMinutes}" "${vmName}" "${srcVmimPhase}" "${destVmimPhase}" >&2
                DumpDiagnostics
                false
            fi
        fi
    done

    (( anyRunning )) || syncPhaseStartedAt=0
    true
}

# RefreshProviderInventory — re-scan spoke KubeVirt inventory before live Plan validation.
function RefreshProviderInventory () {
    typeset providerName="${1:?}"; (($#)) && shift
    typeset ts

    ts="$(date -u +%s)"
    HubOc annotate "provider/${providerName}" -n "${MTV__PROVIDER_NAMESPACE}" \
        "forklift.konveyor.io/inventory-refresh=${ts}" --overwrite
}

# RefreshProvidersForLivePlan — both providers must reflect current KubeVirt feature gates.
function RefreshProvidersForLivePlan () {
    [[ "${MTV__PLAN_TYPE}" != "live" ]] && return 0

    RefreshProviderInventory "${sourceProvider}"
    RefreshProviderInventory "${destinationProvider}"
    HubOc wait "provider/${sourceProvider}" -n "${MTV__PROVIDER_NAMESPACE}" \
        --for=condition=Ready --timeout="${MTV__PROVIDER_INVENTORY_REFRESH_WAIT}"
    HubOc wait "provider/${destinationProvider}" -n "${MTV__PROVIDER_NAMESPACE}" \
        --for=condition=Ready --timeout="${MTV__PROVIDER_INVENTORY_REFRESH_WAIT}"
}

# CleanupDestinationStaleResources — remove stale VM/DV/PVC artifacts on the destination.
# Required before a return-leg Plan when the destination may still hold the original
# pre-migration VMs (MTV leaves them in Stopped state after the forward migration).
# --ignore-not-found=true handles the "already gone" case; real delete failures
# (e.g. timeout) are propagated so the caller can decide whether to abort.
function CleanupDestinationStaleResources () {
    typeset -i i
    typeset vmName dvName

    for (( i = 1; i <= vmCount; i++ )); do
        vmName="$(VmName "${i}")"
        dvName="${vmName}-rootdisk"

        DestOc delete "virtualmachine/${vmName}" -n "${targetNs}" \
            --ignore-not-found=true --timeout=2m
        DestOc delete "datavolume/${dvName}" -n "${targetNs}" \
            --ignore-not-found=true --timeout=2m
        DestOc delete "pvc/${dvName}" -n "${targetNs}" \
            --ignore-not-found=true --timeout=2m
    done
    true
}

# ApplyPlan — create or update MTV Plan CR including all VMs via jq marshalling.
# Uses PlanHubOc (kube:admin after webhook deny probe), not installer system:admin.
function ApplyPlan () {
    typeset planJson

    planJson="$(BuildPlanJson "${MTV__PLAN_NAME}")"
    printf '%s\n' "${planJson}" | {
        PlanHubOc create -f - --dry-run=client -o json --save-config |
        jq -c .
    } | PlanHubOc apply -f -
}

# WaitPlanReady — wait for Plan Ready condition.
function WaitPlanReady () {
    HubOc wait "plan/${MTV__PLAN_NAME}" -n "${MTV__PROVIDER_NAMESPACE}" \
        --for=condition=Ready --timeout="${MTV__PLAN_READY_TIMEOUT}"
}

# ApplyMigration — create Migration CR referencing the Plan.
function ApplyMigration () {
    # jq marshalling avoids raw heredoc expansion of YAML-special chars,
    # consistent with ApplyNetworkMap / ApplyStorageMap / ApplyPlan.
    jq -cn \
        --arg migName  "${MTV__MIGRATION_NAME}" \
        --arg ns       "${MTV__PROVIDER_NAMESPACE}" \
        --arg planName "${MTV__PLAN_NAME}" \
        '{
            "apiVersion": "forklift.konveyor.io/v1beta1",
            "kind": "Migration",
            "metadata": {"name": $migName, "namespace": $ns},
            "spec": {"plan": {"name": $planName, "namespace": $ns}}
        }' \
    | {
        PlanHubOc create -f - --dry-run=client -o yaml --save-config
      } \
    | PlanHubOc apply -f -
}

# ParseOcWaitDurationSeconds — convert oc wait duration (e.g. 2h, 15m) to seconds.
function ParseOcWaitDurationSeconds () {
    typeset duration="${1:?}"; (($#)) && shift
    if [[ "${duration}" =~ ^([0-9]+)h$ ]]; then
        printf '%d\n' $(( BASH_REMATCH[1] * 3600 ))
    elif [[ "${duration}" =~ ^([0-9]+)m$ ]]; then
        printf '%d\n' $(( BASH_REMATCH[1] * 60 ))
    elif [[ "${duration}" =~ ^([0-9]+)s$ ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
    else
        printf '%d\n' 7200
    fi
}

# PrintMigrationPipeline — log migration VM pipeline phases.
function PrintMigrationPipeline () {
    HubOc get "migration/${MTV__MIGRATION_NAME}" -n "${MTV__PROVIDER_NAMESPACE}" \
        -o jsonpath='{range .status.vms[*]}{.name}{"\n"}{range .pipeline[*]}  {.name}: {.phase}{"\n"}{end}{"\n"}{end}' \
        || true
}

# WaitMigrationSucceeded — poll until Migration Succeeded or Failed.
function WaitMigrationSucceeded () {
    typeset -i deadline
    typeset succeededStatus failedStatus msg

    deadline=$((SECONDS + $(ParseOcWaitDurationSeconds "${MTV__MIGRATION_TIMEOUT}")))

    # Fail fast if ApplyMigration never created the CR (avoids hours of NotFound polls).
    # Explicit return: JStep runs this on the LHS of || so errexit is disabled in the body.
    HubOc get "migration/${MTV__MIGRATION_NAME}" -n "${MTV__PROVIDER_NAMESPACE}" -o name >/dev/null || return 1

    while (( SECONDS < deadline )); do
        succeededStatus="$(HubOc get "migration/${MTV__MIGRATION_NAME}" -n "${MTV__PROVIDER_NAMESPACE}" \
            -o jsonpath='{.status.conditions[?(@.type=="Succeeded")].status}' || true)"
        failedStatus="$(HubOc get "migration/${MTV__MIGRATION_NAME}" -n "${MTV__PROVIDER_NAMESPACE}" \
            -o jsonpath='{.status.conditions[?(@.type=="Failed")].status}' || true)"
        msg="$(HubOc get "migration/${MTV__MIGRATION_NAME}" -n "${MTV__PROVIDER_NAMESPACE}" \
            -o jsonpath='{.status.conditions[?(@.type=="Succeeded")].message}' || true)"

        [[ "${succeededStatus}" == "True" ]] && return 0

        if [[ "${failedStatus}" == "True" ]]; then
            HubOc get "migration/${MTV__MIGRATION_NAME}" -n "${MTV__PROVIDER_NAMESPACE}" \
                -o jsonpath='{range .status.conditions[*]}{.type}{": "}{.status}{" — "}{.message}{"\n"}{end}' \
                1>&2 || true
            PrintMigrationPipeline 1>&2
            false
        fi

        CheckSyncStuck

        PrintMigrationPipeline
        : "Migration in progress${msg:+: ${msg}} (${SECONDS}/${deadline}s)"
        sleep "${migrationPollInterval}"
    done

    false
}

# VerifyMigration — all destination VMIs must be Running after migration.
function VerifyMigration () {
    typeset -i i
    typeset vmName destPhase

    for (( i = 1; i <= vmCount; i++ )); do
        vmName="$(VmName "${i}")"
        destPhase="$(DestOc get "virtualmachineinstance/${vmName}" -n "${targetNs}" \
            -o jsonpath='{.status.phase}' || true)"
        [[ "${destPhase}" == "Running" ]] \
            || { : "VMI ${vmName} not Running on destination (phase=${destPhase})"; false; }
    done
}

# VerifyDestVmsRunStrategy — destination VMs must have runStrategy=Always after migration.
# Guards against OCPBUGS-101771 where Forklift leaves runStrategy=Halted, silently breaking
# VM auto-restart (the migrated VM will not recover from a pod crash without manual start).
function VerifyDestVmsRunStrategy () {
    typeset -i i
    typeset vmName strategy

    for (( i = 1; i <= vmCount; i++ )); do
        vmName="$(VmName "${i}")"
        strategy="$(DestOc get "virtualmachine/${vmName}" -n "${targetNs}" \
            -o jsonpath='{.spec.runStrategy}' || true)"
        [[ "${strategy}" == "Always" ]] \
            || { : "VM ${vmName} runStrategy='${strategy}', expected 'Always' (OCPBUGS-101771)"; false; }
    done
    true
}

# VerifySourceVmimNotFailed — source VMIMs must not be in Failed phase after migration.
# Guards against OCPBUGS-99403 where a mid-migration QEMU socket disruption causes the
# guest to crash on source while Forklift reports Succeeded based on target-side status only.
# An absent VMIM (phase="") means it was cleaned up after success — that is expected.
function VerifySourceVmimNotFailed () {
    typeset -i i
    typeset vmName srcVmimPhase

    for (( i = 1; i <= vmCount; i++ )); do
        vmName="$(VmName "${i}")"
        srcVmimPhase="$(VmimPhase "${sourceKubeconfig}" "${MTV__TEST_VM_NAMESPACE}" "${vmName}")"
        [[ "${srcVmimPhase}" != "Failed" ]] \
            || { : "Source VMIM for ${vmName} is Failed — false-positive migration (OCPBUGS-99403)"; false; }
    done
    true
}

# VerifyAllVmsSsh — probe SSH port 22 on each migrated VM via a peer virt-launcher.
# Uses cross-VM probing: VM[i] is probed from VM[(i+1)%N]'s virt-launcher, so
# the anchor pod differs from the target VM (avoids hairpin NAT in masquerade mode).
# Skipped for vmCount=1 (no peer launcher; self-probe is meaningless).
# Best-effort: caller wraps with || true so failure is logged but doesn't block.
function VerifyAllVmsSsh () {
    [[ "${vmSshVerify}" == "true" ]] || return 0
    [[ "${MTV__PLAN_TYPE}" == "live" ]] || return 0
    # Self-probe with vmCount=1 would use the same pod as both anchor and target.
    (( vmCount > 1 )) || return 0

    typeset -i i
    typeset -a vmNamesArr=()
    typeset -a launcherPodsArr=()

    # Collect virt-launcher pods for all migrated VMs on destination.
    # VM IPs and pod names are resolved inside set +x to avoid tracing
    # internal cluster endpoint identifiers into CI logs.
    for (( i = 1; i <= vmCount; i++ )); do
        typeset vmn pod
        vmn="$(VmName "${i}")"
        vmNamesArr+=("${vmn}")
        pod="$(DestOc get pods -n "${targetNs}" -o json \
            | jq -r --arg d "${vmn}" \
                'first(.items[]
                 | select(.metadata.labels["kubevirt.io/domain"]==$d)
                 | select(.status.phase=="Running")
                 | .metadata.name) // ""' \
            || true)"
        launcherPodsArr+=("${pod}")
    done

    typeset -i failed=0
    for (( i = 0; i < vmCount; i++ )); do
        typeset vmName
        vmName="${vmNamesArr[${i}]}"

        typeset -i anchorIdx=$(( (i + 1) % vmCount ))

        if [[ -z "${launcherPodsArr[${anchorIdx}]}" ]]; then
            : "No probe anchor available for SSH check on ${vmName}; skipping"
            continue
        fi

        # Resolve VM IP and exec the probe inside a set +x subshell to prevent
        # internal endpoint identifiers from appearing in the xtrace log.
        typeset probeRc=0
        ( set +x
          vmIp="$(DestOc get "virtualmachineinstance/${vmName}" -n "${targetNs}" \
              -o jsonpath='{.status.interfaces[0].ipAddress}' || true)"
          anchorPod="${launcherPodsArr[${anchorIdx}]}"
          [[ -n "${vmIp}" ]] || exit 2
          DestOc exec -n "${targetNs}" "${anchorPod}" -c compute -- \
              timeout 15 bash -c "echo > /dev/tcp/${vmIp}/22"
        ) || probeRc=$?

        case "${probeRc}" in
            0) : "SSH port 22 reachable on ${vmName}" ;;
            2) : "No IP on VMI ${vmName}; skipping SSH probe" ;;
            *) : "SSH port 22 not reachable on ${vmName} (rc=${probeRc})"
               (( ++failed )) ;;
        esac
    done

    (( failed == 0 ))
}

# JStep — run a function, append PASS/FAIL record to junitFile.
# On failure, exit the enclosing subshell (do not return): with an ERR trap set,
# a non-zero return from a function does not reliably stop later steps under set -e,
# which previously let WaitMigrationSucceeded spin for hours after ApplyPlan failed.
# Use --allow-fail to record FAIL and continue (return 0): SSH probe only.
# ACM-52415 Plan webhook deny is a hard fail (no kube:admin workaround).
function JStep () {
    typeset isFailAllowed=false
    if [[ "${1:-}" == '--allow-fail' ]]; then
        isFailAllowed=true
        shift
    fi
    typeset name="${1:?}"; shift
    typeset -i t0=$SECONDS rc=0
    # A function on the LHS of || runs with errexit disabled; the subshell keeps set -e active.
    set +e
    ( set -e; "$@" )
    rc=$?
    set -e
    typeset -i elapsed=$(( SECONDS - t0 ))
    if (( rc == 0 )); then
        printf 'PASS\t%s\t%d\t\n' "${name}" "${elapsed}" >> "${junitFile}"
        return 0
    fi
    printf 'FAIL\t%s\t%d\tFailed (rc=%d); see diagnostics in mtv-live-migration%s-diagnostics/\n' \
        "${name}" "${elapsed}" "${rc}" "${migrationSuffix}" >> "${junitFile}"
    if [[ "${isFailAllowed}" == 'true' ]]; then
        # FAIL already recorded; return 0 so set -e / ERR does not abort remaining steps.
        return 0
    fi
    exit "${rc}"
}

# XmlEscape — replace XML special characters for attribute/text values.
function XmlEscape () {
    typeset s="${1}"
    s="${s//&/\&amp;}"
    s="${s//</\&lt;}"
    s="${s//>/\&gt;}"
    s="${s//\"/\&quot;}"
    s="${s//\'/\&apos;}"
    printf '%s' "${s}"
}

# WriteJunit — emit JUnit XML from accumulated junitFile records.
function WriteJunit () {
    [[ -n "${ARTIFACT_DIR}" ]] || return 0
    [[ -f "${junitFile}" ]] || return 0

    typeset xmlFile="${ARTIFACT_DIR}/junit_cclm_live_migration${migrationSuffix//-/_}.xml"
    mkdir -p "${ARTIFACT_DIR}"

    typeset -i total=0 failures=0 totalTime=0
    typeset status name elapsed failMsg

    while IFS=$'\t' read -r status name elapsed failMsg; do
        (( total++ )) || true
        (( totalTime += elapsed )) || true
        [[ "${status}" == "FAIL" ]] && (( failures++ )) || true
    done < "${junitFile}"

    {
        typeset suiteName="${LP_QE__CR__TS_NAME__PFX__ACM:+${LP_QE__CR__TS_NAME__PFX__ACM}--}cclm-live-migration${migrationSuffix}"
        typeset escapedSuiteName; escapedSuiteName="$(XmlEscape "${suiteName}")"
        printf '<?xml version="1.0" encoding="UTF-8"?>\n'
        printf '<testsuite name="%s" tests="%d" failures="%d" errors="0" skipped="0" time="%d">\n' \
            "${escapedSuiteName}" "${total}" "${failures}" "${totalTime}"
        while IFS=$'\t' read -r status name elapsed failMsg; do
            typeset escapedName; escapedName="$(XmlEscape "${name}")"
            printf '  <testcase name="%s" classname="%s" time="%d">\n' \
                "${escapedName}" "${escapedSuiteName}" "${elapsed}"
            if [[ "${status}" == "FAIL" ]]; then
                typeset escapedMsg; escapedMsg="$(XmlEscape "${failMsg}")"
                printf '    <failure message="%s">%s</failure>\n' \
                    "${escapedMsg}" "${escapedMsg}"
            fi
            printf '  </testcase>\n'
        done < "${junitFile}"
        printf '</testsuite>\n'
    } > "${xmlFile}"

    : "JUnit XML written -> ${xmlFile} (${total} tests, ${failures} failures, ${totalTime}s total)"
    rm -f "${junitFile}"
}

trap - ERR

ResolveSpokeKubeconfigs
ResolveProviderNames
targetNs="${targetNs:-${MTV__TEST_VM_NAMESPACE}}"

typeset -i cclmStepRc=0
# Not `( ... ) || rc=$?`: the LHS of || runs with errexit disabled.
set +e
(
    set -e

    [[ "${MTV__PLAN_TYPE}" == "live" || "${MTV__PLAN_TYPE}" == "cold" ]]

    JStep "Preflight: Providers and Maps Ready"          PreflightHub
    JStep "Preflight: DecentralizedLiveMigration Gates"  MaybeEnsureDecentralizedLiveMigration
    JStep "Preflight: Sync Controllers Available"        MaybeWaitForSyncControllers
    JStep "Preflight: MTV CCLM Feature Gate Active"      PreflightCclm
    JStep "Preflight: Submariner No Globalnet"           MaybePreflightSubmarinerNoGlobalnet
    JStep "Preflight: Provider Inventory Refresh"        RefreshProvidersForLivePlan
    JStep "Preflight: Source VMs Running"                PreflightSourceVm
    JStep "Preflight: VM Storage Classes Mapped"         PreflightVmStorageMapped
    JStep "Preflight: Plan webhook ValidatingWebhook present" AssertPlanWebhookPresent
    # ACM-52415: hard-fail immediately if system:admin Plan create is denied by validate.mtv.plan.
    # No kube:admin / impersonation workaround — product must allow the CI caller.
    JStep "Plan webhook: system:admin Plan admission (ACM-52415)" \
        ProbePlanCreateAsSystemAdmin
    [[ "${cleanupDestBeforeMigration}" == "true" ]] && \
        JStep "Pre-migration: Cleanup stale destination resources" CleanupDestinationStaleResources
    JStep "Migration: Apply Plan"                        ApplyPlan
    JStep "Migration: Plan Ready"                        WaitPlanReady
    JStep "Migration: Apply Migration"                   ApplyMigration
    JStep "Migration: Succeeded"                         WaitMigrationSucceeded
    JStep "Verification: Destination VMIs Running"       VerifyMigration
    JStep "Verification: Destination VM runStrategy"     VerifyDestVmsRunStrategy
    JStep "Verification: Source VMIM Not Failed"         VerifySourceVmimNotFailed

    # SSH port probe is best-effort: failure is recorded in JUnit but does not
    # block overall migration success (--allow-fail keeps JStep from exiting).
    JStep --allow-fail "Verification: VM SSH Port Probe" VerifyAllVmsSsh

    if [[ -n "${ARTIFACT_DIR}" ]]; then
        mkdir -p "${ARTIFACT_DIR}"
        {
            HubOc get "plan/${MTV__PLAN_NAME}" "migration/${MTV__MIGRATION_NAME}" -n "${MTV__PROVIDER_NAMESPACE}" -o wide
            HubOc get "plan/${MTV__PLAN_NAME}" -n "${MTV__PROVIDER_NAMESPACE}" \
                -o jsonpath='{range .status.conditions[*]}{.type}{": "}{.status}{" — "}{.message}{"\n"}{end}'
            HubOc get "migration/${MTV__MIGRATION_NAME}" -n "${MTV__PROVIDER_NAMESPACE}" \
                -o jsonpath='{range .status.conditions[*]}{.type}{": "}{.status}{" — "}{.message}{"\n"}{end}'
            PrintMigrationPipeline
            typeset -i m
            for (( m = 1; m <= vmCount; m++ )); do
                typeset vn
                vn="$(VmName "${m}")"
                SourceOc get "virtualmachine/${vn}" "virtualmachineinstance/${vn}" \
                    -n "${MTV__TEST_VM_NAMESPACE}" -o wide || true
                DestOc get "virtualmachine/${vn}" "virtualmachineinstance/${vn}" \
                    -n "${targetNs}" -o wide || true
            done
        } > "${ARTIFACT_DIR}/mtv-live-migration${migrationSuffix}-status.txt"
    fi
    true
)
cclmStepRc=$?
set -e

# Always write JUnit XML — on success and on failure.
WriteJunit

if (( cclmStepRc != 0 )); then
    DumpDiagnostics
    if [[ "${cclmDebugMode}" == "true" ]]; then
        printf 'WARNING: p2p-mtv-execute-live-migration%s failed (rc=%d); not failing job (debug mode)\n' \
            "${migrationSuffix}" "${cclmStepRc}" >&2
    else
        exit "${cclmStepRc}"
    fi
fi

true
