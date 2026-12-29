#!/bin/bash
# Artifact contents and model/tool output may contain credentials.
set +x
set -euo pipefail

echo "=== oc-mirror E2E Failure Analyzer ==="

JOB_NAME="${JOB_NAME:-unknown}"
BUILD_ID="${BUILD_ID:-unknown}"
JOB_TYPE="${JOB_TYPE:-}"
PULL_NUMBER="${PULL_NUMBER:-}"
REPO_OWNER="${REPO_OWNER:-}"
REPO_NAME="${REPO_NAME:-}"

if [[ -z "${TEST_NAME:-}" ]]; then
  if [[ "${JOB_NAME}" =~ (ocp-[^/]+)$ ]]; then
    TEST_NAME="${BASH_REMATCH[1]}"
  elif [[ "${JOB_NAME}" =~ (e2e-[^/]+)$ ]]; then
    TEST_NAME="${BASH_REMATCH[1]}"
  else
    echo "ERROR: TEST_NAME is empty and could not be derived from JOB_NAME=${JOB_NAME} — skipping analysis."
    exit 0
  fi
fi

if [[ "${JOB_TYPE}" == "presubmit" && -n "${PULL_NUMBER}" ]]; then
  GCS_BUCKET_PATH="pr-logs/pull/${REPO_OWNER}_${REPO_NAME}/${PULL_NUMBER}/${JOB_NAME}/${BUILD_ID}"
else
  GCS_BUCKET_PATH="logs/${JOB_NAME}/${BUILD_ID}"
fi

GCSWEB_BASE="https://gcs.ci.openshift.org/gcs/test-platform-results-public"
PROW_JOB_URL="${GCSWEB_BASE}/${GCS_BUCKET_PATH}"
ARTIFACTS_BASE="${GCSWEB_BASE}/${GCS_BUCKET_PATH}/artifacts/${TEST_NAME}"

echo "Waiting for test step artifacts in GCS (TEST_NAME=${TEST_NAME}, TEST_STEPS=${TEST_STEPS})..."
FAILURE_DETECTED=false
FAILED_STEP=""
MAX_WAIT=600
POLL_INTERVAL=15
WAITED=0

while [[ ${WAITED} -lt ${MAX_WAIT} ]]; do
  for STEP_NAME in ${TEST_STEPS}; do
    FINISHED_JSON=$(curl -sL --connect-timeout 10 --max-time 20 "${ARTIFACTS_BASE}/${STEP_NAME}/finished.json" 2>/dev/null || true)
    if echo "${FINISHED_JSON}" | jq -e '.passed == false' &>/dev/null; then
      echo "Detected failure in ${STEP_NAME}/finished.json (waited ${WAITED}s)"
      FAILURE_DETECTED=true
      FAILED_STEP="${STEP_NAME}"
      break 2
    fi
  done

  all_passed=true
  saw_any=false
  for STEP_NAME in ${TEST_STEPS}; do
    FINISHED_JSON=$(curl -sL --connect-timeout 10 --max-time 20 "${ARTIFACTS_BASE}/${STEP_NAME}/finished.json" 2>/dev/null || true)
    if echo "${FINISHED_JSON}" | jq -e '.passed == true' &>/dev/null; then
      saw_any=true
      continue
    fi
    if echo "${FINISHED_JSON}" | jq -e '.passed == false' &>/dev/null; then
      all_passed=false
      break
    fi
    all_passed=false
  done
  if [[ "${saw_any}" == "true" && "${all_passed}" == "true" ]]; then
    echo "Listed test steps passed — skipping analysis."
    exit 0
  fi

  echo "  Waiting for artifacts... (${WAITED}s/${MAX_WAIT}s)"
  sleep "${POLL_INTERVAL}"
  WAITED=$((WAITED + POLL_INTERVAL))
done

if [[ "${FAILURE_DETECTED}" == "false" ]]; then
  echo "Timed out waiting for failed-step artifacts after ${WAITED}s — skipping analysis."
  exit 0
