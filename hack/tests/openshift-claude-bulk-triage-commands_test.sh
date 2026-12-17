#!/bin/bash
# Offline fixture tests for the release resolution of the openshift-claude-bulk-triage step:
#   bash hack/tests/openshift-claude-bulk-triage-commands_test.sh
# Needs bash, jq and python3 with PyYAML (the claude-ai-helpers step image has all three). Nothing touches the
# network: the unit tests call the resolvers on fixture files, and the end-to-end tests run the commands script
# with git, curl, date, gcloud and agentic-ci replaced by mocks.

set -o nounset
set -o errexit
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
COMMANDS="${REPO_ROOT}/ci-operator/step-registry/openshift/claude/bulk-triage/openshift-claude-bulk-triage-commands.sh"
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "${TEST_ROOT}"' EXIT
FIXTURES="${TEST_ROOT}/fixtures"
mkdir -p "${FIXTURES}"
MOCK_SHA="0123456789abcdef0123456789abcdef01234567"
PASSES=0
FAILURES=0

pass() { PASSES=$(( PASSES + 1 )); echo "PASS: $*"; }
fail() { FAILURES=$(( FAILURES + 1 )); echo "FAIL: $*" >&2; }
expect_eq() {
    # expect_eq <description> <expected> <actual>
    if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1: expected '$2', got '$3'"; fi
}

# --- The helper block of the commands script (function definitions and constants only) ---
HELPERS="${TEST_ROOT}/helpers.sh"
sed -n '/^# >>> release-resolution helpers$/,/^# <<< release-resolution helpers$/p' "${COMMANDS}" > "${HELPERS}"
if ! grep -q '^# <<< release-resolution helpers$' "${HELPERS}"; then
    echo "FAIL: release-resolution helper markers not found in ${COMMANDS}" >&2
    exit 1
fi
# shellcheck source=/dev/null
source "${HELPERS}"

# --- Fixtures, modelled on Sippy's /api/releases and /api/component_readiness/views on 2026-12-16 ---
# 5.2 is the config brancher's current release, 5.1 is pre-GA (stabilization), 5.0 reached GA on 2026-11-03.
# 4.23 is pre-GA but off the active chain (its previous_release is 4.22); 4.20-main is not tracked; 4.19 has
# no Component Readiness; mcp-1.1 is not OCP.
cat > "${FIXTURES}/base-releases.json" <<'EOF'
{
  "releases": ["5.2", "5.1", "5.0", "4.23", "4.22", "4.21", "4.20", "4.19", "mcp-1.1"],
  "last_updated": "2026-12-16T09:08:07.053974Z",
  "release_attrs": {
    "4.19": {"name": "4.19", "ga": "2025-06-17", "previous_release": "4.18", "product": "OCP", "capabilities": {"componentReadiness": false}},
    "4.20": {"name": "4.20", "ga": "2025-10-21", "previous_release": "4.19", "product": "OCP", "capabilities": {"componentReadiness": true}},
    "4.21": {"name": "4.21", "ga": "2026-02-03", "previous_release": "4.20", "product": "OCP", "capabilities": {"componentReadiness": true}},
    "4.22": {"name": "4.22", "ga": "2026-06-09", "previous_release": "4.21", "product": "OCP", "capabilities": {"componentReadiness": true}},
    "4.23": {"name": "4.23", "previous_release": "4.22", "product": "OCP", "capabilities": {"componentReadiness": true}},
    "5.0": {"name": "5.0", "ga": "2026-11-03", "previous_release": "4.22", "product": "OCP", "capabilities": {"componentReadiness": true}},
    "5.1": {"name": "5.1", "previous_release": "5.0", "product": "OCP", "capabilities": {"componentReadiness": true}},
    "5.2": {"name": "5.2", "previous_release": "5.1", "product": "OCP", "capabilities": {"componentReadiness": true}},
    "mcp-1.1": {"name": "mcp-1.1", "ga": "2026-01-01", "product": "MCP", "capabilities": {"componentReadiness": true}}
  }
}
EOF
jq -n '[("4.19", "4.20", "4.21", "4.22", "4.23", "5.0", "5.1", "5.2", "5.3", "mcp-1.1")
        | {name: (. + "-main"), regression_tracking: {enabled: (. != "4.20")}, sample_release: {release: .}}]
       + [{name: "5.2-amd64", regression_tracking: {enabled: true}, sample_release: {release: "5.2"}}]' \
    > "${FIXTURES}/base-views.json"

make_scenario() {
    # make_scenario <name> <jq filter for releases> [<jq filter for views>]
    mkdir -p "${FIXTURES}/$1"
    jq "$2" "${FIXTURES}/base-releases.json" > "${FIXTURES}/$1/releases.json"
    jq "${3:-.}" "${FIXTURES}/base-views.json" > "${FIXTURES}/$1/views.json"
}
NEXT='.release_attrs["5.3"] = {"name": "5.3", "previous_release": "5.2", "product": "OCP", "capabilities": {"componentReadiness": true}}'
make_scenario base '.'
make_scenario pre-cut 'del(.release_attrs["5.2"])' 'map(select(.name != "5.2-main"))'
# Sippy gives 5.1 and 5.2 no GA date yet. The scenarios that need one use fictional dates in 2099 (5.1: 2099-01-20,
# 5.2: 2099-07-21); they are synthetic test values, not release dates. The clocks of those cases are set relative to
# them: the days around 2099-01-20, 2099-03-03 after the 5.3 cut, and 2099-07-22.
make_scenario ga-day '.release_attrs["5.1"].ga = "2099-01-20"'
make_scenario ga-day-untracked '.release_attrs["5.1"].ga = "2099-01-20"' 'map(if .name == "5.1-main" then .regression_tracking.enabled = false else . end)'
make_scenario ga-time-suffix '.release_attrs["5.1"].ga = "2099-01-20T00:00:00Z"'
# with-5.3: Sippy already lists 5.3 (previous_release 5.2) and 5.1 is still pre-GA. With the brancher at 5.2 it is a
# future release; with the brancher at 5.3 and 5.1's GA slipped, 5.1 is an excess pre-GA release on the active chain.
make_scenario with-5.3 "${NEXT}"
make_scenario subsequent-cut "${NEXT}"' | .release_attrs["5.1"].ga = "2099-01-20"'
make_scenario stale-brancher '.release_attrs["5.1"].ga = "2099-01-20" | .release_attrs["5.2"].ga = "2099-07-21"'
make_scenario no-previous 'del(.release_attrs["5.2"].previous_release)'
make_scenario previous-unknown '.release_attrs["5.2"].previous_release = "5.9"'
make_scenario previous-invalid '.release_attrs["5.2"].previous_release = "five"'
make_scenario previous-self '.release_attrs["5.2"].previous_release = "5.2"'
make_scenario view-missing '.' 'map(select(.name != "5.1-main"))'
make_scenario view-untracked '.' 'map(if .name == "5.2-main" then .regression_tracking.enabled = false else . end)'
make_scenario view-sample '.' 'map(if .name == "5.1-main" then .sample_release.release = "5.0" else . end)'
make_scenario view-duplicate '.' '. + [{name: "5.2-main", regression_tracking: {enabled: true}, sample_release: {release: "5.2"}}]'
make_scenario current-not-cr '.release_attrs["5.2"].capabilities.componentReadiness = false'
make_scenario previous-not-ocp '.release_attrs["5.1"].product = "OKD"'
make_scenario name-mismatch '.release_attrs["5.2"].name = "5.1"'
make_scenario bad-ga '.release_attrs["5.1"].ga = "soon"'
# Calendar validation: GA values that are not real dates must never count as GA. 2026-02-31 and 2026-12-00 are
# impossible days before the fixture date; 2096-02-29 (a leap day) and 2100-02-29 (not one: 2100 is not a leap year)
# are fictional future values.
make_scenario impossible-ga '.release_attrs["5.1"].ga = "2026-02-31"'
make_scenario day-zero-ga '.release_attrs["5.1"].ga = "2026-12-00"'
make_scenario leap-day-ga '.release_attrs["5.1"].ga = "2096-02-29"'
make_scenario non-leap-ga '.release_attrs["5.1"].ga = "2100-02-29"'
make_scenario numeric-ga '.release_attrs["4.21"].ga = 20260203'
# Boolean false is malformed (jq's // would read it as missing); null and "" mean no GA date, like a missing key.
make_scenario false-ga-current '.release_attrs["5.2"].ga = false'
make_scenario false-ga-previous '.release_attrs["5.1"].ga = false'
make_scenario false-ga-chain '.release_attrs["5.0"].ga = false'
make_scenario null-ga '.release_attrs["5.1"].ga = null'
make_scenario empty-ga '.release_attrs["5.1"].ga = ""'
make_scenario no-attrs 'del(.release_attrs)'
make_scenario views-not-list '.' '{}'
make_scenario chain-cycle '.release_attrs["5.0"].ga = "" | .release_attrs["5.0"].previous_release = "5.1"'
# Responses with a second JSON document appended: invalid, as the original --argjson-based GA resolver treated them.
mkdir -p "${FIXTURES}/two-releases-docs" "${FIXTURES}/two-views-docs"
cat "${FIXTURES}/base-releases.json" <(echo '{"release_attrs": {}}') > "${FIXTURES}/two-releases-docs/releases.json"
cp "${FIXTURES}/base-views.json" "${FIXTURES}/two-releases-docs/views.json"
cp "${FIXTURES}/base-releases.json" "${FIXTURES}/two-views-docs/releases.json"
cat "${FIXTURES}/base-views.json" <(echo '[]') > "${FIXTURES}/two-views-docs/views.json"
make_scenario large-views '.' '. + [range(0; 1500) | {name: "padding-view-\(.)", regression_tracking: {enabled: false},
    sample_release: {release: "0.0"}, description: "pads the document past the 128 KiB single-argument limit"}]'

