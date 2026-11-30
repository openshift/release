#!/bin/bash
# Validates z-stream release PRs for openshift/lvm-operator.
#
# Scope: PRs against the 'release-management' branch that only touch
# releases/lvm-operator-(rhba|catalog)-vX.Y.Z.yaml with Z > 0.
# Anything else is skipped (exit 0).
#
# Checks (rhba/bundle releases - release-notes content only; structural
# fields like namespace/releasePlan/snapshot are validated against the real
# Konflux cluster by the required release-dry-run presubmit):
#   - description: present, TODO placeholder filled, CVE ids mentioned in
#     the prose match the structured cves list, grammar/spelling/style on
#     the hand-written delta checked LOCALLY with vale and the Red Hat
#     documentation style package (no network calls; error- and
#     warning-level findings fail the run, suggestions are advisory)
#   - CVEs: well-formed, exist in the Red Hat security data API, no
#     duplicates, not previously declared by an earlier patch release of
#     the same stream (structured declarations fail; prose-only mentions
#     in pre-convention releases warn)
#   - fixed bugs (needs Jira creds): well-formed, exist, Verified or
#     Closed/Done (release-owner rule), LVMS component, targeted at the
#     stream via Target Version/fixVersions (summaries are unreliable -
#     cloned bugs keep old titles), CVE set from Jira's structured CVE
#     field matches the CVE set in release notes
#   - advisory: open CVE trackers for the stream (warning only)
#
# Catalog-only releases carry no docs-relevant content and pass trivially.
#
# This job is read-only: it never writes to GitHub or Jira. Applying the
# docs-approved label stays manual; automated labeling, if ever wanted, is
# a separate follow-up.
#
# Revision safety: in CI the exact commits prow reports on (PULL_BASE_SHA /
# PULL_PULL_SHA) are used, the file list is derived from git at the merge
# base, and the checked-out commit is verified to match - a push during the
# run aborts the job instead of validating a mix of revisions. Untrusted
# input (CVE ids, issue ids) is strictly validated before it reaches any
# URL or JQL, and Jira ticket data is never written to the (public) logs.
#
# Environment:
#   PR_NUMBER / PULL_NUMBER  PR to validate (or pass --pr N)
#   JIRA_TOKEN, JIRA_EMAIL   Jira Cloud API token + account email for the bug
#                            checks. In CI these are read from mounted
#                            credential files (JIRA_CREDS_DIR, default
#                            /var/run/microshift-dev-access-keys, files
#                            'jira_token' and 'jira_username') - the same
#                            credentials the microshift/lvms CI doctor steps
#                            use. Missing credentials make the Jira checks
#                            NOT VERIFIED and fail the run.
#   VALE_STYLES              path to the vendored vale styles (default
#                            /usr/local/share/vale/styles, where the
#                            edge-tooling-ai-helpers image installs the
#                            Red Hat documentation style package)
#   GH_TOKEN                 optional token for GitHub API reads (rate
#                            limits); not required for public repos
#
# Exit codes: 0 = passed with all required checks verified, or out of scope;
#             1 = validation failed OR a required check could not be verified;
#             2 = error. A nonzero exit on an optional presubmit does not
#             block Tide - it only marks the check red on the PR.
set -uo pipefail
# Explicitly disable errexit: the CI step wrapper may source this script
# with -e already active, and this script manages error handling itself
# (deliberate exit codes + the RESULT summary). Under a wrapper's -e, the
# first command that legitimately returns nonzero would kill the script
# silently - diff exits 1 whenever the compared descriptions differ.
set +e

ORG="${ORG:-openshift}"
REPO="${REPO:-lvm-operator}"
JIRA_TOKEN="${JIRA_TOKEN:-}"
JIRA_EMAIL="${JIRA_EMAIL:-}"
CVE_API="${CVE_API:-https://access.redhat.com/hydra/rest/securitydata/cve}"
JIRA_API="${JIRA_API:-https://redhat.atlassian.net/rest/api/2}"
# Local prose linting: vale with the Red Hat documentation style package
# (vendored in the edge-tooling-ai-helpers image). The check runs entirely
# offline - public grammar APIs such as LanguageTool's prohibit automated
# requests, so nothing is sent anywhere.
VALE_STYLES="${VALE_STYLES:-/usr/local/share/vale/styles}"

# TODO: remove before merge - test override to rehearse this job against
# an existing lvm-operator PR. The unset forces revision data to come from
# the GitHub API for the PR below even if prow provides SHAs for the
# triggering PR.
PULL_NUMBER=4133
ZSTREAM_VERSION=4.22.1
unset PULL_PULL_SHA PULL_BASE_SHA
echo "test override active: PULL_NUMBER=${PULL_NUMBER} ZSTREAM_VERSION=${ZSTREAM_VERSION}"

# TODO: remove after openshift-eng/edge-tooling#354 merges and the image is
# rebuilt - fetch vale and the Red Hat styles from that unmerged PR, since
# the CI image does not carry them yet (same test pattern as #84859 used
# for unreleased edge-tooling changes).
git clone --quiet --depth 1 https://github.com/openshift-eng/edge-tooling.git /tmp/edge-tooling
git -C /tmp/edge-tooling fetch --quiet --depth 1 origin pull/354/head
git -C /tmp/edge-tooling checkout --quiet FETCH_HEAD
# CI pods run unprivileged: install into a writable prefix instead of the
# default /usr/local that install_vale uses for image builds.
# shellcheck disable=SC1091  # cloned at runtime, not present at lint time
( export VALE_INSTALL_PREFIX=/tmp/vale-install
  source /tmp/edge-tooling/images/install_tools.sh
  install_vale ) \
  || echo "WARN: vale install from edge-tooling#354 failed; grammar check will report not available"
