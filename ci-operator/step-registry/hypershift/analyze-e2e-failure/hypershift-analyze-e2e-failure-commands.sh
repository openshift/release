#!/bin/bash
set -euo pipefail

echo "=== HyperShift E2E Failure Analyzer ==="

# ---------------------------------------------------------------------------
# 1. Construct GCS base path and wait for test step artifacts
# ---------------------------------------------------------------------------
JOB_NAME="${JOB_NAME:-unknown}"
BUILD_ID="${BUILD_ID:-unknown}"
JOB_TYPE="${JOB_TYPE:-}"
PULL_NUMBER="${PULL_NUMBER:-}"
REPO_OWNER="${REPO_OWNER:-}"
REPO_NAME="${REPO_NAME:-}"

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
  # Bound the run so it cannot hold the job's lease for the whole step timeout.
  # Skip the wrapper rather than fail the step if coreutils' timeout is absent.
  if [ -n "${CLAUDE_TIMEOUT:-}" ]; then
    if command -v timeout >/dev/null 2>&1; then
      timeout_cmd=(timeout "${CLAUDE_TIMEOUT}")
    else
      echo "WARNING: CLAUDE_TIMEOUT=${CLAUDE_TIMEOUT} set but 'timeout' not found; running unbounded" >&2
    fi
  fi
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

# Build GCS bucket path from CI env vars
if [[ "$JOB_TYPE" == "presubmit" ]] && [[ -n "$PULL_NUMBER" ]]; then
  GCS_BUCKET_PATH="pr-logs/pull/${REPO_OWNER}_${REPO_NAME}/${PULL_NUMBER}/${JOB_NAME}/${BUILD_ID}"
else
  GCS_BUCKET_PATH="logs/${JOB_NAME}/${BUILD_ID}"
fi

GCSWEB_BASE="https://gcs.ci.openshift.org/gcs/test-platform-results-public"
PROW_JOB_URL="${GCSWEB_BASE}/${GCS_BUCKET_PATH}"

# The sidecar uploads every step of a multi-stage test under
# <job>/<build>/artifacts/<test name>/<step name>/, where <test name> is the
# test's `as:` value in the ci-operator config. ci-operator exports exactly that
# string to each step pod as JOB_NAME_SAFE, so use it directly.
#
# Do NOT derive it from JOB_NAME. The previous `${JOB_NAME##*-main-}` only
# produced the test name for jobs built from the main branch config; for
# `pull-ci-openshift-hypershift-release-5.0-e2e-aws` there is no `-main-` to
# strip, so the whole job name was used as the directory and every artifact
# fetch below missed. gcsweb answers a nonexistent path with 200 and an empty
# body rather than a 404, so the miss was silent: `jq -e` saw no JSON, the poll
# ran to its ceiling, and the step reported "no finished.json" on jobs whose
# test step had in fact finished. This affected every release-branch job and
# every rehearse- job, which is all of them outside main.
TEST_NAME="${JOB_NAME_SAFE:-}"
if [[ -z "$TEST_NAME" ]]; then
  echo "JOB_NAME_SAFE is unset, so the test step's artifact path cannot be built — skipping analysis."
  exit 0
fi
ARTIFACTS_BASE="${GCSWEB_BASE}/${GCS_BUCKET_PATH}/artifacts/${TEST_NAME}"

# The test step's sidecar uploads artifacts to GCS asynchronously.
# Artifacts may not be available yet when this post-step starts,
# so we need to poll until they appear.
#
# Keep this wait short. ci-operator wraps the whole multi-stage test in a lease
# (pkg/steps/lease.go acquires before `pre` and releases after the last `post`
# step), so every second spent here holds the job's cluster-profile quota slice
# -- an AWS slice out of a pool of 30 -- and keeps it away from another job.
#
# The poll only needs to cover the gap between the test step's pod terminating
# and its sidecar finishing the upload, which is seconds. The case it must not
# pay full price for is a job that failed in `pre`: the test step never ran,
# finished.json will never appear, and the old 600s ceiling was burned in full
# before exiting without any analysis. That is the common case exactly when the
# AWS pool is already exhausted, so the old value fed the contention it was
# caught in. Nothing distinguishes "not uploaded yet" from "never ran" -- a
# step's build-log.txt and finished.json are uploaded together when it ends,
# and no started.json is written per step -- so the wait is simply bounded.
# Known test step names used by workflows that include this analyzer.
TEST_STEPS="hypershift-aws-run-e2e-nested hypershift-azure-run-e2e hypershift-azure-run-e2e-self-managed"

