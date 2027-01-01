#!/bin/bash
# Offline tests for the rosa-gather-hcp-cr-status step:
#   bash hack/tests/rosa-gather-hcp-cr-status-commands_test.sh
# Needs bash and python3. Nothing touches the network or a cluster: the unit
# tests source the step's pure correlation helpers and drive them directly,
# and the end-to-end tests run the commands script with curl, ocm,
# ocm-backplane and oc replaced by mocks that serve synthetic fixtures. All
# cluster identifiers below are invented.

set -o nounset
set -o errexit
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
STEP_DIR="${REPO_ROOT}/ci-operator/step-registry/rosa/gather/hcp-cr-status"
COMMANDS="${STEP_DIR}/rosa-gather-hcp-cr-status-commands.sh"
REF_FILE="${STEP_DIR}/rosa-gather-hcp-cr-status-ref.yaml"
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "${TEST_ROOT}"' EXIT

PASSES=0
FAILURES=0

pass() { PASSES=$(( PASSES + 1 )); echo "PASS: $*"; }
fail() { FAILURES=$(( FAILURES + 1 )); echo "FAIL: $*" >&2; }

expect_eq() {
    # expect_eq <description> <expected> <actual>
    if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1: expected '$2', got '$3'"; fi
}

expect_contains() {
    # expect_contains <description> <file> <literal>
    if [[ ! -f "$2" ]]; then
        fail "$1: $2 does not exist"
    elif grep -Fq -- "$3" "$2"; then
        pass "$1"
    else
        fail "$1: '$3' not found in $2"
    fi
}

expect_not_contains() {
    # expect_not_contains <description> <file> <literal>
    # A missing file is a failure: every caller's precondition is that the
    # artifact exists and merely lacks the literal.
    if [[ ! -f "$2" ]]; then
        fail "$1: $2 does not exist"
    elif grep -Fq -- "$3" "$2"; then
        fail "$1: unexpected '$3' in $2"
    else
        pass "$1"
    fi
}

[[ -x "${COMMANDS}" ]] || { echo "FAIL: ${COMMANDS} is not executable" >&2; exit 1; }

# --- The step's pure correlation helpers ------------------------------------
HELPERS="${TEST_ROOT}/helpers.sh"
sed -n '/^# >>> hcp correlation helpers$/,/^# <<< hcp correlation helpers$/p' "${COMMANDS}" > "${HELPERS}"
if ! grep -q '^# <<< hcp correlation helpers$' "${HELPERS}"; then
    echo "FAIL: hcp correlation helper markers not found in ${COMMANDS}" >&2
    exit 1
fi
# shellcheck source=/dev/null
source "${HELPERS}"

# --- Synthetic management-cluster fixtures -----------------------------------
# One HostedCluster "my-hcp-cluster" in namespace "ocm-int-synthetic", so the
# control-plane namespace HyperShift derives is "ocm-int-synthetic-my-hcp-cluster".
CLUSTER_ID_FIXTURE="2synthetic0cluster0id0000000000a"
HC_NAMESPACE="ocm-int-synthetic"
HC_NAME="my-hcp-cluster"
HCP_NAMESPACE="${HC_NAMESPACE}-${HC_NAME}"

hostedcluster_item() {
    # hostedcluster_item <namespace> <name> <clusterID> [<infraID>]
    python3 -c '
import json, sys
print(json.dumps({
    "apiVersion": "hypershift.openshift.io/v1beta1",
    "kind": "HostedCluster",
    "metadata": {"name": sys.argv[2], "namespace": sys.argv[1]},
    "spec": {"clusterID": sys.argv[3],
             "infraID": sys.argv[4] if len(sys.argv) > 4 else sys.argv[2] + "-infra"},
}))' "$@"
}

hostedcluster_list() {
    # hostedcluster_list <item json>...
    python3 -c '
import json, sys
print(json.dumps({"apiVersion": "v1", "kind": "List",
                  "items": [json.loads(a) for a in sys.argv[1:]]}))' "$@"
}

FIXTURES="${TEST_ROOT}/fixtures"
mkdir -p "${FIXTURES}"

OTHER_ITEM="$(hostedcluster_item "ocm-int-other" "another-cluster" "0other0cluster0id00000000000000b")"

# Matched through spec.clusterID.
hostedcluster_list \
    "$(hostedcluster_item "${HC_NAMESPACE}" "${HC_NAME}" "${CLUSTER_ID_FIXTURE}")" \
    "${OTHER_ITEM}" \
    > "${FIXTURES}/hc-unique.json"

# Matched through spec.infraID: the cluster ID is the infraID, not the clusterID.
hostedcluster_list \
    "$(hostedcluster_item "${HC_NAMESPACE}" "${HC_NAME}" "0unrelated0cluster0id0000000000c" "${CLUSTER_ID_FIXTURE}")" \
    "${OTHER_ITEM}" \
    > "${FIXTURES}/hc-by-infraid.json"

# Matched through metadata.name: the cluster ID is the HostedCluster's name.
hostedcluster_list \
    "$(hostedcluster_item "${HC_NAMESPACE}" "${CLUSTER_ID_FIXTURE}" "0unrelated0cluster0id0000000000c")" \
    "${OTHER_ITEM}" \
    > "${FIXTURES}/hc-by-name.json"

# Two HostedClusters claim the same cluster ID in different namespaces.
hostedcluster_list \
    "$(hostedcluster_item "${HC_NAMESPACE}" "${HC_NAME}" "${CLUSTER_ID_FIXTURE}")" \
    "$(hostedcluster_item "ocm-int-duplicate" "my-hcp-cluster-copy" "${CLUSTER_ID_FIXTURE}")" \
    > "${FIXTURES}/hc-ambiguous.json"

# No HostedCluster carries the cluster ID.
hostedcluster_list "${OTHER_ITEM}" > "${FIXTURES}/hc-none.json"

