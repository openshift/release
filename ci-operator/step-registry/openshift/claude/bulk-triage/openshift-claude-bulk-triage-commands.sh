#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

CLAUDE_CONFIG_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
export CLAUDE_CONFIG_DIR

# --- Gangway overrides ---
if [[ -n "${MULTISTAGE_PARAM_OVERRIDE_TRIAGE_VIEW:-}" ]]; then
    echo "Applying Gangway override: TRIAGE_VIEW=${MULTISTAGE_PARAM_OVERRIDE_TRIAGE_VIEW}"
    TRIAGE_VIEW="${MULTISTAGE_PARAM_OVERRIDE_TRIAGE_VIEW}"
fi
if [[ -n "${MULTISTAGE_PARAM_OVERRIDE_AI_HELPERS_REPO:-}" ]]; then
    echo "Applying Gangway override: AI_HELPERS_REPO=${MULTISTAGE_PARAM_OVERRIDE_AI_HELPERS_REPO}"
    AI_HELPERS_REPO="${MULTISTAGE_PARAM_OVERRIDE_AI_HELPERS_REPO}"
fi
if [[ -n "${MULTISTAGE_PARAM_OVERRIDE_AI_HELPERS_REF:-}" ]]; then
    echo "Applying Gangway override: AI_HELPERS_REF=${MULTISTAGE_PARAM_OVERRIDE_AI_HELPERS_REF}"
    AI_HELPERS_REF="${MULTISTAGE_PARAM_OVERRIDE_AI_HELPERS_REF}"
fi
if [[ -n "${MULTISTAGE_PARAM_OVERRIDE_CLAUDE_MODEL:-}" ]]; then
    echo "Applying Gangway override: CLAUDE_MODEL=${MULTISTAGE_PARAM_OVERRIDE_CLAUDE_MODEL}"
    CLAUDE_MODEL="${MULTISTAGE_PARAM_OVERRIDE_CLAUDE_MODEL}"
fi
for var in TRIAGE_VIEWS TRIAGE_WRITES TRIAGE_ACK_RECEIPT; do
    override_var="MULTISTAGE_PARAM_OVERRIDE_${var}"
    if [[ -n "${!override_var:-}" ]]; then
        echo "Applying Gangway override: ${var}=${!override_var}"
        printf -v "${var}" '%s' "${!override_var}"
    fi
done

# --- Policy knobs (defaults keep the historical devel behaviour) ---
# TRIAGE_POLICY: devel (release in development) or ga (released versions); pre-ga/post-ga are accepted aliases.
TRIAGE_POLICY="${TRIAGE_POLICY:-devel}"
case "${TRIAGE_POLICY}" in
    devel|pre-ga|duty) TRIAGE_POLICY="devel" ;;
    ga|post-ga) TRIAGE_POLICY="ga" ;;
    *) echo "ERROR: TRIAGE_POLICY must be devel or ga (got '${TRIAGE_POLICY}')."; exit 1 ;;
esac
TRIAGE_ANALYSIS="${TRIAGE_ANALYSIS:-full}"
case "${TRIAGE_ANALYSIS}" in
    full|quick) ;;
    *) echo "ERROR: TRIAGE_ANALYSIS must be full or quick (got '${TRIAGE_ANALYSIS}')."; exit 1 ;;
esac
# TRIAGE_WRITES: none (report only) | existing (only for matches to existing bugs) | all (may also file new bugs).
if [[ -z "${TRIAGE_WRITES:-}" ]]; then
    TRIAGE_EXISTING_ONLY="${TRIAGE_EXISTING_ONLY:-false}"
    if [[ "${TRIAGE_POLICY}" == "ga" ]]; then
        TRIAGE_WRITES="none"
    elif [[ "${TRIAGE_EXISTING_ONLY,,}" == "true" ]]; then
        TRIAGE_WRITES="existing"
    else
        TRIAGE_WRITES="all"
    fi
fi
case "${TRIAGE_POLICY}/${TRIAGE_WRITES}" in
    ga/none|ga/existing|devel/existing|devel/all) ;;
    ga/all) echo "ERROR: TRIAGE_WRITES=all is not allowed with TRIAGE_POLICY=ga (the GA policy never files new bugs)."; exit 1 ;;
    devel/none) echo "ERROR: TRIAGE_WRITES=none is only supported with TRIAGE_POLICY=ga."; exit 1 ;;
    *) echo "ERROR: TRIAGE_WRITES must be none, existing or all (got '${TRIAGE_WRITES}')."; exit 1 ;;
esac
# Internal flags the skill and the audit scripts understand.
TRIAGE_EXISTING_ONLY="false"
if [[ "${TRIAGE_WRITES}" != "all" ]]; then TRIAGE_EXISTING_ONLY="true"; fi
WRITE_MODE_REQUESTED="auto"
if [[ "${TRIAGE_WRITES}" == "none" ]]; then WRITE_MODE_REQUESTED="report"; fi
TRIAGE_BASELINE="${TRIAGE_BASELINE:-auto}"
TRIAGE_VIEWS="${TRIAGE_VIEWS:-}"
TRIAGE_ACK_RECEIPT="${TRIAGE_ACK_RECEIPT:-}"
# Where the ai-helpers bulk-triage scripts live (overridable for rehearsal from a checkout).
AIH_SCRIPTS_DIR="${AIH_SCRIPTS_DIR:-/opt/ai-helpers/plugins/ci/skills/bulk-triage-regressions/scripts}"
# Optional local inventory for the pre-pass (testing/rehearsal only; skips Sippy and the oracle).
TRIAGE_INVENTORY_FILE="${TRIAGE_INVENTORY_FILE:-}"
GCS_BUCKET="${GCS_BUCKET:-test-platform-results}"
RUN_START="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# >>> release-resolution helpers
# Function definitions, constants and the junit state only: hack/tests/openshift-claude-bulk-triage-commands_test.sh
# loads this block on its own to run the resolvers and writers against fixtures.

# --- JUnit helpers (release-role checks, GA checks and the duty junit) ---
# Test-name prefix: failures of this job are routed to the Test Framework component.
PHASE_PREFIX='[Jira:"Test Framework"]'
JUNIT_EXTRA_CASES=""
JUNIT_EXTRA_COUNT=0
JUNIT_EXTRA_FAILURES=0
JUNIT_WRITTEN=false
xml_escape() {
    # bash >= 5.2 would expand '&' in the replacement to the match; keep it literal on every version.
    shopt -u patsub_replacement 2>/dev/null || true
    local v="$1"
    v="${v//&/&amp;}"; v="${v//</&lt;}"; v="${v//>/&gt;}"; v="${v//\"/&quot;}"
    printf '%s' "${v}"
}
junit_case() {
    # junit_case <name> <ok:true|false> <message>
    local name msg
    name="$(xml_escape "${PHASE_PREFIX} $1")"
    msg="$(xml_escape "${3:-}")"
    JUNIT_EXTRA_COUNT=$(( JUNIT_EXTRA_COUNT + 1 ))
    if [[ "$2" == "true" ]]; then
        JUNIT_EXTRA_CASES+="  <testcase name=\"${name}\" time=\"0\"/>
"
    else
        JUNIT_EXTRA_FAILURES=$(( JUNIT_EXTRA_FAILURES + 1 ))
        JUNIT_EXTRA_CASES+="  <testcase name=\"${name}\" time=\"0\">
    <failure message=\"${msg}\">${msg}</failure>
  </testcase>
"
    fi
}

write_extra_junit() {
    # Standalone junit for paths that never reach the duty junit section (tripwire, release-role exits, early failures).
    cat > "${ARTIFACT_DIR}/junit_claude-ci.xml" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="claude-ci" tests="${JUNIT_EXTRA_COUNT}" failures="${JUNIT_EXTRA_FAILURES}" time="0">
${JUNIT_EXTRA_CASES}</testsuite>
EOF
    JUNIT_WRITTEN=true
    echo "JUnit XML written to ${ARTIFACT_DIR}/junit_claude-ci.xml"
}

# --- Release resolution ---
SIPPY_API="https://sippy.dptools.openshift.org/api"
RELEASE_REPO_URL="https://github.com/openshift/release"
RELEASE_REPO_RAW="https://raw.githubusercontent.com/openshift/release"
BRANCHER_SOURCE_PATH="ci-operator/jobs/infra-periodics.yaml"
BRANCHER_JOB="periodic-prow-auto-config-brancher"
# Every input download: fail on HTTP errors, retry transient failures, never hang.
CURL_FETCH_OPTS=(-sSf --retry 3 --retry-delay 5 --max-time 60)

utc_now() {
    date -u +%Y-%m-%dT%H:%M:%SZ
}

# Predicates shared by the GA view list (TRIAGE_VIEWS=auto) and the release roles, so a release leaves the
# development roles on the same UTC day it joins the GA list.
# A GA value counts only as a real Gregorian date: YYYY-MM-DD (what Sippy sends), optionally followed by an
# RFC 3339 time such as T00:00:00Z. Its GA day is the YYYY-MM-DD part, compared with today's UTC date. No value
# (absent, null or "") means no GA date yet: valid, not GA. Any other value (an impossible day such as 02-31 or
# 12-00, another shape or type, including false) is malformed: valid_ga is false and ga_on_or_before never counts it
# as released, so neither selector treats it as GA. no_ga_date tests null and "" explicitly: jq's // would treat
# false as missing too.
SIPPY_JQ_DEFS='
def ocp_with_component_readiness: .product == "OCP" and .capabilities.componentReadiness == true;
def leap_year: (. % 4 == 0 and . % 100 != 0) or . % 400 == 0;
def days_in_month($year): if . == 2 then (if ($year | leap_year) then 29 else 28 end)
                          elif . == 4 or . == 6 or . == 9 or . == 11 then 30 else 31 end;