echo "Waiting for test step artifacts in GCS under ${ARTIFACTS_BASE}/ ..."
FAILURE_DETECTED=false
FAILED_STEP=""
MAX_WAIT=120  # 2 minutes; the upload takes seconds, see the note above
POLL_INTERVAL=10
WAITED=0

while [[ $WAITED -lt $MAX_WAIT ]]; do
  for STEP_NAME in $TEST_STEPS; do
    FINISHED_JSON=$(curl -sL "${ARTIFACTS_BASE}/${STEP_NAME}/finished.json" 2>/dev/null || true)
    if echo "$FINISHED_JSON" | jq -e '.passed == false' &>/dev/null; then
      echo "Detected test failure in ${STEP_NAME}/finished.json (waited ${WAITED}s)"
      FAILURE_DETECTED=true
      FAILED_STEP="$STEP_NAME"
      break 2
    elif echo "$FINISHED_JSON" | jq -e '.passed == true' &>/dev/null; then
      echo "Test step ${STEP_NAME} passed — skipping analysis."
      exit 0
    fi
  done

  echo "  Waiting for artifacts... (${WAITED}s/${MAX_WAIT}s)"
  sleep "$POLL_INTERVAL"
  WAITED=$((WAITED + POLL_INTERVAL))
done

if [[ "$FAILURE_DETECTED" == "false" ]]; then
  echo "No finished.json under ${ARTIFACTS_BASE}/ for any of [${TEST_STEPS}] after ${WAITED}s — skipping analysis."
  echo "This is expected when the job failed before the test phase (so the test step never ran),"
  echo "and when the test step is not one this analyzer knows about."
  echo "If the test step did run, check that it is named above and that the path printed is the"
  echo "one holding its artifacts (JOB_NAME_SAFE=${JOB_NAME_SAFE:-<unset>})."
  exit 0
fi

# ---------------------------------------------------------------------------
# 2. Verify Claude Code CLI
# ---------------------------------------------------------------------------
if ! command -v claude &>/dev/null; then
  echo "ERROR: Claude Code CLI not found — skipping analysis"
  exit 0
fi

echo "Claude Code CLI: $(claude --version 2>/dev/null || echo 'unknown')"

# ---------------------------------------------------------------------------
# 3. Clone ai-helpers and set up skill
# ---------------------------------------------------------------------------
echo "Cloning ai-helpers repository..."
git clone --depth 1 https://github.com/openshift-eng/ai-helpers /tmp/ai-helpers

SKILL_FILE="/tmp/ai-helpers/plugins/ci/skills/prow-job-analyze-test-failure/SKILL.md"

if [[ ! -f "$SKILL_FILE" ]]; then
  echo "ERROR: Skill file not found at $SKILL_FILE — skipping analysis"
  exit 0
fi

# Load both command and skill content as system prompt (skill has the implementation details)
SKILL_CONTENT=$(cat "$SKILL_FILE")

# Also load dependent skills that are referenced
FETCH_PROWJOB_SKILL="/tmp/ai-helpers/plugins/ci/skills/fetch-prowjob-json/SKILL.md"
FETCH_PROWJOB_CONTENT=""
if [[ -f "$FETCH_PROWJOB_SKILL" ]]; then
  FETCH_PROWJOB_CONTENT=$(cat "$FETCH_PROWJOB_SKILL")
fi

echo "Skill files loaded."

# ---------------------------------------------------------------------------
# 4. Run Claude with the skill
# ---------------------------------------------------------------------------
echo "Prow job URL: $PROW_JOB_URL"
echo "Failed step: $FAILED_STEP"

# Build the system prompt from skill content
SYSTEM_PROMPT="You are analyzing a CI test failure using the Prow Job Analyze Test Failure skill.

IMPORTANT CI CONTEXT:
- You are running inside the CI job itself as a post-step.
- This step's artifact directory is: ${ARTIFACT_DIR}
- Other steps' artifacts (build-log, JUnit, intervals) are available via GCS at: ${PROW_JOB_URL}
- You have network access to download artifacts from GCS using curl or gcloud.
- Use --fast mode (skip must-gather prompting — do NOT use AskUserQuestion).
- Write the final analysis report to: ${ARTIFACT_DIR}/failure-analysis.md
- Do NOT prompt for JIRA export — just write the markdown analysis.

REFERENCED SKILLS:
${SKILL_CONTENT}

DEPENDENT SKILL - Fetch ProwJob JSON:
${FETCH_PROWJOB_CONTENT}"

USER_PROMPT="${PROW_JOB_URL} --fast"

echo ""
echo "Running Claude with /ci:prow-job-analyze-test-failure skill..."
echo ""