# A HostedCluster whose name contains dots: HyperShift replaces them with dashes.
hostedcluster_list \
    "$(hostedcluster_item "${HC_NAMESPACE}" "my.dotted.cluster" "${CLUSTER_ID_FIXTURE}")" \
    > "${FIXTURES}/hc-dotted.json"

# The listing could not be read at all, and a listing that is not JSON.
: > "${FIXTURES}/hc-unreadable.json"
echo 'Error from server: the server could not find the requested resource' \
    > "${FIXTURES}/hc-garbage.json"

# The matched HostedControlPlane. The free-form condition message is a canary:
# it must never reach the sanitized summary.
CANARY_MESSAGE="FREEFORM-MESSAGE-MUST-NOT-LEAK kubeconfig token=abc"
python3 -c '
import json, sys
print(json.dumps({
    "apiVersion": "hypershift.openshift.io/v1beta1",
    "kind": "HostedControlPlane",
    "metadata": {"name": sys.argv[1], "namespace": sys.argv[2]},
    "spec": {"pullSecret": {"name": "pull-secret"}, "secretEncryption": {"type": "aescbc"}},
    "status": {"conditions": [
        {"type": "Available", "status": "True", "reason": "AsExpected",
         "observedGeneration": 7, "lastTransitionTime": "2099-01-02T03:04:05Z",
         "message": sys.argv[3]},
        {"type": "Degraded", "status": "False", "reason": "AsExpected",
         "observedGeneration": 7, "lastTransitionTime": "2099-01-02T03:04:06Z"},
        {"type": "EtcdAvailable", "status": "Unknown",
         "reason": "Quorum lost: member 2\tunreachable",
         "lastTransitionTime": "2099-01-02T03:04:07Z"},
    ]},
}))' "${HC_NAME}" "${HCP_NAMESPACE}" "${CANARY_MESSAGE}" > "${FIXTURES}/hcp-conditions.json"

python3 -c '
import json, sys
print(json.dumps({"kind": "HostedControlPlane",
                  "metadata": {"name": sys.argv[1], "namespace": sys.argv[2]},
                  "status": {}}))' \
    "${HC_NAME}" "${HCP_NAMESPACE}" > "${FIXTURES}/hcp-no-conditions.json"

# What `oc get hostedcontrolplanes -n <derived namespace> -o yaml` would return:
# the whole object body, carrying every class of content the summary excludes.
RAW_CANARIES=(
    "RAW-FREEFORM-MESSAGE-MUST-NOT-LEAK"
    "RAW-PULL-SECRET-REF-MUST-NOT-LEAK"
    "RAW-ETCD-ENCRYPTION-REF-MUST-NOT-LEAK"
    "RAW-ISSUER-URL-MUST-NOT-LEAK"
)
cat > "${FIXTURES}/hcp-raw.yaml" <<EOF
apiVersion: v1
items:
- apiVersion: hypershift.openshift.io/v1beta1
  kind: HostedControlPlane
  metadata:
    name: ${HC_NAME}
    namespace: ${HCP_NAMESPACE}
  spec:
    issuerURL: https://${RAW_CANARIES[3]}.example.invalid
    pullSecret:
      name: ${RAW_CANARIES[1]}
    secretEncryption:
      aescbc:
        activeKey:
          name: ${RAW_CANARIES[2]}
      type: aescbc
  status:
    conditions:
    - lastTransitionTime: "2099-01-02T03:04:05Z"
      message: ${RAW_CANARIES[0]}
      reason: AsExpected
      status: "True"
      type: Available
kind: List
EOF

# More conditions than the step's cap, to exercise truncation.
OVERSIZED_CONDITIONS=70
python3 -c '
import json, sys
total = int(sys.argv[3])
print(json.dumps({
    "kind": "HostedControlPlane",
    "metadata": {"name": sys.argv[1], "namespace": sys.argv[2]},
    "status": {"conditions": [
        {"type": "Synthetic%03d" % i, "status": "True", "reason": "AsExpected",
         "observedGeneration": i, "lastTransitionTime": "2099-01-02T03:04:05Z"}
        for i in range(total)
    ]},
}))' "${HC_NAME}" "${HCP_NAMESPACE}" "${OVERSIZED_CONDITIONS}" > "${FIXTURES}/hcp-oversized.json"

# --- Unit tests: read_hostedcluster_match ------------------------------------

match_result() {
    # match_result <cluster id> <listing json>
    CLUSTER_ID="$1" read_hostedcluster_match <<<"$2" | tr '\t' '|'
}

echo "=== read_hostedcluster_match: correlation by name, infraID and clusterID ==="
expect_eq "a clusterID match is unique" "unique|${HC_NAME}|${HC_NAMESPACE}" \
    "$(match_result "${CLUSTER_ID_FIXTURE}" "$(cat "${FIXTURES}/hc-unique.json")")"
expect_eq "an infraID match is unique" "unique|${HC_NAME}|${HC_NAMESPACE}" \
    "$(match_result "${CLUSTER_ID_FIXTURE}" "$(cat "${FIXTURES}/hc-by-infraid.json")")"
expect_eq "a metadata.name match is unique" "unique|${CLUSTER_ID_FIXTURE}|${HC_NAMESPACE}" \
    "$(match_result "${CLUSTER_ID_FIXTURE}" "$(cat "${FIXTURES}/hc-by-name.json")")"
expect_eq "two claimants are ambiguous" "ambiguous|${HC_NAME}|${HC_NAMESPACE}" \
    "$(match_result "${CLUSTER_ID_FIXTURE}" "$(cat "${FIXTURES}/hc-ambiguous.json")")"
expect_eq "an unmatched cluster ID is not-found" "not-found||" \
    "$(match_result "${CLUSTER_ID_FIXTURE}" "$(cat "${FIXTURES}/hc-none.json")")"