role_summary() {
    # role_summary <role> <current> <scenario> <today>: "status|reason|views|excess_pre_ga"
    local result
    result="$(select_role_release "$1" "$2" "${FIXTURES}/$3/releases.json" "${FIXTURES}/$3/views.json" "$4")" \
        || { echo "select_role_release failed"; return 0; }
    jq -r '[.status, (.reason // ""), (.views | join(" ")), (.excess_pre_ga | join(" "))] | join("|")' <<< "${result}"
}
expect_role() {
    # expect_role <description> <role> <current> <scenario> <today> <expected status|reason|views|excess>
    expect_eq "role: $1" "$6" "$(role_summary "$2" "$3" "$4" "$5")"
}
ga_list() {
    select_ga_views "${FIXTURES}/$1/releases.json" "${FIXTURES}/$1/views.json" "$2"
}

echo "=== select_role_release: release lifecycle ==="
expect_role "after the 5.2 cut, dev triages the brancher's current release" dev 5.2 base 2026-12-16 "selected|current_release|5.2-main|"
expect_role "after the 5.2 cut, stabilization triages pre-GA 5.1" stabilization 5.2 base 2026-12-16 "selected|previous_release_pre_ga|5.1-main|"
expect_role "before the 5.2 cut, dev triages 5.1" dev 5.1 pre-cut 2026-11-20 "selected|current_release|5.1-main|"
expect_role "before the 5.2 cut, stabilization skips the released 5.0" stabilization 5.1 pre-cut 2026-11-20 "skipped|already_ga||"
expect_role "the day before 5.1 GA, stabilization still triages it" stabilization 5.2 ga-day 2099-01-19 "selected|previous_release_pre_ga|5.1-main|"
expect_role "on 5.1 GA day, stabilization skips successfully" stabilization 5.2 ga-day 2099-01-20 "skipped|already_ga||"
expect_role "on 5.1 GA day, dev keeps triaging 5.2" dev 5.2 ga-day 2099-01-20 "selected|current_release|5.2-main|"
expect_role "a GA timestamp counts from its UTC day" stabilization 5.2 ga-time-suffix 2099-01-20 "skipped|already_ga||"
expect_role "a future 5.3 in Sippy is not selected by dev" dev 5.2 with-5.3 2026-12-16 "selected|current_release|5.2-main|"
expect_role "a future 5.3 in Sippy is not selected by stabilization" stabilization 5.2 with-5.3 2026-12-16 "selected|previous_release_pre_ga|5.1-main|"
expect_role "after the 5.3 cut, dev moves to 5.3" dev 5.3 subsequent-cut 2099-03-03 "selected|current_release|5.3-main|"
expect_role "after the 5.3 cut, stabilization moves to 5.2" stabilization 5.3 subsequent-cut 2099-03-03 "selected|previous_release_pre_ga|5.2-main|"
expect_role "a slipped 5.1 is flagged by dev without losing 5.3" dev 5.3 with-5.3 2099-03-03 "selected|current_release|5.3-main|5.1"
expect_role "a slipped 5.1 is flagged by stabilization without losing 5.2" stabilization 5.3 with-5.3 2099-03-03 "selected|previous_release_pre_ga|5.2-main|5.1"

echo "=== select_role_release: missing, stale and mismatched inputs ==="
expect_role "Sippy without the brancher's 5.3 (stale Sippy)" dev 5.3 base 2027-01-05 "error|current_release_not_in_sippy||"
expect_role "Sippy without the brancher's 5.3 (stale Sippy, stabilization)" stabilization 5.3 base 2027-01-05 "error|current_release_not_in_sippy||"
expect_role "dev on the GA day of its release (stale brancher)" dev 5.2 stale-brancher 2099-07-21 "error|current_release_already_ga||"
expect_role "dev after the GA of its release (stale brancher)" dev 5.2 stale-brancher 2099-07-22 "error|current_release_already_ga||"
expect_role "stabilization while the brancher still names a released version" stabilization 5.2 stale-brancher 2099-07-22 "error|current_release_already_ga||"
expect_role "missing previous_release" stabilization 5.2 no-previous 2026-12-16 "error|previous_release_missing||"
expect_role "dev does not need previous_release" dev 5.2 no-previous 2026-12-16 "selected|current_release|5.2-main|"
expect_role "previous_release unknown to Sippy" stabilization 5.2 previous-unknown 2026-12-16 "error|previous_release_not_in_sippy||"
expect_role "malformed previous_release" stabilization 5.2 previous-invalid 2026-12-16 "error|previous_release_invalid||"
expect_role "previous_release pointing at itself" stabilization 5.2 previous-self 2026-12-16 "error|previous_release_is_current||"
expect_role "missing -main view" stabilization 5.2 view-missing 2026-12-16 "error|view_missing||"
expect_role "untracked -main view" dev 5.2 view-untracked 2026-12-16 "error|view_not_tracked||"
expect_role "-main view sampling another release" stabilization 5.2 view-sample 2026-12-16 "error|view_sample_mismatch||"
expect_role "duplicate -main view" dev 5.2 view-duplicate 2026-12-16 "error|view_ambiguous||"
expect_role "current release without Component Readiness" dev 5.2 current-not-cr 2026-12-16 "error|current_release_not_ocp_component_readiness||"
expect_role "previous release that is not OCP" stabilization 5.2 previous-not-ocp 2026-12-16 "error|previous_release_not_ocp_component_readiness||"
expect_role "release_attrs entry with another name" dev 5.2 name-mismatch 2026-12-16 "error|sippy_release_name_mismatch||"
expect_role "malformed GA date" stabilization 5.2 bad-ga 2026-12-16 "error|previous_release_invalid_ga_date||"
expect_role "releases response without release_attrs" dev 5.2 no-attrs 2026-12-16 "error|sippy_releases_invalid||"
expect_role "views response that is not a list" dev 5.2 views-not-list 2026-12-16 "error|sippy_views_invalid||"
expect_role "releases response with two JSON documents" dev 5.2 two-releases-docs 2026-12-16 "error|sippy_releases_invalid||"
expect_role "views response with two JSON documents" stabilization 5.2 two-views-docs 2026-12-16 "error|sippy_views_invalid||"
expect_role "malformed brancher value" dev 5.x base 2026-12-16 "error|current_release_invalid||"
expect_role "a previous_release cycle stops the chain walk" dev 5.2 chain-cycle 2026-12-16 "selected|current_release|5.2-main|5.0"