fi

if ! command -v claude &>/dev/null; then
  echo "ERROR: Claude Code CLI not found — skipping analysis"
  exit 0
fi

echo "Claude Code CLI: $(claude --version 2>/dev/null || echo 'unknown')"
echo "Failed step: ${FAILED_STEP}"

# --- Claude session metrics (cost/tokens/timing) via agentic-ci + OTEL ---
# extract_metrics.py ships in the claude-ai-helpers image and produces the
# claude_session_metrics BigQuery autodl consumed by the CI cost dashboards.
EXTRACT_METRICS="/opt/ai-helpers/plugins/prow-agent/scripts/extract_metrics.py"
OTEL_LOG="${ARTIFACT_DIR}/claude-otel.jsonl"

# run_claude_metered <prompt> <stream_json_out> [extra claude args...]
# Runs Claude through `agentic-ci run` so an ephemeral OTEL collector captures
# cost/token/timing telemetry. Writes raw stream-json to <stream_json_out>
# (agentic-ci log lines stripped) and appends per-run OTEL to ${OTEL_LOG}.
# Honors ${CLAUDE_TIMEOUT} (a `timeout`-style duration, e.g. 1200 or 35m) when set.
# Returns the claude/agentic-ci exit code.
run_claude_metered() {
  local prompt="$1"; shift
  local out_file="$1"; shift
  local raw rc=0 timeout_cmd=()
  raw="$(mktemp)"
  [ -n "${CLAUDE_TIMEOUT:-}" ] && timeout_cmd=(timeout "${CLAUDE_TIMEOUT}")
  "${timeout_cmd[@]}" agentic-ci run \
    --backend local \
    --harness claude-code \
    --model "${CLAUDE_MODEL}" \
    --workdir "${PWD}" \
    --no-streaming \
    "${prompt}" \
    -- \
    --verbose \
    --output-format stream-json \
    "$@" \
    > "${raw}" 2>>"${ARTIFACT_DIR}/claude-agentic-ci.log" || rc=$?
  grep '^{' "${raw}" > "${out_file}" || true
  rm -f "${raw}"
  local f
  for f in /tmp/agentic-ci-run.*/claude-otel.jsonl; do
    [ -f "$f" ] && cat "$f" >> "${OTEL_LOG}"
  done
  rm -rf /tmp/agentic-ci-run.* 2>/dev/null || true
  return $rc
}

# emit_session_metrics [stream_json_out]
# Best-effort: emit ${ARTIFACT_DIR}/claude-session-metrics-autodl.json from the
# collected OTEL, enriched with identity fields from the stream-json when given.
emit_session_metrics() {
  local stream_log="${1:-}"
  [ -s "${OTEL_LOG}" ] || { echo "No OTEL data collected; skipping session metrics"; return 0; }
  [ -f "${EXTRACT_METRICS}" ] || { echo "extract_metrics.py not found; skipping session metrics"; return 0; }
  local args=("${OTEL_LOG}" "${ARTIFACT_DIR}/claude-session-metrics-autodl.json")
  [ -n "${stream_log}" ] && [ -s "${stream_log}" ] && args+=(--stream-log "${stream_log}")
  python3 "${EXTRACT_METRICS}" "${args[@]}" || echo "Warning: session metrics extraction failed"
  return 0
}