expect_eq "an empty cluster ID matches nothing" "not-found||" \
    "$(match_result "" "$(cat "${FIXTURES}/hc-unique.json")")"
expect_eq "the same HostedCluster listed twice is still unique" "unique|${HC_NAME}|${HC_NAMESPACE}" \
    "$(match_result "${CLUSTER_ID_FIXTURE}" \
        "$(hostedcluster_list \
            "$(hostedcluster_item "${HC_NAMESPACE}" "${HC_NAME}" "${CLUSTER_ID_FIXTURE}")" \
            "$(hostedcluster_item "${HC_NAMESPACE}" "${HC_NAME}" "${CLUSTER_ID_FIXTURE}")")")"
expect_eq "malformed entries are skipped, not fatal" "unique|${HC_NAME}|${HC_NAMESPACE}" \
    "$(match_result "${CLUSTER_ID_FIXTURE}" \
        "{\"items\": [null, \"oops\", {\"metadata\": \"not-a-dict\"}, {\"metadata\": {}, \"spec\": {}}, \
          {\"metadata\": {\"name\": \"\", \"namespace\": \"${HC_NAMESPACE}\"}, \"spec\": {\"clusterID\": \"${CLUSTER_ID_FIXTURE}\"}}, \
          $(hostedcluster_item "${HC_NAMESPACE}" "${HC_NAME}" "${CLUSTER_ID_FIXTURE}")]}")"
expect_eq "a listing without items is not-found" "not-found||" "$(match_result "${CLUSTER_ID_FIXTURE}" '{}')"
for bad in 'not json at all' '[]' '"a string"'; do
    if CLUSTER_ID="${CLUSTER_ID_FIXTURE}" read_hostedcluster_match <<<"${bad}" >/dev/null 2>&1; then
        fail "an unusable listing (${bad}) is rejected"
    else
        pass "an unusable listing (${bad}) is rejected"
    fi
done

# --- Unit tests: sanitize_hcp_conditions -------------------------------------

sanitize() {
    # sanitize <limit> <hcp json>
    HCP_CONDITION_LIMIT="$1" sanitize_hcp_conditions <<<"$2"
}

condition_object() {
    # condition_object <condition json>...
    python3 -c '
import json, sys
print(json.dumps({"status": {"conditions": [json.loads(a) for a in sys.argv[1:]]}}))' "$@"
}

echo "=== sanitize_hcp_conditions: fixed fields, bounding and hostile values ==="
expect_eq "a well-formed condition keeps its five fields" \
    "$(printf '1\nAvailable\tTrue\tAsExpected\t7\t2099-01-02T03:04:05Z')" \
    "$(sanitize 64 "$(condition_object '{"type": "Available", "status": "True", "reason": "AsExpected",
        "observedGeneration": 7, "lastTransitionTime": "2099-01-02T03:04:05Z"}')")"
expect_eq "the message is never read" "0" \
    "$(sanitize 64 "$(condition_object '{"type": "Available", "message": "secret"}')" | grep -c "secret" || true)"
expect_eq "a credential-shaped reason is reduced to the reason alphabet" \
    "Leak_False_https:__user:PASSWORD_host_token_1__-_-" \
    "$(sanitize 64 "$(condition_object '{"type": "Leak", "status": "False",
        "reason": "https://user:PASSWORD@host/token-1!"}')" | tail -n1 | tr '\t' '_')"
expect_eq "a tab in a value cannot forge a column" "5" \
    "$(sanitize 64 "$(condition_object '{"type": "A\tB", "status": "True", "reason": "C\tD"}')" \
        | tail -n1 | awk -F'\t' '{print NF}')"
expect_eq "a newline in a value cannot forge a row" "2" \
    "$(sanitize 64 "$(condition_object '{"type": "A\nFORGED\tTrue\tX\t1\tnow", "status": "True"}')" | wc -l)"
