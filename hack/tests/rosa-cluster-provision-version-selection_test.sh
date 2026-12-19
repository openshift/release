#!/bin/bash
# Offline fixture tests for the provision-version-selection-v1 diagnostic of the rosa-cluster-provision step:
#   bash hack/tests/rosa-cluster-provision-version-selection_test.sh
# Needs only bash, sed and awk -- the tooling the step-registry-shellcheck image provides. Nothing touches
# the network, no cloud or cluster is provisioned and the ROSA CLI is never invoked: the tests source the
# step's marker-delimited blocks and run them against fixture strings and stubs.

set -o nounset
set -o errexit
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
COMMANDS="${REPO_ROOT}/ci-operator/step-registry/rosa/cluster/provision/rosa-cluster-provision-commands.sh"
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "${TEST_ROOT}"' EXIT
PASSES=0
FAILURES=0

# The step reads ARTIFACT_DIR from the environment. Drop any ambient value so that the cases below control it
# and an inherited one can neither mask a failure nor have the tests write into a real artifact directory.
unset ARTIFACT_DIR

pass() { PASSES=$(( PASSES + 1 )); echo "PASS: $*"; }
fail() { FAILURES=$(( FAILURES + 1 )); echo "FAIL: $*" >&2; }
expect_eq() {
    # expect_eq <description> <expected> <actual>
    if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1: expected '$2', got '$3'"; fi
}
expect_contains() {
    # expect_contains <description> <haystack> <needle>
    if [[ "$2" == *"$3"* ]]; then pass "$1"; else fail "$1: '$3' not found"; fi
}
expect_absent() {
    # expect_absent <description> <haystack> <needle>
    if [[ "$2" != *"$3"* ]]; then pass "$1"; else fail "$1: '$3' should not appear"; fi
}
expect_no_word() {
    # expect_no_word <description> <haystack> <word regex>
    if grep -qE "$3" <<<"$2"; then fail "$1: '$3' should not appear"; else pass "$1"; fi
}