echo "=== select_role_release: active chain and warnings ==="
role_warnings() {
    # role_warnings <role> <current> <scenario> <today>
    select_role_release "$1" "$2" "${FIXTURES}/$3/releases.json" "${FIXTURES}/$3/views.json" "$4" | jq -r '.warnings | join("; ")'
}
expect_eq "a skip the GA job takes over has no warning" "" "$(role_warnings stabilization 5.2 ga-day 2099-01-21)"
expect_role "a GA release whose -main view is untracked still skips" stabilization 5.2 ga-day-untracked 2099-01-21 "skipped|already_ga||"
expect_eq "... but warns that neither job covers it" "neither the stabilization role nor the GA job covers 5.1: 5.1-main is not regression-tracked" \
    "$(role_warnings stabilization 5.2 ga-day-untracked 2099-01-21)"
expect_eq "... and the GA list indeed excludes it" "4.21-main 4.22-main 5.0-main" "$(select_ga_views "${FIXTURES}/ga-day-untracked/releases.json" "${FIXTURES}/ga-day-untracked/views.json" 2099-01-21)"
RESULT="$(select_role_release dev 5.2 "${FIXTURES}/base/releases.json" "${FIXTURES}/base/views.json" 2026-12-16)"
expect_eq "active chain runs from 5.2 down to the newest GA release" "5.2:pre 5.1:pre 5.0:2026-11-03" \
    "$(jq -r '[.active_chain[] | "\(.release):\(if .pre_ga then "pre" else .ga end)"] | join(" ")' <<< "${RESULT}")"
expect_eq "off-chain pre-GA 4.23 is not reported as excess" "" "$(jq -r '.excess_pre_ga | join(" ")' <<< "${RESULT}")"
RESULT="$(select_role_release dev 5.2 "${FIXTURES}/no-previous/releases.json" "${FIXTURES}/no-previous/views.json" 2026-12-16)"
expect_eq "a pre-GA release without previous_release ends the chain with a warning" "active chain stops at 5.2: no_previous_release" \
    "$(jq -r '.warnings | join("; ")' <<< "${RESULT}")"
RESULT="$(select_role_release dev 5.2 "${FIXTURES}/chain-cycle/releases.json" "${FIXTURES}/chain-cycle/views.json" 2026-12-16)"
expect_eq "a cycle is reported as a warning" "active chain stops at 5.1: cycle" "$(jq -r '.warnings | join("; ")' <<< "${RESULT}")"
RESULT="$(select_role_release dev 5.2 "${FIXTURES}/with-5.3/releases.json" "${FIXTURES}/with-5.3/views.json" 2026-12-16)"
expect_eq "a future release is not on the active chain" "5.2 5.1 5.0" "$(jq -r '[.active_chain[].release] | join(" ")' <<< "${RESULT}")"

echo "=== select_ga_views: the GA rule shared with the release roles ==="
expect_eq "GA views on 2026-12-16 (untracked, non-CR, non-OCP and pre-GA excluded)" "4.21-main 4.22-main 5.0-main" "$(ga_list base 2026-12-16)"
expect_eq "GA views exclude 5.1 the day before its GA (future excluded)" "4.21-main 4.22-main 5.0-main" "$(ga_list ga-day 2099-01-19)"
expect_eq "GA views include 5.1 on its GA day" "4.21-main 4.22-main 5.0-main 5.1-main" "$(ga_list ga-day 2099-01-20)"
expect_eq "GA views read a GA timestamp by its UTC day" "4.21-main 4.22-main 5.0-main 5.1-main" "$(ga_list ga-time-suffix 2099-01-20)"
expect_eq "GA views after the 5.3 cut" "4.21-main 4.22-main 5.0-main 5.1-main" "$(ga_list subsequent-cut 2099-03-03)"
expect_eq "the large views fixture is above the 128 KiB single-argument limit" "true" \
    "$( [[ "$(wc -c < "${FIXTURES}/large-views/views.json")" -gt 131072 ]] && echo true || echo false )"
for scenario in two-releases-docs two-views-docs; do
    if ga_list "${scenario}" 2026-12-16 > /dev/null 2> "${TEST_ROOT}/ga-${scenario}.err"; then
        fail "GA views reject a response with two JSON documents (${scenario}): accepted"
    elif grep -qF "exactly one JSON document" "${TEST_ROOT}/ga-${scenario}.err"; then
        pass "GA views reject a response with two JSON documents (${scenario})"
    else
        fail "GA views reject a response with two JSON documents (${scenario}) for another reason: $(head -c 200 "${TEST_ROOT}/ga-${scenario}.err")"
    fi
done
expect_eq "GA views from a views document above 128 KiB" "4.21-main 4.22-main 5.0-main" "$(ga_list large-views 2026-12-16)"
for day in 2099-01-18 2099-01-19 2099-01-20 2099-01-21; do
    # Handover: on every day exactly one of stabilization and the GA job covers 5.1.
    stabilization="$(role_summary stabilization 5.2 ga-day "${day}" | cut -d'|' -f1)"
    in_ga=false
    if [[ " $(ga_list ga-day "${day}") " == *" 5.1-main "* ]]; then in_ga=true; fi
    case "${stabilization}/${in_ga}" in
        selected/false|skipped/true) pass "handover on ${day}: stabilization ${stabilization}, GA list has 5.1-main: ${in_ga}" ;;
        *) fail "handover on ${day}: stabilization ${stabilization}, GA list has 5.1-main: ${in_ga}" ;;
    esac
done