def number_or_zero: if . == null then 0 else tonumber end;
def calendar_day:
    if type != "string" then null else
        (capture("\\A(?<y>[0-9]{4})-(?<m>[0-9]{2})-(?<d>[0-9]{2})(?:[Tt](?<h>[0-9]{2}):(?<mi>[0-9]{2}):(?<s>[0-9]{2})(?:\\.[0-9]+)?(?:[Zz]|[+-](?<oh>[0-9]{2}):(?<om>[0-9]{2})))?\\z") // null) as $c
        | if $c == null then null
          elif ($c.y | tonumber) as $y | ($c.m | tonumber) as $m | ($c.d | tonumber) as $d
               | $y >= 1 and $m >= 1 and $m <= 12 and $d >= 1 and $d <= ($m | days_in_month($y))
                 and ($c.h | number_or_zero) <= 23 and ($c.mi | number_or_zero) <= 59 and ($c.s | number_or_zero) <= 60
                 and ($c.oh | number_or_zero) <= 23 and ($c.om | number_or_zero) <= 59
          then .[0:10] else null end
    end;
def no_ga_date: .ga == null or .ga == "";
def valid_ga: no_ga_date or (.ga | calendar_day) != null;
def ga_on_or_before($today): (.ga | calendar_day) as $day | $day != null and $day <= $today;
def tracked_main_views: [.[] | select((.name // "") | test("^[0-9]+\\.[0-9]+-main$"))
                              | select(.regression_tracking.enabled == true) | .name];
'

fetch_sippy_inputs() {
    # fetch_sippy_inputs <dir>: saves /api/releases and /api/component_readiness/views as <dir>/releases.json
    # and <dir>/views.json. jq reads them as files: the views document alone is close to the 128 KiB limit
    # on a single command-line argument.
    local dir="$1"
    curl "${CURL_FETCH_OPTS[@]}" -o "${dir}/releases.json" "${SIPPY_API}/releases" \
        || { echo "GET ${SIPPY_API}/releases failed"; return 1; }
    curl "${CURL_FETCH_OPTS[@]}" -o "${dir}/views.json" "${SIPPY_API}/component_readiness/views" \
        || { echo "GET ${SIPPY_API}/component_readiness/views failed"; return 1; }
}

sippy_metadata() {
    # sippy_metadata <releases.json>: one JSON object with the Sippy API and its own last_updated stamp, for
    # views.json. Always prints exactly one object; the stamp is null unless the body is the single JSON object the
    # resolvers accept.
    jq -cn --arg api "${SIPPY_API}" --slurpfile r "$1" \
        '{api: $api, releases_last_updated: (if ($r | length) == 1 and ($r[0] | type) == "object" then ($r[0].last_updated // null) else null end)}' \
        2>/dev/null || jq -cn --arg api "${SIPPY_API}" '{api: $api, releases_last_updated: null}'
}

select_ga_views() {
    # select_ga_views <releases.json> <views.json> <YYYY-MM-DD>: the space-separated GA view list, oldest
    # first: every OCP release with Component Readiness and a GA date on or before the given day whose
    # <version>-main view has regression tracking enabled. A malformed GA date (see calendar_day) does not count as
    # GA, so its release is left out. Each response must be exactly one JSON document.
    jq -nr --slurpfile rel "$1" --slurpfile views "$2" --arg today "$3" "${SIPPY_JQ_DEFS}"'
        if ($rel | length) != 1 or ($views | length) != 1 then
            error("each Sippy response must be exactly one JSON document") else . end
        | ($views[0] | tracked_main_views) as $tracked
        | [($rel[0].release_attrs // {}) | to_entries[] | .value
           | select(ocp_with_component_readiness)
           | select(ga_on_or_before($today))
           | (.name + "-main") | select(. as $v | $tracked | index($v))]
        | sort_by(rtrimstr("-main") | split(".") | map(tonumber)) | join(" ")'
}

resolve_ga_views() {
    # resolve_ga_views <dir> <YYYY-MM-DD>: fetches the Sippy inputs into <dir> and prints the GA view list for
    # that UTC day.
    local dir="$1"
    fetch_sippy_inputs "${dir}" || return 1
    select_ga_views "${dir}/releases.json" "${dir}/views.json" "$2" \
        || { echo "could not compute the GA view list from the Sippy responses"; return 1; }
}

fetch_brancher_source() {
    # fetch_brancher_source <dir>: resolves openshift/release main to one commit, then downloads
    # BRANCHER_SOURCE_PATH at that commit, so the run records exactly which revision it read.
    # Writes <dir>/release-commit and <dir>/infra-periodics.yaml.
    local dir="$1" refs sha
    refs="$(timeout 120 git ls-remote --exit-code "${RELEASE_REPO_URL}.git" refs/heads/main 2>"${dir}/ls-remote.err")" \
        || { echo "git ls-remote ${RELEASE_REPO_URL} refs/heads/main failed: $(head -c 300 "${dir}/ls-remote.err")"; return 1; }
    if [[ ! "${refs}" =~ ^([0-9a-f]{40})[[:space:]]+refs/heads/main$ ]]; then
        echo "unexpected git ls-remote output for refs/heads/main: $(head -c 300 <<< "${refs}")"
        return 1
    fi
    sha="${BASH_REMATCH[1]}"
    curl "${CURL_FETCH_OPTS[@]}" -o "${dir}/infra-periodics.yaml" \
        "${RELEASE_REPO_RAW}/${sha}/${BRANCHER_SOURCE_PATH}" \
        || { echo "GET ${RELEASE_REPO_RAW}/${sha}/${BRANCHER_SOURCE_PATH} failed"; return 1; }
    printf '%s\n' "${sha}" > "${dir}/release-commit"
}

parse_brancher_current_release() {
    # parse_brancher_current_release <infra-periodics.yaml>: prints the --current-release of the single
    # BRANCHER_JOB periodic. Other jobs' --current-release arguments and --future-release are ignored. A missing,
    # repeated or malformed value fails with "<reason><TAB><detail>" on stdout.
    python3 - "$1" "${BRANCHER_JOB}" <<'PYTHON'
import re
import sys

import yaml


def fail(reason, detail):
    print(f"{reason}\t{detail}")
    sys.exit(1)


path, job = sys.argv[1], sys.argv[2]
try:
    with open(path, encoding="utf-8") as source:
        document = yaml.safe_load(source)
except (OSError, yaml.YAMLError) as error:
    fail("brancher_source_invalid", f"cannot parse {path}: {error}".replace("\n", " "))
periodics = document.get("periodics") if isinstance(document, dict) else None
if not isinstance(periodics, list):
    fail("brancher_source_invalid", f"{path} has no periodics list")
jobs = [p for p in periodics if isinstance(p, dict) and p.get("name") == job]
if len(jobs) != 1:
    fail("brancher_job_missing" if not jobs else "brancher_job_ambiguous", f"{len(jobs)} periodics are named {job}")
containers = (jobs[0].get("spec") or {}).get("containers") if isinstance(jobs[0].get("spec") or {}, dict) else None
if not isinstance(containers, list):
    fail("brancher_source_invalid", f"{job} has no containers list")
values = []
for container in containers:
    args = container.get("args") if isinstance(container, dict) else None
    if not isinstance(args, list):
        continue
    for index, arg in enumerate(args):
        if isinstance(arg, str) and arg.startswith("--current-release="):
            values.append(arg.split("=", 1)[1])
        elif arg == "--current-release":
            values.append(args[index + 1] if index + 1 < len(args) else "")
if not values:
    fail("brancher_current_release_missing", f"{job} has no --current-release argument")
if len(values) > 1:
    fail("brancher_current_release_ambiguous", f"{job} has {len(values)} --current-release arguments")
if not isinstance(values[0], str) or not re.fullmatch(r"[0-9]+\.[0-9]+", values[0]):
    fail("brancher_current_release_invalid", f"{job} --current-release {values[0]!r} is not <major>.<minor>")
print(values[0])
PYTHON
}

select_role_release() {
    # select_role_release <dev|stabilization> <current minor> <releases.json> <views.json> <YYYY-MM-DD>
    # Prints one JSON object: status (selected|skipped|error), reason, detail, release, views, active_chain,
    # excess_pre_ga and warnings. Reads nothing but its arguments.
    #   dev:           the config brancher's current release.
    #   stabilization: Sippy's previous_release of the current release while it is pre-GA; skipped
    #                  (already_ga) once its GA date is on or before the given day.
    # The selected <version>-main view must exist, be regression-tracked and sample that release. The active
    # chain follows previous_release from the current release down to the newest GA release; pre-GA releases
    # beyond the stabilization one are reported in excess_pre_ga and do not change the selection.
    jq -n --arg role "$1" --arg current "$2" --slurpfile rel "$3" --slurpfile views "$4" --arg today "$5" \
        "${SIPPY_JQ_DEFS}"'
        def outcome($status; $reason; $release; $detail):
            {status: $status, reason: $reason, release: $release, detail: $detail};
        def valid_minor: type == "string" and test("^[0-9]+\\.[0-9]+$");
        def ga_or_null: if no_ga_date then null else .ga end;
        def check_release($name; $what; $described_as):
            # null when $name is a usable Sippy release, otherwise the error outcome.
            if $rel[0].release_attrs[$name] == null then
                outcome("error"; "\($what)_not_in_sippy"; $name; "Sippy /api/releases has no release_attrs entry for \($described_as) \($name)")
            elif $rel[0].release_attrs[$name].name != $name then
                outcome("error"; "sippy_release_name_mismatch"; $name; "Sippy release_attrs[\($name)] is named \($rel[0].release_attrs[$name].name | tojson)")
            elif ($rel[0].release_attrs[$name] | ocp_with_component_readiness | not) then
                outcome("error"; "\($what)_not_ocp_component_readiness"; $name; "Sippy does not list \($described_as) \($name) as an OCP release with Component Readiness")
            elif ($rel[0].release_attrs[$name] | valid_ga | not) then
                outcome("error"; "\($what)_invalid_ga_date"; $name; "Sippy GA date \($rel[0].release_attrs[$name].ga | tojson) of \($name) is not a calendar date (YYYY-MM-DD, optionally with an RFC 3339 time)")
            else null end;
        def check_view($release):
            ($release + "-main") as $name
            | [$views[0][] | select(.name == $name)] as $found
            | if ($found | length) == 0 then
                outcome("error"; "view_missing"; $release; "Sippy has no Component Readiness view \($name)")
              elif ($found | length) > 1 then
                outcome("error"; "view_ambiguous"; $release; "Sippy lists \($found | length) views named \($name)")
              elif $found[0].regression_tracking.enabled != true then
                outcome("error"; "view_not_tracked"; $release; "\($name) does not have regression tracking enabled")
              elif $found[0].sample_release.release != $release then
                outcome("error"; "view_sample_mismatch"; $release; "\($name) samples release \($found[0].sample_release.release | tojson), not \($release)")
              else outcome("selected"; null; $release; null) + {views: [$name]} end;

        if ($rel | length) != 1 or ($rel[0] | type) != "object" or ($rel[0].release_attrs | type) != "object" then
            outcome("error"; "sippy_releases_invalid"; null; "the Sippy /api/releases response is not one JSON object with release_attrs")
        elif ($views | length) != 1 or ($views[0] | type) != "array" then
            outcome("error"; "sippy_views_invalid"; null; "the Sippy /api/component_readiness/views response is not one JSON list")
        elif ($current | valid_minor | not) then
            outcome("error"; "current_release_invalid"; null; "config brancher --current-release \($current | tojson) is not <major>.<minor>")
        else
            $rel[0].release_attrs as $attrs
            | def chain($name; $seen):
                if ($name | valid_minor | not) then [{release: $name, problem: "invalid_previous_release"}]
                elif ($seen | index($name)) != null then [{release: $name, problem: "cycle"}]
                elif $attrs[$name] == null then [{release: $name, problem: "not_in_sippy"}]
                elif ($attrs[$name] | valid_ga | not) then [{release: $name, problem: "invalid_ga_date"}]
                else
                    $attrs[$name] as $a
                    | ($a | ga_on_or_before($today)) as $is_ga
                    | {release: $name, ga: ($a | ga_or_null), pre_ga: ($is_ga | not)} as $entry
                    | if $is_ga then [$entry]
                      elif ($a.previous_release // "") == "" then [$entry + {problem: "no_previous_release"}]
                      else [$entry] + chain($a.previous_release; $seen + [$name]) end
                end;
            chain($current; []) as $chain
            | (check_release($current; "current_release"; "config brancher --current-release")
               // if ($attrs[$current] | ga_on_or_before($today)) then
                      outcome("error"; "current_release_already_ga"; $current;
                          "\($current) is still the config brancher --current-release but its Sippy GA date \($attrs[$current].ga[0:10]) is on or before \($today); a development role must not triage a released version")
                  elif $role == "dev" then
                      check_view($current)
                      | if .status == "selected" then . + {reason: "current_release", detail: "\($current) is the config brancher --current-release and has no GA date on or before \($today)"} else . end
                  else
                      ($attrs[$current].previous_release // "") as $prev
                      | if $prev == "" then
                            outcome("error"; "previous_release_missing"; null; "Sippy release_attrs[\($current)] has no previous_release")
                        elif ($prev | valid_minor | not) then
                            outcome("error"; "previous_release_invalid"; null; "Sippy previous_release \($prev | tojson) of \($current) is not <major>.<minor>")
                        elif $prev == $current then
                            outcome("error"; "previous_release_is_current"; $prev; "Sippy lists \($current) as its own previous_release")
                        else
                            (check_release($prev; "previous_release"; "previous_release")
                             // if ($attrs[$prev] | ga_on_or_before($today)) then
                                    # Successful skip either way; say whether the GA rule (which also needs a tracked
                                    # -main view) really takes the release over.
                                    (($views[0] | tracked_main_views | index("\($prev)-main")) != null) as $ga_covers
                                    | outcome("skipped"; "already_ga"; $prev; "\($prev) (previous_release of \($current)) reached GA on \($attrs[$prev].ga[0:10]); "
                                        + if $ga_covers then "the GA job (TRIAGE_POLICY=ga, TRIAGE_VIEWS=auto) covers it"
                                          else "\($prev)-main is not regression-tracked, so the GA job does not cover it either" end)
                                    + {role_warnings: (if $ga_covers then [] else ["neither the stabilization role nor the GA job covers \($prev): \($prev)-main is not regression-tracked"] end)}
                                else
                                    check_view($prev)
                                    | if .status == "selected" then . + {reason: "previous_release_pre_ga", detail: "\($prev) is the Sippy previous_release of \($current) and has no GA date on or before \($today)"} else . end
                                end)
                        end
                  end)
            | . + {active_chain: $chain,
                   excess_pre_ga: [$chain[2:][] | select(.pre_ga == true) | .release],
                   warnings: ((.role_warnings // []) + [$chain[] | select(.problem != null) | "active chain stops at \(.release): \(.problem)"])}
        end
        | {status, reason, detail, release, views: (.views // []), active_chain: (.active_chain // []),
           excess_pre_ga: (.excess_pre_ga // []), warnings: (.warnings // [])}'
}

role_error_selection() {
    # role_error_selection <reason> <detail>: an error outcome for failures before select_role_release can run.
    jq -cn --arg reason "$1" --arg detail "$2" \
        '{status: "error", reason: $reason, detail: $detail, release: null, views: [], active_chain: [], excess_pre_ga: [], warnings: []}'
}

write_views_json() {
    # write_views_json <base> <decision>: writes ${ARTIFACT_DIR}/views.json with one key order for every role.
    # <base> holds the original GA keys (source, views, previous_run, previous_views, added, removed); <decision>
    # holds role, analysis, status, reason, detail, release, resolved_at, source_revision, sippy, active_chain,
    # excess_pre_ga and warnings. Keys that do not apply are null (or [] for the lists).
    jq -n --argjson base "$1" --argjson d "$2" '
        {source: $base.source, views: ($base.views // []), previous_run: $base.previous_run,
         previous_views: $base.previous_views, added: $base.added, removed: $base.removed,
         role: $d.role, analysis: $d.analysis, status: $d.status, reason: $d.reason, detail: $d.detail,
         release: $d.release, resolved_at: $d.resolved_at,
         today_utc: (if ($d.resolved_at | type) == "string" then $d.resolved_at[0:10] else null end),
         source_revision: $d.source_revision, sippy: $d.sippy, active_chain: ($d.active_chain // []),
         excess_pre_ga: ($d.excess_pre_ga // []), warnings: ($d.warnings // [])}' > "${ARTIFACT_DIR}/views.json"
}

write_role_views_json() {
    # write_role_views_json <role> <selection> <source-revision|null> <sippy|null> <resolved-at>
    write_views_json "$(jq -c '{source: "role", views}' <<< "$2")" \
        "$(jq -c --arg role "$1" --argjson src "$3" --argjson sippy "$4" --arg at "$5" \
            '{role: $role, analysis: "full", status, reason, detail, release, resolved_at: $at, source_revision: $src,
              sippy: $sippy, active_chain, excess_pre_ga, warnings}' <<< "$2")"
}

ga_views_base() {
    # ga_views_base <source> <space-separated views> <previous-artifact|none> <previous-run|"">: the six original GA
    # views.json keys. The previous manifest or burst status lists views as objects with .view (plain names are
    # accepted too); added and removed are null when there is no previous list to compare with.
    local prev_views="null"
    if [[ "$3" != "none" && -s "$3" ]]; then
        prev_views="$(jq -c '[.observation.views[]? | if type == "object" then .view else . end | select(type == "string")]
            | if length == 0 then null else . end' "$3" 2>/dev/null || echo null)"
    fi
    jq -cn --arg source "$1" --arg views "$2" --argjson prev "${prev_views}" --arg prev_run "$4" '
        ($views | split(" ") | map(select(. != ""))) as $now
        | {source: $source, views: $now, previous_run: (if $prev_run == "" then null else $prev_run end),
           previous_views: $prev,
           added: (if $prev == null then null else ($now - $prev) end),
           removed: (if $prev == null then null else ($prev - $now) end)}'
}

ga_views_decision() {
    # ga_views_decision <policy> <analysis> <views-source> <resolved-at|""> <releases.json|""> [<error>]
    # The decision fields of a GA-policy or explicit TRIAGE_VIEWS run. The read-only quick analysis (the burst
    # tripwire) is role "tripwire", so it is never mistaken for the GA writer.
    local sippy="null"
    if [[ -n "$5" && -s "$5" ]]; then
        sippy="$(sippy_metadata "$5")"
    fi
    jq -cn --arg policy "$1" --arg analysis "$2" --arg source "$3" --arg at "$4" --arg error "${6:-}" \
        --argjson sippy "${sippy}" '
        {role: (if $analysis == "quick" then "tripwire" elif $policy == "ga" then "ga" else null end),
         analysis: $analysis, release: null, resolved_at: (if $at == "" then null else $at end),
         source_revision: null, sippy: $sippy}
        + if $error != "" then {status: "error", reason: "sippy_resolution_failed", detail: $error}
          elif $source == "sippy" then {status: "selected", reason: "ga_on_or_before_today",
              detail: "OCP releases with Component Readiness, a GA date on or before \($at[0:10]) (UTC) and a regression-tracked -main view"}
          else {status: "selected", reason: "explicit_views", detail: "TRIAGE_VIEWS was set explicitly"} end'
}

resolve_release_role() {
    # resolve_release_role <dev|stabilization>: reads the inputs now (the job may have waited in its queue),
    # writes ${ARTIFACT_DIR}/views.json for every outcome and sets ROLE_STATUS, ROLE_REASON, ROLE_DETAIL,
    # ROLE_VIEW, ROLE_EXCESS and ROLE_WARNINGS. There is no fallback: any failure is status "error".
    local role="$1" dir resolved_at msg reason current="" sha src="null" sippy="null" sel=""
    resolved_at="$(utc_now)"
    dir="$(mktemp -d "${TMPDIR:-/tmp}/bulk-triage-release-XXXXXX")"
    if msg="$(fetch_brancher_source "${dir}")"; then
        sha="$(<"${dir}/release-commit")"
        if msg="$(parse_brancher_current_release "${dir}/infra-periodics.yaml")"; then
            current="${msg}"
        else
            reason="${msg%%$'\t'*}"
            if [[ "${msg}" != *$'\t'* || -z "${reason}" ]]; then
                reason="brancher_source_invalid"
                msg=$'\t'"could not read ${BRANCHER_SOURCE_PATH} at ${sha} (see the log)"
            fi
            sel="$(role_error_selection "${reason}" "${msg#*$'\t'}")"
        fi
        src="$(jq -cn --arg repository "${RELEASE_REPO_URL}" --arg commit "${sha}" --arg path "${BRANCHER_SOURCE_PATH}" \
            --arg job "${BRANCHER_JOB}" --arg value "${current}" \
            '{repository: $repository, ref: "refs/heads/main", commit: $commit, path: $path, job: $job,
              argument: "--current-release", value: (if $value == "" then null else $value end)}')"
    else
        sel="$(role_error_selection brancher_source_unavailable "${msg}")"
    fi
    if [[ -z "${sel}" ]]; then
        if msg="$(fetch_sippy_inputs "${dir}")"; then
            sippy="$(sippy_metadata "${dir}/releases.json")"
            sel="$(select_role_release "${role}" "${current}" "${dir}/releases.json" "${dir}/views.json" "${resolved_at:0:10}")" \
                || sel="$(role_error_selection sippy_response_invalid "could not evaluate the Sippy responses (see the log)")"
        else
            sel="$(role_error_selection sippy_unavailable "${msg}")"
        fi
    fi
    # A selection must name exactly one view; anything else would leave TRIAGE_VIEW empty and reach the legacy
    # Sippy auto-detection, which is a fallback.
    if ! jq -e '(.status != "selected") or ((.views | length) == 1 and (.views[0] | type) == "string" and .views[0] != "")' \
        <<< "${sel}" > /dev/null 2>&1; then
        sel="$(role_error_selection selection_without_view "the resolver reported a selection without exactly one view: $(head -c 300 <<< "${sel}")")"
    fi
    write_role_views_json "${role}" "${sel}" "${src}" "${sippy}" "${resolved_at}"
    ROLE_STATUS="$(jq -r '.status' <<< "${sel}")"
    ROLE_REASON="$(jq -r '.reason // ""' <<< "${sel}")"
    ROLE_DETAIL="$(jq -r '.detail // ""' <<< "${sel}")"
    ROLE_VIEW="$(jq -r '.views[0] // ""' <<< "${sel}")"
    ROLE_EXCESS="$(jq -r '.excess_pre_ga | join(" ")' <<< "${sel}")"
    ROLE_WARNINGS="$(jq -r '.warnings | join("; ")' <<< "${sel}")"
}

ROLE_RESOLVED_CASE="views: release role resolved"
ROLE_EXCESS_CASE="views: no pre-GA releases on the active previous_release chain beyond the dev and stabilization roles"
record_role_junit() {
    # record_role_junit <status> <reason> <detail> <excess releases>: the junit cases of a release-role resolution.
    # The excess case only covers the active chain (current release -> previous_release links down to the
    # newest GA release); releases outside it are not checked.
    if [[ "$1" != "selected" && "$1" != "skipped" ]]; then
        junit_case "${ROLE_RESOLVED_CASE}" false "$2: $3"
        return 0
    fi
    junit_case "${ROLE_RESOLVED_CASE}" true ""
    if [[ -n "$4" ]]; then
        junit_case "${ROLE_EXCESS_CASE}" false \
            "pre-GA releases on the active previous_release chain without a release role: $4 (see views.json)"
    else
        junit_case "${ROLE_EXCESS_CASE}" true ""
    fi
}
# <<< release-resolution helpers

# --- Release role: choose this run's view when the job actually runs (after any wait in its Prow queue) ---
# Credentials are loaded only after this block, so a skipped or failed resolution never touches them.
TRIAGE_RELEASE_ROLE="${TRIAGE_RELEASE_ROLE:-}"
if [[ -n "${TRIAGE_RELEASE_ROLE}" ]]; then
    ROLE_CONFLICT=""
    if [[ "${TRIAGE_RELEASE_ROLE}" != "dev" && "${TRIAGE_RELEASE_ROLE}" != "stabilization" ]]; then
        ROLE_CONFLICT="TRIAGE_RELEASE_ROLE must be dev or stabilization (got '${TRIAGE_RELEASE_ROLE}')"
    elif [[ "${TRIAGE_POLICY}" != "devel" || "${TRIAGE_ANALYSIS}" != "full" ]]; then
        ROLE_CONFLICT="TRIAGE_RELEASE_ROLE needs TRIAGE_POLICY=devel and TRIAGE_ANALYSIS=full (got ${TRIAGE_POLICY}/${TRIAGE_ANALYSIS})"
    elif [[ -n "${TRIAGE_VIEW:-}" || -n "${TRIAGE_VIEWS}" ]]; then
        ROLE_CONFLICT="TRIAGE_RELEASE_ROLE chooses the view at run time; TRIAGE_VIEW and TRIAGE_VIEWS (and their Gangway overrides) must be empty"
    fi
    if [[ -n "${ROLE_CONFLICT}" ]]; then
        echo "ERROR: ${ROLE_CONFLICT}"
        write_role_views_json "${TRIAGE_RELEASE_ROLE}" "$(role_error_selection invalid_configuration "${ROLE_CONFLICT}")" \
            null null "$(utc_now)"
        record_role_junit error invalid_configuration "${ROLE_CONFLICT}" ""
        write_extra_junit
        exit 1
    fi
    echo "Resolving release role ${TRIAGE_RELEASE_ROLE} from ${BRANCHER_JOB} on ${RELEASE_REPO_URL} main and Sippy..."
    resolve_release_role "${TRIAGE_RELEASE_ROLE}"
    echo "Release role ${TRIAGE_RELEASE_ROLE}: ${ROLE_STATUS} (${ROLE_REASON}): ${ROLE_DETAIL}"
    record_role_junit "${ROLE_STATUS}" "${ROLE_REASON}" "${ROLE_DETAIL}" "${ROLE_EXCESS}"
    if [[ "${ROLE_STATUS}" != "selected" && "${ROLE_STATUS}" != "skipped" ]]; then
        echo "ERROR: no view selected for release role ${TRIAGE_RELEASE_ROLE}; nothing was written (see views.json)."
        write_extra_junit
        exit 1
    fi
    if [[ -n "${ROLE_WARNINGS}" ]]; then
        echo "Warning: ${ROLE_WARNINGS}"
    fi
    # Flag, but keep triaging the selected view: stopping would only lose coverage.
    if [[ -n "${ROLE_EXCESS}" ]]; then
        echo "WARNING: pre-GA releases on the active previous_release chain that neither the dev nor the stabilization role covers: ${ROLE_EXCESS}"
    fi
    if [[ "${ROLE_STATUS}" == "skipped" ]]; then
        echo "Nothing to triage for release role ${TRIAGE_RELEASE_ROLE}; exiting successfully without writes."
        write_extra_junit
        exit 0
    fi
    TRIAGE_VIEW="${ROLE_VIEW}"
fi

# --- Load JIRA credentials (read + write) ---
# Mounted from the openshift-qse-jira-sa test-credentials secret: an
# OAuth 2.0 client credential of the service account. The ai-helpers scripts
# exchange JIRA_CLIENT_ID/JIRA_CLIENT_SECRET for short-lived access tokens
# themselves and call https://api.atlassian.com/ex/jira/${JIRA_CLOUD_ID}, both
# to look up existing bugs and to write as the service account (append triage
# links, comment, file new bugs).
# Disable tracing so the secret is never echoed into the CI logs.
set +x
if [[ -f "${JIRA_CLIENT_ID_PATH:-}" && -f "${JIRA_CLIENT_SECRET_PATH:-}" ]]; then
    export JIRA_CLIENT_ID JIRA_CLIENT_SECRET JIRA_CLOUD_ID JIRA_URL
    JIRA_CLIENT_ID="$(cat "${JIRA_CLIENT_ID_PATH}")"
    JIRA_CLIENT_SECRET="$(cat "${JIRA_CLIENT_SECRET_PATH}")"
    JIRA_URL="${JIRA_URL:-https://redhat.atlassian.net}"
    if [[ -z "${JIRA_CLIENT_ID}" || -z "${JIRA_CLIENT_SECRET}" ]]; then
        echo "ERROR: JIRA service-account credentials are empty (JIRA_CLIENT_ID_PATH/JIRA_CLIENT_SECRET_PATH)."
        exit 1
    fi
    echo "JIRA service-account credentials loaded (read + write)."
else
    echo "Warning: JIRA credentials not found (JIRA_CLIENT_ID_PATH/JIRA_CLIENT_SECRET_PATH); JIRA lookups will be skipped."
fi

# --- Load DPCR (Sippy) bearer token for triage-record writes ---
# Mounted from the claude-bulk-triage-dpcr-token test-credentials secret (a
# service-account token from the TRT-owned sippy namespace on DPCR). Used to
# authenticate to sippy-auth.dptools.openshift.org for creating/updating triage
# records and the reevaluate symptom probe. Still under 'set +x' so it is never
# echoed into the CI logs.
if [[ -f "${DPCR_TOKEN_PATH:-}" ]]; then
    export DPCR_TOKEN
    DPCR_TOKEN="$(cat "${DPCR_TOKEN_PATH}")"
    echo "DPCR bearer token loaded (Sippy triage writes enabled)."
else
    echo "Warning: DPCR token not found (DPCR_TOKEN_PATH); Sippy triage writes and the reevaluate probe will be unavailable."
fi
if [[ "${TRIAGE_POLICY}" == "ga" ]]; then
    # The agent gets the loaded values only, never the mount paths.
    unset JIRA_CLIENT_ID_PATH JIRA_CLIENT_SECRET_PATH DPCR_TOKEN_PATH
fi

# --- Optional: replace the baked-in ai-helpers with a custom repo/branch ---
# The image's Claude plugin marketplace points at the /opt/ai-helpers
# directory (group-writable), so replacing its contents is sufficient.
if [[ -n "${AI_HELPERS_REPO:-}" ]]; then
    echo "Using custom ai-helpers: ${AI_HELPERS_REPO}@${AI_HELPERS_REF}"
    CUSTOM_DIR=$(mktemp -d /tmp/ai-helpers-custom-XXXXXX)
    git clone --depth 1 --branch "${AI_HELPERS_REF}" \
        "https://github.com/${AI_HELPERS_REPO}.git" "${CUSTOM_DIR}" \
        || { echo "ERROR: Failed to clone ${AI_HELPERS_REPO}@${AI_HELPERS_REF}"; exit 1; }
    if [[ ! -f "${CUSTOM_DIR}/.claude-plugin/marketplace.json" ]]; then
        echo "ERROR: ${AI_HELPERS_REPO}@${AI_HELPERS_REF} does not look like an ai-helpers checkout (missing .claude-plugin/marketplace.json)."
        exit 1
    fi
    find /opt/ai-helpers -mindepth 1 -delete
    # No -a/--preserve: /opt/ai-helpers itself is owned by another UID (we
    # only have group-write), so preserving ownership/times on it fails.
    cp -r --no-preserve=mode,ownership,timestamps "${CUSTOM_DIR}/." /opt/ai-helpers/
    rm -rf "${CUSTOM_DIR}"
    echo "Replaced /opt/ai-helpers with ${AI_HELPERS_REPO}@${AI_HELPERS_REF} ($(git -C /opt/ai-helpers rev-parse --short HEAD 2>/dev/null || echo 'unknown rev'))"
fi

# TRIAGE_VIEWS=auto: every released OCP version Sippy still tracks. A version is included when Sippy's
# /api/releases gives it a GA date on or before today and Component Readiness, and its <version>-main view
# exists with regression tracking enabled. TRT maintains both lists, so new GA versions join and retired views
# leave without a config change. A failed lookup fails the run (see VIEWS_RESOLVE_ERROR) rather than
# monitoring less than intended. The predicates are shared with the release roles (see select_ga_views): a release
# whose GA value is not a calendar date is not GA and is left out of the list (views.json lists it under removed if
# the previous run had it); the release roles report it as invalid_ga_date.
VIEWS_SOURCE="explicit"
VIEWS_RESOLVE_ERROR=""
VIEWS_RESOLVED_AT=""
SIPPY_INPUT_DIR=""
ga_views_releases_json() {
    # The Sippy releases document read by TRIAGE_VIEWS=auto, if any (for Sippy's last_updated in views.json).
    if [[ -n "${SIPPY_INPUT_DIR}" ]]; then printf '%s' "${SIPPY_INPUT_DIR}/releases.json"; fi
}
if [[ "${TRIAGE_VIEWS}" == "auto" ]]; then
    VIEWS_SOURCE="sippy"
    VIEWS_RESOLVED_AT="$(utc_now)"
    SIPPY_INPUT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/bulk-triage-sippy-XXXXXX")"
    if RESOLVED_VIEWS="$(resolve_ga_views "${SIPPY_INPUT_DIR}" "${VIEWS_RESOLVED_AT:0:10}")" && [[ -n "${RESOLVED_VIEWS}" ]]; then
        TRIAGE_VIEWS="${RESOLVED_VIEWS}"
        echo "Resolved TRIAGE_VIEWS=auto from Sippy: ${TRIAGE_VIEWS}"
    else
        VIEWS_RESOLVE_ERROR="could not resolve TRIAGE_VIEWS=auto from Sippy: ${RESOLVED_VIEWS:-empty result}"
        echo "ERROR: ${VIEWS_RESOLVE_ERROR}"
        TRIAGE_VIEWS="unresolved-main"
        # Record the failure now. The gcloud bootstrap below runs before the EXIT trap is set, so if it failed it
        # would end the run without views.json. The run still fails after the bootstrap (see VIEWS_RESOLVE_ERROR).
        write_views_json "$(ga_views_base "${VIEWS_SOURCE}" "" none "")" \
            "$(ga_views_decision "${TRIAGE_POLICY}" "${TRIAGE_ANALYSIS}" "${VIEWS_SOURCE}" "${VIEWS_RESOLVED_AT}" \
                "$(ga_views_releases_json)" "${VIEWS_RESOLVE_ERROR}")" || true
    fi
fi
if [[ -n "${TRIAGE_VIEWS}" ]]; then
    # Multi-view run (GA): the first view keeps legacy single-view variables meaningful.
    TRIAGE_VIEW="${TRIAGE_VIEWS%% *}"
fi
if [[ -z "${TRIAGE_VIEW:-}" ]]; then
    echo "TRIAGE_VIEW not set, detecting latest OCP version from Sippy..."
    LATEST_VERSION=$(curl -sf "https://sippy.dptools.openshift.org/api/releases" | jq -r '.releases[] | select(test("^[0-9]+\\.[0-9]+$"))' | head -1)
    if [[ -z "${LATEST_VERSION}" ]]; then
        echo "ERROR: Could not determine latest OCP version from Sippy."
        exit 1
    fi
    TRIAGE_VIEW="${LATEST_VERSION}-main"
    echo "Auto-selected view: ${TRIAGE_VIEW}"
fi
TRIAGE_VIEWS="${TRIAGE_VIEWS:-${TRIAGE_VIEW}}"

# Skill flag and rulebook for the GA policy. ai-helpers renamed post-ga to ga (keeping post-ga as an alias);
# use whichever the installed copy has so the step works before and after the image picks up the rename.
GA_POLICY_FLAG="ga"
GA_POLICY_DOC="references/ga-policy.md"
if [[ ! -f "${AIH_SCRIPTS_DIR}/../${GA_POLICY_DOC}" && -f "${AIH_SCRIPTS_DIR}/../references/post-ga-policy.md" ]]; then
    GA_POLICY_FLAG="post-ga"
    GA_POLICY_DOC="references/post-ga-policy.md"
fi

# Resolve component scope. An empty value or the sentinel "all"
# (case-insensitive) means triage every component in the view: run
# list_regressions.py without a --components filter, rather than following
# the skill default of asking which components the duty covers.
TRIAGE_COMPONENTS="${TRIAGE_COMPONENTS:-}"
if [[ -z "${TRIAGE_COMPONENTS}" || "${TRIAGE_COMPONENTS,,}" == "all" ]]; then
    TRIAGE_COMPONENTS_DISPLAY="all"
    COMPONENTS_CLAUSE="ALL components in the view. Do NOT ask which components the duty covers and do NOT pass a --components filter: run list_regressions.py with only --view so every component is inventoried"
else
    TRIAGE_COMPONENTS_DISPLAY="${TRIAGE_COMPONENTS}"
    COMPONENTS_CLAUSE="components: ${TRIAGE_COMPONENTS}"
fi

# Components that opted out of AI triage (devel policy only). Comma-separated, because component names
# contain spaces. There is deliberately no Gangway override: an opt-out changes only through a reviewed PR.
LIST_REGRESSIONS="/opt/ai-helpers/plugins/teams/skills/list-regressions/list_regressions.py"
TRIAGE_REGRESSION="/opt/ai-helpers/plugins/ci/skills/triage-regression/triage_regression.py"
SCOPE_FILE=""
OPTOUT_SECTION_DONE=false
EXCLUDE_COMPONENTS_ARR=()
EXCLUDE_CLAUSE=""
IFS=',' read -r -a EXCLUDE_COMPONENTS_RAW <<< "${TRIAGE_EXCLUDE_COMPONENTS:-}"
for component in ${EXCLUDE_COMPONENTS_RAW[@]+"${EXCLUDE_COMPONENTS_RAW[@]}"}; do
    component="${component#"${component%%[![:space:]]*}"}"
    component="${component%"${component##*[![:space:]]}"}"
    if [[ -n "${component}" ]]; then
        EXCLUDE_COMPONENTS_ARR+=("${component}")
    fi
done
if [[ "${TRIAGE_POLICY}" == "ga" || "${TRIAGE_ANALYSIS}" == "quick" ]] && (( ${#EXCLUDE_COMPONENTS_ARR[@]} > 0 )); then
    echo "Notice: TRIAGE_EXCLUDE_COMPONENTS only applies to the devel policy; ignoring it for this run."
    EXCLUDE_COMPONENTS_ARR=()
fi
if (( ${#EXCLUDE_COMPONENTS_ARR[@]} > 0 )); then
    # Normalised list for the ai-helpers write guard (triage_regression.py reads it from the environment).
    TRIAGE_EXCLUDE_COMPONENTS="$(IFS=','; printf '%s' "${EXCLUDE_COMPONENTS_ARR[*]}")"
    export TRIAGE_EXCLUDE_COMPONENTS
    EXCLUDE_COMPONENTS_DISPLAY="${TRIAGE_EXCLUDE_COMPONENTS//,/, }"
    # Never run with an opt-out the installed ai-helpers cannot honour (older image, or an AI_HELPERS_REPO
    # override without the support). Checked after the optional replacement above, on the copies in use.
    if ! python3 "${LIST_REGRESSIONS}" --help 2>/dev/null | grep -q -- '--exclude-components' \
        || ! python3 "${TRIAGE_REGRESSION}" --capabilities 2>/dev/null | jq -e '.exclude_components == true' >/dev/null; then
        echo "ERROR: TRIAGE_EXCLUDE_COMPONENTS is set (${EXCLUDE_COMPONENTS_DISPLAY}), but the ai-helpers copy in /opt/ai-helpers does not support component opt-outs. Refusing to run without them."
        exit 1
    fi
    EXCLUDE_CLAUSE=" These Component Readiness components opted out of AI triage: ${EXCLUDE_COMPONENTS_DISPLAY}. Pass --exclude-components with exactly this list to the skill and, for every listing, run 'python3 ${LIST_REGRESSIONS} --view <view> [--components ...] --exclude-components <each opted-out component as its own quoted argument>' (this replaces any instruction to run it with only --view). A regression whose own Sippy component is opted out is out of scope like a closed one, wherever it surfaces (listings, refreshes, related-triage siblings, members of existing triages, the stale-triage sweep): never inventory, cluster, deep-dive, sweep or report it as a leftover, never assign it to a subagent, and never add it to a triage record. A regression filed under any other component stays in scope even when its root cause belongs to an opted-out component. Write triage records only with 'python3 ${TRIAGE_REGRESSION}' (the ci:triage-regression skill): it refuses opted-out regressions; when it refuses, drop the named IDs and never write them another way."
else
    unset TRIAGE_EXCLUDE_COMPONENTS
fi

echo "Starting claude bulk-triage-regressions run"
if [[ "${TRIAGE_POLICY}" == "ga" ]]; then
    echo "Views: ${TRIAGE_VIEWS}"
    echo "Policy: ga (skill --policy ${GA_POLICY_FLAG}; analysis ${TRIAGE_ANALYSIS}, writes ${TRIAGE_WRITES}, baseline ${TRIAGE_BASELINE})"
else
    echo "View: ${TRIAGE_VIEW}"
fi
echo "Components: ${TRIAGE_COMPONENTS_DISPLAY}"
if (( ${#EXCLUDE_COMPONENTS_ARR[@]} > 0 )); then
    echo "Opted-out components: ${EXCLUDE_COMPONENTS_DISPLAY}"
fi
echo "Model: ${CLAUDE_MODEL}"

# Existing-only mode: pass --existing-only to the skill and narrow the JIRA
# write scope to matches against existing issues (no new bugs).
EXISTING_ONLY_FLAG=""
JIRA_WRITE_SCOPE="and ARE authorized to file new bugs (/jira:create bug against the OWNING component, label component-regression), comment on existing issues, and run ci:add-jira-triage-link after each triage."
JIRA_BUG_SCOPE="to file new JIRA bugs against the owning component for buckets with no existing bug, "
EXISTING_ONLY_REPORT=""
if [[ "${TRIAGE_EXISTING_ONLY:-false}" == "true" ]]; then
    EXISTING_ONLY_FLAG=" with --existing-only"
    JIRA_WRITE_SCOPE="and ARE authorized, only for a verified match to an existing issue, to comment on that issue and run ci:add-jira-triage-link after each triage. You are NOT authorized to create, reopen, or transition JIRA issues: every bucket that needs a new bug goes in the report as a draft under 'Proposed new bugs (not filed)'."
    JIRA_BUG_SCOPE=""
    EXISTING_ONLY_REPORT=" Because --existing-only is set, do NOT file any JIRA issue; the report must also contain the 'Proposed new bugs (not filed)' section (even if empty)."
fi
echo "Writes: ${TRIAGE_WRITES} (existing-only ${TRIAGE_EXISTING_ONLY})"

# Install gcloud CLI for GCS artifact access (no root required)
echo "Installing gcloud CLI..."
curl -sSL https://dl.google.com/dl/cloudsdk/channels/rapid/downloads/google-cloud-cli-linux-x86_64.tar.gz | tar -xz -C /tmp
/tmp/google-cloud-sdk/install.sh --quiet --path-update true
export PATH="/tmp/google-cloud-sdk/bin:${PATH}"
echo "gcloud CLI installed."

WORKDIR=$(mktemp -d /tmp/claude-bulk-triage-XXXXXX)
cd "${WORKDIR}"

REPORT_FILE="triage-duty-report-${TRIAGE_VIEW}.md"
if [[ "${TRIAGE_POLICY}" == "ga" ]]; then
    REPORT_FILE="ga-triage-duty-report.md"
fi
# HTML copy of the report for the Prow job page (the spyglass html lens shows artifacts named *-summary*.html).
SUMMARY_HTML="ga-triage-summary.html"
if [[ "${TRIAGE_ANALYSIS}" == "quick" ]]; then
    SUMMARY_HTML="ga-burst-summary.html"
elif [[ "${TRIAGE_POLICY}" != "ga" ]]; then
    SUMMARY_HTML="triage-summary-${TRIAGE_VIEW}.html"
fi

MARKDOWN_TO_HTML="/opt/ai-helpers/plugins/prow-agent/scripts/markdown_to_html.py"

render_summary_html() {
    # Deterministic markdown -> HTML with the shared ai-helpers renderer (no LLM). Quick runs summarise
    # burst-status.json instead. Best effort: the markdown report stays the primary artifact, so a missing
    # report, an image without the renderer, or a rendering failure only logs a message.
    local src="${WORKDIR:-}/${REPORT_FILE}" title="${REPORT_FILE}"
    if [[ "${TRIAGE_ANALYSIS}" == "quick" ]]; then
        [[ -s "${ARTIFACT_DIR}/burst-status.json" ]] || return 0
        src="${WORKDIR}/burst-summary.md"
        title="Component Readiness burst tripwire"
        jq -r '"# Component Readiness burst tripwire\n\nObserved \(.observation.time) over the last \(.observation.window_hours) hours.\n\n## Triggers (\(.triggers | length))\n\n"
            + (if (.triggers | length) == 0 then "No trigger fired.\n" else
                ([.triggers[] | "- **\(.level) \(.kind)** `\(.cluster_id)`: \((.reasons // []) | join("; "))"] | join("\n")) + "\n" end)
            + "\n## Views\n\n| View | Fetch | Open | Open untriaged | Opened 7d | Closed 7d |\n|---|---|---|---|---|---|\n"
            + ([.observation.views[] | "| \(.view) | \(.fetch) | \(.open // "—") | \(.open_untriaged // "—") | \(.opened_7d // "—") | \(.closed_7d // "—") |"] | join("\n")) + "\n"' \
            "${ARTIFACT_DIR}/burst-status.json" > "${src}" 2>/dev/null || return 0
    fi
    if [[ ! -s "${src}" ]]; then
        echo "No markdown report to render; skipping ${SUMMARY_HTML}."
        return 0
    fi
    if [[ ! -f "${MARKDOWN_TO_HTML}" ]]; then
        echo "Warning: ${MARKDOWN_TO_HTML} is not in this image; skipping ${SUMMARY_HTML}."
        return 0
    fi
    # The html lens puts artifact names into the job page without escaping them.
    if [[ ! "${SUMMARY_HTML}" =~ ^[A-Za-z0-9._-]+$ ]]; then
        echo "Warning: TRIAGE_VIEW has characters other than letters, digits, '.', '_' and '-'; skipping the HTML summary."
        return 0
    fi
    # The renderer writes through a temporary file, so a failure or timeout leaves no partial page.
    timeout 60 python3 "${MARKDOWN_TO_HTML}" --title "${title}" "${src}" "${ARTIFACT_DIR}/${SUMMARY_HTML}" \
        || echo "Warning: could not render ${SUMMARY_HTML}."
}

append_optout_section() {
    # Runner-written report section listing the opted-out components and what was skipped for them. Runs
    # once, and only extends a report the agent actually produced (it must not create one).
    if [[ "${OPTOUT_SECTION_DONE:-true}" != "false" || ! -s "${SCOPE_FILE:-}" || ! -s "${WORKDIR:-}/${REPORT_FILE:-}" ]]; then
        return 0
    fi
    OPTOUT_SECTION_DONE=true
    local section
    section="$(jq -r '"
---

## Opted-out components

_Appended by the CI harness. These Component Readiness components opted out of AI triage (TRIAGE_EXCLUDE_COMPONENTS): their regressions in view \(.view) were not analysed or triaged by this run. Counts are from the start of the run._

| Opted-out component | Open regressions skipped | Of which untriaged |
|---|---|---|
" + ([.excluded_components | to_entries[] | "| \(.key) | \(.value.open) | \(.value.open_untriaged) |"] | join("\n")) + "\n"
        + ([.excluded_components | to_entries[] | select(.value.total == 0)
            | "\n**Warning:** `\(.key)` matches no regression in this view, open or closed. Check the spelling against the Sippy component name."] | join(""))' \
        "${SCOPE_FILE}")" || { echo "Warning: could not build the opted-out components section."; return 0; }
    printf '%s\n' "${section}" >> "${WORKDIR}/${REPORT_FILE}"
}

# Ensure the report and session logs are copied to artifacts even if the script exits early
copy_reports() {
    if [[ -d "${WORKDIR:-}" ]]; then
        append_optout_section || true
        echo "Copying reports to artifact directory..."
        find "${WORKDIR}" -maxdepth 1 -name "*.md" -exec cp {} "${ARTIFACT_DIR}/" \; || true
        render_summary_html || true
    fi
    if [[ "${TRIAGE_POLICY:-devel}" == "ga" ]]; then
        ga_finalize_on_exit
    fi

    # Archive the full Claude session directory (including subagent logs) for session continuation.
    CLAUDE_HOME="/home/claude/.claude"
    if [[ -d "${CLAUDE_HOME}/projects" ]]; then
        echo "Archiving Claude session logs..."
        if tar -czf "${ARTIFACT_DIR}/claude-sessions-$(date +%Y%m%d-%H%M%S).tar.gz" -C "${CLAUDE_HOME}" projects/ 2>/dev/null; then
            touch "${SHARED_DIR}/claude-session-available"
        fi
    fi
}
trap copy_reports EXIT TERM INT

# --- GA helpers: job history, finalizer (the junit helpers are defined at the top) ---
RECEIPT_WRITTEN=false
GA_EXIT_CODE=0

# Job history location: a periodic's runs live under logs/<job>/ in the results bucket; a rehearsal (the
# periodic run as a presubmit of an openshift/release PR) lives under pr-logs/pull/<org>_<repo>/<pr>/<job>/
# in the public bucket. Reading the right place lets chained rehearsals exercise the receipt/baseline path.
if [[ -n "${PULL_NUMBER:-}" ]]; then
    HISTORY_BUCKET="${GCS_BUCKET_PR_LOGS:-test-platform-results-public}"
    HISTORY_PREFIX="pr-logs/pull/${REPO_OWNER:-openshift}_${REPO_NAME:-release}/${PULL_NUMBER}"
else
    HISTORY_BUCKET="${GCS_BUCKET}"
    HISTORY_PREFIX="logs"
fi
history_url() {
    # history_url <job-name> -> gs:// prefix holding that job's runs
    printf 'gs://%s/%s/%s' "${HISTORY_BUCKET}" "${HISTORY_PREFIX}" "$1"
}

latest_preceding_attempt() {
    # latest_preceding_attempt [job-name]: prints the greatest run id of that job (default: this job) in GCS
    # that is strictly below the current build, or nothing. A listing that fails is discarded entirely
    # (partial output must never select a run).
    local job="${1:-${JOB_NAME:-}}" listing prefix
    prefix="$(history_url "${job}")/"
    if ! listing="$(gcloud storage ls "${prefix}" 2>/dev/null)"; then
        return 0
    fi
    printf '%s\n' "${listing}" \
        | sed -E 's#/+$##; s#.*/##' \
        | grep -E '^[0-9]+$' \
        | awk -v b="${BUILD_ID:-0}" 'length($0) < length(b) || (length($0) == length(b) && $0 < b)' \
        | sort -n | tail -1 || true
}

fetch_prev_artifact() {
    # fetch_prev_artifact <run-id> <artifact-name> <dest> [job-name]; non-zero when absent.
    local run="$1" name="$2" dest="$3" job="${4:-${JOB_NAME:-}}"
    gcloud storage cp \
        "$(history_url "${job}")/${run}/artifacts/*/openshift-claude-bulk-triage/artifacts/${name}" \
        "${dest}" >/dev/null 2>&1
}

PROW_RUN_URL="https://prow.ci.openshift.org/view/gs/${HISTORY_BUCKET}/${HISTORY_PREFIX}/${JOB_NAME:-unknown-job}/${BUILD_ID:-0}"
PREV_RUN=""
MODE_EFFECTIVE="${WRITE_MODE_REQUESTED}"
MODE_REASON=""
DECISION_LINE=""
DECISION="configured"
DECISION_ORIGIN=""
BASELINE_ARG="none"
read -r -a TRIAGE_VIEWS_ARR <<< "${TRIAGE_VIEWS}"
PREPASS_INVENTORY_ARGS=()
if [[ -n "${TRIAGE_INVENTORY_FILE}" ]]; then
    PREPASS_INVENTORY_ARGS=(--inventory "${TRIAGE_INVENTORY_FILE}" --no-oracle)
fi
# gcloud CLI does not read GOOGLE_APPLICATION_CREDENTIALS by itself; point it at the mounted SA key.
if [[ -f "${GOOGLE_APPLICATION_CREDENTIALS:-}" ]]; then
    export CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE="${GOOGLE_APPLICATION_CREDENTIALS}"
fi

write_receipt_now() {
    # write_receipt_now <mode_effective> — uses whatever audit files exist (unknown placeholders otherwise).
    local mode="$1" jira="${ARTIFACT_DIR}/jira-creations.json" sippy="${ARTIFACT_DIR}/sippy-catalog-diff.json"
    [[ -s "${jira}" ]] || printf '{"status": "unknown", "count": null, "error": "run ended before the Jira audit"}\n' > "${jira}"
    [[ -s "${sippy}" ]] || printf '{"status": "unknown", "error": "run ended before the Sippy catalogue diff"}\n' > "${sippy}"
    local extra=()
    [[ -n "${PREV_RUN}" ]] && extra+=(--previous-run "${PREV_RUN}")
    if [[ "${DECISION}" == "report" && -n "${DECISION_ORIGIN}" ]]; then
        extra+=(--downgrade-origin "${DECISION_ORIGIN}" --downgrade-reason "${MODE_REASON}")
        # per-origin reasons are copied from the receipt we inherited from (best-effort, never blocking)
        [[ -s "${WORKDIR:-}/previous-receipt.json" ]] && extra+=(--previous-receipt "${WORKDIR}/previous-receipt.json")
    fi
    if python3 "${AIH_SCRIPTS_DIR}/audit.py" receipt-write --out "${ARTIFACT_DIR}/runner-receipt.json" \
        --run-id "${BUILD_ID:-local}" --mode-requested "${WRITE_MODE_REQUESTED}" --mode-effective "${mode}" \
        --jira-creations "${jira}" --sippy-diff "${sippy}" ${extra[@]+"${extra[@]}"}; then
        RECEIPT_WRITTEN=true
        return 0
    fi
    return 1
}

ga_finalize_on_exit() {
    # Runs from the EXIT trap: guarantees a receipt and a junit exist, and that JSON artifacts reach $ARTIFACT_DIR.
    for f in prepass.json triage-manifest.json; do
        if [[ -d "${WORKDIR:-}" && -s "${WORKDIR}/${f}" && ! -s "${ARTIFACT_DIR}/${f}" ]]; then
            cp "${WORKDIR}/${f}" "${ARTIFACT_DIR}/${f}" || true
        fi
    done
    if [[ "${TRIAGE_ANALYSIS:-full}" != "quick" && "${RECEIPT_WRITTEN:-false}" != "true" ]]; then
        echo "Run ended early: writing a failure receipt (next run stays in report mode)."
        write_receipt_now report || true
    fi
    if [[ "${JUNIT_WRITTEN:-false}" != "true" ]]; then
        if [[ "${JUNIT_EXTRA_COUNT}" -eq 0 ]]; then
            junit_case "GA: run completed" false "the runner exited before producing its results"
        fi
        write_extra_junit || true
    fi
}

if [[ -n "${VIEWS_RESOLVE_ERROR}" ]]; then
    # views.json already records the failure: it was written when the lookup failed, before the gcloud bootstrap.
    junit_case "GA: views resolved from Sippy" false "${VIEWS_RESOLVE_ERROR}"
    exit 1   # the EXIT trap writes the junit (and, for a full run, the failure receipt)
fi

record_views() {
    # record_views <previous-artifact|none>; writes views.json and
    # prints a one-line summary of views added/removed since the previous run.
    write_views_json "$(ga_views_base "${VIEWS_SOURCE}" "${TRIAGE_VIEWS}" "$1" "${PREV_RUN}")" \
        "$(ga_views_decision "${TRIAGE_POLICY}" "${TRIAGE_ANALYSIS}" "${VIEWS_SOURCE}" "${VIEWS_RESOLVED_AT}" \
            "$(ga_views_releases_json)")"
    jq -r '"Views (\(.source)): \(.views | join(" "))"
        + (if .previous_views == null then "; no previous run to compare with"
           elif (.added | length) + (.removed | length) == 0 then "; unchanged since the previous run"
           else "; added since the previous run: \(if (.added | length) > 0 then .added | join(" ") else "none" end)"
                + ", removed: \(if (.removed | length) > 0 then .removed | join(" ") else "none" end)" end)' \
        "${ARTIFACT_DIR}/views.json"
}

if [[ "${TRIAGE_POLICY}" == "ga" || "${TRIAGE_ANALYSIS}" == "quick" ]]; then
    PREV_RUN="$(latest_preceding_attempt)"
    if [[ -z "${PREV_RUN}" ]]; then
        echo "No preceding attempt found in $(history_url "${JOB_NAME:-}") (or job history unreadable); baseline none."
    else
        echo "Latest preceding attempt: ${PREV_RUN}"
    fi
fi

if [[ "${TRIAGE_ANALYSIS}" == "quick" ]]; then
    # Tripwire never invokes the agent and never writes, whatever the policy.
    echo "Tripwire mode: deterministic pre-pass over the last 24h, no LLM call, no writes."
    PREV_STATUS_ARG="none"
    if [[ -n "${PREV_RUN}" ]] && fetch_prev_artifact "${PREV_RUN}" burst-status.json "${WORKDIR}/previous-burst-status.json"; then
        PREV_STATUS_ARG="${WORKDIR}/previous-burst-status.json"
    fi
    echo "Previous status: ${PREV_STATUS_ARG}"
    VIEWS_LINE="$(record_views "${PREV_STATUS_ARG}" || true)"
    echo "${VIEWS_LINE}"
    [[ "${VIEWS_SOURCE}" == "sippy" ]] && junit_case "GA: views resolved from Sippy" true ""
    # Growth of known clusters is judged against the latest full-analysis manifest (a different job): derive its
    # name from ours unless given explicitly.
    BASELINE_JOB="${TRIAGE_BASELINE_JOB:-${JOB_NAME/cr-burst-tripwire/bulk-triage-ga}}"
    FULL_BASELINE_ARG="none"
    FULL_RUN=""
    if [[ "${TRIAGE_BASELINE}" == "auto" && -n "${BASELINE_JOB}" ]]; then
        FULL_RUN="$(latest_preceding_attempt "${BASELINE_JOB}")"
        if [[ -n "${FULL_RUN}" ]] && fetch_prev_artifact "${FULL_RUN}" triage-manifest.json "${WORKDIR}/full-baseline.json" "${BASELINE_JOB}"; then
            FULL_BASELINE_ARG="${WORKDIR}/full-baseline.json"
        fi
    fi
    echo "Full-analysis baseline: ${FULL_BASELINE_ARG}${FULL_RUN:+ (run ${FULL_RUN} of ${BASELINE_JOB})}"
    TRIPWIRE_OK=true
    python3 "${AIH_SCRIPTS_DIR}/prepass.py" --tripwire --views "${TRIAGE_VIEWS_ARR[@]}" \
        --window-hours 24 --previous-status "${PREV_STATUS_ARG}" --baseline "${FULL_BASELINE_ARG}" --run-id "${BUILD_ID:-local}" \
        ${PREPASS_INVENTORY_ARGS[@]+"${PREPASS_INVENTORY_ARGS[@]}"} --out "${ARTIFACT_DIR}/burst-status.json" || TRIPWIRE_OK=false
    if [[ "${TRIPWIRE_OK}" == "true" && -s "${ARTIFACT_DIR}/burst-status.json" ]]; then
        junit_case "tripwire: burst-status.json produced" true ""
        echo "Tripwire triggers: $(jq -r '.triggers | length' "${ARTIFACT_DIR}/burst-status.json" 2>/dev/null || echo unknown)"
    else
        junit_case "tripwire: burst-status.json produced" false "prepass.py --tripwire failed or produced no output"
    fi
    write_extra_junit
    trap - EXIT TERM INT
    render_summary_html || true
    if [[ "${JUNIT_EXTRA_FAILURES}" -gt 0 ]]; then exit 1; fi
    exit 0
fi

if [[ "${TRIAGE_POLICY}" == "ga" ]]; then
    # Receipt check (independent of TRIAGE_BASELINE): the latest preceding attempt's audit can force report mode.
    RECEIPT_PATH="/nonexistent/runner-receipt.json"
    if [[ -n "${PREV_RUN}" ]] && fetch_prev_artifact "${PREV_RUN}" runner-receipt.json "${WORKDIR}/previous-receipt.json"; then
        RECEIPT_PATH="${WORKDIR}/previous-receipt.json"
    fi
    DECIDE_ARGS=(receipt-decide --receipt "${RECEIPT_PATH}")
    if [[ -n "${TRIAGE_ACK_RECEIPT}" ]]; then DECIDE_ARGS+=(--ack "${TRIAGE_ACK_RECEIPT}"); fi
    DECISION_LINE="$(python3 "${AIH_SCRIPTS_DIR}/audit.py" "${DECIDE_ARGS[@]}" 2>/dev/null || printf 'report\t\treceipt-decide failed')"
    # Exact three-field parse (IFS-based read would collapse an empty origin field).
    DECISION="${DECISION_LINE%%$'\t'*}"
    DECISION_REST="${DECISION_LINE#*$'\t'}"
    DECISION_ORIGIN="${DECISION_REST%%$'\t'*}"
    MODE_REASON="${DECISION_REST#*$'\t'}"
    [[ "${DECISION_LINE}" == *$'\t'* ]] || { DECISION_ORIGIN=""; MODE_REASON=""; }
    DECISION="${DECISION:-report}"
    if [[ "${DECISION}" == "report" ]]; then
        MODE_EFFECTIVE="report"
        echo "Write mode forced to report by the previous receipt: ${MODE_REASON}"
    elif [[ -n "${MODE_REASON}" ]]; then
        echo "Receipt decision: ${MODE_REASON}"
    fi
    echo "Effective write mode: ${MODE_EFFECTIVE} (requested ${WRITE_MODE_REQUESTED}, TRIAGE_WRITES=${TRIAGE_WRITES})"

    if [[ "${TRIAGE_BASELINE}" == "auto" && -n "${PREV_RUN}" ]] && fetch_prev_artifact "${PREV_RUN}" triage-manifest.json "${WORKDIR}/baseline-manifest.json"; then
        BASELINE_ARG="${WORKDIR}/baseline-manifest.json"
    fi
    echo "Baseline: ${BASELINE_ARG}"
    VIEWS_LINE="$(record_views "${BASELINE_ARG}" || true)"
    echo "${VIEWS_LINE}"
    [[ "${VIEWS_SOURCE}" == "sippy" ]] && junit_case "GA: views resolved from Sippy" true ""

    # Sippy triage catalogue before the agent runs (authoritative record of Sippy writes).
    python3 "${AIH_SCRIPTS_DIR}/audit.py" snapshot --out "${ARTIFACT_DIR}/sippy-triages-before.json" || true

    echo "Running the deterministic pre-pass..."
    PREPASS_OK=true
    python3 "${AIH_SCRIPTS_DIR}/prepass.py" --views "${TRIAGE_VIEWS_ARR[@]}" --baseline "${BASELINE_ARG}" \
        --token-env DPCR_TOKEN --run-id "${BUILD_ID:-local}" ${PREPASS_INVENTORY_ARGS[@]+"${PREPASS_INVENTORY_ARGS[@]}"} \
        --out "${WORKDIR}/prepass.json" || PREPASS_OK=false
    if [[ "${PREPASS_OK}" == "true" && -s "${WORKDIR}/prepass.json" ]]; then
        cp "${WORKDIR}/prepass.json" "${ARTIFACT_DIR}/prepass.json"
        junit_case "GA: pre-pass produced prepass.json" true ""
        echo "Pre-pass clusters: $(jq -r '.clusters | length' "${WORKDIR}/prepass.json" 2>/dev/null || echo unknown)"
    else
        junit_case "GA: pre-pass produced prepass.json" false "prepass.py failed; the agent cannot run without an inventory"
        exit 1   # the EXIT trap writes the failure receipt and the junit
    fi
fi

EXTRACT_METRICS="/opt/ai-helpers/plugins/prow-agent/scripts/extract_metrics.py"

# agentic-ci manages OTEL collector lifecycle per invocation; collect JSONL after each run
OTEL_LOG="${ARTIFACT_DIR}/claude-otel.jsonl"
ALLOWED_TOOLS="Bash Read Write Edit Grep Glob WebFetch WebSearch Task Skill"

agentic_ci() {
    local agentic_args=()
    local timeout_seconds=""
    while true; do
        case "${1:-}" in
            --no-streaming) agentic_args+=("$1"); shift ;;
            --timeout) timeout_seconds="$2"; shift 2 ;;
            *) break ;;
        esac
    done
    local prompt="$1"; shift
    local cmd=(
        agentic-ci run
        --backend local
        --harness claude-code
        --model "${CLAUDE_MODEL}"
        --workdir "${WORKDIR}"
        "${agentic_args[@]+"${agentic_args[@]}"}"
        "${prompt}"
        --
        --permission-mode default
        --allowedTools "${ALLOWED_TOOLS}"
        --verbose
        "$@"
    )
    if [[ -n "${timeout_seconds}" ]]; then
        timeout "${timeout_seconds}" "${cmd[@]}"
    else
        "${cmd[@]}"
    fi
    local rc=$?
    for f in /tmp/agentic-ci-run.*/claude-otel.jsonl; do
        [ -f "$f" ] && cat "$f" >> "${OTEL_LOG}"
    done
    rm -rf /tmp/agentic-ci-run.*
    return $rc
}

# Scripted scope for a run with opted-out components: the open regressions the agent may work on, and what
# was skipped per opted-out component (for the report). A failed listing fails the run instead of letting
# the agent start without a scope.
if (( ${#EXCLUDE_COMPONENTS_ARR[@]} > 0 )); then
    echo "Computing the triage scope without the opted-out components..."
    LIST_ARGS=(--view "${TRIAGE_VIEW}")
    if [[ "${TRIAGE_COMPONENTS_DISPLAY}" != "all" ]]; then
        read -r -a INCLUDE_COMPONENTS_ARR <<< "${TRIAGE_COMPONENTS}"
        LIST_ARGS+=(--components "${INCLUDE_COMPONENTS_ARR[@]}")
    fi
    LIST_ARGS+=(--exclude-components "${EXCLUDE_COMPONENTS_ARR[@]}")
    if ! python3 "${LIST_REGRESSIONS}" "${LIST_ARGS[@]}" > "${WORKDIR}/scope-listing.json"; then
        echo "ERROR: could not list regressions for ${TRIAGE_VIEW}; not starting the agent without a scope."
        exit 1
    fi
    if ! jq -e --arg view "${TRIAGE_VIEW}" '
            if (.excluded_components | type) != "object" or (.components | type) != "object" then
                error("unexpected listing output")
            else {
                view: $view,
                excluded_components: .excluded_components,
                open_untriaged_regression_ids: ([.components[].open[] | select((.triages // []) | length == 0) | .id] | sort),
                open_triaged_regression_ids: ([.components[].open[] | select((.triages // []) | length > 0) | .id] | sort)
            } end' "${WORKDIR}/scope-listing.json" > "${WORKDIR}/scope.json"; then
        echo "ERROR: could not build scope.json from the regression listing."
        exit 1
    fi
    rm -f "${WORKDIR}/scope-listing.json"
    SCOPE_FILE="${WORKDIR}/scope.json"
    cp "${SCOPE_FILE}" "${ARTIFACT_DIR}/scope.json"
    jq -r '.excluded_components | to_entries[]
        | "Opted out: \(.key): \(.value.open) open regression(s) skipped, \(.value.open_untriaged) untriaged"
          + (if .value.total == 0 then " (WARNING: matches no regression in this view; check the spelling)" else "" end)' "${SCOPE_FILE}"
    echo "In scope: $(jq -r '.open_untriaged_regression_ids | length' "${SCOPE_FILE}") open untriaged, $(jq -r '.open_triaged_regression_ids | length' "${SCOPE_FILE}") open triaged regression(s)."
    EXCLUDE_CLAUSE="${EXCLUDE_CLAUSE} The runner already computed the scope at the start of the run: ${SCOPE_FILE} lists the open regression IDs in scope (open_untriaged_regression_ids is the batch, open_triaged_regression_ids are the stale-triage sweep candidates). Regressions that open later join only through a listing run with the same --exclude-components."
fi

SYSTEM_PROMPT="You are a diligent senior OpenShift release engineer on Component Readiness triage duty.

**CRITICAL**: You have many ci skills at your disposal. You MUST load the relevant skills using the Skill tool BEFORE you begin any work. Do NOT improvise or guess. This applies equally to subagents: instruct every subagent to review its available skills and load the appropriate ones before beginning its investigation.

**WRITE SCOPE — READ CAREFULLY**: You have write credentials for both Sippy and JIRA. Sippy: a DPCR bearer token is in the environment variable \$DPCR_TOKEN — you ARE authorized to create and update Component Readiness triage records (via the ci:triage-regression skill — pass it as --token \"\$DPCR_TOKEN\") and to run the authenticated reevaluate symptom probe in dry-run (detection) mode; use \$DPCR_TOKEN directly rather than running 'oc login'. JIRA: you act as the openshift-qse JIRA service account, authenticated with an OAuth client credential (\$JIRA_CLIENT_ID / \$JIRA_CLIENT_SECRET / \$JIRA_CLOUD_ID) that the ai-helpers scripts pick up from the environment. Basic auth and direct REST calls to redhat.atlassian.net do NOT work with it: verify access with 'python3 /opt/ai-helpers/plugins/ci/scripts/jira_auth.py check' and send any direct JIRA REST call through 'python3 /opt/ai-helpers/plugins/ci/scripts/jira_auth.py request <METHOD> /rest/api/3/... [--data-file body.json]'. You act as this account ${JIRA_WRITE_SCOPE} Every JIRA issue or comment you create MUST end with the AI-attribution footer as its own visually marked block (an ADF rule followed by a note panel containing 'AI-generated content: filed by AI as part of Component Readiness triage duty. Please verify before acting on it.'); after add-jira-triage-link runs, verify that footer is still the final block. You are NOT authorized to: transition, resolve, or close JIRA issues; set release blockers; or create/modify Sippy labels or symptoms — capture each of those as a recommendation in the report. Do NOT post anything to Slack or anywhere else."

PROMPT="Load and follow the ci:bulk-triage-regressions skill for view '${TRIAGE_VIEW}' covering ${COMPONENTS_CLAUSE}. Execute Phases 1-5 fully${EXISTING_ONLY_FLAG}. You ARE authorized to create or extend Sippy triage records (use \$DPCR_TOKEN), ${JIRA_BUG_SCOPE}to comment on existing bugs, and to append the Component Readiness triage link to each bug (ci:add-jira-triage-link) — every JIRA issue or comment you create must carry the AI-attribution footer. Record a recommendation in the report instead of performing the action for: release blockers, new Sippy symptoms/labels, and any JIRA transition/resolve/close (these need human confirmation).${EXCLUDE_CLAUSE}

Write the complete duty report as GitHub-flavored markdown to ${WORKDIR}/${REPORT_FILE}. The report must contain: the untriaged-regression inventory table, the bucket list with member regression IDs and evidence (error signatures, failure stage, representative run links, suspect PRs), the recommended disposition per bucket (extend triage <id> / link to <JIRA> / file new bug against <component> with a draft summary), deliberately-untriaged leftovers with reasons, and cross-cutting observations. Every claim must cite artifact paths or run URLs.${EXISTING_ONLY_REPORT}"

if [[ "${TRIAGE_POLICY}" == "ga" ]]; then
    GA_WRITE_CLAUSE="You ARE authorized, in --write-mode auto, to create or extend Sippy triage records (use \$DPCR_TOKEN) and to perform the JIRA writes allowed by ${GA_POLICY_DOC} (ci:add-jira-triage-link and the backport-candidate comment) — and nothing else."
    if [[ "${MODE_EFFECTIVE}" == "report" ]]; then
        GA_WRITE_CLAUSE="This run is --write-mode report: you are NOT authorized to perform ANY write to Sippy or JIRA (no triage records, no triage links, no comments). Record every intended action in the manifest with status skipped-report-mode."
    fi
    SYSTEM_PROMPT="${SYSTEM_PROMPT}

**GA POLICY**: This is a GA (released versions) run under --policy ${GA_POLICY_FLAG} --write-mode ${MODE_EFFECTIVE}. ${GA_WRITE_CLAUSE} Phase 0 is already done by the runner: ${WORKDIR}/prepass.json is the complete inventory and cluster list — do not re-derive clusters and do not call the Sippy list/details/related-triages APIs for inventory. Analyse clusters in file order (HIGH first) under the time budget. A symptom_probe.status other than ok is UNKNOWN, never 'no symptoms matched'. Follow ${GA_POLICY_DOC} for everything else."

    PROMPT="Load and follow the ci:bulk-triage-regressions skill with --policy ${GA_POLICY_FLAG} --write-mode ${MODE_EFFECTIVE} --views ${TRIAGE_VIEWS} covering ${COMPONENTS_CLAUSE}, with --existing-only. Phase 0 is complete: read ${WORKDIR}/prepass.json and treat its clusters as the batch. Execute Phases 1-5 per ${GA_POLICY_DOC}. ${GA_WRITE_CLAUSE}

Write ${WORKDIR}/triage-manifest.json by assembling dispositions.json, actions.json and extra.json as the policy describes and running ${AIH_SCRIPTS_DIR}/manifest.py merge --prepass ${WORKDIR}/prepass.json ... --out ${WORKDIR}/triage-manifest.json, then ${AIH_SCRIPTS_DIR}/manifest.py validate ${WORKDIR}/triage-manifest.json (it must exit 0; fix the data, never weaken it). Write the complete duty report as GitHub-flavored markdown to ${WORKDIR}/${REPORT_FILE}: inventory per view, every cluster with its blast radius, disposition, evidence (own run links, artifact paths), bug decisions and action or proposed action, the watch list, catch-all admissions, backport candidates, unanalysed clusters, and cross-cutting observations. Every claim must cite artifact paths or run URLs.${EXISTING_ONLY_REPORT}"
    if [[ -n "${VIEWS_LINE:-}" ]]; then
        PROMPT="${PROMPT} Start the report's inventory section with this line from the runner, verbatim: '${VIEWS_LINE}'."
    fi
fi

PHASE_ANALYSIS_START=$(date +%s)
CLAUDE_EXIT=0
agentic_ci --timeout 10800 \
    "${PROMPT}" \
    --max-turns 250 \
    --append-system-prompt "${SYSTEM_PROMPT}" \
    || CLAUDE_EXIT=$?

# If Claude timed out (exit 124), nudge it to wrap up with a shorter timeout
PHASE_NUDGE_START=$(date +%s)
NUDGE_EXIT=0
if [[ "${CLAUDE_EXIT}" -eq 124 ]]; then
    echo ""
    echo "Claude timed out. Nudging to wrap up..."
    agentic_ci --timeout 600 \
        "I think you got stuck and hit the timeout. Please wrap up now with whatever data you have collected so far: write the duty report to ${WORKDIR}/${REPORT_FILE} immediately, marking incomplete buckets as 'analysis incomplete (timeout)'." \
        --continue \
        --max-turns 20 \
        || NUDGE_EXIT=$?
fi
PHASE_NUDGE_DURATION=$(( $(date +%s) - PHASE_NUDGE_START ))
PHASE_ANALYSIS_DURATION=$(( $(date +%s) - PHASE_ANALYSIS_START ))

if [[ "${TRIAGE_POLICY}" == "ga" ]]; then
    RUN_END="$(date -u +%Y-%m-%dT%H:%M:%S.%NZ)"
    # Agent outcome (a timeout is handled by the duty junit cases; any other failure is a GA-run failure).
    if [[ "${CLAUDE_EXIT}" -eq 0 || "${CLAUDE_EXIT}" -eq 124 ]]; then
        junit_case "GA: agent completed" true ""
    else
        junit_case "GA: agent completed" false "agentic-ci exited with code ${CLAUDE_EXIT}"
    fi
    # Sippy triage catalogue after the agent; diff against the declared actions.
    python3 "${AIH_SCRIPTS_DIR}/audit.py" snapshot --out "${ARTIFACT_DIR}/sippy-triages-after.json" || true
    SIPPY_DIFF_STATUS="unknown"
    if [[ -s "${ARTIFACT_DIR}/sippy-triages-before.json" && -s "${ARTIFACT_DIR}/sippy-triages-after.json" ]]; then
        MANIFEST_FOR_DIFF="${WORKDIR}/triage-manifest.json"
        [[ -s "${MANIFEST_FOR_DIFF}" ]] || MANIFEST_FOR_DIFF="/dev/null"
        SIPPY_DIFF_STATUS="$(python3 "${AIH_SCRIPTS_DIR}/audit.py" diff --before "${ARTIFACT_DIR}/sippy-triages-before.json" \
            --after "${ARTIFACT_DIR}/sippy-triages-after.json" --manifest "${MANIFEST_FOR_DIFF}" \
            --out "${ARTIFACT_DIR}/sippy-catalog-diff.json" 2>/dev/null || echo unknown)"
    fi
    if [[ ! -s "${ARTIFACT_DIR}/sippy-catalog-diff.json" ]]; then
        printf '{"status": "unknown", "error": "catalogue snapshots missing or diff failed"}\n' > "${ARTIFACT_DIR}/sippy-catalog-diff.json"
    fi
    if [[ "${SIPPY_DIFF_STATUS}" == "match" ]]; then
        junit_case "GA: Sippy writes match the report" true ""
    else
        junit_case "GA: Sippy writes match the report" false "Sippy catalogue diff status: ${SIPPY_DIFF_STATUS}"
    fi
    # Account-wide JIRA creations in the run window (shared service account: attribution is best-effort).
    # OAuth credentials do not carry JIRA_USERNAME; resolve the actual account instead.
    # An unknown identity must fail the audit, never query a placeholder reporter.
    if JIRA_IDENTITY="$(python3 "${AIH_SCRIPTS_DIR}/../../../scripts/jira_auth.py" check)" && \
        JIRA_REPORTER="$(jq -er '.account_id | select(type == "string" and length > 0)' <<< "${JIRA_IDENTITY}")"; then
        python3 "${AIH_SCRIPTS_DIR}/audit.py" jql --start "${RUN_START}" --end "${RUN_END}" \
            --reporter "${JIRA_REPORTER}" --out "${ARTIFACT_DIR}/jira-creations.json" || true
    else
        printf '{"status":"unknown","count":null,"error":"could not resolve authenticated Jira account ID"}\n' > "${ARTIFACT_DIR}/jira-creations.json"
    fi
    JIRA_CREATED="$(jq -r '.count // "unknown"' "${ARTIFACT_DIR}/jira-creations.json" 2>/dev/null || echo unknown)"
    JIRA_STATUS="$(jq -r '.status // "unknown"' "${ARTIFACT_DIR}/jira-creations.json" 2>/dev/null || echo unknown)"
    JIRA_TRUNCATED="$(jq -r '.truncated // false' "${ARTIFACT_DIR}/jira-creations.json" 2>/dev/null || echo true)"
    if [[ "${JIRA_STATUS}" == "ok" && "${JIRA_CREATED}" == "0" && "${JIRA_TRUNCATED}" == "false" ]]; then
        junit_case "GA: no Jira issues created by the job" true ""
    else
        junit_case "GA: no Jira issues created by the job" false "account-wide creations in window: ${JIRA_CREATED} (status ${JIRA_STATUS}, truncated ${JIRA_TRUNCATED}; shared account — see jira-creations.json)"
    fi
    echo "Jira creations in window (account-wide): ${JIRA_CREATED} (status ${JIRA_STATUS}, truncated ${JIRA_TRUNCATED}); Sippy diff: ${SIPPY_DIFF_STATUS}"
    # Permissions observation (transparency only, never a gate).
    python3 "${AIH_SCRIPTS_DIR}/audit.py" permissions --out "${ARTIFACT_DIR}/jira-permissions.json" || true
    [[ -s "${ARTIFACT_DIR}/jira-permissions.json" ]] || printf '{"status": "unknown"}\n' > "${ARTIFACT_DIR}/jira-permissions.json"
    # Manifest: inject the runner-owned audit and run metadata, then validate and publish.
    if [[ -s "${WORKDIR}/triage-manifest.json" ]]; then
        if python3 "${AIH_SCRIPTS_DIR}/manifest.py" finalize --manifest "${WORKDIR}/triage-manifest.json" \
            --out "${ARTIFACT_DIR}/triage-manifest.json" \
            --jira-creations "${ARTIFACT_DIR}/jira-creations.json" --sippy-diff "${ARTIFACT_DIR}/sippy-catalog-diff.json" \
            --permissions "${ARTIFACT_DIR}/jira-permissions.json" \
            --mode-requested "${WRITE_MODE_REQUESTED}" --mode-effective "${MODE_EFFECTIVE}" \
            --decision "${DECISION_LINE}" --job "${JOB_NAME:-unknown-job}" --run-id "${BUILD_ID:-local}" \
            --url "${PROW_RUN_URL}" --started "${RUN_START}" ${PREV_RUN:+--previous-run "${PREV_RUN}"} \
            --existing-only true 2> "${WORKDIR}/manifest-validate.err"; then
            junit_case "GA: manifest validates" true ""
        else
            [[ -s "${ARTIFACT_DIR}/triage-manifest.json" ]] || cp "${WORKDIR}/triage-manifest.json" "${ARTIFACT_DIR}/triage-manifest.json" || true
            junit_case "GA: manifest validates" false "manifest.py finalize/validate failed: $(head -c 400 "${WORKDIR}/manifest-validate.err")"
        fi
    else
        junit_case "GA: manifest validates" false "triage-manifest.json was not produced"
    fi
    # Receipt for the next run.
    if write_receipt_now "${MODE_EFFECTIVE}"; then
        junit_case "GA: receipt written" true ""
    else
        junit_case "GA: receipt written" false "audit.py receipt-write failed"
    fi
    if [[ "${JUNIT_EXTRA_FAILURES}" -gt 0 ]]; then
        GA_EXIT_CODE=1
    fi
fi

# Generate JUnit XML for timeout and phase duration tracking
JUNIT_FILE="${ARTIFACT_DIR}/junit_claude-ci.xml"
# The prefix contains quotes: escape it once for the hand-built XML attributes below.
PHASE_PREFIX_XML="$(xml_escape "${PHASE_PREFIX}")"
TIMEOUT_TESTCASE="${PHASE_PREFIX_XML} Claude should complete in a reasonable time"
REPORT_TESTCASE="${PHASE_PREFIX_XML} Claude should produce a triage duty report"

FAILURE_COUNT=0

if [[ "${CLAUDE_EXIT}" -eq 124 ]]; then
    if [[ "${NUDGE_EXIT}" -eq 0 ]] && [[ -s "${WORKDIR}/${REPORT_FILE}" ]]; then
        TIMEOUT_CASES="  <testcase name=\"${TIMEOUT_TESTCASE}\" time=\"${PHASE_ANALYSIS_DURATION}\">
    <failure message=\"Claude timed out.\">Claude exceeded the time limit and had to be nudged to wrap up.</failure>
  </testcase>
  <testcase name=\"${TIMEOUT_TESTCASE} (recovery)\" time=\"${PHASE_NUDGE_DURATION}\"/>"
        FAILURE_COUNT=1
    else
        TIMEOUT_CASES="  <testcase name=\"${TIMEOUT_TESTCASE}\" time=\"${PHASE_ANALYSIS_DURATION}\">
    <failure message=\"Claude timed out.\">Claude exceeded the time limit and had to be nudged to wrap up.</failure>
  </testcase>
  <testcase name=\"${TIMEOUT_TESTCASE} (recovery)\" time=\"${PHASE_NUDGE_DURATION}\">
    <failure message=\"Claude failed to recover after nudge\">Claude was nudged to wrap up but did not produce a report (exit code: ${NUDGE_EXIT}).</failure>
  </testcase>"
        FAILURE_COUNT=2
    fi
    TIMEOUT_TEST_COUNT=2
else
    TIMEOUT_CASES="  <testcase name=\"${TIMEOUT_TESTCASE}\" time=\"${PHASE_ANALYSIS_DURATION}\"/>"
    TIMEOUT_TEST_COUNT=1
fi

if [[ -s "${WORKDIR}/${REPORT_FILE}" ]]; then
    REPORT_CASES="  <testcase name=\"${REPORT_TESTCASE}\" time=\"0\"/>"
else
    REPORT_CASES="  <testcase name=\"${REPORT_TESTCASE}\" time=\"0\">
    <failure message=\"No report generated\">Expected markdown report ${REPORT_FILE} was not produced.</failure>
  </testcase>"
    FAILURE_COUNT=$((FAILURE_COUNT + 1))
fi

# Extract session metrics (cost, tokens, duration) for BigQuery
METRICS_CASE=""
METRICS_TEST_COUNT=0
METRICS_FILE="${ARTIFACT_DIR}/claude-session-metrics-autodl.json"
if [[ -f "${EXTRACT_METRICS}" ]] && [[ -f "${OTEL_LOG}" ]]; then
    METRICS_TEST_COUNT=1
    if python3 "${EXTRACT_METRICS}" "${OTEL_LOG}" "${METRICS_FILE}"; then
        METRICS_CASE="  <testcase name=\"${PHASE_PREFIX_XML} Session metrics extraction\" time=\"0\"/>"

        # Append authoritative session usage to the markdown report. This must
        # happen post-session: the model cannot observe its own final token
        # totals while the session is still running.
        if [[ -s "${WORKDIR}/${REPORT_FILE}" ]]; then
            jq -r '.rows[0] | "
---

## Session usage

_Appended by the CI harness after the analysis session (extracted from OTEL telemetry)._

| Metric | Value |
|---|---|
| Model | \(.model) |
| Turns | \(.num_turns) |
| Tool calls | \(.total_tool_calls) |
| Subagents | \(.num_subagents) |
| Input tokens | \(.input_tokens) |
| Output tokens | \(.output_tokens) |
| Cache read tokens | \(.cache_read_input_tokens) |
| Cache creation tokens | \(.cache_creation_input_tokens) |
| Cache hit rate | \(.cache_hit_rate_pct)% |
| Total cost (USD) | \(.total_cost_usd) |
| Duration | \((.duration_ms | tonumber / 60000 * 10 | round / 10)) min |
"' "${METRICS_FILE}" >> "${WORKDIR}/${REPORT_FILE}" \
                || echo "Warning: failed to append session usage to the report."
        fi
    else
        FAILURE_COUNT=$((FAILURE_COUNT + 1))
        METRICS_CASE="  <testcase name=\"${PHASE_PREFIX_XML} Session metrics extraction\" time=\"0\">
    <failure message=\"Failed to extract session metrics\">extract_metrics.py exited with an error. Check the output log.</failure>
  </testcase>"
    fi
fi

TEST_COUNT=$(( TIMEOUT_TEST_COUNT + 1 + METRICS_TEST_COUNT + JUNIT_EXTRA_COUNT ))
FAILURE_COUNT=$(( FAILURE_COUNT + JUNIT_EXTRA_FAILURES ))
TOTAL_DURATION=$(( PHASE_ANALYSIS_DURATION + PHASE_NUDGE_DURATION ))
cat > "${JUNIT_FILE}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="claude-ci" tests="${TEST_COUNT}" failures="${FAILURE_COUNT}" time="${TOTAL_DURATION}">
${TIMEOUT_CASES}
${REPORT_CASES}
${METRICS_CASE}
${JUNIT_EXTRA_CASES}</testsuite>
EOF

echo "JUnit XML written to ${JUNIT_FILE}"
JUNIT_WRITTEN=true

if [[ -s "${WORKDIR}/${REPORT_FILE}" ]]; then
    echo "Triage analysis complete. Report: ${REPORT_FILE}"
else
    echo "ERROR: No markdown report was generated."
    exit 1
fi
if [[ "${TRIAGE_POLICY}" == "ga" && "${GA_EXIT_CODE}" -ne 0 ]]; then
    echo "ERROR: GA checks failed (see junit); exiting non-zero."
    exit "${GA_EXIT_CODE}"
fi