export PATH="/tmp/vale-install/bin:${PATH}"
# Only redirect to the bootstrapped styles when the caller did not supply
# their own VALE_STYLES and the bootstrap install actually provided them;
# an explicit caller value always wins.
if [ "${VALE_STYLES:-}" = "/usr/local/share/vale/styles" ] && [ -d /tmp/vale-install/share/vale/styles ]; then
  export VALE_STYLES="/tmp/vale-install/share/vale/styles"
fi

FAILURES=0
WARNINGS=0
REQUIRED_SKIPPED=0   # required checks that could not run; fails the run
NOTES=()             # per-check outcome lines for the job log summary
declare -A PR_CVE_CLAIMS=()   # cve -> file, across all rhba manifests in this PR

# Line-level execution trace for diagnosability: prow collects $ARTIFACT_DIR.
# Records ONLY line numbers (no variable expansions), so secrets cannot leak
# into the public artifacts; the last line of the trace is where a run died.
TRACE_FILE="${ARTIFACT_DIR:-/tmp}/lvms-docs-approve-trace.log"
rc=0   # exit code, recorded by the EXIT trap
if (printf '' >> "$TRACE_FILE") 2>/dev/null; then
  trap 'echo "L${LINENO}" >> "$TRACE_FILE"' DEBUG
  set -o functrace   # DEBUG traps do not inherit into functions by default
fi

fail() { echo "FAIL: $*" >&2; FAILURES=$((FAILURES + 1)); }
warn() { echo "WARN: $*"; WARNINGS=$((WARNINGS + 1)); }
ok()   { echo "  ok: $*"; }
note() { NOTES+=("$1"); echo "  note: $1"; }

# ---------------------------------------------------------------------------
# Argument / environment resolution
# ---------------------------------------------------------------------------
PR_NUMBER="${PR_NUMBER:-${PULL_NUMBER:-}}"
while [ $# -gt 0 ]; do
  case "$1" in
    --pr) PR_NUMBER="$2"; shift 2 ;;
    *) shift ;;
  esac
done
[ -z "$PR_NUMBER" ] && { echo "error: no PR number (use --pr N or PR_NUMBER/PULL_NUMBER env)" >&2; exit 2; }

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
# The Release YAML files are small and generated from a fixed template
# (hack/generate-release.sh), so anchored awk extraction is sufficient and
# avoids depending on yq or python+pyyaml in the CI image.
yaml_description_stream() { # stdin - the block after 'description: |' (8-space indent)
  awk '/^      description: \|/ { f=1; next } f && /^      [a-zA-Z]/ { exit } f { sub(/^        /, ""); print }'
}
yaml_description() { # $1: file - the block after 'description: |' (8-space indent)
  yaml_description_stream < "$1"
}
yaml_cve_keys_stream() { # stdin - values of the list '- key:' entries under cves
  awk '/^      cves:/ { f=1; next } f && /^      [a-zA-Z]/ { exit } f && /- key:/ { print $3 }'
}
yaml_cve_keys() { # $1: file - values of the list '- key:' entries under cves
  yaml_cve_keys_stream < "$1"
}
yaml_fixed_ids() { # $1: file - values of the list '- id:' entries under issues.fixed
  awk '/^      issues:/ { f=1; next }
       f && /^      [a-zA-Z]/ && !/^      issues:/ { exit }
       f && /^        fixed:/ { g=1; next }
       g && /^        [a-zA-Z]/ { g=0; next }
       g && /- id:/ { print $3 }' "$1"
}
yaml_release_plan() { # $1: file - value of the 2-space-indented releasePlan line
  awk '$0 ~ "^  releasePlan:" { sub(/^  [^:]+:[ ]*/, ""); print; exit }' "$1"
}
github_get() { # $1: url; prints body + http code on last line
  local auth=()
  case "$1" in
    https://api.github.com/*)
      [ -n "${GH_TOKEN:-}" ] && auth=(-H "Authorization: Bearer ${GH_TOKEN}") ;;
  esac
  curl -sS --max-time 30 -w '\n%{http_code}' "${auth[@]}" "$1"
}
github_get_json() { # $1: url; prints body, fails on http != 200
  local out code
  out=$(github_get "$1") || return 1
  code=$(tail -n1 <<<"$out")
  [ "$code" = "200" ] || return 1
  sed '$d' <<<"$out"
}

# Jira credentials: env vars for local runs, or the same mounted credential
# files the microshift/lvms CI doctor steps use (redhat-et collection,
# microshift-dev-access-keys group: 'jira_token' and 'jira_username' files,
# Jira Cloud at redhat.atlassian.net, Basic auth).
JIRA_CREDS_DIR="${JIRA_CREDS_DIR:-/var/run/microshift-dev-access-keys}"
if [ -z "$JIRA_TOKEN" ] && [ -f "${JIRA_CREDS_DIR}/jira_token" ]; then
  JIRA_TOKEN=$(cat "${JIRA_CREDS_DIR}/jira_token")
  [ -f "${JIRA_CREDS_DIR}/jira_username" ] && JIRA_EMAIL=$(cat "${JIRA_CREDS_DIR}/jira_username")