echo "=== GA dates: calendar validation shared by the release roles and the GA list ==="
ga_predicates() {
    # ga_predicates <release attributes as JSON> <today>: "<valid_ga>|<ga_on_or_before today>" from the shared definitions
    jq -nr --argjson attrs "$1" --arg today "$2" "${SIPPY_JQ_DEFS}"'$attrs | "\(valid_ga)|\(ga_on_or_before($today))"'
}
expect_ga() {
    # expect_ga <description> <GA value as JSON> <today> <expected "valid|ga">
    expect_eq "GA date: $1" "$4" "$(ga_predicates "{\"ga\": $2}" "$3")"
}
expect_eq "GA date: no ga key" "true|false" "$(ga_predicates '{"name": "5.1"}' 2026-12-16)"
expect_ga "plain date, the format Sippy sends" '"2026-11-03"' 2026-12-16 "true|true"
expect_ga "RFC 3339 UTC time" '"2026-11-03T00:00:00Z"' 2026-12-16 "true|true"
expect_ga "RFC 3339 time with fraction, leap second and offset" '"2026-11-03T23:59:60.5+05:30"' 2026-12-16 "true|true"
expect_ga "RFC 3339 lower-case t and z" '"2026-11-03t00:00:00z"' 2026-12-16 "true|true"
expect_ga "no GA date (null)" 'null' 2026-12-16 "true|false"
expect_ga "no GA date (empty)" '""' 2026-12-16 "true|false"
expect_ga "31 February" '"2026-02-31"' 2026-12-16 "false|false"
expect_ga "31 April" '"2026-04-31"' 2026-12-16 "false|false"
expect_ga "day 00" '"2026-12-00"' 2026-12-16 "false|false"
expect_ga "month 00" '"2026-00-10"' 2026-12-16 "false|false"
expect_ga "month 13" '"2026-13-01"' 2026-12-16 "false|false"
expect_ga "year 0000" '"0000-01-01"' 2026-12-16 "false|false"
expect_ga "29 February of a year divisible by 400" '"2000-02-29"' 2026-12-16 "true|true"
expect_ga "29 February of a century year not divisible by 400" '"1900-02-29"' 2026-12-16 "false|false"
expect_ga "29 February of a leap year, the day before" '"2096-02-29"' 2096-02-28 "true|false"
expect_ga "29 February of a leap year, on the day" '"2096-02-29"' 2096-02-29 "true|true"
expect_ga "28 February of a common year" '"2097-02-28"' 2097-03-01 "true|true"
expect_ga "29 February of a common year" '"2097-02-29"' 2097-03-01 "false|false"
expect_ga "29 February 2100 (not a leap year)" '"2100-02-29"' 2100-03-01 "false|false"
expect_ga "unpadded month and day" '"2026-1-5"' 2026-12-16 "false|false"
expect_ga "trailing text after the date" '"2026-11-03junk"' 2026-12-16 "false|false"
expect_ga "trailing newline after the date" '"2026-11-03\n"' 2026-12-16 "false|false"
expect_ga "trailing newline after the time" '"2026-11-03T00:00:00Z\n"' 2026-12-16 "false|false"
expect_ga "leading space" '" 2026-11-03"' 2026-12-16 "false|false"
expect_ga "hour 24" '"2026-11-03T24:00:00Z"' 2026-12-16 "false|false"
expect_ga "minute 60" '"2026-11-03T00:60:00Z"' 2026-12-16 "false|false"
expect_ga "offset hour 24" '"2026-11-03T00:00:00+24:00"' 2026-12-16 "false|false"
expect_ga "time without an offset" '"2026-11-03T00:00:00"' 2026-12-16 "false|false"
expect_ga "a number" '20261103' 2026-12-16 "false|false"
expect_ga "an object" '{"date": "2026-11-03"}' 2026-12-16 "false|false"
expect_ga "boolean false" 'false' 2026-12-16 "false|false"
expect_ga "boolean true" 'true' 2026-12-16 "false|false"
expect_role "GA false on the current release is an input error for dev" dev 5.2 false-ga-current 2026-12-16 "error|current_release_invalid_ga_date||"
expect_role "GA false on the current release is an input error for stabilization" stabilization 5.2 false-ga-current 2026-12-16 "error|current_release_invalid_ga_date||"
expect_eq "... and the active chain stops at the current release" "active chain stops at 5.2: invalid_ga_date" "$(role_warnings dev 5.2 false-ga-current 2026-12-16)"
expect_role "GA false on the previous release is an input error for stabilization" stabilization 5.2 false-ga-previous 2026-12-16 "error|previous_release_invalid_ga_date||"
expect_role "dev still triages its release above a GA false" dev 5.2 false-ga-previous 2026-12-16 "selected|current_release|5.2-main|"
expect_eq "... and warns where the active chain stops" "active chain stops at 5.1: invalid_ga_date" "$(role_warnings dev 5.2 false-ga-previous 2026-12-16)"
expect_role "GA false further down the chain does not make it an excess pre-GA release (dev)" dev 5.2 false-ga-chain 2026-12-16 "selected|current_release|5.2-main|"
expect_role "GA false further down the chain does not make it an excess pre-GA release (stabilization)" stabilization 5.2 false-ga-chain 2026-12-16 "selected|previous_release_pre_ga|5.1-main|"
expect_eq "... and both roles warn where the active chain stops" "active chain stops at 5.0: invalid_ga_date|active chain stops at 5.0: invalid_ga_date" \
    "$(role_warnings dev 5.2 false-ga-chain 2026-12-16)|$(role_warnings stabilization 5.2 false-ga-chain 2026-12-16)"
expect_eq "GA views leave out a release whose GA value is false" "4.21-main 4.22-main" "$(ga_list false-ga-chain 2026-12-16)"
for scenario in null-ga empty-ga; do
    # null and "" stay "no GA date yet", exactly like the missing key in the base fixture.
    expect_role "GA ${scenario%-ga} on the previous release is still pre-GA" stabilization 5.2 "${scenario}" 2026-12-16 "selected|previous_release_pre_ga|5.1-main|"
    expect_role "GA ${scenario%-ga} on the previous release: dev unchanged" dev 5.2 "${scenario}" 2026-12-16 "selected|current_release|5.2-main|"
    expect_eq "GA ${scenario%-ga} on the previous release: no warnings" "" "$(role_warnings stabilization 5.2 "${scenario}" 2026-12-16)"
    expect_eq "GA ${scenario%-ga} on the previous release: GA views unchanged" "4.21-main 4.22-main 5.0-main" "$(ga_list "${scenario}" 2026-12-16)"
done
expect_role "an impossible GA date (31 February) is an input error, not an already_ga skip" stabilization 5.2 impossible-ga 2026-12-16 "error|previous_release_invalid_ga_date||"
expect_role "GA day 00 is an input error, not an already_ga skip" stabilization 5.2 day-zero-ga 2026-12-16 "error|previous_release_invalid_ga_date||"
expect_role "29 February 2100 is an input error" stabilization 5.2 non-leap-ga 2100-03-01 "error|previous_release_invalid_ga_date||"
expect_role "dev still triages its release above a malformed GA date" dev 5.2 impossible-ga 2026-12-16 "selected|current_release|5.2-main|"
expect_eq "... and warns where the active chain stops" "active chain stops at 5.1: invalid_ga_date" "$(role_warnings dev 5.2 impossible-ga 2026-12-16)"
expect_eq "GA views leave out a release whose GA date is 31 February" "4.21-main 4.22-main 5.0-main" "$(ga_list impossible-ga 2026-12-16)"
expect_eq "GA views leave out a release whose GA date is day 00" "4.21-main 4.22-main 5.0-main" "$(ga_list day-zero-ga 2026-12-16)"
expect_eq "GA views leave out 29 February 2100" "4.21-main 4.22-main 5.0-main" "$(ga_list non-leap-ga 2100-03-01)"
expect_eq "GA views leave out a non-string GA date instead of failing" "4.22-main 5.0-main" "$(ga_list numeric-ga 2026-12-16)"
expect_handover() {
    # expect_handover <scenario> <day> <expected "<stabilization status>/<GA list has 5.1-main>">
    local in_ga=false
    if [[ " $(ga_list "$1" "$2") " == *" 5.1-main "* ]]; then in_ga=true; fi
    expect_eq "handover on $2 ($1)" "$3" "$(role_summary stabilization 5.2 "$1" "$2" | cut -d'|' -f1)/${in_ga}"
}
expect_handover leap-day-ga 2096-02-28 "selected/false"
expect_handover leap-day-ga 2096-02-29 "skipped/true"
expect_handover leap-day-ga 2096-03-01 "skipped/true"