# ---------------------------------------------------------------------------
# Redact sensitive information before it ever reaches CI logs/artifacts
# ---------------------------------------------------------------------------
# Claude has Bash/Read/WebFetch access and reads build-log/gather/must-gather
# artifacts that may themselves contain leaked credentials/tokens. Never
# stream its raw tool output to stdout (Prow's build-log.txt is public);
# only a redacted report/transcript is ever left in ARTIFACT_DIR.
redact_secrets() {
  # Match literal, percent-encoded and JSON-escaped URL separators without
  # decoding whole log lines. Stop at literal authority boundaries, but keep
  # encoded delimiters in the match: %2F may be a real password character.
  # Ambiguous encoded paths/queries may be over-redacted rather than leak it.
  # Auth tokens end at ASCII whitespace, including encoded forms. Keep + in
  # token bodies: a partially form-encoded log may leave base64 + unescaped.
  # Normalize a leading + separator run so token-leading + cannot survive
  # outside the marker or be reprocessed on a second redaction pass.
  local encoded_auth_octet='%([13-9A-Fa-f][0-9A-Fa-f]|2[1-9A-Fa-f]|0[0-8EeFf])'
  local auth_space='([[:blank:]]|%20|%0[9A-Da-d]|\\+t)'
  local auth_char="([A-Za-z0-9._~+/-]|${encoded_auth_octet})"
  local auth_initial_char="([A-Za-z0-9._~/-]|${encoded_auth_octet})"
  sed -E \
    -e 's;((https?|socks[45]h?)(:|%3A)(\\*/|%2F){2})[^/?#[:space:]"<>]+(@|%40);\1[REDACTED-USERINFO]\5;gi' \
    -e "s#((Basic|Bearer)\\+)(${auth_space}|\\+)*${auth_initial_char}${auth_char}*=*#\\1[REDACTED-HTTP-AUTH]#gi" \
    -e "s#((Basic|Bearer)${auth_space}+)${auth_char}+=*#\\1[REDACTED-HTTP-AUTH]#gi" \
    -e 's/AKIA[0-9A-Z]{16}/[REDACTED-AWS-ACCESS-KEY]/g' \
    -e 's/(aws_secret_access_key[" :=]+)[A-Za-z0-9/+=]{40}/\1[REDACTED-AWS-SECRET]/g' \
    -e 's/"private_key": ?"-----BEGIN[^"]*END[^"]*"/"private_key": "[REDACTED-GCP-PRIVATE-KEY]"/g' \
    -e 's/Bearer +[A-Za-z0-9._~+-]+=*/Bearer [REDACTED-TOKEN]/g' \
    -e 's/(password[" :=]+)[^ "'"'"']+/\1[REDACTED-PASSWORD]/gi' \
    -e 's/(api[_-]?key[" :=]+)[^ "'"'"']+/\1[REDACTED-APIKEY]/gi' \
    -e 's/(token[" :=]+)[A-Za-z0-9._~+-]+=*/\1[REDACTED-TOKEN]/gi' \
    -e 's/(secret[" :=]+)[^ "'"'"']{16,}/\1[REDACTED-SECRET]/gi' \
    -e 's/eyJ[A-Za-z0-9_-]*\.eyJ[A-Za-z0-9_-]*\.[A-Za-z0-9_-]*/[REDACTED-JWT-TOKEN]/g' \
    -e 's/-----BEGIN (RSA |EC )?PRIVATE KEY-----[^-]*-----END (RSA |EC )?PRIVATE KEY-----/[REDACTED-PRIVATE-KEY]/g'
}

SYSTEM_PROMPT="IMPORTANT CI CONTEXT:
- You are running inside the CI job itself as a post-step.
- This step's artifact directory is: ${ARTIFACT_DIR}
- Other steps' artifacts (build-log, JUnit, install, gather) are available via GCS at: ${PROW_JOB_URL}
- You have network access to download artifacts from GCS using curl.
- Write the final analysis report to: ${ARTIFACT_DIR}/failure-analysis.md
- Use --fast mode (do NOT use AskUserQuestion).
- Do NOT prompt for JIRA export — just write the markdown analysis.
- Never reproduce credentials, Authorization/Proxy-Authorization values, or
  credential-bearing URLs in reports, excerpts, or tool commands. URL-encoded
  and base64-encoded authorization values are still secrets.
- Suppress sensitive values when inspecting artifacts. Cite artifact paths
  and line numbers and describe the error instead of forwarding raw excerpts.

OC-MIRROR CONTEXT:
- This step analyzes e2e jobs that install a disconnected/mirrored OpenShift
  cluster using oc-mirror to mirror the release payload into a registry.
