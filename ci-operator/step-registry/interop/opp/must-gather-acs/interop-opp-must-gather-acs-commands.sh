#!/bin/bash
# xtrace makes bootstrap failures diagnosable from the log alone;
# inherit_errexit keeps a failing command substitution from being swallowed.
set -euxo pipefail; shopt -s inherit_errexit

# Bootstrap for interop-opp-must-gather-acs: fetches payload out of the
# single bash -c argument to stay below MAX_ARG_STRLEN (131072).
# Payload lives alongside this file as interop-opp-must-gather-acs-payload-commands.sh
# and is fetched from raw.githubusercontent at the Prow-provided commit ref.
# From-image was considered; kept pinned fetch to avoid image rebuilds and stay under the arg limit.

PAYLOAD_SHA256="803f4e2321d0d44b2c9a396488ba871e89933fa28f42c2a0585e2ff217837e7e"
STEP_SUBDIR="ci-operator/step-registry/interop/opp/must-gather-acs"
PAYLOAD_FILE="interop-opp-must-gather-acs-payload-commands.sh"

# The payload URL targets openshift/release, so the ref must be an
# openshift/release sha. PULL_PULL_SHA is that on presubmits; on periodics
# PULL vars are empty and JOB_SPEC carries the test repo sha, never
# openshift/release, so fetching from JOB_SPEC would 404 on every periodic.
# Post-merge the payload lives on main, which is the periodic fallback.
resolve_ref() {
  if [[ -n "${PULL_PULL_SHA:-}" ]]; then
    printf '%s' "${PULL_PULL_SHA}"
    return 0
  fi
  if [[ -n "${PULL_BASE_SHA:-}" ]]; then
    printf '%s' "${PULL_BASE_SHA}"
    return 0
  fi
  printf 'main'
}

REF="$(resolve_ref)"
PAYLOAD_URL="https://raw.githubusercontent.com/openshift/release/${REF}/${STEP_SUBDIR}/${PAYLOAD_FILE}"
TMP_PAYLOAD="$(mktemp)"

cleanup() {
  rm -f "${TMP_PAYLOAD}"
}
trap cleanup EXIT

if [[ -f "${SHARED_DIR:-}/proxy-conf.sh" ]]; then
  # proxy-conf.sh may export HTTP_PROXY with embedded credentials.
  # shellcheck disable=SC1091
  set +x
  source "${SHARED_DIR}/proxy-conf.sh"
  set -x
fi

echo "[bootstrap] fetching payload from ${PAYLOAD_URL}" >&2
if ! curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 60 \
    "${PAYLOAD_URL}" -o "${TMP_PAYLOAD}"; then
  echo "[bootstrap] ERROR: failed to fetch payload from ${PAYLOAD_URL} (ref=${REF})" >&2
  exit 1
fi

ACTUAL_SHA256="$(sha256sum "${TMP_PAYLOAD}" | awk '{print $1}')"
if [[ "${ACTUAL_SHA256}" != "${PAYLOAD_SHA256}" ]]; then
  echo "[bootstrap] ERROR: payload sha256 mismatch: expected ${PAYLOAD_SHA256} got ${ACTUAL_SHA256} (ref=${REF})" >&2
  exit 1
fi

echo "[bootstrap] payload verified (sha256=${PAYLOAD_SHA256}), executing" >&2
exec bash "${TMP_PAYLOAD}"
