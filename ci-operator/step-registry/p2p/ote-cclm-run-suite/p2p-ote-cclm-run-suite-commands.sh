#!/bin/bash
# Run ote--interop CCLM suite. CI job YAML uses MTV_*/P2P_*; OTE scripts use MTV__*/P2P__*.
set -euo pipefail
shopt -s inherit_errexit

if [[ -z "${KUBECONFIG:-}" || ! -r "${KUBECONFIG}" ]]; then
	printf 'ERROR: KUBECONFIG is unset or unreadable\n' >&2
	exit 1
fi
if [[ -z "${SHARED_DIR:-}" || ! -d "${SHARED_DIR}" ]]; then
	printf 'ERROR: SHARED_DIR is unset or not a directory\n' >&2
	exit 1
fi
if [[ -z "${ARTIFACT_DIR:-}" ]]; then
	printf 'ERROR: ARTIFACT_DIR is unset\n' >&2
	exit 1
fi
if [[ -z "${OTE_SUITE:-}" ]]; then
	printf 'ERROR: OTE_SUITE is unset\n' >&2
	exit 1
fi

: "${OTE_COMPONENT:=acm:layered-product:interop-test}"

# ---------------------------------------------------------------------------
# CI → OTE env bridge (MTV_*/P2P_* → MTV__*/P2P__*)
#
# Classic step-registry / job YAML use single-underscore names (MTV_*, P2P_*).
# OTE scripts under interop-testing/src/OTE read double-underscore names
# (MTV__*, P2P__*). Prefer already-exported MTV__* / P2P__* (scenario env);
# otherwise copy from the CI name when the OTE name is unset.
# DEST spoke vars use MTV__DEST__* (double underscore after DEST) in OTE.
#
# Why jobs stay on classic names for now:
#   Prep steps in the same job (p2p-create-cclm-test-vms, maps, verify helpers)
#   declare only MTV_*/P2P_* and would not see MTV__*/P2P__* job env. Dual-write
#   (both spellings in job YAML) is noisy and easy to drift. Keep classic job env
#   + this bridge until OTE CCLM jobs are green and classic execute/verify jobs
#   are removed; then switch job/test env to OTE-native names and delete the shim.
# Requires bash ≥ 4.3 (nameref); ubi9/ote-interop ships bash 5.x.
# ---------------------------------------------------------------------------
map_if_unset() {
	typeset dest="${1:?}"
	typeset src_val="${2-}"
	# nameref: read/write the caller's variable by name without eval
	declare -n ref="${dest}"
	if [[ -z "${ref-}" && -n "${src_val}" ]]; then
		export "${dest}=${src_val}"
	fi
}