- Depending on the workflow under test, mirroring is done either:
    * directly, mirror-to-mirror (source registry -> mirror registry) via the
      mirror-images-by-oc-mirror step (MIRROR_BIN=oc-mirror), or
    * in two phases: mirror-to-disk (source registry -> disk archive) via
      mirror-images-by-oc-mirror-to-disk, then disk-to-mirror (disk archive ->
      mirror registry, without internet access) via
      mirror-images-by-oc-mirror-from-disk.
- The cluster is installed pointing at the mirror registry using IDMS/ICSP
  generated from the mirroring step(s), then the standard openshift-e2e-test
  suite is executed through the bastion proxy.
- Prefer evidence from oc-mirror logs, install logs, build-log.txt, and junit
  results over speculation. Common failure classes: oc-mirror registry auth
  or archive errors, IDMS/ICSP mirror misconfiguration, and proxy/network
  connectivity failures during install or e2e."

echo ""
echo "Running Claude with /ci:prow-job-analysis skill..."
echo ""

set +e
CLAUDE_TIMEOUT=1200 run_claude_metered "/ci:prow-job-analysis ${PROW_JOB_URL} --fast" \
  "${ARTIFACT_DIR}/claude-failure-analysis.json" \
  --append-system-prompt "${SYSTEM_PROMPT}" \
  --allowedTools "Bash Read Write Edit Grep Glob WebFetch Skill" \
  --max-turns 100
CLAUDE_EXIT=$?
set -e

# Best-effort: emit claude-session-metrics-autodl.json from collected OTEL.
emit_session_metrics "${ARTIFACT_DIR}/claude-failure-analysis.json"

if [[ "${CLAUDE_EXIT}" -eq 124 ]]; then
  echo "Claude timed out — report may be incomplete"
fi

TOKENS_JSON=$(grep '"type":"result"' "${ARTIFACT_DIR}/claude-failure-analysis.json" 2>/dev/null \
  | head -1 \
  | jq '{
      total_cost_usd: (.total_cost_usd // 0),
      duration_ms: (.duration_ms // 0),
      num_turns: (.num_turns // 0),
      input_tokens: (.usage.input_tokens // 0),
      output_tokens: (.usage.output_tokens // 0),
      cache_read_input_tokens: (.usage.cache_read_input_tokens // 0),
      cache_creation_input_tokens: (.usage.cache_creation_input_tokens // 0)
    }' 2>/dev/null \
  || echo '{"total_cost_usd":0,"duration_ms":0,"num_turns":0,"input_tokens":0,"output_tokens":0,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}')

jq -j 'select(.type == "assistant") | .message.content[]? | select(.type == "text") | .text // empty' \
  "${ARTIFACT_DIR}/claude-failure-analysis.json" \
  | redact_secrets \
  > "${ARTIFACT_DIR}/claude-failure-analysis-text.txt" 2>/dev/null || true

echo "${TOKENS_JSON}" > "${SHARED_DIR}/claude-failure-analysis-tokens.json" 2>/dev/null || true

# Redact the report Claude wrote directly, and the raw stream-json transcript
# and agentic-ci log (which can contain full tool-call inputs/outputs from
# artifacts it read, e.g. build-log/gather/must-gather), in place before any
# of them are left in ARTIFACT_DIR for GCS upload.
for f in "${ARTIFACT_DIR}/failure-analysis.md" "${ARTIFACT_DIR}/claude-failure-analysis.json" "${ARTIFACT_DIR}/claude-agentic-ci.log"; do
  if [[ -f "${f}" ]]; then
    redact_secrets < "${f}" > "${f}.redacted" 2>/dev/null && mv "${f}.redacted" "${f}"
  fi
done

echo ""
echo "=== Failure Analysis Complete ==="
echo "Claude exit code: ${CLAUDE_EXIT}"
echo "Analysis (redacted): ${ARTIFACT_DIR}/failure-analysis.md"

exit 0