echo "=== views.json writer, GA decision and release-role junit ==="
UNIT_ARTIFACTS="${TEST_ROOT}/unit-artifacts"
mkdir -p "${UNIT_ARTIFACTS}"
KEY_ORDER="source,views,previous_run,previous_views,added,removed,role,analysis,status,reason,detail,release,resolved_at,today_utc,source_revision,sippy,active_chain,excess_pre_ga,warnings"
unit_views() {
    # unit_views <jq filter> <base> <decision>: writes views.json with the shared writer and queries it.
    ARTIFACT_DIR="${UNIT_ARTIFACTS}" write_views_json "$2" "$3" && jq -r "$1" "${UNIT_ARTIFACTS}/views.json"
}
GA_BASE='{"source": "sippy", "views": ["4.21-main", "5.0-main"], "previous_run": "99", "previous_views": ["4.21-main"], "added": ["5.0-main"], "removed": []}'
DECISION="$(ga_views_decision ga full sippy 2026-12-16T05:00:00Z "${FIXTURES}/base/releases.json")"
expect_eq "GA writer run: key order shared with the release roles" "${KEY_ORDER}" "$(unit_views 'keys_unsorted | join(",")' "${GA_BASE}" "${DECISION}")"
expect_eq "GA writer run: GA keys kept and decision recorded" "4.21-main 5.0-main|99|5.0-main|ga|full|selected|ga_on_or_before_today|2026-12-16|2026-12-16T09:08:07.053974Z|null" \
    "$(unit_views '[(.views | join(" ")), .previous_run, (.added | join(" ")), .role, .analysis, .status, .reason, .today_utc, .sippy.releases_last_updated, (.source_revision | tojson)] | join("|")' "${GA_BASE}" "${DECISION}")"
DECISION="$(ga_views_decision ga full sippy 2026-12-16T05:00:00Z "" "GET https://sippy.example/api/releases failed")"
expect_eq "GA resolution failure: error with its reason" "error|sippy_resolution_failed|GET https://sippy.example/api/releases failed|null" \
    "$(unit_views '[.status, .reason, .detail, (.sippy | tojson)] | join("|")' '{"source": "sippy", "views": []}' "${DECISION}")"
expect_eq "tripwire run is role tripwire, not the GA writer" "tripwire|quick" \
    "$(ga_views_decision ga quick sippy 2026-12-16T06:30:00Z "${FIXTURES}/base/releases.json" | jq -r '[.role, .analysis] | join("|")')"
expect_eq "explicit TRIAGE_VIEWS run" "ga|explicit_views|null|null" \
    "$(ga_views_decision ga full explicit "" "" | jq -r '[.role, .reason, (.resolved_at | tojson), (.sippy | tojson)] | join("|")')"
expect_eq "role writer run: same key order" "${KEY_ORDER}" \
    "$(ARTIFACT_DIR="${UNIT_ARTIFACTS}" write_role_views_json dev "$(role_error_selection invalid_configuration "conflict")" null null 2026-12-16T07:00:00Z \
        && jq -r 'keys_unsorted | join(",")' "${UNIT_ARTIFACTS}/views.json")"
expect_eq "GA base without a previous run" '["4.21-main","5.0-main"]|null|null|null|null' \
    "$(ga_views_base sippy "4.21-main 5.0-main" none "" | jq -r '[(.views | tojson), (.previous_run | tojson), (.previous_views | tojson), (.added | tojson), (.removed | tojson)] | join("|")')"
printf '%s\n' '{"observation": {"views": [{"view": "4.21-main"}, {"view": "4.22-main"}]}}' > "${UNIT_ARTIFACTS}/previous-manifest.json"
expect_eq "GA base against a previous manifest" '99|["4.21-main","4.22-main"]|["5.0-main"]|["4.22-main"]' \
    "$(ga_views_base sippy "4.21-main 5.0-main" "${UNIT_ARTIFACTS}/previous-manifest.json" 99 | jq -r '[.previous_run, (.previous_views | tojson), (.added | tojson), (.removed | tojson)] | join("|")')"
printf '%s\n' '{"observation": {"views": ["4.21-main", "5.0-main"]}}' > "${UNIT_ARTIFACTS}/previous-burst.json"
expect_eq "GA base against a previous burst status with plain names" '[]|[]' \
    "$(ga_views_base sippy "4.21-main 5.0-main" "${UNIT_ARTIFACTS}/previous-burst.json" 98 | jq -r '[(.added | tojson), (.removed | tojson)] | join("|")')"
expect_eq "GA error base has no views" '[]|explicit' "$(ga_views_base explicit "" none "" | jq -r '[(.views | tojson), .source] | join("|")')"
printf '%s\n' '{"last_updated": "2026-12-16T09:00:00Z"} trailing junk' > "${UNIT_ARTIFACTS}/releases-junk.json"
expect_eq "Sippy metadata from a body with trailing junk is one object" '1|null' \
    "$(sippy_metadata "${UNIT_ARTIFACTS}/releases-junk.json" | wc -l | tr -d ' ')|$(sippy_metadata "${UNIT_ARTIFACTS}/releases-junk.json" | jq -r '.releases_last_updated | tojson')"
printf '%s\n' '{"last_updated": "a"}' '{"last_updated": "b"}' > "${UNIT_ARTIFACTS}/releases-two.json"
expect_eq "Sippy metadata from a body with two documents is one object without a stamp" '1|null' \
    "$(sippy_metadata "${UNIT_ARTIFACTS}/releases-two.json" | wc -l | tr -d ' ')|$(sippy_metadata "${UNIT_ARTIFACTS}/releases-two.json" | jq -r '.releases_last_updated | tojson')"
role_junit() {
    # role_junit <status> <reason> <detail> <excess>: "<tests> <failures>|<junit xml on one line>"
    (
        # shellcheck disable=SC2034 # read by junit_case and write_extra_junit from the sourced helper block
        JUNIT_EXTRA_CASES="" JUNIT_EXTRA_COUNT=0 JUNIT_EXTRA_FAILURES=0
        record_role_junit "$@"
        ARTIFACT_DIR="${UNIT_ARTIFACTS}" write_extra_junit > /dev/null
        printf '%s %s|%s' "${JUNIT_EXTRA_COUNT}" "${JUNIT_EXTRA_FAILURES}" "$(tr -d '\n' < "${UNIT_ARTIFACTS}/junit_claude-ci.xml")"
    )
}
JUNIT="$(role_junit selected current_release "5.3 is current" "5.1")"
expect_eq "junit: excess release on the active chain fails its case, the selection passes" "2 1" "${JUNIT%%|*}"
if [[ "${JUNIT}" == *"${ROLE_EXCESS_CASE}"*"pre-GA releases on the active previous_release chain without a release role: 5.1"* ]]; then
    pass "junit: excess failure names the release"
else
    fail "junit: excess failure does not name the release: ${JUNIT}"
fi
expect_eq "junit: skipped (already GA) passes both cases" "2 0" "$(role_junit skipped already_ga "5.1 reached GA" "" | cut -d'|' -f1)"
JUNIT="$(role_junit error view_missing "Sippy has no Component Readiness view 5.1-main" "")"
expect_eq "junit: error fails the resolution case only" "1 1" "${JUNIT%%|*}"
if [[ "${JUNIT}" == *'message="view_missing: Sippy has no Component Readiness view 5.1-main"'* ]]; then
    pass "junit: error message carries reason and detail"