expect_eq "a long value is truncated to its field width" "64" \
    "$(sanitize 64 "$(python3 -c '
import json
print(json.dumps({"status": {"conditions": [{"type": "T" * 300}]}}))')" | tail -n1 | cut -f1 | wc -c \
        | awk '{print $1 - 1}')"
expect_eq "a non-scalar value becomes a placeholder" "$(printf -- '-\t-\t-\t-\t-')" \
    "$(sanitize 64 "$(condition_object '{"type": {}, "status": [], "reason": null}')" | tail -n1)"
expect_eq "a boolean value is normalized" "true" \
    "$(sanitize 64 "$(condition_object '{"type": true}')" | tail -n1 | cut -f1)"
expect_eq "observedGeneration 0 is kept, not blanked" "0" \
    "$(sanitize 64 "$(condition_object '{"type": "A", "observedGeneration": 0}')" | tail -n1 | cut -f4)"
expect_eq "non-dict conditions are skipped" "1" \
    "$(sanitize 64 '{"status": {"conditions": ["oops", null, {"type": "A"}]}}' | head -n1)"
expect_eq "a non-list conditions field counts as none" "0" \
    "$(sanitize 64 '{"status": {"conditions": "oops"}}' | head -n1)"
expect_eq "a missing status counts as none" "0" "$(sanitize 64 '{}' | head -n1)"
expect_eq "the total is reported even when rows are capped" "70" \
    "$(sanitize 64 "$(cat "${FIXTURES}/hcp-oversized.json")" | head -n1)"
expect_eq "... and exactly the cap is emitted" "64" \
    "$(sanitize 64 "$(cat "${FIXTURES}/hcp-oversized.json")" | tail -n +2 | wc -l)"
expect_eq "a zero cap emits no rows but keeps the total" "70" \
    "$(sanitize 0 "$(cat "${FIXTURES}/hcp-oversized.json")" | head -n1)"
expect_eq "... with no rows at all" "0" \
    "$(sanitize 0 "$(cat "${FIXTURES}/hcp-oversized.json")" | tail -n +2 | wc -l)"
expect_eq "a negative cap is clamped to zero" "0" \
    "$(sanitize -5 "$(cat "${FIXTURES}/hcp-oversized.json")" | tail -n +2 | wc -l)"
expect_eq "a non-numeric cap falls back to the default" "64" \
    "$(sanitize "many" "$(cat "${FIXTURES}/hcp-oversized.json")" | tail -n +2 | wc -l)"
for bad in 'not json' '[]'; do
    if sanitize 64 "${bad}" >/dev/null 2>&1; then
        fail "an unusable HostedControlPlane response (${bad}) is rejected"
    else
        pass "an unusable HostedControlPlane response (${bad}) is rejected"
    fi
done

# --- Mock binaries -----------------------------------------------------------
# curl always fails, so the step skips the ocm-backplane install and takes the
# shared management-cluster kubeconfig path. No download is attempted.
MOCKS="${TEST_ROOT}/mocks"
mkdir -p "${MOCKS}"

cat > "${MOCKS}/curl" <<'EOF'
#!/bin/bash
echo "mock curl refuses all network access" >&2
exit 7
EOF

cat > "${MOCKS}/ocm" <<'EOF'
#!/bin/bash
echo "mock ocm must not be reached" >&2
exit 1
EOF
cp "${MOCKS}/ocm" "${MOCKS}/ocm-backplane"

# The oc mock serves fixtures and records every invocation. Its behavior per
# case comes from MOCK_HC_LIST, MOCK_HCP_MODE and MOCK_HCP_FIXTURE.
cat > "${MOCKS}/oc" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${MOCK_OC_CALLS}"
printf '%s\n' "${KUBECONFIG:-}" >> "${MOCK_OC_KUBECONFIGS}"

args=("$@")
resource=""
name=""
namespace=""
all_namespaces=false
i=0
while [[ ${i} -lt ${#args[@]} ]]; do
  arg="${args[${i}]}"
  case "${arg}" in
    get|-o|yaml|json|--request-timeout=*|--ignore-not-found|--kubeconfig=*)
      if [[ "${arg}" == "-o" ]]; then i=$(( i + 1 )); fi
      ;;
    -A) all_namespaces=true ;;
    -n) i=$(( i + 1 )); namespace="${args[${i}]}" ;;
    *)
      if [[ -z "${resource}" ]]; then resource="${arg}"; else name="${arg}"; fi
      ;;
  esac
  i=$(( i + 1 ))
done

case "${resource}" in
  hostedclusters.hypershift.openshift.io)
    if [[ "${all_namespaces}" == true ]]; then
      cat "${MOCK_HC_LIST}"
    else
      echo "items: []"
    fi
    ;;
  hostedcontrolplanes.hypershift.openshift.io)
    if [[ -z "${name}" ]]; then
      # The raw list dump. Record the namespace it targeted and, when it
      # targets the derived control-plane namespace, serve the real object
      # body: that is what a retargeted dump would export into the artifact,
      # so the leak assertions have something to catch.
      printf '%s\n' "${namespace:-__ALL__}" > "${MOCK_HCP_DUMP_NS}"
      if [[ -n "${namespace}" && "${namespace}" != "${MOCK_HC_NAMESPACE}" ]]; then
        # Any namespaced target other than the legacy HostedCluster namespace
        # is a derived control-plane namespace, where the object really lives.
        cat "${MOCK_HCP_RAW_YAML}"
      else
        echo "items: []"
      fi
      exit 0
    fi
    case "${MOCK_HCP_MODE}" in
      fixture) cat "${MOCK_HCP_FIXTURE}" ;;
      missing) : ;;                 # --ignore-not-found: no output, exit 0
      denied)
        echo 'Error from server (Forbidden): hostedcontrolplanes.hypershift.openshift.io is forbidden' >&2
        exit 1
        ;;
      garbage) echo 'not json at all' ;;
      *) : ;;
    esac
    ;;
  *)
    echo "items: []"
    ;;
esac
exit 0
EOF