set +e
run_claude_metered "$USER_PROMPT" "${ARTIFACT_DIR}/claude-failure-analysis.json" \
  --system-prompt "$SYSTEM_PROMPT" \
  --allowedTools "Bash Read Write Grep Glob WebFetch" \
  --max-turns 100
CLAUDE_EXIT=$?
set -e

# ---------------------------------------------------------------------------
# 5. Extract token usage and generate HTML report
# ---------------------------------------------------------------------------

# Extract token usage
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

COST=$(echo "$TOKENS_JSON" | jq -r '.total_cost_usd // 0')
DURATION_MS=$(echo "$TOKENS_JSON" | jq -r '.duration_ms // 0')
DURATION_S=$((DURATION_MS / 1000))
NUM_TURNS=$(echo "$TOKENS_JSON" | jq -r '.num_turns // 0')
INPUT_TOKENS=$(echo "$TOKENS_JSON" | jq -r '.input_tokens // 0')
OUTPUT_TOKENS=$(echo "$TOKENS_JSON" | jq -r '.output_tokens // 0')

# Read the markdown analysis if it was written
ANALYSIS_MD=""
if [[ -f "${ARTIFACT_DIR}/failure-analysis.md" ]]; then
  ANALYSIS_MD=$(cat "${ARTIFACT_DIR}/failure-analysis.md")
fi

# Extract Claude text output
jq -j 'select(.type == "assistant") | .message.content[]? | select(.type == "text") | .text // empty' \
  "${ARTIFACT_DIR}/claude-failure-analysis.json" \
  > "${ARTIFACT_DIR}/claude-failure-analysis-text.txt" 2>/dev/null || true

# Save token usage to SHARED_DIR for potential report aggregation
echo "$TOKENS_JSON" > "${SHARED_DIR}/claude-failure-analysis-tokens.json" 2>/dev/null || true

