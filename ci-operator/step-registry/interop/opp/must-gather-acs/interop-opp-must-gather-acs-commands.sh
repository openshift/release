#!/bin/bash
set -euo pipefail

# Bootstrap for interop-opp-must-gather-acs: fetches payload out of the
# single bash -c argument to stay below MAX_ARG_STRLEN (131072).
# Payload lives alongside this file as interop-opp-must-gather-acs-payload-commands.sh
# and is fetched from raw.githubusercontent at the Prow-provided commit ref.

PAYLOAD_SHA256="803f4e2321d0d44b2c9a396488ba871e89933fa28f42c2a0585e2ff217837e7e"
STEP_SUBDIR="ci-operator/step-registry/interop/opp/must-gather-acs"
PAYLOAD_FILE="interop-opp-must-gather-acs-payload-commands.sh"

resolve_ref() {
  if [[ -n "${PULL_PULL_SHA:-}" ]]; then
    printf '%s' "${PULL_PULL_SHA}"
    return 0
  fi
  if [[ -n "${PULL_BASE_SHA:-}" ]]; then
    printf '%s' "${PULL_BASE_SHA}"
    return 0
  fi
  if [[ -n "${JOB_SPEC:-}" ]] && command -v jq >/dev/null 2>&1; then
    local js_ref
    js_ref=$(echo "${JOB_SPEC}" | jq -r '
      (.refs.base_sha // empty),
      (.extra_refs[0].base_sha // empty)
      | select(length > 0)' 2>/dev/null | head -n1)
    if [[ -n "${js_ref}" ]]; then
      printf '%s' "${js_ref}"
      return 0
    fi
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