fi
jira_auth=()
if [ -n "$JIRA_TOKEN" ]; then
  jira_auth=(-u "${JIRA_EMAIL}:${JIRA_TOKEN}")
fi

skip() {
  echo "SKIP: $* - not validating (docs approval remains manual for this PR)"
  exit 0
}

# ---------------------------------------------------------------------------
# Revision resolution and repo verification
# ---------------------------------------------------------------------------
echo "=== lvm-operator doc validation for z-stream release PRs (PR #${PR_NUMBER}) ==="

# In CI, prow provides the exact commits this run reports on. Using them (and
# deriving the file list from git) guarantees the file list, the checked-out
# content and the reported revision cannot disagree when the PR is pushed to
# mid-run. Locally (no prow env) the GitHub API is the source.
if [ -n "${PULL_PULL_SHA:-}" ] && [ -n "${PULL_BASE_SHA:-}" ]; then
  if [ -n "${REPO_NAME:-}" ] && [ "${REPO_NAME}" != "${REPO}" ]; then
    echo "error: job runs against repo '${REPO_NAME}', expected '${REPO}'" >&2
    exit 2
  fi
  if [ -n "${REPO_OWNER:-}" ] && [ "${REPO_OWNER}" != "${ORG}" ]; then
    echo "error: job runs against org '${REPO_OWNER}', expected '${ORG}'" >&2
    exit 2
  fi
  BASE_SHA="${PULL_BASE_SHA}"
  HEAD_SHA="${PULL_PULL_SHA}"
  BASE_REF="${PULL_BASE_REF:-}"
else
  PR_JSON=$(github_get_json "https://api.github.com/repos/${ORG}/${REPO}/pulls/${PR_NUMBER}") \
    || { echo "error: cannot fetch PR ${PR_NUMBER}" >&2; exit 2; }
  BASE_REF=$(jq -r '.base.ref' <<<"$PR_JSON")
  BASE_SHA=$(jq -r '.base.sha' <<<"$PR_JSON")
  HEAD_SHA=$(jq -r '.head.sha' <<<"$PR_JSON")
fi
echo "base: ${BASE_REF:-unknown} (${BASE_SHA:0:12})  head: ${HEAD_SHA:0:12}"

[ "$BASE_REF" = "release-management" ] || skip "PR targets '${BASE_REF}', not release-management"

# ---------------------------------------------------------------------------
# Check out the exact revisions
# ---------------------------------------------------------------------------
WORKDIR=$(mktemp -d /tmp/lvms-docs-approve-XXXXXX)
trap 'rc=$?; [ -n "${TRACE_FILE:-}" ] && echo "EXIT rc=${rc}" >> "$TRACE_FILE"; rm -rf "$WORKDIR"' EXIT
git clone --quiet --depth 1 -b release-management "https://github.com/${ORG}/${REPO}.git" "$WORKDIR/repo" \
  || { echo "error: cannot clone ${ORG}/${REPO}" >&2; exit 2; }
git -C "$WORKDIR/repo" fetch --quiet --depth 1 origin "${BASE_SHA}" \
  || { echo "error: cannot fetch base commit ${BASE_SHA}" >&2; exit 2; }
git -C "$WORKDIR/repo" fetch --quiet --depth 1 origin "pull/${PR_NUMBER}/head" \
  || { echo "error: cannot fetch PR head" >&2; exit 2; }
if [ "$(git -C "$WORKDIR/repo" rev-parse FETCH_HEAD)" != "$HEAD_SHA" ]; then
  echo "error: PR head moved during this run (expected ${HEAD_SHA}), aborting - retrigger the job" >&2
  exit 2
fi
git -C "$WORKDIR/repo" checkout --quiet "$HEAD_SHA" \
  || { echo "error: cannot check out ${HEAD_SHA}" >&2; exit 2; }
REPO_DIR="$WORKDIR/repo"

# The file list must reflect what the PR changes relative to where it
# branched (three-dot semantics, like GitHub's own files view). BASE_SHA is
# the base branch head and is NOT necessarily an ancestor of the PR head, so
# a plain BASE..HEAD diff also shows base-side changes the PR does not make.
# Diff from the merge base instead, deepening the shallow fetch until one
# is found.
MB=""
for depth in 50 200 1000; do
  git -C "$WORKDIR/repo" fetch --quiet --depth "${depth}" origin "${BASE_SHA}" "${HEAD_SHA}" 2>/dev/null || true
  if MB=$(git -C "$WORKDIR/repo" merge-base "${BASE_SHA}" "${HEAD_SHA}" 2>/dev/null) && [ -n "$MB" ]; then
    break
  fi
done
if [ -z "$MB" ]; then
  echo "error: cannot find a merge base between ${BASE_SHA} and ${HEAD_SHA}" >&2
  exit 2
fi
echo "merge-base: ${MB:0:12}"

# ---------------------------------------------------------------------------
# Scope: derive the file list from git between the merge base and the head
# ---------------------------------------------------------------------------
# rhba files carry a 'v' before the version, catalog files do not:
#   lvm-operator-rhba-v4.20.3.yaml   lvm-operator-catalog-4.20.3.yaml
RELEASE_RE='^releases/lvm-operator-(rhba-v|catalog-)([0-9]+)\.([0-9]+)\.([0-9]+)\.yaml$'

