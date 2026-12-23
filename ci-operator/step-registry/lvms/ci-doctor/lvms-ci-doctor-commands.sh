#!/bin/bash
set -euo pipefail

# LVMS CI doctor report for an lvm-operator release pull request.
#
# This runs as its own presubmit on the release pull request, next to the
# e2e jobs of the same release version. It watches those sibling jobs and,
# as soon as they have all finished, runs the lvms-ci doctor over the ones
# that failed. The doctor writes its own HTML report, which is published
# as this job's artifact.
#
# When every sibling job passes there is nothing to analyse: the job ends
# green without starting the doctor, so a clean release pull request costs
# nothing beyond the watching itself.
#
# The step exits nonzero when it cannot deliver its report: sibling
# results still unknown after SIBLING_WAIT_TIMEOUT, or failures found
# but no HTML report produced. The check is optional in every variant
# config, so a nonzero exit signals a doctor problem without blocking
# the merge.

echo "=== LVMS CI doctor report (release ${RELEASE_VERSION}) ==="

# ---------------------------------------------------------------------------
# 1. Only act on presubmits of release pull requests
# ---------------------------------------------------------------------------
if [[ "${JOB_TYPE:-}" != "presubmit" ]]; then
    echo "Not a presubmit (JOB_TYPE=${JOB_TYPE:-unset}) — nothing to do."
    exit 0
fi
if [[ "${PULL_BASE_REF:-}" != "${DOCTOR_BASE_REF}" ]]; then
    echo "Base branch ${PULL_BASE_REF:-unset} is not ${DOCTOR_BASE_REF} — nothing to do."
    exit 0
fi
if [[ -z "${PULL_NUMBER:-}" ]]; then
    echo "No pull request number — nothing to do."
    exit 0
fi

WORKDIR="/tmp/lvm-operator-ci-doctor.${PULL_NUMBER}.${BUILD_ID:-0}"
mkdir -p "${WORKDIR}/jobs"

GCS_BUCKET="test-platform-results-public"
GCS_API="https://storage.googleapis.com/storage/v1/b/${GCS_BUCKET}/o"
GCS_BASE="https://storage.googleapis.com/${GCS_BUCKET}"
PROW_VIEW="https://prow.ci.openshift.org/view/gs/${GCS_BUCKET}"
PR_PREFIX="pr-logs/pull/${REPO_OWNER}_${REPO_NAME}/${PULL_NUMBER}"

# ---------------------------------------------------------------------------
# 2. Find the sibling jobs of this pull request for this release version
# ---------------------------------------------------------------------------
# Every job of the release pull request is stored under the pull request's
# GCS prefix. The release version is part of the ci-operator variant, and
# so of the job name, which is what scopes this report to one version.
list_sibling_jobs() {
    curl -s --max-time 60 --retry 3 --retry-delay 5 "${GCS_API}?prefix=${PR_PREFIX}/&delimiter=/" \
        | jq -r '.prefixes[]? // empty' \
        | sed "s|${PR_PREFIX}/||; s|/$||" \
        | grep -F -- "${RELEASE_VERSION}" \
        | grep -vxF "${JOB_NAME}" \
        || true
}

# Latest build of a job, and its outcome for the commit under test.
# Prints "<build_id> <state>" where state is SUCCESS, FAILURE or PENDING.
# Builds from an earlier push of the pull request count as PENDING: the
# job is expected to run again for the current commit.
sibling_state() {
    local job="${1}" build finished revision result
    build="$(curl -s --max-time 30 "${GCS_BASE}/${PR_PREFIX}/${job}/latest-build.txt" 2>/dev/null || true)"
    if [[ -z "${build}" || "${build}" == *"<"* ]]; then
        echo " PENDING"
        return 0
    fi
    finished="$(curl -s --max-time 30 "${GCS_BASE}/${PR_PREFIX}/${job}/${build}/finished.json" 2>/dev/null || true)"
    if ! jq -e . >/dev/null 2>&1 <<< "${finished}"; then
        echo "${build} PENDING"
        return 0
    fi
    revision="$(jq -r '.revision // empty' <<< "${finished}")"
    if [[ -n "${PULL_PULL_SHA:-}" && -n "${revision}" && "${revision}" != "${PULL_PULL_SHA}" ]]; then
        echo "${build} PENDING"
        return 0
    fi
    result="$(jq -r '.result // "PENDING"' <<< "${finished}")"
    echo "${build} ${result}"
}