else
    fail "junit: error message lacks reason and detail: ${JUNIT}"
fi
expect_eq "a selection without a view becomes an explicit error (no fallback)" "error|selection_without_view|" "$(
    # Stub the inputs and the resolver; resolve_release_role must refuse a selected outcome without a view.
    fetch_brancher_source() { printf '%s\n' "${MOCK_SHA}" > "$1/release-commit"; : > "$1/infra-periodics.yaml"; }
    parse_brancher_current_release() { echo 5.2; }
    fetch_sippy_inputs() { cp "${FIXTURES}/base/releases.json" "${FIXTURES}/base/views.json" "$1/"; }
    select_role_release() {
        echo '{"status": "selected", "reason": "current_release", "detail": "", "release": "5.2", "views": [], "active_chain": [], "excess_pre_ga": [], "warnings": []}'
    }
    ARTIFACT_DIR="${UNIT_ARTIFACTS}" TMPDIR="${TEST_ROOT}" resolve_release_role dev
    echo "${ROLE_STATUS}|${ROLE_REASON}|${ROLE_VIEW}"
)"

echo "=== parse_brancher_current_release ==="
brancher_yaml() {
    # brancher_yaml <args of the brancher container, one YAML list item per line>
    cat <<EOF
periodics:
- name: periodic-openshift-release-merge-blockers
  spec:
    containers:
    - args:
      - --current-release=5.0
      - --future-release=5.1
- name: periodic-prow-auto-config-brancher
  spec:
    containers:
    - args:
      - --config-dir=./ci-operator/config
$1
      command:
      - /usr/bin/auto-config-brancher
- name: periodic-openshift-release-fast-forward
  spec:
    containers:
    - args:
      - --current-release=4.22
EOF
}
expect_parse() {
    # expect_parse <description> <yaml file> <expected value or reason>
    local out
    if out="$(parse_brancher_current_release "$2" 2>/dev/null)"; then
        expect_eq "brancher: $1" "$3" "${out}"
    else
        expect_eq "brancher: $1" "$3" "${out%%$'\t'*}"
    fi
}
brancher_yaml $'      - --current-release=5.2\n      - --future-release=5.3' > "${FIXTURES}/brancher-ok.yaml"
expect_parse "only the brancher job's --current-release counts" "${FIXTURES}/brancher-ok.yaml" "5.2"
brancher_yaml $'      - --current-release\n      - "5.2"' > "${FIXTURES}/brancher-split.yaml"
expect_parse "separate-value form" "${FIXTURES}/brancher-split.yaml" "5.2"
brancher_yaml $'      - --current-release\n      - 5.10' > "${FIXTURES}/brancher-number.yaml"
expect_parse "unquoted number is rejected (5.10 would read as 5.1)" "${FIXTURES}/brancher-number.yaml" "brancher_current_release_invalid"
brancher_yaml $'      - --future-release=5.3' > "${FIXTURES}/brancher-no-flag.yaml"
expect_parse "--future-release is not a fallback" "${FIXTURES}/brancher-no-flag.yaml" "brancher_current_release_missing"
brancher_yaml $'      - --current-release=5.2\n      - --current-release=5.3' > "${FIXTURES}/brancher-two.yaml"
expect_parse "repeated --current-release" "${FIXTURES}/brancher-two.yaml" "brancher_current_release_ambiguous"
brancher_yaml $'      - --current-release=5.x' > "${FIXTURES}/brancher-invalid.yaml"
expect_parse "malformed --current-release" "${FIXTURES}/brancher-invalid.yaml" "brancher_current_release_invalid"
brancher_yaml '' | sed 's/periodic-prow-auto-config-brancher/periodic-prow-auto-config-brancher-renamed/' > "${FIXTURES}/brancher-missing.yaml"
expect_parse "brancher job missing" "${FIXTURES}/brancher-missing.yaml" "brancher_job_missing"
{ brancher_yaml $'      - --current-release=5.2'; brancher_yaml $'      - --current-release=5.2' | tail -n +2; } > "${FIXTURES}/brancher-duplicate.yaml"
expect_parse "brancher job defined twice" "${FIXTURES}/brancher-duplicate.yaml" "brancher_job_ambiguous"
printf 'periodics: [unterminated\n' > "${FIXTURES}/brancher-broken.yaml"
expect_parse "unparsable YAML" "${FIXTURES}/brancher-broken.yaml" "brancher_source_invalid"
if REAL_CURRENT="$(parse_brancher_current_release "${REPO_ROOT}/${BRANCHER_SOURCE_PATH}")" && [[ "${REAL_CURRENT}" =~ ^[0-9]+\.[0-9]+$ ]]; then
    pass "brancher: this checkout's ${BRANCHER_SOURCE_PATH} parses (--current-release=${REAL_CURRENT})"
else
    fail "brancher: this checkout's ${BRANCHER_SOURCE_PATH} does not parse: ${REAL_CURRENT:-}"
fi

echo "=== end to end: the commands script with mocked git, curl and date ==="
MOCKS="${TEST_ROOT}/mocks"
mkdir -p "${MOCKS}"
cat > "${MOCKS}/git" <<'EOF'
#!/bin/bash
echo "git $*" >> "${MOCK_LOG}"
if [[ "${1:-}" == "ls-remote" ]]; then
    [[ "${MOCK_GIT:-ok}" == "fail" ]] && { echo "fatal: unable to access the repository" >&2; exit 128; }
    [[ "${MOCK_GIT:-ok}" == "garbage" ]] && { echo "not a ref listing"; exit 0; }
    printf '%s\trefs/heads/main\n' "${MOCK_SHA}"
    exit 0
fi
echo "unexpected git call: $*" >&2
exit 99
EOF
cat > "${MOCKS}/curl" <<'EOF'
#!/bin/bash
out="" url=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o) out="$2"; shift 2 ;;
        --retry|--retry-delay|--max-time) shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
echo "curl ${url}" >> "${MOCK_LOG}"
case "${url}" in
    "${MOCK_SIPPY_API}/releases") src="${MOCK_FIXTURE}/releases.json" ;;
    "${MOCK_SIPPY_API}/component_readiness/views") src="${MOCK_FIXTURE}/views.json" ;;
    "${MOCK_RELEASE_RAW}/${MOCK_SHA}/${MOCK_BRANCHER_PATH}") src="${MOCK_BRANCHER}" ;;
    https://dl.google.com/*) exit 22 ;;  # the gcloud download: a simulated bootstrap failure, where selected runs stop
    *) exit 22 ;;