RHBA_FILES=()
CATALOG_FILES=()
DIFF_OUT=$(git -C "$REPO_DIR" diff --name-status "${MB}" "${HEAD_SHA}") \
  || { echo "error: cannot diff ${MB}..${HEAD_SHA}" >&2; exit 2; }
while IFS=$'\t' read -r st p; do
  [ -z "$p" ] && continue
  [ "$st" = "D" ] && skip "PR deletes $p"
  [[ "$p" =~ $RELEASE_RE ]] || skip "PR touches non-release path $p (mixed PRs keep manual docs approval)"
  if [[ "$p" =~ ^releases/lvm-operator-rhba-v ]]; then
    # z-stream check per file: a minor (X.Y.0) release anywhere in the PR
    # makes the whole PR out of scope (the docs team reviews those manually).
    z=$(basename "$p" .yaml | awk -F. '{print $NF}')
    [ "$z" != "0" ] || skip "minor release (X.Y.0) in $p - docs team reviews these manually"
    RHBA_FILES+=("$p")
  else
    CATALOG_FILES+=("$p")
  fi
done <<< "$DIFF_OUT"
if [ ${#RHBA_FILES[@]} -eq 0 ] && [ ${#CATALOG_FILES[@]} -eq 0 ]; then
  # An empty diff means something went wrong upstream (a real PR always
  # changes something); never let that pass silently as a green run.
  echo "error: no changed files found between ${MB} and ${HEAD_SHA}" >&2
  exit 2
fi

# ---------------------------------------------------------------------------
# Catalog releases: no docs-relevant content. Catalog Release objects carry
# no releaseNotes data, and their structure (namespace, releasePlan,
# snapshot, name uniqueness) is validated against the real Konflux cluster
# by the required release-dry-run presubmit.
# ---------------------------------------------------------------------------
validate_catalog() { # $1: catalog file path
  local f="$1" plan
  if grep -q '^  data:' "${REPO_DIR}/${f}"; then
    warn "$f: catalog release carries spec.data (generator normally strips it)"
  fi
  plan=$(yaml_release_plan "${REPO_DIR}/${f}")
  [[ "$plan" == lvm-operator-catalog-production-releaseplan-* ]] \
    || warn "$f: releasePlan '$plan' is not a catalog production plan (structure enforced by release-dry-run)"
  ok "$f: catalog release - no docs-relevant content (structure covered by release-dry-run)"
}

# ---------------------------------------------------------------------------
# Full validation (rhba/bundle Release objects)
# ---------------------------------------------------------------------------
validate_rhba() { # $1: rhba file path
  local f="$1" ver stream jira_tag desc
  f="$1"
  ver=$(basename "$f" .yaml | sed 's/^lvm-operator-rhba-v//')
  stream=$(echo "$ver" | cut -d. -f1,2)          # 4.20
  # jira_tag is derived from the filename, which the scope regex already
  # restricted to digits and dots, so it cannot inject into the JQL below.
  jira_tag="lvms-operator-${stream}"             # lvms-operator-4.20

  echo "--- validating $f (stream ${stream}) ---"

  # Structural fields (namespace, releasePlan, snapshot, metadata.name) are
  # validated against the real Konflux cluster by the required
  # release-dry-run presubmit; this job checks only the release-notes content.

  if [ ${#CATALOG_FILES[@]} -eq 0 ]; then
    warn "no catalog release file in this PR (usual practice is rhba + catalog together)"
  fi
  local plan
  plan=$(yaml_release_plan "${REPO_DIR}/${f}")
  [[ "$plan" == lvm-operator-production-releaseplan-* ]] \
    || warn "$f: releasePlan '$plan' is not an operator production plan (structure enforced by release-dry-run)"

  # -- description ----------------------------------------------------------
  desc=$(yaml_description "${REPO_DIR}/${f}")
  [ -n "$desc" ] || fail "$f: empty releaseNotes.description"
  grep -q '{!! TODO !!}' <<<"$desc" && fail "$f: description still contains the {!! TODO !!} placeholder"
  ok "description present and placeholder filled"

  # -- CVE list -------------------------------------------------------------
  local CVES=()
  mapfile -t CVES < <(yaml_cve_keys "${REPO_DIR}/${f}")
  if [ ${#CVES[@]} -eq 0 ] || { [ ${#CVES[@]} -eq 1 ] && [ -z "${CVES[0]}" ]; }; then
    # A release without security content is legitimate (e.g. a plain image
    # refresh); the Jira completeness check is the real guard against
    # missing CVEs, so only warn here.
    warn "$f: no CVEs listed in releaseNotes - verify this release truly has no security content"
    note "CVE list: EMPTY (verify this release has no security content)"
  else
    local cve sev code body verified=0 notverified=0
    # duplicates within the list
    local -A seen=()
    for cve in "${CVES[@]}"; do
      [ -z "$cve" ] && continue
      [ -n "${seen[$cve]:-}" ] && fail "$f: duplicate CVE entry $cve"
      seen[$cve]=1
    done
    for cve in "${CVES[@]}"; do
      # untrusted input: validate the shape before it reaches a URL
      [[ "$cve" =~ ^CVE-[0-9]{4}-[0-9]{4,7}$ ]] || { fail "$f: malformed CVE id '$cve'"; continue; }
      body=$(github_get "${CVE_API}/${cve}.json") || { warn "$f: CVE API unreachable, cannot verify $cve"; notverified=$((notverified+1)); REQUIRED_SKIPPED=$((REQUIRED_SKIPPED+1)); continue; }
      code=$(tail -n1 <<<"$body")
      sev=$(sed '$d' <<<"$body" | jq -r '.threat_severity // empty')
      if [ "$code" = "404" ]; then
        fail "$f: $cve not found in the Red Hat CVE database"
      elif [ "$code" != "200" ]; then
        warn "$f: CVE API returned HTTP $code for $cve, cannot verify"
        notverified=$((notverified+1))
        REQUIRED_SKIPPED=$((REQUIRED_SKIPPED+1))
      elif [ -z "$sev" ]; then
        fail "$f: $cve has no severity data in the Red Hat CVE database"
      else
        ok "$cve verified (severity: $sev)"
        verified=$((verified+1))
      fi
    done
    note "CVE database verification: ${verified} verified, ${notverified} not verified"
  fi

  # -- CVE ids mentioned in the description prose must match the list -------
  local -a prose_cves=() prose_not_listed=() listed_not_in_prose=()
  mapfile -t prose_cves < <(grep -oE 'CVE-[0-9]{4}-[0-9]{4,7}' <<<"$desc" | sort -u || true)
  local pc found
  for pc in "${prose_cves[@]}"; do
    found=0
    for cve in "${CVES[@]}"; do [ "$cve" = "$pc" ] && found=1; done
    [ "$found" = "1" ] || prose_not_listed+=("$pc")
  done
  for cve in "${CVES[@]}"; do
    [ -n "$cve" ] || continue
    found=0
    for pc in "${prose_cves[@]}"; do [ "$pc" = "$cve" ] && found=1; done
    [ "$found" = "1" ] || listed_not_in_prose+=("$cve")
  done
  [ ${#prose_not_listed[@]} -eq 0 ] || fail "$f: CVEs mentioned in the description but missing from the cves list: ${prose_not_listed[*]}"
  [ ${#listed_not_in_prose[@]} -eq 0 ] || fail "$f: CVEs in the cves list but not mentioned in the description: ${listed_not_in_prose[*]}"
  ok "description prose and structured CVE list agree"

  # -- CVEs must not repeat in an earlier patch release of the same stream --
  # "Earlier" means strictly lower patch version, enumerated from the pinned
  # BASE_SHA (what the branch declares at the base this PR will merge onto -
  # not the merge base, which would miss same-stream releases merged to the
  # branch after this PR branched off). These are branch
  # manifests, not published advisories, so findings are worded "previously
  # declared". Two tiers of evidence:
  #   - a structured cves[].key match in an earlier release is definitive
  #     and fails the run
  #   - older manifests predating the structured convention declared CVEs
  #     only in description prose; a prose mention is ambiguous, so it only
  #     warns
  # Duplicates across the PR's own new manifests are reported separately.
  local cve old_file old_z cur_z base_list
  local -A earlier_cves=()
  local -a older_files=()
  cur_z=$(echo "$ver" | cut -d. -f3)
  local stream_re
  stream_re=${stream//./\\.}
  # enumerate the pinned base recursively; distinguish a read failure (the
  # history is then NOT VERIFIED) from a legitimately empty result
  if ! base_list=$(git -C "$REPO_DIR" ls-tree -r --name-only "${BASE_SHA}" -- releases/ 2>/dev/null); then
    warn "cannot enumerate release manifests at the base - CVE history not verified"
    note "CVE history: NOT VERIFIED (base enumeration failed)"
    REQUIRED_SKIPPED=$((REQUIRED_SKIPPED+1))
    base_list=""
  fi
  while read -r old_file; do
    [ -z "$old_file" ] && continue
    old_z=$(basename "$old_file" .yaml | awk -F. '{print $NF}')
    [ "$old_z" -lt "$cur_z" ] || continue
    older_files+=("$old_file")
    while read -r c; do
      [ -n "$c" ] && earlier_cves[$c]="${old_file}"
    done < <(git -C "$REPO_DIR" show "${BASE_SHA}:${old_file}" | yaml_cve_keys_stream)
  done < <(grep -E "^releases/lvm-operator-rhba-v${stream_re}\.[0-9]+\.yaml$" <<<"$base_list" || true)
  local before_repeat=$FAILURES
  for cve in "${CVES[@]}"; do
    [ -z "$cve" ] && continue
    if [ -n "${earlier_cves[$cve]:-}" ]; then
      fail "$f: $cve was previously declared in ${earlier_cves[$cve]}"
      continue
    fi
    # prose-only mention in an older, pre-structured-convention release
    for old_file in "${older_files[@]}"; do
      if git -C "$REPO_DIR" show "${BASE_SHA}:${old_file}" 2>/dev/null | grep -qF -- "$cve"; then
        warn "$f: $cve is mentioned in the description of ${old_file} - verify it was not already fixed there"
        break
      fi
    done
  done
  # duplicates across the manifests added by this PR, per stream: the same
  # CVE legitimately ships in parallel z-streams of different streams (e.g.
  # the same golang fix in 4.20.x and 4.21.x), so claims are keyed by
  # stream AND cve - only a duplicate claim within one stream is rejected
  for cve in "${CVES[@]}"; do
    [ -z "$cve" ] && continue
    local claim_key="${stream}:${cve}"
    if [ -n "${PR_CVE_CLAIMS[$claim_key]:-}" ] && [ "${PR_CVE_CLAIMS[$claim_key]}" != "$f" ]; then
      fail "$f: $cve is declared by both ${PR_CVE_CLAIMS[$claim_key]} and $f for stream ${stream} in this PR"
    fi
    PR_CVE_CLAIMS[$claim_key]="$f"
  done
  [ "$FAILURES" -eq "$before_repeat" ] && ok "no CVEs previously declared in earlier ${stream} patch releases or elsewhere in this PR"

  # -- fixed bugs (Jira) ----------------------------------------------------
  local BUGS=()
  mapfile -t BUGS < <(yaml_fixed_ids "${REPO_DIR}/${f}")
  if [ ${#jira_auth[@]} -eq 0 ]; then
    warn "no Jira credentials (JIRA_TOKEN/JIRA_EMAIL or ${JIRA_CREDS_DIR}) - bug validity, CVE<->bug mapping and open-tracker checks NOT VERIFIED"
    note "Jira bug checks: NOT VERIFIED (no credentials)"
    REQUIRED_SKIPPED=$((REQUIRED_SKIPPED+1))
  else
    if [ ${#BUGS[@]} -eq 0 ] || { [ ${#BUGS[@]} -eq 1 ] && [ -z "${BUGS[0]}" ]; }; then
      if [ ${#CVES[@]} -gt 1 ] || { [ ${#CVES[@]} -eq 1 ] && [ -n "${CVES[0]}" ]; }; then
        fail "$f: CVEs are listed but there are no fixed issues to map them to"
      else
        warn "$f: no fixed issues and no CVEs listed - verify this release truly fixes nothing"
      fi
      note "Jira bug checks: no fixed issues listed"
    else
      # duplicates within the list
      local -A seen_bug=()
      for bug in "${BUGS[@]}"; do
        [ -z "$bug" ] && continue
        [ -n "${seen_bug[$bug]:-}" ] && fail "$f: duplicate fixed-issue entry $bug"
        seen_bug[$bug]=1
      done
      local -A cves_in_bugs=()
      local bug jbody jcode summary status resolution components cve_field before bugs_ok=0 bugs_bad=0 bugs_nv=0
      for bug in "${BUGS[@]}"; do
        # untrusted input: validate the shape before it reaches a URL
        [[ "$bug" =~ ^OCPBUGS-[0-9]+$ ]] || { fail "$f: malformed issue id '$bug'"; continue; }
        # Outcomes below report only the PR-supplied issue id and a generic
        # result: prow job logs are publicly readable, ticket details are not.
        jbody=$(curl -sS --max-time 30 -w '\n%{http_code}' \
                  "${jira_auth[@]}" \
                  "${JIRA_API}/issue/${bug}?fields=summary,status,resolution,components,customfield_10667,fixVersions,customfield_10855") || { warn "Jira unreachable, cannot verify $bug"; bugs_nv=$((bugs_nv+1)); REQUIRED_SKIPPED=$((REQUIRED_SKIPPED+1)); continue; }
        jcode=$(tail -n1 <<<"$jbody")
        if [ "$jcode" = "404" ]; then fail "$f: $bug not found in Jira"; bugs_bad=$((bugs_bad+1)); continue; fi
        [ "$jcode" = "200" ] || { warn "$f: Jira lookup for $bug failed, not verified"; bugs_nv=$((bugs_nv+1)); REQUIRED_SKIPPED=$((REQUIRED_SKIPPED+1)); continue; }
        # ticket fields are used for the checks below but never printed
        summary=$(sed '$d' <<<"$jbody" | jq -r '.fields.summary')
        status=$(sed '$d' <<<"$jbody" | jq -r '.fields.status.name')
        resolution=$(sed '$d' <<<"$jbody" | jq -r '.fields.resolution.name // empty')
        components=$(sed '$d' <<<"$jbody" | jq -r '.fields.components[].name' | sort)
        cve_field=$(sed '$d' <<<"$jbody" | jq -r '.fields.customfield_10667 // empty')

        before=$FAILURES
        # LVMS must be among ALL the issue's components
        grep -qx "Logical Volume Manager Storage" <<<"$components" || fail "$f: $bug does not have the LVMS component"
        # Release-owner rule: only bugs that are Verified (QE done, pre-errata)
        # or Closed with resolution Done (post-errata) may be listed as fixed.
        # Anything else - including closed as Done-Errata (already shipped in
        # another release) - must not be included.
        if [ "$status" = "Verified" ]; then
          :
        elif [ "$status" = "Closed" ]; then
          [ "$resolution" = "Done" ] || fail "$f: $bug is not Closed/Done - only Verified or Closed/Done bugs may be listed"
        else
          fail "$f: $bug is not Verified or Closed/Done"
        fi
        # Stream attribution: Target Version (customfield_10855) and
        # fixVersions are the authoritative fields - the release runbook's
        # own JQL selects on them. Summaries are NOT reliable (cloned bugs
        # often keep the original title), so the summary tag is
        # deliberately not checked. The bug must be targeted at this
        # release's stream.
        local target_refs
        target_refs=$(sed '$d' <<<"$jbody" | jq -r '(.fields.fixVersions // []) + (.fields.customfield_10855 // []) | .[].name' | sort -u)
        if ! grep -qE "^${stream_re}\." <<<"$target_refs"; then
          # no Jira-derived values in the message: public job logs carry
          # only the PR-supplied issue id and the expected stream
          fail "$f: $bug is not targeted at stream ${stream} (check its Target Version in Jira)"
        fi
        # prefer Jira's structured CVE ID field; fall back to the summary for
        # tickets where the field is not set
        if [ -n "$cve_field" ] && [[ "$cve_field" =~ ^CVE-[0-9]{4}-[0-9]{4,7}$ ]]; then
          cves_in_bugs[$cve_field]=1
        else
          while read -r c; do cves_in_bugs[$c]=1; done < <(grep -oE 'CVE-[0-9]{4}-[0-9]+' <<<"$summary" | sort -u)
        fi
        if [ "$FAILURES" -eq "$before" ]; then
          ok "$bug verified"
          bugs_ok=$((bugs_ok+1))
        else
          bugs_bad=$((bugs_bad+1))
        fi
      done
      if [ "$bugs_nv" -gt 0 ]; then
        note "Jira bug checks: ${bugs_ok} verified, ${bugs_bad} failed, ${bugs_nv} NOT VERIFIED (lookup failure)"
      else
        note "Jira bug checks: ${bugs_ok} verified, ${bugs_bad} failed"
      fi

      # CVE <-> bug mapping: compare only when EVERY listed issue was
      # retrieved and passed its checks - a missing issue (404, lookup
      # failure, or failed check) contributes no CVEs, so comparing on
      # partial data could fabricate a mismatch. The run is already nonzero
      # in that case; the mapping itself must read as not verified.
      if [ "$bugs_ok" -ne "${#BUGS[@]}" ]; then
        note "CVE <-> bug mapping: NOT VERIFIED (not every listed issue was retrieved and verified)"
      else
        local -a listed_not_in_bugs=()
        local found missing_from_list=0
        for cve in "${CVES[@]}"; do
          [ -n "$cve" ] || continue
          [ -n "${cves_in_bugs[$cve]:-}" ] || listed_not_in_bugs+=("$cve")
        done
        for c in "${!cves_in_bugs[@]}"; do
          found=0
          for cve in "${CVES[@]}"; do [ "$cve" = "$c" ] && found=1; done
          [ "$found" = "1" ] || missing_from_list=$((missing_from_list+1))
        done
        before=$FAILURES
        [ ${#listed_not_in_bugs[@]} -eq 0 ] || fail "$f: CVEs listed but not referenced by any fixed bug: ${listed_not_in_bugs[*]}"
        [ "$missing_from_list" -eq 0 ] || fail "$f: ${missing_from_list} CVE(s) referenced by the fixed bugs are missing from the CVE list"
        [ "$FAILURES" -eq "$before" ] && ok "CVE <-> bug mapping consistent"
      fi
    fi

    # -- advisory: open CVE trackers for this stream --------------------------
    # This is a stream-level signal, NOT proof of release-note completeness:
    # an open tracker may legitimately target a LATER patch release, and a
    # closed fix missing from both the Jira list and the CVE list is not
    # found by this query. True completeness needs a snapshot-tied inventory.
    # Purely advisory: a failure here never fails the run. Only a count is
    # reported - tracker keys are internal Jira data, not for public logs.
    # Uses the /search/jql endpoint; the legacy /search endpoint is
    # scheduled for removal by Atlassian.
    local jql open_count search_out
    # Only Closed is excluded: the runbook's inclusion JQL also excludes New,
# but that serves "bugs ready to be listed as fixed"; this advisory signal
# wants every tracker still open for the stream, including freshly-filed
# ones nobody has started on yet.
jql="project = OCPBUGS AND component = \"Logical Volume Manager Storage\" AND summary ~ \"CVE-\" AND summary ~ \"${jira_tag}\" AND status != Closed"
    search_out=$(curl -sS --max-time 30 -G \
                    "${jira_auth[@]}" \
                    --data-urlencode "jql=${jql}" --data-urlencode "maxResults=50" \
                    "${JIRA_API}/search/jql" 2>/dev/null) || search_out=""
    open_count=$(jq -r '.issues // [] | length' <<<"$search_out" 2>/dev/null)
    if [ -z "$search_out" ] || ! jq -e '.issues' <<<"$search_out" >/dev/null 2>&1; then
      warn "open-tracker search failed, not verified (advisory only)"
      note "Open stream trackers: NOT VERIFIED (search failed; advisory only)"
    elif [ "${open_count:-0}" -gt 0 ]; then
      warn "open CVE trackers exist for stream ${stream} (count: ${open_count}) - confirm in Jira that they are not expected in this release"
      note "Open stream trackers: ${open_count} open (may target a later patch release)"
    else
      ok "no open CVE trackers for stream ${stream}"
      note "Open stream trackers: none"
    fi
  fi

  # -- grammar/spelling/style on the hand-written description delta --------
  # Checked LOCALLY with vale and the Red Hat documentation style package
  # (vendored in the image, no network calls). Spelling findings and errors
  # fail the run; terminology and style warnings/suggestions are advisory
  # (calibrated on shipped release notes: e.g. "OS" for "operating system"
  # appears in previously approved text and is reported, not blocked).
  local prev_file="" prev_desc delta vout vbad vadv cand old_z
  local -a prev_cands=()
  # The comparison baseline is the nearest strictly LOWER patch release of
  # the same stream, read from the pinned base (reusing the BASE_SHA
  # enumeration from the CVE-history check above): PR-added files are not a
  # valid baseline, and a higher patch release on the branch is not
  # "previous" to this one. Ordinary single-release PRs still compare
  # against the immediately preceding release.
  while read -r cand; do
    [ -z "$cand" ] && continue
    old_z=$(basename "$cand" .yaml | awk -F. '{print $NF}')
    [ "$old_z" -lt "$cur_z" ] || continue
    prev_cands+=("$cand")
  done < <(grep -E "^releases/lvm-operator-rhba-v${stream_re}\.[0-9]+\.yaml$" <<<"${base_list:-}" || true)
  if [ ${#prev_cands[@]} -gt 0 ]; then
    prev_file=$(printf '%s\n' "${prev_cands[@]}" | sort -V | tail -1)
  fi
  if [ -z "$prev_file" ]; then
    warn "$f: no previous ${stream} release at the base to diff the description against; checking full description"
    delta="$desc"
  else
    prev_desc=$(git -C "$REPO_DIR" show "${BASE_SHA}:${prev_file}" | yaml_description_stream)
    # diff exits 1 whenever the texts differ - that is the expected case
    delta=$(diff <(echo "$prev_desc") <(echo "$desc") | sed -n 's/^> //p' || true)
  fi
  # Normalize the text for linting: strip non-prose tokens (CVE ids with
  # their separators, versions, URLs) and rewrite product terms and
  # house-style phrasings into standard English so the checker reports only
  # genuine mistakes. "This errata ..." is established house style in LVMS
  # release notes, so it is normalized to "This erratum".
  delta=$(sed -E \
    -e 's/CVE-[0-9]{4}-[0-9]{4,7}(, )?//g' \
    -e 's/[0-9]+(\.[0-9]+)+//g' \
    -e 's|https?://[^ ]+||g' \
    -e 's/[Tt]his errata/this erratum/g' \
    -e 's/\bgolang\b/Go/g' \
    -e 's/\blvms\b/LVMS/g' \
    -e 's/\btopolvm\b/TopoLVM/g' \
    -e 's/\blvm\b/LVM/g' \
    <<<"$delta" | tr -s ' ' | grep -vE '^[[:space:]]*$' || true)
  if [ -z "$delta" ]; then
    ok "description is identical to the previous release (boilerplate) - nothing new to lint"
    note "Grammar check: nothing new to check (boilerplate description)"
  elif ! command -v vale >/dev/null 2>&1 || [ ! -d "${VALE_STYLES}" ]; then
    # The image does not carry vale yet (image rollout in progress). The
    # check is deliberately absent rather than failed; once the rebuilt
    # image is live, reaching this branch means something is wrong.
    note "Grammar check: not available (vale or the Red Hat styles are not present in the image)"
  else
    cat > "$WORKDIR/vale.ini" <<EOF
StylesPath = ${VALE_STYLES}
MinAlertLevel = suggestion
[*.txt]
BasedOnStyles = RedHat
EOF
    printf '%s\n' "$delta" > "$WORKDIR/delta.txt"
    # --no-exit: vale returns nonzero when it finds alerts, which must be
    # handled by the counting below, not mistaken for a tool failure. The
    # NOT VERIFIED branch is reserved for actual tool/config failures, with
    # vale's stderr captured for reporting.
    local vstderr
    if ! vout=$(vale --no-exit --config "$WORKDIR/vale.ini" --output=JSON "$WORKDIR/delta.txt" 2>"$WORKDIR/vale-stderr.log"); then
      vstderr=$(head -c 500 "$WORKDIR/vale-stderr.log" 2>/dev/null || true)
      warn "grammar checker (vale) failed to run - grammar check not verified: ${vstderr:-no stderr captured}"
      note "Grammar check: NOT VERIFIED (vale failed to run)"
      REQUIRED_SKIPPED=$((REQUIRED_SKIPPED+1))
    else
      vbad=$(jq '[.[] | .[] | select(.Severity == "error" or .Check == "RedHat.Spelling")] | length' <<<"$vout")
      vadv=$(jq '[.[] | .[] | select((.Severity == "warning" and .Check != "RedHat.Spelling") or .Severity == "suggestion")] | length' <<<"$vout")
      if [ "${vbad:-0}" -gt 0 ]; then
        fail "$f: grammar/spelling issues in the new description text:"
        jq -r '.[] | .[] | select(.Severity == "error" or .Check == "RedHat.Spelling") | "      [\(.Severity)] \(.Check): \(.Message)"' <<<"$vout" >&2
        note "Grammar check: FAILED (${vbad} spelling/error finding(s))"
      else
        ok "description delta free of spelling/grammar findings"
        note "Grammar check: passed (${vadv} style warning(s)/suggestion(s), advisory)"
      fi
    fi
  fi
}

# ---------------------------------------------------------------------------
# Run
# ---------------------------------------------------------------------------
for f in "${CATALOG_FILES[@]}"; do validate_catalog "$f"; done
for f in "${RHBA_FILES[@]}";   do validate_rhba   "$f"; done

echo
echo "=== RESULT: ${FAILURES} failure(s), ${WARNINGS} warning(s), ${REQUIRED_SKIPPED} not-verified check(s) ==="
if [ ${#NOTES[@]} -gt 0 ]; then
  echo "--- summary ---"
  for n in "${NOTES[@]}"; do echo "- $n"; done
fi

# A required check that could not run must fail the run - a green check must
# mean verified, not verified-what-we-could-reach. The presubmit is optional,
# so this does not block Tide; it marks the check red on the PR so the gap
# is visible and retriable.
[ "$FAILURES" -eq 0 ] && [ "$REQUIRED_SKIPPED" -eq 0 ] || exit 1
exit 0