# ---------------------------------------------------------------------------
# 3. Wait for the sibling jobs to finish
# ---------------------------------------------------------------------------
# A job that is still queued in the build cluster has no GCS prefix yet,
# so an early scan can see an incomplete set of siblings. The set of
# visible siblings must therefore be unchanged from the previous scan
# before its all-finished state is trusted. The wait budget is measured
# as real elapsed time: counting only sleep time would let slow GCS
# requests push the wait far past SIBLING_WAIT_TIMEOUT.
wait_started="${SECONDS}"
waited=0
wait_timed_out=false
previous_signature=""
failed_jobs="[]"
while :; do
    jobs_list="$(list_sibling_jobs)"
    signature="$(sort <<< "${jobs_list}")"
    pending=0
    failed_jobs="[]"
    total=0

    while IFS= read -r job; do
        [[ -z "${job}" ]] && continue
        total=$((total + 1))
        read -r build state <<< "$(sibling_state "${job}")"
        case "${state}" in
            SUCCESS) ;;
            FAILURE|ERROR|ABORTED)
                failed_jobs="$(jq -c \
                    --arg job "${job}" \
                    --arg build "${build}" \
                    --arg url "${PROW_VIEW}/${PR_PREFIX}/${job}/${build}" \
                    --argjson pr "${PULL_NUMBER}" \
                    '. + [{job: $job, build_id: $build, url: $url, status: "FAILURE", pr_number: $pr}]' \
                    <<< "${failed_jobs}")"
                ;;
            *) pending=$((pending + 1)) ;;
        esac
    done <<< "${jobs_list}"

    failed_count="$(jq 'length' <<< "${failed_jobs}")"
    echo "[$(date -u +%H:%M:%S)] ${RELEASE_VERSION}: ${total} sibling job(s), ${pending} pending, ${failed_count} failed"

    if [[ "${total}" -gt 0 && "${pending}" -eq 0 && "${signature}" == "${previous_signature}" ]]; then
        break
    fi
    previous_signature="${signature}"

    waited=$((SECONDS - wait_started))
    if [[ "${waited}" -ge "${SIBLING_WAIT_TIMEOUT}" ]]; then
        echo "Timed out after ${waited}s waiting for sibling jobs (${pending} still pending)."
        wait_timed_out=true
        break
    fi
    sleep "${SIBLING_POLL_INTERVAL}"
done

failed_count="$(jq 'length' <<< "${failed_jobs}")"
if [[ "${failed_count}" -eq 0 ]]; then
    if [[ "${wait_timed_out}" == "true" ]]; then
        echo "ERROR: ${pending} sibling job(s) were still pending after ${waited}s and none failed; the result is incomplete, not passing."
        exit 1
    fi
    echo "No failed ${RELEASE_VERSION} presubmit jobs on this pull request — no report needed."
    exit 0
fi

echo "Failed ${RELEASE_VERSION} job(s) to analyse:"
jq -r '.[] | "  - \(.job) (\(.build_id))"' <<< "${failed_jobs}"
if [[ "${wait_timed_out}" == "true" ]]; then
    echo "WARNING: ${pending} sibling job(s) were still pending when the wait timed out; the report covers only the failures above."
fi