# --- Reading the artifact without jq ---------------------------------------
# The image this runs in under ci/prow/step-registry-shellcheck provides neither jq nor python, so the
# artifact is read with bash, sed and awk alone. json_object_is_well_formed is deliberately stricter than a
# generic JSON parse: it accepts only the exact rendering the step emits -- a one-level object, one
# "key": value per line, a comma on every field line but the last, and values limited to a quoted string
# with no quote or backslash in it, an integer, or null. That pins the artifact's structure as well as its
# contents, so a malformed or injected value fails here rather than slipping through as "valid JSON".
json_object_is_well_formed() {
    # json_object_is_well_formed <file>
    awk '
        { line[NR] = $0; last = NR }
        END {
            ok = 1
            if (last < 3) { ok = 0 }
            if (line[1] != "{") { ok = 0 }
            if (line[last] != "}") { ok = 0 }
            for (i = 2; i <= last - 1; i++) {
                s = line[i]
                if (i < last - 1) {
                    if (s !~ /,$/) { ok = 0 }
                    sub(/,$/, "", s)
                } else if (s ~ /,$/) {
                    ok = 0
                }
                if (s !~ /^  "[A-Za-z_][A-Za-z0-9_]*": (null|-?[0-9]+|"[^"\\]*")$/) { ok = 0 }
            }
            exit ok ? 0 : 1
        }
    ' "$1"
}

json_keys() {
    # json_keys <file> -- the object's keys, one per line, in document order.
    sed -n 's/^  "\([A-Za-z_][A-Za-z0-9_]*\)": .*$/\1/p' "$1"
}

json_raw() {
    # json_raw <file> <key> -- the key's raw JSON value token, trailing comma removed.
    sed -n "s/^  \"$2\": \(.*\)\$/\1/p" "$1" | sed 's/,$//'
}

json_type() {
    # json_type <file> <key> -- the JSON type, named as jq's `type` would name it.
    local raw
    raw="$(json_raw "$1" "$2")"
    if [[ -z "${raw}" ]]; then echo "missing"
    elif [[ "${raw}" == "null" ]]; then echo "null"
    elif [[ "${raw}" =~ ^-?[0-9]+$ ]]; then echo "number"
    elif [[ "${raw}" =~ ^\"[^\"\\]*\"$ ]]; then echo "string"
    else echo "invalid"
    fi
}

json_value() {
    # json_value <file> <key> -- the value as `jq -r` would print it: strings unquoted, null as "null".
    local raw
    raw="$(json_raw "$1" "$2")"
    if [[ "${raw}" =~ ^\".*\"$ ]]; then
        raw="${raw#\"}"
        raw="${raw%\"}"
    fi
    printf '%s' "${raw}"
}

expect_well_formed() {
    # expect_well_formed <description> <file>
    if json_object_is_well_formed "$2"; then pass "$1"; else fail "$1"; fi
}

extract_block() {
    # extract_block <marker name> -- the step script's marker-delimited blocks, so the tests bind to code
    # rather than to comment wording.
    local name="$1" out="${TEST_ROOT}/block-${1// /-}.sh"
    sed -n "/^# >>> ${name}\$/,/^# <<< ${name}\$/p" "${COMMANDS}" > "${out}"
    if ! grep -q "^# <<< ${name}\$" "${out}"; then
        echo "FAIL: '${name}' block markers not found in ${COMMANDS}" >&2
        exit 1
    fi
    echo "${out}"
}

# --- The helper block of the commands script (function definitions and constants only) ---
HELPERS="$(extract_block "version-selection-diagnostic helpers")"

# The block logs through the step's log(); stand in for it so the helpers can run on their own.
LOG_FILE="${TEST_ROOT}/log.txt"
: > "${LOG_FILE}"
log() { echo "${*}" >> "${LOG_FILE}"; }

# shellcheck source=/dev/null
source "${HELPERS}"

# --- Fixtures ---
# The ROSA CLI renders a service error through a single shared helper, as
#   status is <code>, identifier is '<id>', code is '<CODE>': <reason>
# (openshift/rosa pkg/ocm/helpers.go handleErr). A version rejected at create time arrives in that form.
REJECTED_VERSION_OUTPUT="ERR: Failed to create cluster: status is 400, identifier is '400', \
code is 'CLUSTERS-MGMT-400': Version '4.19.2' is not available for product 'rosa'"

# A create failure that carries no service error at all, e.g. the CLI died before it reached the API.
NO_STATUS_OUTPUT="ERR: Failed to create cluster: Post \"https://api.example.test/api/clusters_mgmt/v1/clusters\": \
dial tcp: lookup api.example.test: no such host"

# Deliberately hostile output: identifiers, credentials, an endpoint, JSON metacharacters and a shell
# substitution, all of which must stay out of the artifact. Every value here is synthetic -- the host is a
# reserved .test name and the account, cluster, subscription, operation and token values are made up.
HOSTILE_OUTPUT='ERR: Failed to create cluster: status is 403, identifier is '"'"'7f3c1d9e-aaaa-bbbb-cccc-1234567890ab'"'"', \
operation identifier is '"'"'op-9988776655'"'"', code is '"'"'CLUSTERS-MGMT-403'"'"': account 123456789012 \
cluster 2ab3cd4ef5gh6ij7kl8mn9op0qr1st2u subscription 1qAzXsW2 token sha256~EXAMPLE-SYNTHETIC-TOKEN \
endpoint https://api.ocm.example.test reason "unauthorized" \\ $(whoami) `id` '"$'\n'"'trailing'

# A realistic long transcript: the CLI's progress output dwarfs the error, which is printed last.
LONG_PREFIX="$(printf 'I: creating account roles, attaching policy %04d\n' $(seq 1 400))"
LONG_REJECTED_OUTPUT="${LONG_PREFIX}"$'\n'"${REJECTED_VERSION_OUTPUT}"

# A run that hit a transient failure first and was retried; only the final outcome describes the create.
RETRIED_OUTPUT="I: request failed: status is 503, code is 'CLUSTERS-MGMT-503': upstream busy, retrying
I: retrying request
${REJECTED_VERSION_OUTPUT}"

# ---------------------------------------------------------------------------
# Channel group allowlist
# ---------------------------------------------------------------------------
for group in stable candidate nightly fast eus; do
    expect_eq "channel token keeps the OCM channel group ${group}" "${group}" "$(pvs_channel_token "${group}")"
done
expect_eq "channel token drops an unknown group" "" "$(pvs_channel_token "mystery")"
expect_eq "channel token drops an unresolved group list" "" "$(pvs_channel_token "nightly,candidate,stable")"
expect_eq "channel token drops an injected value" "" "$(pvs_channel_token 'stable","x":"y')"
expect_eq "channel token drops an empty group" "" "$(pvs_channel_token "")"

# ---------------------------------------------------------------------------
# Selected version allowlist
# ---------------------------------------------------------------------------
expect_eq "version token keeps a patch release" "4.19.2" "$(pvs_version_token "4.19.2")"
expect_eq "version token keeps a Y-stream reference" "4.19" "$(pvs_version_token "4.19")"
expect_eq "version token keeps an engineering candidate" "4.20.0-ec.3" "$(pvs_version_token "4.20.0-ec.3")"
expect_eq "version token keeps a release candidate" "4.20.0-rc.1" "$(pvs_version_token "4.20.0-rc.1")"
expect_eq "version token keeps a feature candidate" "4.20.0-fc.2" "$(pvs_version_token "4.20.0-fc.2")"
expect_eq "version token keeps a nightly payload tag" \
    "4.21.0-0.nightly-2026-12-18-123456" "$(pvs_version_token "4.21.0-0.nightly-2026-12-18-123456")"
expect_eq "version token keeps a single-qualifier nightly payload tag" \
    "4.21.0-0.nightly-arm64-2026-12-18-123456" "$(pvs_version_token "4.21.0-0.nightly-arm64-2026-12-18-123456")"
expect_eq "version token keeps a two-qualifier nightly payload tag" \
    "4.21.0-0.nightly-arm64-multi-2026-12-18-123456" \
    "$(pvs_version_token "4.21.0-0.nightly-arm64-multi-2026-12-18-123456")"
expect_eq "version token drops an empty version" "" "$(pvs_version_token "")"
expect_eq "version token drops a quoted injection" "" "$(pvs_version_token '4.19.2","leak":"1')"
expect_eq "version token drops an embedded newline" "" "$(pvs_version_token "4.19.2"$'\n'"4.19.3")"
expect_eq "version token drops free text" "" "$(pvs_version_token "release:latest")"
# The length guard is a second bound behind the patterns: nothing long enough to trip it can match them
# either, so this asserts the outcome rather than which guard produced it.
expect_eq "version token drops an over-long value" "" "$(pvs_version_token "$(printf '4.19.%09000d' 1)")"

# ---------------------------------------------------------------------------
# Lookup timestamp
# ---------------------------------------------------------------------------
expect_eq "timestamp token keeps the step's own UTC format" \
    "2026-12-19T03:04:05Z" "$(pvs_timestamp_token "2026-12-19T03:04:05Z")"
expect_eq "timestamp token drops a local-time value" "" "$(pvs_timestamp_token "2026-12-19 03:04:05")"
expect_eq "timestamp token drops a missing lookup time" "" "$(pvs_timestamp_token "")"
expect_eq "timestamp token drops a fractional-second value" "" "$(pvs_timestamp_token "2026-12-19T03:04:05.123Z")"

# The producer and the validator must agree: read the format string the step actually uses and check that
# what it produces is accepted. A change to either side alone fails here instead of silently nulling the field.
LOOKUP_TIME_FORMAT="$(sed -n 's/^PROVISION_VERSION_LOOKUP_TIME_UTC="\$(date -u '"'"'\(.*\)'"'"' || true)".*/\1/p' \
    "${COMMANDS}" | head -n 1)"
expect_eq "the step's lookup-time format string was found" "+%Y-%m-%dT%H:%M:%SZ" "${LOOKUP_TIME_FORMAT}"
# Read the clock once and reuse it. Reading it separately for the expected and the actual value would let a
# second tick between the two reads fail the test for no reason. The `|| true` keeps a format string that
# date rejects reporting as a clean assertion failure rather than aborting the suite under errexit.
LOOKUP_TIME_SAMPLE="$(date -u "${LOOKUP_TIME_FORMAT}" 2>/dev/null || true)"
# Without this the comparison below would be vacuous when the format string is unusable: both sides empty.
expect_eq "the step's format produces a timestamp" "yes" \
    "$([[ -n "${LOOKUP_TIME_SAMPLE}" ]] && echo yes || echo no)"
expect_eq "the timestamp the step writes is accepted by its own validator" \
    "${LOOKUP_TIME_SAMPLE}" "$(pvs_timestamp_token "${LOOKUP_TIME_SAMPLE}")"
# Pinned against a fixed instant too, so the contract is checked without depending on the current time.
LOOKUP_TIME_FIXED="$(date -u -d '2026-12-19 03:04:05' "${LOOKUP_TIME_FORMAT}" 2>/dev/null || true)"
expect_eq "the step's format renders a fixed instant in the accepted shape" \
    "2026-12-19T03:04:05Z" "$(pvs_timestamp_token "${LOOKUP_TIME_FIXED}")"

# ---------------------------------------------------------------------------
# CLI version
# ---------------------------------------------------------------------------
expect_eq "cli version token reads a bare version line" "1.2.54" "$(pvs_cli_version_token "1.2.54")"
expect_eq "cli version token reads a reporter-prefixed line" "1.2.54" "$(pvs_cli_version_token "I: 1.2.54")"
expect_eq "cli version token drops an unsupported-flag error" \
    "" "$(pvs_cli_version_token "Error: unknown flag: --client")"
expect_eq "cli version token drops a newer-release notice" \
    "" "$(pvs_cli_version_token "W: There is a newer release version '1.2.99', please consider updating")"
expect_eq "cli version token drops an absent version" "" "$(pvs_cli_version_token "")"

# ---------------------------------------------------------------------------
# Create status and error code: known versus unknown
# ---------------------------------------------------------------------------
expect_eq "known create status is read from the CLI rendering" \
    "400" "$(pvs_create_http_status "${REJECTED_VERSION_OUTPUT}")"
expect_eq "known create error code is read from the CLI rendering" \
    "CLUSTERS-MGMT-400" "$(pvs_create_error_code "${REJECTED_VERSION_OUTPUT}")"
expect_eq "unknown create status yields nothing" "" "$(pvs_create_http_status "${NO_STATUS_OUTPUT}")"
expect_eq "unknown create error code yields nothing" "" "$(pvs_create_error_code "${NO_STATUS_OUTPUT}")"
expect_eq "create status outside the HTTP range is rejected" \
    "" "$(pvs_create_http_status "status is 999, code is 'X-1'")"
expect_eq "create error code is normalised to upper case" \
    "CLUSTERS-MGMT-409" "$(pvs_create_error_code "status is 409, code is 'clusters-mgmt-409': busy")"
expect_eq "a two-segment error code is accepted" "OCM-400" "$(pvs_create_error_code "code is 'OCM-400'")"
expect_eq "a four-segment error code is accepted" \
    "ACCT-MGMT-SUB-401" "$(pvs_create_error_code "code is 'ACCT-MGMT-SUB-401'")"
expect_eq "create status is not inferred from the error code" \
    "" "$(pvs_create_http_status "code is 'CLUSTERS-MGMT-400': rejected")"
expect_eq "the identifier field is never read as the error code" \
    "" "$(pvs_create_error_code "status is 400, identifier is '400': rejected")"
expect_eq "a reason sentence is never read as an error code" \
    "" "$(pvs_create_error_code "status is 400: VERSION NOT AVAILABLE FOR THIS PRODUCT")"

# A word merely ending in "code"/"status" must not be read as the CLI's field.
expect_eq "a word ending in 'code' is not an error-code field" \
    "" "$(pvs_create_error_code "Barcode is 'AWS-ACCESSKEY1234567890-400'")"
expect_eq "a word ending in 'status' is not a status field" \
    "" "$(pvs_create_http_status "substatus is 200 and HTTPstatus is 503")"
# An error code must end in a three-digit status and have bounded segments, so a long opaque token -- the
# shape an identifier or a key takes -- can never be copied out as one.
expect_eq "an opaque token is not accepted as an error code" \
    "" "$(pvs_create_error_code "code is 'deadbeefcafebabedeadbeef-0123456789abcdef-aaaa-bbbb'")"
expect_eq "an error code without a trailing status is rejected" \
    "" "$(pvs_create_error_code "code is 'SOME-OPAQUE-VALUE'")"

# The create transcript is long and the CLI prints its error last, so the tail must be what is read.
expect_eq "the status is found at the tail of a long transcript" \
    "400" "$(pvs_create_http_status "${LONG_REJECTED_OUTPUT}")"
expect_eq "the error code is found at the tail of a long transcript" \
    "CLUSTERS-MGMT-400" "$(pvs_create_error_code "${LONG_REJECTED_OUTPUT}")"
# An earlier transient failure must not be reported as the outcome of the create that finally failed.
expect_eq "a retried transient status does not win over the final one" \
    "400" "$(pvs_create_http_status "${RETRIED_OUTPUT}")"
expect_eq "a retried transient error code does not win over the final one" \
    "CLUSTERS-MGMT-400" "$(pvs_create_error_code "${RETRIED_OUTPUT}")"
expect_eq "a capitalised status rendering is still read" "503" "$(pvs_create_http_status "Status is 503: busy")"

# ---------------------------------------------------------------------------
# Artifact: every lookup and create field found
# ---------------------------------------------------------------------------
run_writer() {
    # run_writer <artifact-dir> <channel> <version> <lookup-time> <cli-line> <create-output>
    # Echoes the writer's return code so a caller can assert it never fails the step. The step's log is reset
    # first, so a caller can also assert which guard fired.
    local rc=0
    : > "${LOG_FILE}"
    ARTIFACT_DIR="$1" write_provision_version_selection "$2" "$3" "$4" "$5" "$6" || rc=$?
    echo "${rc}"
}

ART_FULL="${TEST_ROOT}/artifacts-full"
mkdir -p "${ART_FULL}"
expect_eq "writer succeeds when every field is available" "0" \
    "$(run_writer "${ART_FULL}" "stable" "4.19.2" "2026-12-19T03:04:05Z" "1.2.54" "${REJECTED_VERSION_OUTPUT}")"
FULL_FILE="${ART_FULL}/provision-version-selection.json"

expect_well_formed "artifact is valid JSON" "${FULL_FILE}"
expect_eq "artifact declares the approved schema" \
    "provision-version-selection-v1" "$(json_value "${FULL_FILE}" schema)"
expect_eq "artifact carries exactly the approved field set" \
    "cli_version create_error_code create_http_status lookup_eligible_channels lookup_time_utc requested_channel schema selected_version" \
    "$(json_keys "${FULL_FILE}" | sort | tr '\n' ' ' | sed 's/ $//')"
expect_eq "artifact repeats no key" "8" "$(json_keys "${FULL_FILE}" | sort -u | wc -l | tr -d ' ')"
expect_eq "artifact reports the requested channel" "stable" "$(json_value "${FULL_FILE}" requested_channel)"
expect_eq "artifact reports the selected version" "4.19.2" "$(json_value "${FULL_FILE}" selected_version)"
expect_eq "artifact reports the lookup time" "2026-12-19T03:04:05Z" "$(json_value "${FULL_FILE}" lookup_time_utc)"
expect_eq "artifact reports the CLI version" "1.2.54" "$(json_value "${FULL_FILE}" cli_version)"
expect_eq "artifact reports the create status as a number" "400" "$(json_value "${FULL_FILE}" create_http_status)"
expect_eq "create status is JSON-typed as a number" "number" "$(json_type "${FULL_FILE}" create_http_status)"
expect_eq "string fields are JSON-typed as strings" "string" "$(json_type "${FULL_FILE}" selected_version)"
expect_eq "artifact reports the normalised create error code" \
    "CLUSTERS-MGMT-400" "$(json_value "${FULL_FILE}" create_error_code)"
expect_eq "the artifact is readable by the job's artifact uploader" \
    "644" "$(stat -c '%a' "${ART_FULL}/provision-version-selection.json")"
# The pinned CLI surfaces no per-version set of eligible channel groups, so the field is explicitly null.
# null ("the CLI did not surface this") must stay distinguishable from [] ("the CLI surfaced none").
expect_eq "eligible channels are explicitly null, not absent" \
    "null" "$(json_type "${FULL_FILE}" lookup_eligible_channels)"
expect_eq "eligible channels are not reported as an empty list" \
    "false" "$([[ "$(json_raw "${FULL_FILE}" lookup_eligible_channels)" == "[]" ]] && echo true || echo false)"
expect_eq "eligible channels are not back-filled from the requested channel" \
    "false" \
    "$([[ "$(json_raw "${FULL_FILE}" lookup_eligible_channels)" == "[\"$(json_value "${FULL_FILE}" requested_channel)\"]" ]] \
        && echo true || echo false)"

# ---------------------------------------------------------------------------
# Artifact: lookup fields missing, create status and code unknown
# ---------------------------------------------------------------------------
ART_SPARSE="${TEST_ROOT}/artifacts-sparse"
mkdir -p "${ART_SPARSE}"
expect_eq "writer succeeds when lookup and create fields are missing" "0" \
    "$(run_writer "${ART_SPARSE}" "mystery" "release:latest" "" "" "${NO_STATUS_OUTPUT}")"
SPARSE_FILE="${ART_SPARSE}/provision-version-selection.json"
SPARSE_JSON="$(cat "${SPARSE_FILE}")"

expect_well_formed "artifact with missing fields is valid JSON" "${SPARSE_FILE}"
expect_eq "artifact with missing fields keeps the approved field set" \
    "cli_version create_error_code create_http_status lookup_eligible_channels lookup_time_utc requested_channel schema selected_version" \
    "$(json_keys "${SPARSE_FILE}" | sort | tr '\n' ' ' | sed 's/ $//')"
for field in requested_channel selected_version lookup_time_utc cli_version create_http_status create_error_code; do
    expect_eq "unknown ${field} is reported as null" \
        "null" "$(json_type "${SPARSE_FILE}" "${field}")"
done
expect_absent "an unresolved version is never copied into the artifact" "${SPARSE_JSON}" "release:latest"
expect_absent "an unknown channel is never copied into the artifact" "${SPARSE_JSON}" "mystery"
expect_absent "the unreachable endpoint never reaches the artifact" "${SPARSE_JSON}" "api.example.test"

# ---------------------------------------------------------------------------
# Hostile and sensitive create output is omitted
# ---------------------------------------------------------------------------
ART_HOSTILE="${TEST_ROOT}/artifacts-hostile"
mkdir -p "${ART_HOSTILE}"
expect_eq "writer succeeds on hostile create output" "0" \
    "$(run_writer "${ART_HOSTILE}" "candidate" "4.19.2" "2026-12-19T03:04:05Z" "1.2.54" "${HOSTILE_OUTPUT}")"
HOSTILE_FILE="${ART_HOSTILE}/provision-version-selection.json"
HOSTILE_JSON="$(cat "${HOSTILE_FILE}")"

expect_well_formed "artifact from hostile output is valid JSON" "${HOSTILE_FILE}"
expect_eq "hostile output still yields only the approved field set" \
    "cli_version create_error_code create_http_status lookup_eligible_channels lookup_time_utc requested_channel schema selected_version" \
    "$(json_keys "${HOSTILE_FILE}" | sort | tr '\n' ' ' | sed 's/ $//')"
expect_eq "the recognised status is still read from hostile output" \
    "403" "$(json_value "${HOSTILE_FILE}" create_http_status)"
expect_eq "the recognised error code is still read from hostile output" \
    "CLUSTERS-MGMT-403" "$(json_value "${HOSTILE_FILE}" create_error_code)"
expect_absent "the request identifier is omitted" "${HOSTILE_JSON}" "7f3c1d9e"
expect_absent "the operation identifier is omitted" "${HOSTILE_JSON}" "op-9988776655"
expect_absent "the AWS account id is omitted" "${HOSTILE_JSON}" "123456789012"
expect_absent "the cluster id is omitted" "${HOSTILE_JSON}" "2ab3cd4ef5gh6ij7kl8mn9op0qr1st2u"
expect_absent "the subscription id is omitted" "${HOSTILE_JSON}" "1qAzXsW2"
expect_absent "the credential is omitted" "${HOSTILE_JSON}" "EXAMPLE-SYNTHETIC-TOKEN"
expect_absent "the service endpoint is omitted" "${HOSTILE_JSON}" "api.ocm.example.test"
expect_absent "the free-text reason is omitted" "${HOSTILE_JSON}" "unauthorized"
expect_absent "a shell substitution is never evaluated or copied" "${HOSTILE_JSON}" "whoami"
expect_absent "the raw error prefix is omitted" "${HOSTILE_JSON}" "ERR:"
expect_eq "hostile output leaves no stray key" "8" "$(json_keys "${HOSTILE_FILE}" | wc -l | tr -d ' ')"
expect_eq "hostile output leaves no stray line" "10" "$(wc -l < "${HOSTILE_FILE}" | tr -d ' ')"

# No raw-response artifact, and no staging file, is left under ARTIFACT_DIR in any of the runs above.
for dir in "${ART_FULL}" "${ART_SPARSE}" "${ART_HOSTILE}"; do
    expect_eq "only the diagnostic file remains in $(basename "${dir}")" \
        "provision-version-selection.json" "$(ls -A "${dir}" | sort | tr '\n' ' ' | sed 's/ $//')"
done

# ---------------------------------------------------------------------------
# Artifact-write failures preserve behaviour
# ---------------------------------------------------------------------------
# Each case asserts the return code, the guard that fired (via the step's own log line) and the side effects,
# so that removing a guard is caught rather than silently falling through to a later one.
unset_dir_rc=0
: > "${LOG_FILE}"
( write_provision_version_selection "stable" "4.19.2" "2026-12-19T03:04:05Z" "1.2.54" \
    "${REJECTED_VERSION_OUTPUT}" ) || unset_dir_rc=$?
expect_eq "an unset ARTIFACT_DIR never fails the step" "0" "${unset_dir_rc}"
expect_contains "an unset ARTIFACT_DIR is reported as such" "$(cat "${LOG_FILE}")" "ARTIFACT_DIR is not set"

expect_eq "a missing ARTIFACT_DIR never fails the step" "0" \
    "$(run_writer "${TEST_ROOT}/does-not-exist" "stable" "4.19.2" "2026-12-19T03:04:05Z" "1.2.54" \
        "${REJECTED_VERSION_OUTPUT}")"
expect_contains "a missing ARTIFACT_DIR is reported as unwritable" "$(cat "${LOG_FILE}")" \
    "ARTIFACT_DIR is not a writable directory"
expect_eq "a missing ARTIFACT_DIR is not created" "no" \
    "$([[ -e "${TEST_ROOT}/does-not-exist" ]] && echo yes || echo no)"

NOT_A_DIR="${TEST_ROOT}/not-a-directory"
: > "${NOT_A_DIR}"
expect_eq "an ARTIFACT_DIR that is not a directory never fails the step" "0" \
    "$(run_writer "${NOT_A_DIR}" "stable" "4.19.2" "2026-12-19T03:04:05Z" "1.2.54" "${REJECTED_VERSION_OUTPUT}")"
expect_contains "a non-directory ARTIFACT_DIR is reported as unwritable" "$(cat "${LOG_FILE}")" \
    "ARTIFACT_DIR is not a writable directory"
expect_eq "a non-directory ARTIFACT_DIR is left untouched" "" "$(cat "${NOT_A_DIR}")"

ART_SYMLINK="${TEST_ROOT}/artifacts-symlink"
mkdir -p "${ART_SYMLINK}"
SYMLINK_TARGET="${TEST_ROOT}/symlink-target"
echo "untouched" > "${SYMLINK_TARGET}"
ln -s "${SYMLINK_TARGET}" "${ART_SYMLINK}/provision-version-selection.json"
expect_eq "a symlinked destination never fails the step" "0" \
    "$(run_writer "${ART_SYMLINK}" "stable" "4.19.2" "2026-12-19T03:04:05Z" "1.2.54" "${REJECTED_VERSION_OUTPUT}")"
expect_contains "a symlinked destination is reported as not a regular file" "$(cat "${LOG_FILE}")" \
    "destination is not a regular file"
expect_eq "a symlinked destination is not written through" "untouched" "$(cat "${SYMLINK_TARGET}")"
# The guard must refuse outright: staging plus mv would replace the symlink with a real file, which looks the
# same in a directory listing but has quietly overwritten the operator's link.
expect_eq "a symlinked destination is still a symlink afterwards" "yes" \
    "$([[ -L "${ART_SYMLINK}/provision-version-selection.json" ]] && echo yes || echo no)"
expect_eq "a refused symlink write leaves no staging file" "provision-version-selection.json" \
    "$(ls -A "${ART_SYMLINK}" | sort | tr '\n' ' ' | sed 's/ $//')"

ART_DIR_DEST="${TEST_ROOT}/artifacts-dir-dest"
mkdir -p "${ART_DIR_DEST}/provision-version-selection.json"
expect_eq "a directory where the artifact goes never fails the step" "0" \
    "$(run_writer "${ART_DIR_DEST}" "stable" "4.19.2" "2026-12-19T03:04:05Z" "1.2.54" "${REJECTED_VERSION_OUTPUT}")"
expect_contains "a directory destination is reported as not a regular file" "$(cat "${LOG_FILE}")" \
    "destination is not a regular file"
expect_eq "a directory destination is left in place" "provision-version-selection.json" \
    "$(ls -A "${ART_DIR_DEST}" | sort | tr '\n' ' ' | sed 's/ $//')"
# Nothing may be deposited inside it either, which is what a plain `mv` into a directory would do.
expect_eq "nothing is written inside a directory destination" "" \
    "$(ls -A "${ART_DIR_DEST}/provision-version-selection.json")"

# The three write failures below are forced with shell-function stubs, inside a subshell so the stub cannot
# leak into later cases. Each must be reported distinctly and leave ARTIFACT_DIR clean.
run_writer_stubbed() {
    # run_writer_stubbed <stub definition> <artifact-dir>
    local rc=0
    : > "${LOG_FILE}"
    (
        eval "$1"
        ARTIFACT_DIR="$2" write_provision_version_selection "stable" "4.19.2" "2026-12-19T03:04:05Z" "1.2.54" \
            "${REJECTED_VERSION_OUTPUT}"
    ) || rc=$?
    echo "${rc}"
}

ART_STAGE_FAIL="${TEST_ROOT}/artifacts-stage-fail"
mkdir -p "${ART_STAGE_FAIL}"
expect_eq "a failed staging call never fails the step" "0" \
    "$(run_writer_stubbed 'mktemp() { return 1; }' "${ART_STAGE_FAIL}")"
expect_contains "a failed staging call is reported" "$(cat "${LOG_FILE}")" "could not stage the artifact"
expect_eq "a failed staging call leaves ARTIFACT_DIR empty" "" "$(ls -A "${ART_STAGE_FAIL}")"

ART_WRITE_FAIL="${TEST_ROOT}/artifacts-write-fail"
mkdir -p "${ART_WRITE_FAIL}"
expect_eq "a failed artifact write never fails the step" "0" \
    "$(run_writer_stubbed "mktemp() { echo '${TEST_ROOT}/does-not-exist/staged'; }" "${ART_WRITE_FAIL}")"
expect_contains "a failed artifact write is reported" "$(cat "${LOG_FILE}")" "could not write the artifact"
expect_eq "a failed artifact write leaves ARTIFACT_DIR empty" "" "$(ls -A "${ART_WRITE_FAIL}")"

ART_MV_FAIL="${TEST_ROOT}/artifacts-mv-fail"
mkdir -p "${ART_MV_FAIL}"
expect_eq "a failed rename never fails the step" "0" \
    "$(run_writer_stubbed 'mv() { return 1; }' "${ART_MV_FAIL}")"
expect_contains "a failed rename is reported" "$(cat "${LOG_FILE}")" "could not place the artifact"
expect_eq "a failed rename leaves no staging file behind" "" "$(ls -A "${ART_MV_FAIL}")"

if [[ ${EUID} -ne 0 ]]; then
    ART_RO="${TEST_ROOT}/artifacts-readonly"
    mkdir -p "${ART_RO}"
    chmod 0555 "${ART_RO}"
    expect_eq "an unwritable ARTIFACT_DIR never fails the step" "0" \
        "$(run_writer "${ART_RO}" "stable" "4.19.2" "2026-12-19T03:04:05Z" "1.2.54" "${REJECTED_VERSION_OUTPUT}")"
    expect_contains "an unwritable ARTIFACT_DIR is reported as such" "$(cat "${LOG_FILE}")" \
        "ARTIFACT_DIR is not a writable directory"
    expect_eq "an unwritable ARTIFACT_DIR stays empty" "" "$(ls -A "${ART_RO}")"
    chmod 0755 "${ART_RO}"
else
    echo "SKIP: unwritable ARTIFACT_DIR case (running as root, which bypasses directory permissions)"
fi

# ---------------------------------------------------------------------------
# The writer mutates none of the step's provisioning state
# ---------------------------------------------------------------------------
exit_code=1
cmd_output="${REJECTED_VERSION_OUTPUT}"
retry_count=2
max_retries=3
OPENSHIFT_VERSION="4.19.2"
CHANNEL_GROUP="stable"
ART_INVARIANT="${TEST_ROOT}/artifacts-invariant"
mkdir -p "${ART_INVARIANT}"
ARTIFACT_DIR="${ART_INVARIANT}" write_provision_version_selection \
    "${CHANNEL_GROUP}" "${OPENSHIFT_VERSION}" "2026-12-19T03:04:05Z" "1.2.54" "${cmd_output}"
expect_eq "the writer leaves the create exit code untouched" "1" "${exit_code}"
expect_eq "the writer leaves the captured create output untouched" "${REJECTED_VERSION_OUTPUT}" "${cmd_output}"
expect_eq "the writer leaves the retry counter untouched" "2" "${retry_count}"
expect_eq "the writer leaves the retry budget untouched" "3" "${max_retries}"
expect_eq "the writer leaves the selected version untouched" "4.19.2" "${OPENSHIFT_VERSION}"
expect_eq "the writer leaves the selected channel group untouched" "stable" "${CHANNEL_GROUP}"

# ---------------------------------------------------------------------------
# The emission is gated on a failed create that had a selected version
# ---------------------------------------------------------------------------
EMIT_BLOCK="$(extract_block "version-selection-diagnostic emit")"
run_emit_block() {
    # run_emit_block <exit-code> <selected-version> -- echoes how many times the writer was invoked.
    local calls="${TEST_ROOT}/emit-calls"
    : > "${calls}"
    # shellcheck disable=SC2034  # these are the inputs the sourced emit block reads
    (
        exit_code="$1"
        OPENSHIFT_VERSION="$2"
        CHANNEL_GROUP="stable"
        PROVISION_VERSION_LOOKUP_TIME_UTC="2026-12-19T03:04:05Z"
        cmd_output="${REJECTED_VERSION_OUTPUT}"
        # The CLI is never run: stub both the timeout wrapper and the binary itself.
        timeout() { shift; "$@"; }
        rosa() { echo "1.2.54"; }
        write_provision_version_selection() { echo "call" >> "${calls}"; }
        # shellcheck source=/dev/null
        source "${EMIT_BLOCK}"
    )
    wc -l < "${calls}" | tr -d ' '
}
expect_eq "a failed create with a selected version emits the diagnostic" "1" "$(run_emit_block 1 "4.19.2")"
expect_eq "a successful create emits nothing" "0" "$(run_emit_block 0 "4.19.2")"
expect_eq "a failed create with no selected version emits nothing" "0" "$(run_emit_block 1 "")"
expect_eq "a successful create with no selected version emits nothing" "0" "$(run_emit_block 0 "")"

# The emitting block itself must stay diagnostic: no exit, no request, no retry, no selection change.
EMIT_CODE="$(grep -v '^[[:space:]]*#' "${EMIT_BLOCK}")"
expect_no_word "the diagnostic block never exits" "${EMIT_CODE}" '(^|[^[:alnum:]_])exit([^[:alnum:]_]|$)'
expect_absent "the diagnostic block never creates a cluster" "${EMIT_CODE}" "rosa create"
expect_absent "the diagnostic block never queries the version catalog" "${EMIT_CODE}" "rosa list versions"
expect_absent "the diagnostic block never sleeps or retries" "${EMIT_CODE}" "sleep"
expect_absent "the diagnostic block never reassigns the exit code" "${EMIT_CODE}" "exit_code="
expect_absent "the diagnostic block never reassigns the selected version" "${EMIT_CODE}" "OPENSHIFT_VERSION="
expect_absent "the diagnostic block never reassigns the channel group" "${EMIT_CODE}" "CHANNEL_GROUP="
expect_contains "the diagnostic block cannot fail the step" "${EMIT_CODE}" "|| true"
# The CLI version read must stay a local, bounded print: no remote update check and no service call.
expect_contains "the CLI version is read with the local-only flag" "${EMIT_CODE}" "rosa version --client"
expect_contains "the CLI version read is bounded by a timeout" "${EMIT_CODE}" "timeout 30 rosa version"

# ---------------------------------------------------------------------------
# The create retry loop still behaves exactly as before
# ---------------------------------------------------------------------------
RETRY_BLOCK="$(extract_block "create-retry loop")"
run_retry_loop() {
    # run_retry_loop <attempt output> <attempt exit code>
    # Echoes "<exit_code> <retry_count> <attempts> <sleeps>" after running the step's own loop against a stub.
    local attempts="${TEST_ROOT}/retry-attempts" sleeps="${TEST_ROOT}/retry-sleeps"
    : > "${attempts}"; : > "${sleeps}"
    # shellcheck disable=SC2034  # these are the inputs the sourced retry loop reads
    (
        CLUSTER_INFO_WITHOUT_MASK="${TEST_ROOT}/retry-cluster-info"
        # `cmd` is evaluated in a command substitution, so the attempt count has to be kept in a file.
        fake_create() { echo "call" >> "${attempts}"; echo "$1"; return "$2"; }
        cmd="fake_create \"\${FAKE_OUT}\" \"\${FAKE_RC}\""
        FAKE_OUT="$1"
        FAKE_RC="$2"
        sleep() { echo "slept" >> "${sleeps}"; }
        # shellcheck source=/dev/null
        source "${RETRY_BLOCK}" > /dev/null
        echo "${exit_code} ${retry_count}"
    ) > "${TEST_ROOT}/retry-result"
    echo "$(cat "${TEST_ROOT}/retry-result") $(wc -l < "${attempts}" | tr -d ' ') $(wc -l < "${sleeps}" | tr -d ' ')"
}
expect_eq "a successful create runs once and does not retry" \
    "0 0 1 0" "$(run_retry_loop "Cluster created" 0)"
expect_eq "the retryable error is retried up to the budget" \
    "1 3 3 2" "$(run_retry_loop "ERR: cluster does not have release image for 4.19.2" 1)"
expect_eq "a non-retryable failure breaks after one attempt" \
    "1 0 1 0" "$(run_retry_loop "ERR: status is 400, code is 'CLUSTERS-MGMT-400': rejected" 1)"

# The surrounding login, selection and reporting semantics are untouched.
COMMANDS_TEXT="$(cat "${COMMANDS}")"
expect_contains "the retryable-error trigger is unchanged" "${COMMANDS_TEXT}" \
    'if [[ "$cmd_output" =~ "does not have release image for" ]]; then'
expect_contains "the terminal non-retryable branch is unchanged" "${COMMANDS_TEXT}" \
    'echo "Command failed with non-retryable error, exit code: $exit_code"'
expect_contains "the login retry budget is unchanged" "${COMMANDS_TEXT}" "LOGIN_MAX_RETRIES=3"
expect_contains "install-status.txt is still written from the create exit code" "${COMMANDS_TEXT}" \
    'echo $exit_code > "${SHARED_DIR}/install-status.txt"'

# The diagnostic must come after install-status.txt, so it can never delay or alter the recorded result.
status_line="$(grep -n 'install-status.txt' "${COMMANDS}" | head -n 1 | cut -d: -f1)"
emit_line="$(grep -n '^# >>> version-selection-diagnostic emit$' "${COMMANDS}" | head -n 1 | cut -d: -f1)"
if [[ -n "${status_line}" && -n "${emit_line}" ]] && (( emit_line > status_line )); then
    pass "the diagnostic is emitted after install-status.txt is written"
else
    fail "the diagnostic is emitted after install-status.txt is written (status=${status_line} emit=${emit_line})"
fi

echo
echo "${PASSES} passed, ${FAILURES} failed"
[[ ${FAILURES} -eq 0 ]]