chmod 0755 "${MOCKS}"/*

# --- End-to-end driver -------------------------------------------------------

run_case() {
    # run_case <case name> <hc list fixture> <hcp mode> [<hcp fixture>] [<mock dir>] [<cluster profile dir>]
    local case_name="$1" hc_list="$2" hcp_mode="$3" hcp_fixture="${4:-/dev/null}"
    local mock_dir="${5:-${MOCKS}}" profile_dir="${6:-}"
    local case_dir="${TEST_ROOT}/cases/${case_name}"
    rm -rf "${case_dir}"
    mkdir -p "${case_dir}/artifacts" "${case_dir}/shared" "${case_dir}/home"

    echo -n "${CLUSTER_ID_FIXTURE}" > "${case_dir}/shared/cluster-id"
    # A non-empty shared MC kubeconfig makes the fallback path usable; the oc
    # mock answers the readiness probe without any cluster.
    echo "synthetic-kubeconfig" > "${case_dir}/shared/hs-mc.kubeconfig"

    CASE_DIR="${case_dir}"
    # errexit must not abort the suite when the step exits non-zero: that is
    # exactly what the exit-status assertions exist to catch.
    CASE_STATUS=0
    (
        PATH="${mock_dir}:${PATH}" \
        HOME="${case_dir}/home" \
        ARTIFACT_DIR="${case_dir}/artifacts" \
        SHARED_DIR="${case_dir}/shared" \
        OCM_LOGIN_ENV="integration" \
        CLUSTER_PROFILE_DIR="${profile_dir:-${case_dir}/no-such-profile}" \
        MOCK_OC_CALLS="${case_dir}/oc-calls.txt" \
        MOCK_OC_KUBECONFIGS="${case_dir}/oc-kubeconfigs.txt" \
        MOCK_BP_KUBECONFIGS="${case_dir}/bp-kubeconfigs.txt" \
        MOCK_BP_TARBALL="${MOCK_BP_TARBALL:-}" \
        MOCK_HC_LIST="${hc_list}" \
        MOCK_HCP_MODE="${hcp_mode}" \
        MOCK_HCP_FIXTURE="${hcp_fixture}" \
        MOCK_HCP_DUMP_NS="${case_dir}/hcp-dump-namespace.txt" \
        MOCK_HC_NAMESPACE="${HC_NAMESPACE}" \
        MOCK_HCP_RAW_YAML="${FIXTURES}/hcp-raw.yaml" \
        bash "${COMMANDS}" > "${case_dir}/step.log" 2>&1
    ) || CASE_STATUS=$?
    CASE_SUMMARY="${case_dir}/artifacts/cr-status/hostedcontrolplane-conditions.txt"
    CASE_LOG="${case_dir}/step.log"
    CASE_CALLS="${case_dir}/oc-calls.txt"
    CASE_OC_KUBECONFIGS="${case_dir}/oc-kubeconfigs.txt"
    CASE_BP_KUBECONFIGS="${case_dir}/bp-kubeconfigs.txt"
    CASE_DUMP_NS=""
    [[ ! -f "${case_dir}/hcp-dump-namespace.txt" ]] || CASE_DUMP_NS="$(cat "${case_dir}/hcp-dump-namespace.txt")"
}

summary_field() {
    # summary_field <field>
    local value=""
    [[ ! -f "${CASE_SUMMARY}" ]] || value="$(sed -n "s/^$1: //p" "${CASE_SUMMARY}" | head -n1)"
    printf '%s' "${value}"
}

named_lookup_namespace() {
    # named_lookup_namespace: the namespace of the by-name HostedControlPlane
    # read, or empty when the step did not issue one
    [[ ! -f "${CASE_CALLS}" ]] || awk '
        $1 == "get" && $2 == "hostedcontrolplanes.hypershift.openshift.io" && $3 !~ /^-/ {
            for (i = 4; i < NF; i++) if ($i == "-n") { print $(i + 1); exit }
        }' "${CASE_CALLS}"
}

summary_rows() {
    # summary_rows: the condition rows, without the header block or column header
    [[ ! -f "${CASE_SUMMARY}" ]] || sed -n '8,$p' "${CASE_SUMMARY}"
}

echo "=== split namespaces: only the named HCP is read from the derived namespace ==="
run_case unique "${FIXTURES}/hc-unique.json" fixture "${FIXTURES}/hcp-conditions.json"
expect_eq "the step still exits 0" "0" "${CASE_STATUS}"
expect_contains "the derived namespace is logged" "${CASE_LOG}" "Derived HCP namespace: ${HCP_NAMESPACE}"
expect_eq "exactly one HostedControlPlane is read, by name" "1" \
    "$(grep -c "^get hostedcontrolplanes.hypershift.openshift.io ${HC_NAME} -n ${HCP_NAMESPACE} " "${CASE_CALLS}" || true)"
expect_contains "that read is bounded and json, not a yaml body dump" "${CASE_CALLS}" \
    "get hostedcontrolplanes.hypershift.openshift.io ${HC_NAME} -n ${HCP_NAMESPACE} --request-timeout=30s --ignore-not-found -o json"
expect_contains "the HostedCluster dump still targets the HostedCluster namespace" "${CASE_CALLS}" \
    "get hostedclusters.hypershift.openshift.io -n ${HC_NAMESPACE} -o yaml"
expect_contains "NodePools still target the HostedCluster namespace" "${CASE_CALLS}" \
    "get nodepools.hypershift.openshift.io -n ${HC_NAMESPACE} -o yaml"

echo "=== release gate: no raw HostedControlPlane body is newly exported ==="
expect_eq "the raw yaml dump keeps its HostedCluster-namespace target" "${HC_NAMESPACE}" "${CASE_DUMP_NS}"
expect_eq "no raw yaml dump targets the derived control-plane namespace" "0" \
    "$(grep -c -- "-n ${HCP_NAMESPACE} -o yaml" "${CASE_CALLS}" || true)"
expect_eq "no HostedControlPlane is listed cluster-wide" "0" \
    "$(grep -c "^get hostedcontrolplanes.hypershift.openshift.io -A" "${CASE_CALLS}" || true)"
expect_eq "the only cluster-wide reads are the pre-existing ones" \
    "backups.velero.io hostedclusters.hypershift.openshift.io hostedclusters.hypershift.openshift.io restores.velero.io volumesnapshots" \
    "$(awk '/ -A( |$)/ {
            for (i = 1; i <= NF; i++) if ($i == "get") {
                for (j = i + 1; j <= NF; j++) if ($j !~ /^-/) { print $j; break }
                break
            }
        }' "${CASE_CALLS}" | sort | tr '\n' ' ' | sed 's/ $//')"
# The mock serves the real object body to any derived-namespace yaml dump, so
# a retargeted dump would put these canaries into the artifacts.
for canary in "${RAW_CANARIES[@]}"; do
    hits="$({ grep -rlF -- "${canary}" "${CASE_DIR}/artifacts" 2>/dev/null || true; } | tr '\n' ' ')"
    expect_eq "no artifact carries ${canary}" "" "${hits}"
    expect_not_contains "the step log does not carry ${canary}" "${CASE_LOG}" "${canary}"
done
expect_contains "the legacy hostedcontrolplanes.yaml artifact is still produced" \
    "${CASE_DIR}/artifacts/cr-status/hostedcontrolplanes.yaml" "items: []"

echo "=== correlation: the summary names the matched HostedControlPlane ==="
expect_eq "status is ok" "ok" "$(summary_field status)"
expect_eq "reason is collected" "collected" "$(summary_field reason)"
expect_eq "namespace is the control-plane namespace" "${HCP_NAMESPACE}" "$(summary_field namespace)"
expect_eq "name is the HostedCluster name" "${HC_NAME}" "$(summary_field name)"
expect_eq "all three conditions are counted" "3" "$(summary_field conditions)"
expect_eq "all three conditions are emitted" "3" "$(summary_field emitted)"
expect_contains "the summary keeps the fixed field header" "${CASE_SUMMARY}" \
    "TYPE	STATUS	REASON	OBSERVEDGENERATION	LASTTRANSITIONTIME"
expect_contains "an Available row keeps type, status, reason and generation" "${CASE_SUMMARY}" \
    "Available	True	AsExpected	7	2099-01-02T03:04:05Z"
expect_contains "a missing observedGeneration becomes a placeholder" "${CASE_SUMMARY}" \
    "EtcdAvailable	Unknown	Quorum_lost:_member_2_unreachable	-	2099-01-02T03:04:07Z"
expect_eq "the summary holds exactly three condition rows" "3" "$(summary_rows | wc -l)"

echo "=== sanitization: no free text, spec or credential material ==="
expect_not_contains "the condition message does not reach the summary" "${CASE_SUMMARY}" "FREEFORM-MESSAGE-MUST-NOT-LEAK"
expect_not_contains "no token material reaches the summary" "${CASE_SUMMARY}" "token=abc"
expect_not_contains "the message is not echoed to the step log" "${CASE_LOG}" "FREEFORM-MESSAGE-MUST-NOT-LEAK"
expect_not_contains "spec fields do not reach the summary" "${CASE_SUMMARY}" "pullSecret"
expect_not_contains "spec fields do not reach the summary (encryption)" "${CASE_SUMMARY}" "secretEncryption"

echo "=== bounding: more conditions than the step's cap ==="
run_case oversized "${FIXTURES}/hc-unique.json" fixture "${FIXTURES}/hcp-oversized.json"
expect_eq "the step still exits 0" "0" "${CASE_STATUS}"
expect_eq "status is ok" "ok" "$(summary_field status)"
expect_eq "the full condition count is reported" "${OVERSIZED_CONDITIONS}" "$(summary_field conditions)"
expect_eq "only the capped number is emitted" "64" "$(summary_field emitted)"
expect_eq "... and the artifact holds exactly that many rows" "64" "$(summary_rows | wc -l)"
expect_contains "the log reports the truncation" "${CASE_LOG}" \
    "HCP condition summary: 64 of ${OVERSIZED_CONDITIONS} conditions"

echo "=== dotted HostedCluster names follow the upstream dash replacement ==="
run_case dotted "${FIXTURES}/hc-dotted.json" missing
expect_eq "the step still exits 0" "0" "${CASE_STATUS}"
expect_eq "dots in the name become dashes in the derived namespace" \
    "${HC_NAMESPACE}-my-dotted-cluster" "$(named_lookup_namespace)"
expect_eq "the raw yaml dump still keeps the HostedCluster namespace" "${HC_NAMESPACE}" "${CASE_DUMP_NS}"
expect_eq "the summary reports the same namespace" "${HC_NAMESPACE}-my-dotted-cluster" "$(summary_field namespace)"
expect_eq "the summary keeps the undotted HostedCluster name" "my.dotted.cluster" "$(summary_field name)"

echo "=== not-found: no HostedControlPlane in the derived namespace ==="
run_case notfound "${FIXTURES}/hc-unique.json" missing
expect_eq "the step still exits 0" "0" "${CASE_STATUS}"
expect_eq "status is not-found" "not-found" "$(summary_field status)"
expect_eq "reason names the empty namespace" "no-hostedcontrolplane-in-namespace" "$(summary_field reason)"
expect_eq "no conditions are counted" "0" "$(summary_field conditions)"

echo "=== empty: the HostedControlPlane reports no conditions ==="
run_case empty "${FIXTURES}/hc-unique.json" fixture "${FIXTURES}/hcp-no-conditions.json"
expect_eq "the step still exits 0" "0" "${CASE_STATUS}"
expect_eq "status is empty" "empty" "$(summary_field status)"
expect_eq "reason names the empty condition list" "no-conditions-reported" "$(summary_field reason)"
expect_eq "the namespace is still recorded" "${HCP_NAMESPACE}" "$(summary_field namespace)"
expect_eq "no rows are written" "0" "$(summary_rows | wc -l)"

echo "=== denied: the lookup fails and is not mistaken for an empty result ==="
run_case denied "${FIXTURES}/hc-unique.json" denied
expect_eq "the step still exits 0" "0" "${CASE_STATUS}"
expect_eq "status is lookup-failed" "lookup-failed" "$(summary_field status)"
expect_eq "reason names the failed lookup" "hostedcontrolplane-lookup-failed" "$(summary_field reason)"
expect_not_contains "the API error text is not copied into the artifact" "${CASE_SUMMARY}" "Forbidden"
expect_not_contains "the API error text is not echoed to the step log" "${CASE_LOG}" "is forbidden"
expect_contains "a denied lookup is still bounded by a request timeout" "${CASE_CALLS}" "--request-timeout=30s"

echo "=== unparsable HostedControlPlane response: not reported as an empty list ==="
run_case garbage "${FIXTURES}/hc-unique.json" garbage
expect_eq "the step still exits 0" "0" "${CASE_STATUS}"
expect_eq "status is lookup-failed" "lookup-failed" "$(summary_field status)"
expect_eq "reason names the unparsable response" "unparsable-hostedcontrolplane-response" "$(summary_field reason)"

echo "=== ambiguous: two HostedClusters claim the cluster ID ==="
run_case ambiguous "${FIXTURES}/hc-ambiguous.json" fixture "${FIXTURES}/hcp-conditions.json"
expect_eq "the step still exits 0" "0" "${CASE_STATUS}"
expect_eq "status is missing-target" "missing-target" "$(summary_field status)"
expect_eq "reason is ambiguous" "ambiguous" "$(summary_field reason)"
expect_eq "no namespace is guessed" "-" "$(summary_field namespace)"
expect_eq "no name is guessed" "-" "$(summary_field name)"
expect_eq "no HostedControlPlane is read by name" "0" \
    "$(grep -c "get hostedcontrolplanes.hypershift.openshift.io ${HC_NAME} " "${CASE_CALLS}" || true)"
expect_eq "the HostedControlPlane dump keeps the previous namespaced target" "${HC_NAMESPACE}" "${CASE_DUMP_NS}"
expect_not_contains "ambiguity introduces no cluster-wide HostedControlPlane listing" \
    "${CASE_CALLS}" "get hostedcontrolplanes.hypershift.openshift.io -A"

echo "=== no match: the cluster ID is on no HostedCluster ==="
run_case unmatched "${FIXTURES}/hc-none.json" fixture "${FIXTURES}/hcp-conditions.json"
expect_eq "the step still exits 0" "0" "${CASE_STATUS}"
expect_eq "status is missing-target" "missing-target" "$(summary_field status)"
expect_eq "reason is not-found" "not-found" "$(summary_field reason)"
expect_eq "no HostedControlPlane is read by name" "0" \
    "$(grep -c "get hostedcontrolplanes.hypershift.openshift.io ${HC_NAME} " "${CASE_CALLS}" || true)"
expect_eq "the pre-existing cluster-wide dump behavior is unchanged" "__ALL__" "${CASE_DUMP_NS}"

echo "=== the HostedCluster listing itself is unreadable or unparsable ==="
run_case unreadable "${FIXTURES}/hc-unreadable.json" fixture "${FIXTURES}/hcp-conditions.json"
expect_eq "the step still exits 0" "0" "${CASE_STATUS}"
expect_eq "status is missing-target" "missing-target" "$(summary_field status)"
expect_eq "reason names the absent listing" "no-hostedcluster-listing" "$(summary_field reason)"
run_case unparsable "${FIXTURES}/hc-garbage.json" fixture "${FIXTURES}/hcp-conditions.json"
expect_eq "the step still exits 0" "0" "${CASE_STATUS}"
expect_eq "status is missing-target" "missing-target" "$(summary_field status)"
expect_eq "reason names the unparsable listing" "unparsable-hostedcluster-listing" "$(summary_field reason)"

echo "=== correlation through infraID and through the HostedCluster name ==="
run_case by-infraid "${FIXTURES}/hc-by-infraid.json" fixture "${FIXTURES}/hcp-conditions.json"
expect_eq "an infraID match derives the control-plane namespace" "${HCP_NAMESPACE}" "$(named_lookup_namespace)"
expect_eq "... and collects the conditions" "ok" "$(summary_field status)"
run_case by-name "${FIXTURES}/hc-by-name.json" missing
expect_eq "a name match derives the control-plane namespace" \
    "${HC_NAMESPACE}-${CLUSTER_ID_FIXTURE}" "$(named_lookup_namespace)"

echo "=== preserved behavior: cleanup, status artifact and unrelated dumps ==="
run_case preserved "${FIXTURES}/hc-unique.json" fixture "${FIXTURES}/hcp-conditions.json"
CR_DIR_PRESERVED="${CASE_DIR}/artifacts/cr-status"
expect_contains "the collection still reports success" "${CR_DIR_PRESERVED}/collection-status.txt" "success:"
for artifact in hostedclusters.yaml hostedcontrolplanes.yaml nodepools.yaml machines.yaml \
                machinedeployments.yaml machinehealthchecks.yaml backups.yaml restores.yaml \
                volumesnapshots.yaml; do
    expect_eq "unrelated artifact ${artifact} is still produced" "true" \
        "$([[ -f "${CR_DIR_PRESERVED}/${artifact}" ]] && echo true || echo false)"
done
expect_contains "the condition summary does not inflate the dump counters" \
    "${CR_DIR_PRESERVED}/collection-status.txt" "success: 9 CR dumps collected (9 management-cluster)"

echo "=== best-effort cleanup on the Backplane path ==="
# A second mock set that lets setup_backplane_access succeed, so the step
# really creates its two temporary kubeconfigs and the EXIT trap has something
# to clean up. curl serves a tarball holding the ocm-backplane mock, which is
# what the step extracts onto its PATH.
BP_MOCKS="${TEST_ROOT}/mocks-backplane"
mkdir -p "${BP_MOCKS}" "${TEST_ROOT}/bp-payload"
cat > "${TEST_ROOT}/bp-payload/ocm-backplane" <<'EOF'
#!/bin/bash
printf '%s\n' "${KUBECONFIG:-}" >> "${MOCK_BP_KUBECONFIGS}"
case "${1:-}" in
  login) ;;
  elevate)
    printf 'apiVersion: v1\nkind: Config\ncurrent-context: synthetic\n'
    ;;
esac
exit 0
EOF
chmod 0755 "${TEST_ROOT}/bp-payload/ocm-backplane"
tar -czf "${FIXTURES}/ocm-backplane.tar.gz" -C "${TEST_ROOT}/bp-payload" ocm-backplane

cp "${MOCKS}/oc" "${BP_MOCKS}/oc"
cat > "${BP_MOCKS}/ocm" <<'EOF'
#!/bin/bash
exit 0
EOF
cat > "${BP_MOCKS}/curl" <<'EOF'
#!/bin/bash
# Serve only the ocm-backplane tarball; any other download still fails.
out=""
url=""
prev=""
for arg in "$@"; do
  if [[ "${prev}" == "-o" ]]; then out="${arg}"; fi
  if [[ "${arg}" == http* ]]; then url="${arg}"; fi
  prev="${arg}"
done
if [[ "${url}" == *ocm-backplane* && -n "${out}" ]]; then
  cp "${MOCK_BP_TARBALL}" "${out}"
  exit 0
fi
echo "mock curl refuses ${url}" >&2
exit 7
EOF
chmod 0755 "${BP_MOCKS}"/*

BP_PROFILE="${TEST_ROOT}/bp-profile"
mkdir -p "${BP_PROFILE}"
echo "synthetic-client-id" > "${BP_PROFILE}/backplane_client_id"
echo "synthetic-client-secret" > "${BP_PROFILE}/backplane_client_secret"

MOCK_BP_TARBALL="${FIXTURES}/ocm-backplane.tar.gz" \
    run_case cleanup "${FIXTURES}/hc-unique.json" fixture "${FIXTURES}/hcp-conditions.json" \
    "${BP_MOCKS}" "${BP_PROFILE}"
expect_eq "the step still exits 0 on the Backplane path" "0" "${CASE_STATUS}"
expect_contains "Backplane elevation succeeded" "${CASE_LOG}" "Elevating Backplane access..."
BP_LOGIN_KUBECONFIG_PATH="$(grep -m1 '^/tmp/bp-login-kubeconfig\.' "${CASE_BP_KUBECONFIGS}" || true)"
BP_ELEVATED_KUBECONFIG_PATH="$(grep -m1 '^/tmp/bp-elevated-kubeconfig\.' "${CASE_OC_KUBECONFIGS}" || true)"
expect_eq "the login kubeconfig was really created" "true" \
    "$([[ -n "${BP_LOGIN_KUBECONFIG_PATH}" ]] && echo true || echo false)"
expect_eq "the elevated kubeconfig was really used by oc" "true" \
    "$([[ -n "${BP_ELEVATED_KUBECONFIG_PATH}" ]] && echo true || echo false)"
expect_eq "cleanup removed the login kubeconfig" "false" \
    "$([[ -n "${BP_LOGIN_KUBECONFIG_PATH}" && -e "${BP_LOGIN_KUBECONFIG_PATH}" ]] && echo true || echo false)"
expect_eq "cleanup removed the elevated kubeconfig" "false" \
    "$([[ -n "${BP_ELEVATED_KUBECONFIG_PATH}" && -e "${BP_ELEVATED_KUBECONFIG_PATH}" ]] && echo true || echo false)"
expect_contains "the collection status artifact is still written" \
    "${CASE_DIR}/artifacts/cr-status/collection-status.txt" "success:"
expect_eq "the summary is collected over the elevated kubeconfig too" "ok" "$(summary_field status)"
expect_not_contains "no client secret reaches the step log" "${CASE_LOG}" "synthetic-client-secret"
expect_eq "the raw yaml dump keeps its HostedCluster-namespace target here too" \
    "${HC_NAMESPACE}" "${CASE_DUMP_NS}"

echo "=== best-effort cleanup when the step skips collection early ==="
SKIP_DIR="${TEST_ROOT}/cases/no-cluster-id"
rm -rf "${SKIP_DIR}"; mkdir -p "${SKIP_DIR}/artifacts" "${SKIP_DIR}/shared" "${SKIP_DIR}/home"
SKIP_STATUS=0
(
    PATH="${MOCKS}:${PATH}" HOME="${SKIP_DIR}/home" \
    ARTIFACT_DIR="${SKIP_DIR}/artifacts" SHARED_DIR="${SKIP_DIR}/shared" \
    OCM_LOGIN_ENV="integration" CLUSTER_PROFILE_DIR="${SKIP_DIR}/none" \
    MOCK_OC_CALLS="${SKIP_DIR}/oc-calls.txt" MOCK_OC_KUBECONFIGS="${SKIP_DIR}/oc-kubeconfigs.txt" \
    MOCK_BP_KUBECONFIGS="${SKIP_DIR}/bp-kubeconfigs.txt" MOCK_HC_LIST="${FIXTURES}/hc-unique.json" \
    MOCK_HCP_MODE="fixture" MOCK_HCP_FIXTURE="${FIXTURES}/hcp-conditions.json" \
    MOCK_HCP_DUMP_NS="${SKIP_DIR}/hcp-dump-namespace.txt" MOCK_HC_NAMESPACE="${HC_NAMESPACE}" \
    MOCK_HCP_RAW_YAML="${FIXTURES}/hcp-raw.yaml" \
    bash "${COMMANDS}" > "${SKIP_DIR}/step.log" 2>&1
) || SKIP_STATUS=$?
expect_eq "a run without a cluster-id still exits 0" "0" "${SKIP_STATUS}"
expect_contains "... and the cleanup trap still writes the status artifact" \
    "${SKIP_DIR}/artifacts/cr-status/collection-status.txt" "skipped: no cluster-id in SHARED_DIR"
expect_eq "... and no cluster is contacted" "0" \
    "$([[ -f "${SKIP_DIR}/oc-calls.txt" ]] && wc -l < "${SKIP_DIR}/oc-calls.txt" | tr -d '[:space:]' || echo 0)"
expect_eq "... and no condition summary is invented" "false" \
    "$([[ -f "${SKIP_DIR}/artifacts/cr-status/hostedcontrolplane-conditions.txt" ]] && echo true || echo false)"

echo "=== the step reference documents every status the script can emit ==="
for status in ok empty not-found lookup-failed missing-target; do
    expect_contains "ref.yaml documents the ${status} status" "${REF_FILE}" "- ${status}:"
done
expect_contains "ref.yaml names the summary artifact" "${REF_FILE}" "hostedcontrolplane-conditions.txt"

echo
echo "${PASSES} passed, ${FAILURES} failed"
[[ "${FAILURES}" -eq 0 ]]
