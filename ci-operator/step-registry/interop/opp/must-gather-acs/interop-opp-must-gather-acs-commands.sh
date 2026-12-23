#!/bin/bash
# xtrace makes bootstrap failures diagnosable from the log alone;
# inherit_errexit keeps a failing command substitution from being swallowed.
set -euxo pipefail; shopt -s inherit_errexit

# Bootstrap for interop-opp-must-gather-acs: fetches payload out of the
# single bash -c argument to stay below MAX_ARG_STRLEN (131072).
# Payload lives alongside this file as interop-opp-must-gather-acs-commands.bash
# and is fetched from raw.githubusercontent at the Prow-provided commit ref.
# From-image was considered; kept pinned fetch to avoid image rebuilds and stay under the arg limit.

PAYLOAD_SHA256="803f4e2321d0d44b2c9a396488ba871e89933fa28f42c2a0585e2ff217837e7e"
# PAYLOAD_BLOB_SHA is the git blob sha of the payload file, content-addressed
# and immutable across merges. Update in lockstep with PAYLOAD_SHA256 and the
# payload file when the payload content changes.
PAYLOAD_BLOB_SHA="96c5e47dd632d8b6f5c1fc0df0ed0da37a13ba53"
STEP_SUBDIR="ci-operator/step-registry/interop/opp/must-gather-acs"
PAYLOAD_FILE="interop-opp-must-gather-acs-commands.bash"

# The payload URL targets openshift/release, so the ref must be an
# openshift/release sha. PULL_PULL_SHA is that on presubmits; on periodics
# PULL vars are empty and JOB_SPEC carries the test repo sha, never
# openshift/release, so fetching from JOB_SPEC would 404 on every periodic.
# Periodics have no Prow-provided release sha, so resolve_ref fails and the
# periodic path fetches the payload content-addressed by PAYLOAD_BLOB_SHA.
resolve_ref() {
  if [[ -n "${PULL_PULL_SHA:-}" ]]; then
    printf '%s' "${PULL_PULL_SHA}"
    return 0
  fi
  if [[ -n "${PULL_BASE_SHA:-}" ]]; then
    printf '%s' "${PULL_BASE_SHA}"
    return 0
  fi
  return 1
}

TMP_PAYLOAD="$(mktemp)"
TMP_BLOB_JSON="$(mktemp)"
BLOB_HTTP_CODE_FILE="$(mktemp)"

cleanup() {
  rm -f "${TMP_PAYLOAD}" "${TMP_BLOB_JSON}" "${BLOB_HTTP_CODE_FILE}"
}
trap cleanup EXIT

if [[ -f "${SHARED_DIR:-}/proxy-conf.sh" ]]; then
  # proxy-conf.sh may export HTTP_PROXY with embedded credentials.
  # shellcheck disable=SC1091
  set +x
  source "${SHARED_DIR}/proxy-conf.sh"
  set -x
fi

if REF="$(resolve_ref)"; then
  PAYLOAD_URL="https://raw.githubusercontent.com/openshift/release/${REF}/${STEP_SUBDIR}/${PAYLOAD_FILE}"
  echo "[bootstrap] fetching payload from ${PAYLOAD_URL}" >&2
  if ! curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 60 \
      "${PAYLOAD_URL}" -o "${TMP_PAYLOAD}"; then
    echo "[bootstrap] ERROR: failed to fetch payload from ${PAYLOAD_URL} (ref=${REF})" >&2
    exit 1
  fi