esac
[[ "${MOCK_SIPPY:-ok}" == "fail" && "${url}" == "${MOCK_SIPPY_API}"/* ]] && exit 22
if [[ -n "${out}" ]]; then cp "${src}" "${out}"; else cat "${src}"; fi
EOF
cat > "${MOCKS}/date" <<'EOF'
#!/bin/bash
exec "${REAL_DATE}" -d "${MOCK_NOW}" "$@"
EOF
for tool in agentic-ci gcloud; do
    printf '#!/bin/bash\necho "%s $*" >> "${MOCK_LOG}"\nexit 0\n' "${tool}" > "${MOCKS}/${tool}"
done
chmod +x "${MOCKS}"/*
REAL_DATE="$(command -v date)"

RUN_DIR=""
RUN_STATUS=0
run_step() {
    # run_step <name> <scenario> <now> <brancher yaml> [VAR=value ...]: runs the commands script in a clean
    # environment; sets RUN_DIR (log, mock.log, artifacts/) and RUN_STATUS.
    local name="$1" scenario="$2" now="$3" brancher="$4"
    shift 4
    RUN_DIR="${TEST_ROOT}/run-${name}"
    mkdir -p "${RUN_DIR}/artifacts" "${RUN_DIR}/shared" "${RUN_DIR}/tmp" "${RUN_DIR}/home"
    : > "${RUN_DIR}/mock.log"
    RUN_STATUS=0
    env -i PATH="${MOCKS}:${PATH}" HOME="${RUN_DIR}/home" TMPDIR="${RUN_DIR}/tmp" \
        ARTIFACT_DIR="${RUN_DIR}/artifacts" SHARED_DIR="${RUN_DIR}/shared" JOB_NAME="test-job" BUILD_ID="100" \
        JIRA_CLIENT_ID_PATH="${RUN_DIR}/absent" JIRA_CLIENT_SECRET_PATH="${RUN_DIR}/absent" DPCR_TOKEN_PATH="${RUN_DIR}/absent" \
        CLAUDE_MODEL="test-model" TRIAGE_COMPONENTS="all" TRIAGE_EXISTING_ONLY="true" \
        MOCK_LOG="${RUN_DIR}/mock.log" MOCK_SHA="${MOCK_SHA}" MOCK_FIXTURE="${FIXTURES}/${scenario}" \
        MOCK_SIPPY_API="${SIPPY_API}" MOCK_RELEASE_RAW="${RELEASE_REPO_RAW}" MOCK_BRANCHER_PATH="${BRANCHER_SOURCE_PATH}" \
        MOCK_BRANCHER="${brancher}" MOCK_NOW="${now}" REAL_DATE="${REAL_DATE}" \
        "$@" bash "${COMMANDS}" > "${RUN_DIR}/log" 2>&1 || RUN_STATUS=$?
}
views_field() { jq -r "$1" "${RUN_DIR}/artifacts/views.json" 2>/dev/null || echo "<no views.json>"; }
junit_counts() {
    sed -n 's/.*<testsuite name="claude-ci" tests="\([0-9]*\)" failures="\([0-9]*\)".*/\1 \2/p' \
        "${RUN_DIR}/artifacts/junit_claude-ci.xml" 2>/dev/null || true
}
# CASE names the end-to-end case that the log assertions below report under.
CASE=""
expect_in_log() { if grep -qF -- "$2" "${RUN_DIR}/$1"; then pass "${CASE}: $1 has '$2'"; else fail "${CASE}: $1 lacks '$2'"; fi; }
expect_not_in_log() { if grep -qF -- "$2" "${RUN_DIR}/$1"; then fail "${CASE}: $1 has '$2'"; else pass "${CASE}: $1 has no '$2'"; fi; }
expect_no_writes() {
    # Skipped and failed resolutions stop before credentials, the gcloud download and the agent.
    expect_not_in_log log "JIRA"
    expect_not_in_log log "DPCR"
    expect_not_in_log mock.log "dl.google.com"
    expect_not_in_log mock.log "agentic-ci"
    expect_not_in_log mock.log "gcloud"
}
BRANCHER_52="${FIXTURES}/brancher-ok.yaml"
brancher_yaml $'      - --current-release=5.3\n      - --future-release=5.4' > "${FIXTURES}/brancher-53.yaml"

CASE="stabilization selects 5.1 at run time"
run_step stabilization-selected base 2026-12-16T09:00:00Z "${BRANCHER_52}" TRIAGE_RELEASE_ROLE=stabilization
expect_eq "${CASE}: stops only at the mocked gcloud download" "true" "$( [[ ${RUN_STATUS} -ne 0 ]] && grep -qF 'Installing gcloud CLI...' "${RUN_DIR}/log" && echo true || echo false)"
expect_eq "${CASE}: views.json" "role|stabilization|selected|previous_release_pre_ga|5.1-main|5.1" \
    "$(views_field '[.source, .role, .status, .reason, (.views | join(" ")), .release] | join("|")')"
expect_eq "${CASE}: source revision" "${MOCK_SHA}|refs/heads/main|ci-operator/jobs/infra-periodics.yaml|periodic-prow-auto-config-brancher|5.2" \
    "$(views_field '[.source_revision.commit, .source_revision.ref, .source_revision.path, .source_revision.job, .source_revision.value] | join("|")')"
expect_eq "${CASE}: Sippy freshness and resolution time" "2026-12-16T09:08:07.053974Z|2026-12-16T09:00:00Z|2026-12-16" \
    "$(views_field '[.sippy.releases_last_updated, .resolved_at, .today_utc] | join("|")')"
expect_eq "${CASE}: GA-compatible keys stay first" "source,views,previous_run,previous_views,added,removed" \
    "$(views_field 'keys_unsorted[0:6] | join(",")')"
expect_in_log log "View: 5.1-main"
expect_in_log log "Writes: existing (existing-only true)"
expect_in_log mock.log "curl ${RELEASE_REPO_RAW}/${MOCK_SHA}/${BRANCHER_SOURCE_PATH}"
expect_eq "${CASE}: no excess releases or warnings" "[]|[]" "$(views_field '[(.excess_pre_ga | tojson), (.warnings | tojson)] | join("|")')"

CASE="dev selects the brancher's current release"
run_step dev-selected base 2026-12-16T07:00:00Z "${BRANCHER_52}" TRIAGE_RELEASE_ROLE=dev
expect_eq "${CASE}: views.json" "dev|selected|current_release|5.2-main" "$(views_field '[.role, .status, .reason, (.views | join(" "))] | join("|")')"
expect_in_log log "View: 5.2-main"

CASE="stabilization on the GA day of 5.1"
run_step stabilization-ga-day ga-day 2099-01-20T09:00:00Z "${BRANCHER_52}" TRIAGE_RELEASE_ROLE=stabilization
expect_eq "${CASE}: exits 0" "0" "${RUN_STATUS}"
expect_eq "${CASE}: views.json" "skipped|already_ga|5.1|" "$(views_field '[.status, .reason, .release, (.views | join(" "))] | join("|")')"
expect_eq "${CASE}: junit (tests failures)" "2 0" "$(junit_counts)"
expect_no_writes

CASE="dev while the brancher still names a released version"
run_step dev-stale-brancher stale-brancher 2099-07-22T07:00:00Z "${BRANCHER_52}" TRIAGE_RELEASE_ROLE=dev
expect_eq "${CASE}: exits 1" "1" "${RUN_STATUS}"
expect_eq "${CASE}: views.json" "error|current_release_already_ga|" "$(views_field '[.status, .reason, (.views | join(" "))] | join("|")')"
expect_eq "${CASE}: junit (tests failures)" "1 1" "$(junit_counts)"
expect_no_writes

CASE="dev with a slipped 5.1 below 5.2"
run_step dev-excess with-5.3 2099-03-03T07:00:00Z "${FIXTURES}/brancher-53.yaml" TRIAGE_RELEASE_ROLE=dev
expect_eq "${CASE}: still triages 5.3 and flags 5.1" "selected|5.3-main|5.1" "$(views_field '[.status, (.views | join(" ")), (.excess_pre_ga | join(" "))] | join("|")')"
expect_in_log log "WARNING: pre-GA releases on the active previous_release chain that neither the dev nor the stabilization role covers: 5.1"
expect_in_log log "View: 5.3-main"

CASE="Sippy unavailable"
run_step sippy-down base 2026-12-16T07:00:00Z "${BRANCHER_52}" TRIAGE_RELEASE_ROLE=dev MOCK_SIPPY=fail
expect_eq "${CASE}: exits 1" "1" "${RUN_STATUS}"
expect_eq "${CASE}: views.json" "error|sippy_unavailable|${MOCK_SHA}" "$(views_field '[.status, .reason, .source_revision.commit] | join("|")')"
expect_no_writes

CASE="Sippy releases response with two JSON documents"
run_step sippy-two-docs two-releases-docs 2026-12-16T07:00:00Z "${BRANCHER_52}" TRIAGE_RELEASE_ROLE=dev
expect_eq "${CASE}: exits 1" "1" "${RUN_STATUS}"
expect_eq "${CASE}: views.json" "error|sippy_releases_invalid|" "$(views_field '[.status, .reason, (.views | join(" "))] | join("|")')"
expect_no_writes

CASE="openshift/release unreachable"
run_step git-down base 2026-12-16T07:00:00Z "${BRANCHER_52}" TRIAGE_RELEASE_ROLE=dev MOCK_GIT=fail
expect_eq "${CASE}: exits 1" "1" "${RUN_STATUS}"
expect_eq "${CASE}: views.json" "error|brancher_source_unavailable|null" "$(views_field '[.status, .reason, (.source_revision | tojson)] | join("|")')"
expect_not_in_log mock.log "sippy"
expect_no_writes

CASE="unexpected git ls-remote output"
run_step git-garbage base 2026-12-16T07:00:00Z "${BRANCHER_52}" TRIAGE_RELEASE_ROLE=stabilization MOCK_GIT=garbage
expect_eq "${CASE}: views.json" "error|brancher_source_unavailable" "$(views_field '[.status, .reason] | join("|")')"
expect_no_writes

CASE="brancher job without --current-release"
run_step brancher-no-flag base 2026-12-16T07:00:00Z "${FIXTURES}/brancher-no-flag.yaml" TRIAGE_RELEASE_ROLE=dev
expect_eq "${CASE}: exits 1" "1" "${RUN_STATUS}"
expect_eq "${CASE}: views.json" "error|brancher_current_release_missing|${MOCK_SHA}|null" \
    "$(views_field '[.status, .reason, .source_revision.commit, (.source_revision.value | tojson)] | join("|")')"
expect_no_writes

for conflict in "TRIAGE_VIEW=5.1-main" "MULTISTAGE_PARAM_OVERRIDE_TRIAGE_VIEW=5.1-main" "TRIAGE_VIEWS=auto" "TRIAGE_POLICY=ga" "TRIAGE_ANALYSIS=quick"; do
    CASE="dev with ${conflict}"
    run_step "conflict-${conflict%%=*}" base 2026-12-16T07:00:00Z "${BRANCHER_52}" TRIAGE_RELEASE_ROLE=dev "${conflict}"
    expect_eq "${CASE}: rejected before any lookup" "1|error|invalid_configuration|0" \
        "${RUN_STATUS}|$(views_field '[.status, .reason] | join("|")')|$(wc -l < "${RUN_DIR}/mock.log" | tr -d ' ')"
done
CASE="unknown role"
run_step conflict-role base 2026-12-16T07:00:00Z "${BRANCHER_52}" TRIAGE_RELEASE_ROLE=current
expect_eq "${CASE}: rejected" "1|error|invalid_configuration" "${RUN_STATUS}|$(views_field '[.status, .reason] | join("|")')"

CASE="GA auto views through the commands script"
run_step ga-auto base 2026-12-16T05:00:00Z "${BRANCHER_52}" TRIAGE_POLICY=ga TRIAGE_VIEWS=auto TRIAGE_ANALYSIS=quick
expect_in_log log "Resolved TRIAGE_VIEWS=auto from Sippy: 4.21-main 4.22-main 5.0-main"
expect_not_in_log mock.log "git ls-remote"
for analysis in quick full; do
    # The lookup fails, then the (mocked) gcloud download fails before the EXIT trap exists: views.json must
    # already hold the original failure.
    CASE="GA auto views (${analysis}) with a releases response of two JSON documents and a failing gcloud bootstrap"
    run_step "ga-auto-two-docs-${analysis}" two-releases-docs 2026-12-16T05:00:00Z "${BRANCHER_52}" \
        TRIAGE_POLICY=ga TRIAGE_VIEWS=auto TRIAGE_ANALYSIS="${analysis}"
    expect_in_log log "ERROR: could not resolve TRIAGE_VIEWS=auto from Sippy"
    expect_not_in_log log "Resolved TRIAGE_VIEWS=auto"
    expect_in_log mock.log "curl https://dl.google.com/"
    expect_not_in_log log "gcloud CLI installed."
    expect_eq "${CASE}: the run fails" "true" "$( [[ ${RUN_STATUS} -ne 0 ]] && echo true || echo false)"
    expect_eq "${CASE}: views.json records the resolution failure" \
        "sippy||$( [[ "${analysis}" == "quick" ]] && echo tripwire || echo ga)|${analysis}|error|sippy_resolution_failed|could not resolve TRIAGE_VIEWS=auto from Sippy" \
        "$(views_field '[.source, (.views | join(" ")), .role, .analysis, .status, .reason, (.detail | split(":")[0])] | join("|")')"
    expect_not_in_log mock.log "agentic-ci"
done
CASE="GA auto views with a views document above 128 KiB"
run_step ga-auto-large large-views 2026-12-16T05:00:00Z "${BRANCHER_52}" TRIAGE_POLICY=ga TRIAGE_VIEWS=auto TRIAGE_ANALYSIS=quick
expect_in_log log "Resolved TRIAGE_VIEWS=auto from Sippy: 4.21-main 4.22-main 5.0-main"
CASE="GA auto views with an impossible GA date for 5.1"
run_step ga-auto-impossible impossible-ga 2026-12-16T05:00:00Z "${BRANCHER_52}" TRIAGE_POLICY=ga TRIAGE_VIEWS=auto TRIAGE_ANALYSIS=quick
expect_in_log log "Resolved TRIAGE_VIEWS=auto from Sippy: 4.21-main 4.22-main 5.0-main"
expect_not_in_log log "5.1-main"

CASE="stabilization with GA false for 5.1"
run_step stabilization-false-ga false-ga-previous 2026-12-16T09:00:00Z "${BRANCHER_52}" TRIAGE_RELEASE_ROLE=stabilization
expect_eq "${CASE}: exits 1 instead of triaging" "1" "${RUN_STATUS}"
expect_eq "${CASE}: views.json" "error|previous_release_invalid_ga_date|5.1|" \
    "$(views_field '[.status, .reason, .release, (.views | join(" "))] | join("|")')"
expect_no_writes

CASE="stabilization with an impossible GA date for 5.1"
run_step stabilization-impossible-ga impossible-ga 2026-12-16T09:00:00Z "${BRANCHER_52}" TRIAGE_RELEASE_ROLE=stabilization
expect_eq "${CASE}: exits 1 instead of skipping" "1" "${RUN_STATUS}"
expect_eq "${CASE}: views.json" "error|previous_release_invalid_ga_date|5.1|" \
    "$(views_field '[.status, .reason, .release, (.views | join(" "))] | join("|")')"
expect_eq "${CASE}: junit (tests failures)" "1 1" "$(junit_counts)"
expect_no_writes

echo
echo "${PASSES} passed, ${FAILURES} failed"
[[ "${FAILURES}" -eq 0 ]]