map_if_unset MTV__TEST_VM_COUNT "${MTV_TEST_VM_COUNT:-${P2P_HS_VM_COUNT:-}}"
map_if_unset MTV__VM_SSH_VERIFY "${MTV_VM_SSH_VERIFY:-}"
map_if_unset MTV__VM_DATA_INTEGRITY "${MTV_VM_DATA_INTEGRITY:-}"
map_if_unset MTV__MIGRATION_TIMEOUT "${MTV_MIGRATION_TIMEOUT:-}"
map_if_unset MTV__MIGRATION_POLL_INTERVAL_SECONDS "${MTV_MIGRATION_POLL_INTERVAL_SECONDS:-}"
map_if_unset MTV__NAMESPACE "${MTV_NAMESPACE:-}"
map_if_unset MTV__SOURCE_PROVIDER "${MTV_SOURCE_PROVIDER:-}"
map_if_unset MTV__DESTINATION_PROVIDER "${MTV_DESTINATION_PROVIDER:-}"
map_if_unset MTV__SOURCE_SPOKE_INDEX "${MTV_SOURCE_SPOKE_INDEX:-}"
map_if_unset MTV__DEST__SPOKE_INDEX "${MTV_DEST_SPOKE_INDEX:-${MTV_DEST__SPOKE_INDEX:-}}"
map_if_unset MTV__SOURCE_SPOKE_KUBECONFIG "${MTV_SOURCE_SPOKE_KUBECONFIG:-}"
map_if_unset MTV__DEST__SPOKE_KUBECONFIG "${MTV_DEST_SPOKE_KUBECONFIG:-${MTV_DEST__SPOKE_KUBECONFIG:-}}"
map_if_unset MTV__PLAN_NAME "${MTV_PLAN_NAME:-}"
map_if_unset MTV__MIGRATION_NAME "${MTV_MIGRATION_NAME:-}"
map_if_unset MTV__NETWORK_MAP_NAME "${MTV_NETWORK_MAP_NAME:-}"
map_if_unset MTV__STORAGE_MAP_NAME "${MTV_STORAGE_MAP_NAME:-}"
map_if_unset MTV__TEST_VM_NAME "${MTV_TEST_VM_NAME:-}"
map_if_unset MTV__TEST_VM_NAMESPACE "${MTV_TEST_VM_NAMESPACE:-}"
map_if_unset MTV__TEST_VM_TARGET_NAMESPACE "${MTV_TEST_VM_TARGET_NAMESPACE:-}"
map_if_unset MTV__PLAN_TYPE "${MTV_PLAN_TYPE:-}"
map_if_unset MTV__PLAN_READY_TIMEOUT "${MTV_PLAN_READY_TIMEOUT:-}"
map_if_unset MTV__CNV_NAMESPACE "${MTV_CNV_NAMESPACE:-}"
map_if_unset MTV__KUBEVIRT_NAME "${MTV_KUBEVIRT_NAME:-}"
map_if_unset MTV__HCO_NAME "${MTV_HCO_NAME:-}"
map_if_unset MTV__ENSURE_DECENTRALIZED_LIVE_MIGRATION "${MTV_ENSURE_DECENTRALIZED_LIVE_MIGRATION:-}"
map_if_unset MTV__FORKLIFT_CONTROLLER_NAME "${MTV_FORKLIFT_CONTROLLER_NAME:-}"
map_if_unset MTV__PROVIDER_INVENTORY_REFRESH_WAIT "${MTV_PROVIDER_INVENTORY_REFRESH_WAIT:-}"
map_if_unset MTV__SYNC_CONTROLLER_WAIT "${MTV_SYNC_CONTROLLER_WAIT:-}"
map_if_unset MTV__SYNC_STUCK_MINUTES "${MTV_SYNC_STUCK_MINUTES:-}"
map_if_unset MTV__PLAN_WEBHOOK_IDENTITY_TEST "${MTV_PLAN_WEBHOOK_IDENTITY_TEST:-}"
map_if_unset MTV__PLAN_REQUIRE_SYSTEM_ADMIN_DENY "${MTV_PLAN_REQUIRE_SYSTEM_ADMIN_DENY:-}"
map_if_unset P2P__HS__VM_COUNT "${P2P_HS_VM_COUNT:-}"
# Prefer P2P_HS_SPOKE_VM_PREFIX, then legacy MTV_HS_SPOKE_VM_PREFIX, then test-vm.
# Ref defaults both aliases empty so a legacy-only override is not masked by test-vm.
map_if_unset P2P__HS__SPOKE_VM_PREFIX "${P2P_HS_SPOKE_VM_PREFIX:-${MTV_HS_SPOKE_VM_PREFIX:-test-vm}}"
map_if_unset P2P__CCLM__DEBUG_MODE "${P2P_CCLM_DEBUG_MODE:-}"
# OTE hub-spoke scripts read P2P__MIGRATION_DIRECTION (double underscore).
# Map CI P2P_MIGRATION_DIRECTION only when P2P__ is unset so scenario env can set
# spoke-to-hub / hub-to-spoke-return per OTE leg. hub-spoke.sh defaults to both.
map_if_unset P2P__MIGRATION_DIRECTION "${P2P_MIGRATION_DIRECTION:-}"
# Classic single-underscore name: default only (no self map_if_unset — that is a no-op).
export P2P_MIGRATION_DIRECTION="${P2P_MIGRATION_DIRECTION:-both}"

# Pin check-spokes discovery to this job's topology when the job did not set it.
# ACM_SPOKE_CLUSTER_COUNT=2 → "1 2"; =1 → "1". Avoids treating a broken 2spoke
# SHARED_DIR (only -1 present) as a valid single-spoke preflight lane.
if [[ -z "${CCLM__CHECK_SPOKE_INDEXES+x}" ]]; then
	_spokeCount="${ACM_SPOKE_CLUSTER_COUNT:-${MTV_SPOKE_CLUSTER_COUNT:-}}"
	if [[ "${_spokeCount}" =~ ^[1-9][0-9]*$ ]]; then
		_idxs=''
		for ((_i = 1; _i <= _spokeCount; _i++)); do
			_idxs="${_idxs:+${_idxs} }${_i}"
		done
		export CCLM__CHECK_SPOKE_INDEXES="${_idxs}"
	fi
	unset _spokeCount _idxs _i
fi

# Image sets OTE__TS__DIR=/home/ote/test-suites; keep it unless the job overrode it.
: "${OTE__TS__DIR:=/home/ote/test-suites}"
export OTE__TS__DIR

if ! command -v ote--interop >/dev/null 2>&1; then
	printf 'ERROR: ote--interop not found on PATH (expected ote-interop image)\n' >&2
	exit 1
fi

mkdir -p "${ARTIFACT_DIR}"
typeset logFile="${ARTIFACT_DIR}/ote-cclm-run-suite.log"
typeset -i rc=0

printf 'INFO: running ote--interop run-suite %s --component %s\n' "${OTE_SUITE}" "${OTE_COMPONENT}"
printf 'INFO: SHARED_DIR=%s OTE__TS__DIR=%s MTV__TEST_VM_COUNT=%s\n' \
	"${SHARED_DIR}" "${OTE__TS__DIR}" "${MTV__TEST_VM_COUNT:-}"

set +e
ote--interop run-suite "${OTE_SUITE}" --component "${OTE_COMPONENT}" 2>&1 | tee "${logFile}"
rc=${PIPESTATUS[0]}
set -e

printf 'INFO: ote--interop exited %d (log %s)\n' "${rc}" "${logFile}"
exit "${rc}"