# Generate HTML report
cat > "${ARTIFACT_DIR}/failure-analysis-report.html" <<'HTMLEOF'
<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<title>E2E Failure Analysis Report</title>
<style>
  body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; max-width: 960px; margin: 0 auto; padding: 20px; background: #f5f5f5; }
  .card { background: white; border-radius: 8px; padding: 20px; margin-bottom: 16px; box-shadow: 0 1px 3px rgba(0,0,0,0.12); }
  h1 { color: #d32f2f; }
  h2 { color: #333; border-bottom: 2px solid #eee; padding-bottom: 8px; }
  .meta { color: #666; font-size: 14px; }
  .meta span { margin-right: 20px; }
  .cost { color: #1565c0; font-weight: bold; }
  pre { background: #263238; color: #eeffff; padding: 16px; border-radius: 4px; overflow-x: auto; white-space: pre-wrap; }
  .analysis { line-height: 1.6; }
  .badge { display: inline-block; padding: 2px 8px; border-radius: 4px; font-size: 12px; font-weight: bold; }
  .badge-fail { background: #ffcdd2; color: #c62828; }
</style>
</head>
<body>
HTMLEOF

cat >> "${ARTIFACT_DIR}/failure-analysis-report.html" <<EOF
<h1>E2E Failure Analysis Report</h1>
<div class="card">
  <h2>Job Information</h2>
  <div class="meta">
    <span><strong>Job:</strong> ${JOB_NAME}</span><br>
    <span><strong>Build ID:</strong> ${BUILD_ID}</span><br>
    <span><strong>Prow URL:</strong> <a href="${PROW_JOB_URL}">${PROW_JOB_URL}</a></span><br>
    <span><strong>Status:</strong> <span class="badge badge-fail">FAILURES DETECTED</span></span>
  </div>
</div>

<div class="card">
  <h2>Analysis Cost</h2>
  <div class="meta">
    <span><strong>Model:</strong> ${CLAUDE_MODEL}</span>
    <span><strong>Turns:</strong> ${NUM_TURNS}</span>
    <span><strong>Duration:</strong> ${DURATION_S}s</span>
    <span class="cost">Cost: \$${COST}</span><br>
    <span><strong>Input tokens:</strong> ${INPUT_TOKENS}</span>
    <span><strong>Output tokens:</strong> ${OUTPUT_TOKENS}</span>
  </div>
</div>

<div class="card">
  <h2>Analysis</h2>
  <div class="analysis">
    <pre>${ANALYSIS_MD:-"Analysis not available. Check claude-failure-analysis.log for errors."}</pre>
  </div>
</div>

</body>
</html>
EOF

# ---------------------------------------------------------------------------
# 6. Post PR comment with link to report (presubmit jobs only)
# ---------------------------------------------------------------------------
if [[ "$JOB_TYPE" == "presubmit" ]] && [[ -n "$PULL_NUMBER" ]] && [[ -n "${REPO_OWNER}" ]] && [[ -n "${REPO_NAME}" ]]; then
  echo "Posting failure analysis comment to PR #${PULL_NUMBER}..."

  # Generate GitHub App token
  GITHUB_APP_CREDS_DIR="/var/run/claude-code-service-account"
  APP_ID_FILE="${GITHUB_APP_CREDS_DIR}/app-id"
  PRIVATE_KEY_FILE="${GITHUB_APP_CREDS_DIR}/private-key"
  INSTALLATION_ID_FILE="${GITHUB_APP_CREDS_DIR}/o-h-installation-id"

  if [[ -f "$APP_ID_FILE" ]] && [[ -f "$PRIVATE_KEY_FILE" ]] && [[ -f "$INSTALLATION_ID_FILE" ]]; then
    APP_ID=$(cat "$APP_ID_FILE")
    INSTALL_ID=$(cat "$INSTALLATION_ID_FILE")

    # Disable tracing due to token handling
    [[ $- == *x* ]] && WAS_TRACING=true || WAS_TRACING=false
    set +x

    NOW=$(date +%s)
    IAT=$((NOW - 60))
    EXP=$((NOW + 600))
    HEADER=$(echo -n '{"alg":"RS256","typ":"JWT"}' | base64 | tr -d '=' | tr '/+' '_-' | tr -d '\n')
    PAYLOAD=$(echo -n "{\"iat\":${IAT},\"exp\":${EXP},\"iss\":\"${APP_ID}\"}" | base64 | tr -d '=' | tr '/+' '_-' | tr -d '\n')
    SIGNATURE=$(echo -n "${HEADER}.${PAYLOAD}" | openssl dgst -sha256 -sign "$PRIVATE_KEY_FILE" | base64 | tr -d '=' | tr '/+' '_-' | tr -d '\n')
    JWT="${HEADER}.${PAYLOAD}.${SIGNATURE}"

    GITHUB_TOKEN=$(curl -s -X POST \
      -H "Authorization: Bearer ${JWT}" \
      -H "Accept: application/vnd.github+json" \
      "https://api.github.com/app/installations/${INSTALL_ID}/access_tokens" \
      | jq -r '.token')

    $WAS_TRACING && set -x

    if [[ -n "$GITHUB_TOKEN" ]] && [[ "$GITHUB_TOKEN" != "null" ]]; then
      export GITHUB_TOKEN

      # Construct the report URL (artifacts will be uploaded to GCS after post steps complete)
      # The step name in the artifact path matches the test name from ci-operator config
      # For presubmit jobs, we need to figure out the test target name
      REPORT_URL="${ARTIFACTS_BASE}/hypershift-analyze-e2e-failure/artifacts/failure-analysis-report.html"

      # Build a concise summary for the PR comment
      COMMENT_BODY="$(cat <<COMMENTEOF
### AI Test Failure Analysis

**Job**: \`${JOB_NAME}\` | **Build**: \`${BUILD_ID}\` | **Cost**: \$${COST} | **Failed step**: \`${FAILED_STEP}\`

[View full analysis report](${REPORT_URL})

---
<sub>Generated by [hypershift-analyze-e2e-failure](https://github.com/openshift/release/tree/main/ci-operator/step-registry/hypershift/analyze-e2e-failure) post-step using Claude ${CLAUDE_MODEL}</sub>
COMMENTEOF
)"

      gh pr comment "$PULL_NUMBER" \
        --repo "${REPO_OWNER}/${REPO_NAME}" \
        --body "$COMMENT_BODY" 2>/dev/null \
        && echo "PR comment posted successfully" \
        || echo "Warning: Failed to post PR comment"
    else
      echo "Warning: Could not generate GitHub App token — skipping PR comment"
    fi
  else
    echo "Warning: GitHub App credentials not available — skipping PR comment"
  fi
else
  echo "Not a presubmit job or missing PR info — skipping PR comment"
fi

# Emit Claude session cost/token metrics autodl (best-effort; never fails the step)
emit_session_metrics "${ARTIFACT_DIR}/claude-failure-analysis.json"

echo ""
echo "=== Failure Analysis Complete ==="
echo "Claude exit code: $CLAUDE_EXIT"
echo "Cost: \$${COST}"
echo "Duration: ${DURATION_S}s"
echo "Report: ${ARTIFACT_DIR}/failure-analysis-report.html"
echo "Analysis: ${ARTIFACT_DIR}/failure-analysis.md"

# Always exit 0 — this is a best-effort post step
exit 0