else
  BLOB_URL="https://api.github.com/repos/openshift/release/git/blobs/${PAYLOAD_BLOB_SHA}"
  echo "[bootstrap] fetching payload blob ${PAYLOAD_BLOB_SHA} from ${BLOB_URL}" >&2
  if ! curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 60 \
      -w "%{http_code}" -o "${TMP_BLOB_JSON}" "${BLOB_URL}" > "${BLOB_HTTP_CODE_FILE}"; then
    BLOB_HTTP_CODE="$(cat "${BLOB_HTTP_CODE_FILE}" 2>/dev/null || echo "000")"
    if [[ "${BLOB_HTTP_CODE}" == "404" ]]; then
      echo "[bootstrap] ERROR: payload blob ${PAYLOAD_BLOB_SHA} not found (HTTP 404) from ${BLOB_URL}" >&2
      exit 1
    fi
    if [[ "${BLOB_HTTP_CODE}" == "403" || "${BLOB_HTTP_CODE}" == "429" || "${BLOB_HTTP_CODE}" == 5* || "${BLOB_HTTP_CODE}" == "000" || "${BLOB_HTTP_CODE}" == "200" ]]; then
      # Availability fallback only: GitHub API rate limit, transient outage
      # (after curl --retry), no HTTP response at all (DNS/refused; code 000),
      # or a transfer-level failure (non-zero curl exit with code 200 means
      # the response aborted mid-body, so the captured JSON is unusable).
      # The digest check still gates integrity, so this is strictly no worse
      # than the pre-fix periodic behavior which always used raw main.
      REF="main"
      PAYLOAD_URL="https://raw.githubusercontent.com/openshift/release/main/${STEP_SUBDIR}/${PAYLOAD_FILE}"
      echo "[bootstrap] WARNING: blob API unavailable (HTTP ${BLOB_HTTP_CODE}), falling back to ${PAYLOAD_URL}" >&2
      echo "[bootstrap] fetching payload from ${PAYLOAD_URL} (availability fallback, digest still enforced)" >&2
      if ! curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 60 \
          "${PAYLOAD_URL}" -o "${TMP_PAYLOAD}"; then
        echo "[bootstrap] ERROR: fallback fetch failed from ${PAYLOAD_URL}" >&2
        exit 1
      fi
    else
      echo "[bootstrap] ERROR: failed to fetch payload blob ${PAYLOAD_BLOB_SHA} from ${BLOB_URL} (HTTP ${BLOB_HTTP_CODE})" >&2
      exit 1
    fi
  else
    BLOB_HTTP_CODE="$(cat "${BLOB_HTTP_CODE_FILE}" 2>/dev/null || echo "200")"
    if ! python3 - "${TMP_BLOB_JSON}" "${TMP_PAYLOAD}" "${PAYLOAD_BLOB_SHA}" <<'PYEOF'
import base64
import json
import sys
from pathlib import Path

blob_json = Path(sys.argv[1])
tmp_payload = Path(sys.argv[2])
expected_sha = sys.argv[3]

data = json.loads(blob_json.read_text())
sha = data.get("sha")
if sha != expected_sha:
    print(f"[bootstrap] ERROR: blob sha mismatch: expected {expected_sha} got {sha}", file=sys.stderr)
    sys.exit(1)
content_b64 = data.get("content") or ""
# GitHub blob API may split base64 content with newlines.
content_b64 = "".join(content_b64.split())
decoded = base64.b64decode(content_b64)
size = data.get("size")
if size is not None and len(decoded) != int(size):
    print(f"[bootstrap] ERROR: decoded size {len(decoded)} != reported size {size}", file=sys.stderr)
    sys.exit(1)
tmp_payload.write_bytes(decoded)
PYEOF
    then
      echo "[bootstrap] ERROR: failed to decode payload blob ${PAYLOAD_BLOB_SHA}" >&2
      exit 1
    fi
  fi
fi

ACTUAL_SHA256="$(sha256sum "${TMP_PAYLOAD}" | awk '{print $1}')"
if [[ "${ACTUAL_SHA256}" != "${PAYLOAD_SHA256}" ]]; then
  echo "[bootstrap] ERROR: payload sha256 mismatch: expected ${PAYLOAD_SHA256} got ${ACTUAL_SHA256} (ref=${REF:-blob:${PAYLOAD_BLOB_SHA}})" >&2
  exit 1
fi

echo "[bootstrap] payload verified (sha256=${PAYLOAD_SHA256}), executing" >&2
# Invoke the payload without exec: exec would replace this shell and defeat
# the EXIT trap above, leaking TMP_PAYLOAD on the success path. Guard the
# invocation so the payload exit code propagates through the trap.
set +e
bash "${TMP_PAYLOAD}"
PAYLOAD_RC=$?
set -e
exit "${PAYLOAD_RC}"