# ---------------------------------------------------------------------------
# 4. Run the lvms-ci doctor over the failed jobs
# ---------------------------------------------------------------------------
CLAUDE_HOME="/home/claude/.claude"
mkdir -p "${CLAUDE_HOME}"
[[ -f "${CLAUDE_HOME}/.claude.json" ]] || echo "{}" > "${CLAUDE_HOME}/.claude.json"
cat > "${CLAUDE_HOME}/settings.json" <<'EOF'
{
  "permissions": {
    "allow": [
      "Read(//tmp/**)",
      "Write(//tmp/**)",
      "Bash(bash plugins/*/scripts/*)",
      "Bash(python3 plugins/*/scripts/*)",
      "Skill(lvms-ci:*)"
    ]
  }
}
EOF

PLUGIN_DIR="${EDGE_TOOLING_DIR}/plugins/lvms-ci"
cd "${EDGE_TOOLING_DIR}"

# The doctor's prepare stage collects failures across every open release
# pull request. This job already knows exactly which jobs to look at, so
# the inputs that prepare would produce are written directly instead:
# the artifacts of the failed jobs, and the summary that the analyse
# stage reads.
echo "Downloading artifacts of the failed jobs..."
jq -c '.' <<< "${failed_jobs}" \
    | bash "${PLUGIN_DIR}/scripts/download-jobs.sh" --workdir "${WORKDIR}" \
    > "${WORKDIR}/jobs/prs-jobs.json"

# download-jobs.sh silently excludes a job whose artifacts it could not
# download; do not let a failed job drop out of the report unnoticed.
downloaded_count="$(jq 'length' "${WORKDIR}/jobs/prs-jobs.json")"
if [[ "${downloaded_count}" -lt "${failed_count}" ]]; then
    echo "WARNING: artifacts of $((failed_count - downloaded_count)) failed job(s) could not be downloaded and are missing from the report:"
    jq -r --slurpfile downloaded "${WORKDIR}/jobs/prs-jobs.json" \
        '.[] | .build_id as $b
         | select([$downloaded[0][].build_id] | index($b) | not)
         | "  - \(.job) (\(.build_id))"' <<< "${failed_jobs}"
fi

jq -n \
    --arg workdir "${WORKDIR}" \
    --arg jobs_file "${WORKDIR}/jobs/prs-jobs.json" \
    --argjson count "$(jq 'length' "${WORKDIR}/jobs/prs-jobs.json")" \
    '{workdir: $workdir, releases: [], prs: {jobs: $count, jobs_file: $jobs_file}}' \
    > "${WORKDIR}/prepare-summary.json"

echo "Running the lvms-ci doctor..."
doctor_rc=0
python3 "${PLUGIN_DIR}/scripts/run-doctor.py" \
    --releases "${RELEASE_VERSION}" \
    --workdir "${WORKDIR}" \
    --harness claude \
    --model "${CLAUDE_MODEL}" \
    --stages analyze,finalize || doctor_rc=$?
if [[ "${doctor_rc}" -ne 0 ]]; then
    echo "WARNING: the doctor reported errors (exit ${doctor_rc}); publishing whatever it produced"
fi

# ---------------------------------------------------------------------------
# 5. Publish the report the doctor produced
# ---------------------------------------------------------------------------
# Copy the reports and summaries, skipping the downloaded job artifacts.
rsync -am --no-perms \
    --exclude='artifacts/' --exclude='sos*/' --exclude='src/' \
    --include='/*/' --exclude='*/' \
    --include='*.html' --include='*.json' --include='*.txt' --include='*.log' \
    --exclude='*' \
    "${WORKDIR}/" "${ARTIFACT_DIR}/" || true

# Name the HTML report so Spyglass shows it as a tab on this job.
report="${ARTIFACT_DIR}/report-lvm-operator-ci-doctor.html"
if [[ -f "${report}" ]]; then
    cp "${report}" "${ARTIFACT_DIR}/0-lvms-ci-doctor-report-summary.html"
    echo "=== Report published: 0-lvms-ci-doctor-report-summary.html ==="
    exit 0
fi

echo "ERROR: the doctor did not produce an HTML report for ${failed_count} failed sibling job(s); partial diagnostics were kept, but the report is missing."
exit 1
