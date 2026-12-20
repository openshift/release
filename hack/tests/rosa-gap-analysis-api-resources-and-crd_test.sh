#!/bin/bash

# Synthetic-fixture tests for the opt-in HCP condition summary added to the
# rosa-gap-analysis-api-resources-and-crd step. The step runs in the workflow
# post phase before deprovision, so these tests cover the paths that matter
# there: the capture must not depend on guest access, must stay scoped to the
# job's own HostedCluster, must fail closed without management-cluster
# identity or permissions, and must publish only allowlisted condition
# metadata.
#
# Run: hack/tests/rosa-gap-analysis-api-resources-and-crd_test.sh
# Requires bash, jq and yq. jq is needed because the step's own discovery
# projection is a jq filter that these tests deliberately exercise rather than
# re-implement.
#
# Not wired into the ci/prow/step-registry-shellcheck presubmit: that job runs
# hack/validate-registry-commands.sh in quay.io/openshift/ci:ci_shellcheck_latest,
# which ships neither jq nor yq, so adding this file there would break the
# presubmit for every step-registry change. Run it locally when editing the
# step. The step itself runs in rosa-aws-cli, which does provide jq.

set -o nounset
set -o errexit
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
STEP_DIR="${SCRIPT_DIR}/../../ci-operator/step-registry/rosa/gap-analysis/api-resources-and-crd"
COMMAND_SCRIPT="${STEP_DIR}/rosa-gap-analysis-api-resources-and-crd-commands.sh"
REF_FILE="${STEP_DIR}/rosa-gap-analysis-api-resources-and-crd-ref.yaml"
WORKFLOW_FILE="${SCRIPT_DIR}/../../ci-operator/step-registry/rosa/e2e/hcp/ho-upgrade/rosa-e2e-hcp-ho-upgrade-workflow.yaml"
CONSUMER_CONFIG="${SCRIPT_DIR}/../../ci-operator/config/openshift-online/rosa-e2e/openshift-online-rosa-e2e-main__ho-upgrade.yaml"

TEST_ROOT=$(mktemp -d)
cleanup() {
  rm -rf "${TEST_ROOT}"
}
trap cleanup EXIT

PASSED=0

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

pass() {
  PASSED=$((PASSED + 1))
  echo "ok - $*"
}

assert_file_exists() {
  [[ -f "$1" ]] || fail "expected file ${1} to exist"
}

assert_file_absent() {
  [[ ! -e "$1" ]] || fail "expected ${1} not to exist"
}

assert_file_equals() {
  local file="$1" expected="$2"
  assert_file_exists "${file}"
  local actual
  actual=$(cat "${file}")
  [[ "${actual}" == "${expected}" ]] ||
    fail "expected ${file} to contain '${expected}', got '${actual}'"
}

assert_jq() {
  local file="$1" filter="$2" expected="$3"
  assert_file_exists "${file}"
  local actual
  actual=$(jq -r "${filter}" "${file}")
  [[ "${actual}" == "${expected}" ]] ||
    fail "expected '${filter}' in ${file} to be '${expected}', got '${actual}'"
}

# Nothing in the published artifacts may contain the sentinel values that the
# fixtures plant in freeform messages, object names, namespaces and specs.
assert_tree_excludes() {
  local dir="$1" sentinel="$2"
  if grep -rqF -- "${sentinel}" "${dir}" 2>/dev/null; then
    grep -rlF -- "${sentinel}" "${dir}" >&2 || true
    fail "sentinel '${sentinel}' leaked into ${dir}"
  fi
}

# ---- sentinels planted in the fixtures --------------------------------------

JOB_CLUSTER_ID="1a2b3c4d5e6f7g8h9i0j"
# The step derives this from OCM_LOGIN_ENV and the job cluster-id; the
# fixtures must agree with that derivation.
HC_NAMESPACE="ocm-staging-${JOB_CLUSTER_ID}"
HC_NAME="hcnamesentinel"
MESSAGE_SENTINEL="Condition message sentinel with customer detail"
SPEC_SENTINEL="specfieldsentinel"
FOREIGN_SENTINEL="foreignclustersentinel"
# Token-shaped values that satisfy a [A-Za-z0-9_.-] character class but are not
# controller-defined literals, and carry an account id and a role ARN fragment.
TOKEN_SHAPED_TYPE="AWSAccount123456789012Degraded"
TOKEN_SHAPED_REASON="arn-aws-iam-123456789012-role-customer.admin"

# ---- fixtures ---------------------------------------------------------------

write_fixtures() {
  local dir="$1"
  mkdir -p "${dir}"

  # Every HostedCluster read is a namespaced list in this job's own namespace,
  # so a fixture is a one-item list. The conditions carry, in order: a type and
  # reason that are both public HyperShift literals; a reason that is freeform
  # prose; an out-of-band status with a malformed timestamp; and a type and
  # reason that are token-shaped but NOT controller-defined literals and carry
  # identifiers, which is the case a character-class regex accepts.
  cat > "${dir}/hc.json" <<EOF
{
  "items": [
    {
      "metadata": {"name": "${HC_NAME}", "namespace": "${HC_NAMESPACE}"},
      "spec": {"pullSecret": {"name": "${SPEC_SENTINEL}"}},
      "status": {
        "conditions": [
          {
            "type": "Available",
            "status": "False",
            "reason": "WaitingForAvailable",
            "lastTransitionTime": "2026-12-19T10:11:12Z",
            "message": "${MESSAGE_SENTINEL}"
          },
          {
            "type": "ClusterVersionSucceeding",
            "status": "Unknown",
            "reason": "upgrade stalled: ${MESSAGE_SENTINEL}",
            "lastTransitionTime": "2026-12-19T10:11:13Z",
            "message": "${MESSAGE_SENTINEL}"
          },
          {
            "type": "ValidConfiguration",
            "status": "degraded-${MESSAGE_SENTINEL}",
            "lastTransitionTime": "not-a-timestamp",
            "message": "${MESSAGE_SENTINEL}"
          },
          {
            "type": "${TOKEN_SHAPED_TYPE}",
            "status": "False",
            "reason": "${TOKEN_SHAPED_REASON}",
            "lastTransitionTime": "2026-12-19T10:11:14Z",
            "message": "${MESSAGE_SENTINEL}"
          }
        ]
      }
    }
  ]
}
EOF

  # An empty namespace and a namespace holding two HostedClusters are both
  # ambiguous targets: the step must not guess which one belongs to this job.
  printf '{"items":[]}\n' > "${dir}/hc-empty.json"
  jq --arg n "${HC_NAME}-second" --arg ns "${HC_NAMESPACE}" \
     '.items += [{metadata: {name: $n, namespace: $ns}, status: {conditions: []}}]' \
     "${dir}/hc.json" > "${dir}/hc-two.json"

  # A HostedCluster whose name carries separators and a foreign-looking value.
  # The control plane namespace is derived from this name, so it must stay
  # confined under this job's own namespace prefix.
  cat > "${dir}/hc-hostile-name.json" <<EOF
{
  "items": [
    {
      "metadata": {"name": "../${FOREIGN_SENTINEL}", "namespace": "${HC_NAMESPACE}"},
      "status": {"conditions": [{"type": "Available", "status": "True", "reason": "AsExpected", "lastTransitionTime": "2026-12-19T10:00:00Z"}]}
    }
  ]
}
EOF

  cat > "${dir}/hcp.json" <<EOF
{
  "items": [
    {
      "metadata": {"name": "${HC_NAME}", "namespace": "${HC_NAMESPACE}-${HC_NAME}"},
      "spec": {"infraID": "${SPEC_SENTINEL}"},
      "status": {
        "conditions": [
          {
            "type": "EtcdAvailable",
            "status": "True",
            "reason": "QuorumAvailable",
            "lastTransitionTime": "2026-12-19T10:00:00Z",
            "message": "${MESSAGE_SENTINEL}"
          }
        ]
      }
    }
  ]
}
EOF

  # Both NodePools belong to this job: they live in this job's own namespace.
  cat > "${dir}/np.json" <<EOF
{
  "items": [
    {
      "metadata": {"name": "zzz-workers", "namespace": "${HC_NAMESPACE}"},
      "spec": {"clusterName": "${HC_NAME}", "release": {"image": "${SPEC_SENTINEL}"}},
      "status": {"conditions": [{"type": "Ready", "status": "True", "reason": "AsExpected", "lastTransitionTime": "2026-12-19T09:00:00Z", "message": "${MESSAGE_SENTINEL}"}]}
    },
    {
      "metadata": {"name": "aaa-workers", "namespace": "${HC_NAMESPACE}"},
      "spec": {"clusterName": "${HC_NAME}"},
      "status": {"conditions": [{"type": "UpdatingVersion", "status": "False", "reason": "AsExpected", "lastTransitionTime": "2026-12-19T09:30:00Z", "message": "${MESSAGE_SENTINEL}"}]}
    }
  ]
}
EOF
}

# ---- oc mock ----------------------------------------------------------------
#
# Records every invocation so the tests can assert the exact resource and
# namespace scope, and serves fixtures or failures per scenario.

write_oc_mock() {
  local bin_dir="$1"
  mkdir -p "${bin_dir}"
  cat > "${bin_dir}/oc" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${MOCK_STATE_DIR}/oc-calls"

# A cluster-wide read is a scope violation, not a mockable call. Record it and
# fail, so any attempt is visible to the assertions instead of silently working.
for arg in "$@"; do
  if [[ "${arg}" == "-A" || "${arg}" == "--all-namespaces" ]]; then
    printf '%s\n' "$*" >> "${MOCK_STATE_DIR}/cluster-wide-reads"
    echo "refused: cluster-wide read" >&2
    exit 1
  fi
done

# The step passes --kubeconfig per call rather than exporting KUBECONFIG, so
# find the subcommand and resource positionally among the non-flag arguments.
positional=()
for arg in "$@"; do
  [[ "${arg}" == -* ]] || positional+=("${arg}")
done
verb="${positional[0]:-}"
resource="${positional[1]:-}"

if [[ "${verb}" == "whoami" ]]; then
  [[ "${MOCK_WHOAMI_FAIL:-false}" == "true" ]] && exit 1
  printf 'system:serviceaccount:ci:mock\n'
  exit 0
fi

if [[ "${verb}" == "get" ]]; then
  namespace=""
  for ((i = 1; i <= $#; i++)); do
    if [[ "${!i}" == "-n" ]]; then
      j=$((i + 1))
      namespace="${!j}"
    fi
  done
  case "${resource}" in
    hostedclusters.hypershift.openshift.io)
      [[ "${MOCK_HC_GET_FAIL:-false}" == "true" ]] && exit 1
      printf '%s\n' "${namespace}" >> "${MOCK_STATE_DIR}/hc-namespaces"
      cat "${MOCK_FIXTURE_DIR}/${MOCK_HC_FIXTURE:-hc.json}"
      exit 0
      ;;
    hostedcontrolplanes.hypershift.openshift.io)
      [[ "${MOCK_HCP_GET_FAIL:-false}" == "true" ]] && exit 1
      printf '%s\n' "${namespace}" >> "${MOCK_STATE_DIR}/hcp-namespaces"
      cat "${MOCK_FIXTURE_DIR}/${MOCK_HCP_FIXTURE:-hcp.json}"
      exit 0
      ;;
    nodepools.hypershift.openshift.io)
      [[ "${MOCK_NP_GET_FAIL:-false}" == "true" ]] && exit 1
      printf '%s\n' "${namespace}" >> "${MOCK_STATE_DIR}/np-namespaces"
      cat "${MOCK_FIXTURE_DIR}/np.json"
      exit 0
      ;;
    # The pre-existing API Resources and CRD snapshot path, mocked only so the
    # whole script can run end to end when the opt-in is off.
    clusterversion)
      printf '4.22.0\n'
      exit 0
      ;;
    crd)
      printf '{"items":[]}\n'
      exit 0
      ;;
    apiservices)
      printf '{"items":[]}\n'
      exit 0
      ;;
    # oc get --raw <path>: --raw is a flag, so the path is the resource slot.
    /api)
      printf '{"versions":["v1"]}\n'
      exit 0
      ;;
    /api/v1)
      printf '{"resources":[{"kind":"Pod","name":"pods","namespaced":true,"verbs":["get"]}]}\n'
      exit 0
      ;;
    /apis)
      printf '{"groups":[]}\n'
      exit 0
      ;;
  esac
fi

printf 'unexpected oc invocation: %s\n' "$*" >&2
exit 1
EOF
  chmod 0755 "${bin_dir}/oc"
}

# ---- scenario driver --------------------------------------------------------
#
# Each scenario gets its own SHARED_DIR and ARTIFACT_DIR. The guest kubeconfig
# is never provided and no OCM credentials exist, so resolve_hosted_kubeconfig
# always fails: whatever the condition summary produces, it produced it without
# guest access.

setup_scenario() {
  local name="$1"
  shift

  SCENARIO_DIR="${TEST_ROOT}/${name}"
  export SHARED_DIR="${SCENARIO_DIR}/shared"
  export ARTIFACT_DIR="${SCENARIO_DIR}/artifacts"
  export CLUSTER_PROFILE_DIR="${SCENARIO_DIR}/profile"
  export MOCK_STATE_DIR="${SCENARIO_DIR}/state"
  export MOCK_FIXTURE_DIR="${SCENARIO_DIR}/fixtures"
  mkdir -p "${SHARED_DIR}" "${ARTIFACT_DIR}" "${CLUSTER_PROFILE_DIR}" "${MOCK_STATE_DIR}"
  write_fixtures "${MOCK_FIXTURE_DIR}"
  write_oc_mock "${SCENARIO_DIR}/bin"

  # Reset every knob so one scenario's override cannot leak into the next.
  export MOCK_HC_FIXTURE=hc.json
  export MOCK_HCP_FIXTURE=hcp.json
  export MOCK_WHOAMI_FAIL=false
  export MOCK_HC_GET_FAIL=false
  export MOCK_HCP_GET_FAIL=false
  export MOCK_NP_GET_FAIL=false
  export CAPTURE_HCP_CONDITION_SUMMARY=true
  export HOSTED_CP=true
  export CLUSTER_TOPOLOGY=""
  export OCM_LOGIN_ENV=staging
  export CHANNEL_GROUP=stable
  export OPENSHIFT_VERSION=""
  export JOB_NAME=periodic-ci-rosa-e2e-hcp-ho-upgrade
  export BUILD_ID=1234567890

  # Management-cluster access as rosa-cluster-credentials-hypershift-mgmt
  # leaves it; no guest kubeconfig, by design.
  printf '%s\n' "${JOB_CLUSTER_ID}" > "${SHARED_DIR}/cluster-id"
  printf 'apiVersion: v1\nkind: Config\n' > "${SHARED_DIR}/hs-mc.kubeconfig"
  printf 'mc-sentinel\n' > "${SHARED_DIR}/mc-cluster-name"
  printf 'mcidsentinel\n' > "${SHARED_DIR}/mc-cluster-id"

  # Scenario overrides.
  while (($# > 0)); do
    eval "export $1"
    shift
  done
  SCENARIO_NAME="${name}"
}

exec_scenario() {
  local status=0
  PATH="${SCENARIO_DIR}/bin:${PATH}" bash "${COMMAND_SCRIPT}" \
    > "${SCENARIO_DIR}/stdout.log" 2> "${SCENARIO_DIR}/stderr.log" || status=$?

  # Every scenario must reach the guest-kubeconfig step and fail there, which
  # is what makes the assertions below evidence of guest independence.
  if [[ "${status}" == "0" ]]; then
    fail "${SCENARIO_NAME}: expected the step to fail on the missing guest kubeconfig"
  fi
  if ! grep -q "No kubeconfig in SHARED_DIR and no cluster-id\|No OCM credentials found" \
       "${SCENARIO_DIR}/stderr.log"; then
    sed -n '1,80p' "${SCENARIO_DIR}/stderr.log" >&2
    fail "${SCENARIO_NAME}: expected the guest kubeconfig resolution to be the failure"
  fi
}

run_scenario() {
  setup_scenario "$@"
  exec_scenario
}

# ---- test 1: capture succeeds without any guest access ----------------------

run_scenario happy-path
CONDITIONS="${SCENARIO_DIR}/artifacts/hcp-conditions/conditions.json"
assert_file_exists "${CONDITIONS}"
assert_file_equals "${SCENARIO_DIR}/artifacts/hcp-conditions/collection-status.txt" \
  "complete: all scoped condition reads succeeded"
assert_file_absent "${SCENARIO_DIR}/shared/kubeconfig"
pass "condition summary is captured with no guest kubeconfig and no guest credentials"

assert_jq "${CONDITIONS}" '.schema_version' '1'
assert_jq "${CONDITIONS}" '.phase' 'pre-deprovision'
assert_jq "${CONDITIONS}" '.job_name' 'periodic-ci-rosa-e2e-hcp-ho-upgrade'
assert_jq "${CONDITIONS}" '.reads | [.hosted_cluster, .hosted_control_plane, .node_pools] | all' 'true'
pass "summary records the capture phase and which scoped reads succeeded"

# ---- test 2: only allowlisted condition metadata is published ---------------

assert_jq "${CONDITIONS}" \
  '[.. | objects | keys[]] | unique | join(",")' \
  'build_id,captured_at,conditions,hosted_cluster,hosted_clusters,hosted_control_plane,hosted_control_planes,index,job_name,lastTransitionTime,node_pools,phase,reads,reason,schema_version,status,type'
pass "no field outside the condition allowlist appears in the summary"

assert_jq "${CONDITIONS}" '.hosted_clusters[0].conditions[0].type' 'Available'
assert_jq "${CONDITIONS}" '.hosted_clusters[0].conditions[0].status' 'False'
assert_jq "${CONDITIONS}" '.hosted_clusters[0].conditions[0].reason' 'WaitingForAvailable'
assert_jq "${CONDITIONS}" '.hosted_clusters[0].conditions[0].lastTransitionTime' '2026-12-19T10:11:12Z'
pass "well-formed conditions keep type, status, reason and transition timestamp"

assert_jq "${CONDITIONS}" '.hosted_clusters[0].conditions[1].reason' 'Unlisted'
assert_jq "${CONDITIONS}" '.hosted_clusters[0].conditions[2].status' 'Unknown'
assert_jq "${CONDITIONS}" '.hosted_clusters[0].conditions[2].reason' 'null'
assert_jq "${CONDITIONS}" '.hosted_clusters[0].conditions[2].lastTransitionTime' 'null'
pass "freeform reasons, out-of-band statuses and malformed timestamps are rejected"

# The case a character-class regex cannot catch: both values are token-shaped
# and would pass [A-Za-z0-9_.-]+, but neither is a controller-defined literal
# and both carry identifiers.
assert_jq "${CONDITIONS}" '.hosted_clusters[0].conditions[3].type' 'Unlisted'
assert_jq "${CONDITIONS}" '.hosted_clusters[0].conditions[3].reason' 'Unlisted'
assert_jq "${CONDITIONS}" '.hosted_clusters[0].conditions[3].status' 'False'
if grep -Eq '^[A-Za-z0-9_.-]+$' <<< "${TOKEN_SHAPED_TYPE}" &&
   grep -Eq '^[A-Za-z0-9_.-]+$' <<< "${TOKEN_SHAPED_REASON}"; then
  :
else
  fail "the token-shaped fixtures must satisfy the old character class to be a regression test"
fi
assert_tree_excludes "${SCENARIO_DIR}/artifacts" "${TOKEN_SHAPED_TYPE}"
assert_tree_excludes "${SCENARIO_DIR}/artifacts" "${TOKEN_SHAPED_REASON}"
assert_tree_excludes "${SCENARIO_DIR}/artifacts" "123456789012"
pass "token-shaped values that are not controller-defined literals are normalized away"

# Safe by construction: every published type and reason must be a literal that
# this script's own allowlists already contain. Parsed out of the step script
# so the invariant is checked against the shipped data, not a copy.
extract_allowlist() {
  local name="$1"
  sed -n "/^readonly ${name}='/,/'\$/p" "${COMMAND_SCRIPT}" \
    | sed -e "1s/^readonly ${name}='//" -e "\$s/'\$//"
}
ALLOWED_TYPES="$(extract_allowlist HCP_CONDITION_TYPE_ALLOWLIST)"
ALLOWED_REASONS="$(extract_allowlist HCP_CONDITION_REASON_ALLOWLIST)"
[[ "$(wc -l <<< "${ALLOWED_TYPES}")" -gt 50 ]] ||
  fail "failed to parse the condition type allowlist out of the step script"
[[ "$(wc -l <<< "${ALLOWED_REASONS}")" -gt 50 ]] ||
  fail "failed to parse the condition reason allowlist out of the step script"

while IFS= read -r value; do
  [[ -z "${value}" || "${value}" == "null" || "${value}" == "Unlisted" ]] && continue
  grep -qxF -- "${value}" <<< "${ALLOWED_TYPES}" ||
    fail "published condition type '${value}' is not in the step's own allowlist"
done < <(jq -r '[.. | objects | select(has("type")) | .type] | .[]' "${CONDITIONS}")

while IFS= read -r value; do
  [[ -z "${value}" || "${value}" == "null" || "${value}" == "Unlisted" ]] && continue
  grep -qxF -- "${value}" <<< "${ALLOWED_REASONS}" ||
    fail "published condition reason '${value}' is not in the step's own allowlist"
done < <(jq -r '[.. | objects | select(has("reason")) | .reason] | .[]' "${CONDITIONS}")

assert_jq "${CONDITIONS}" \
  '[.. | objects | select(has("status")) | .status] | map(select(. != "True" and . != "False" and . != "Unknown")) | length' '0'
assert_jq "${CONDITIONS}" \
  '[.. | objects | select(has("lastTransitionTime")) | .lastTransitionTime]
   | map(select(. != null and (test("\\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\\z") | not))) | length' '0'
pass "every published type, reason, status and timestamp is a value the step itself defines"

assert_tree_excludes "${SCENARIO_DIR}/artifacts" "${MESSAGE_SENTINEL}"
assert_tree_excludes "${SCENARIO_DIR}/artifacts" "${SPEC_SENTINEL}"
assert_tree_excludes "${SCENARIO_DIR}/artifacts" "${HC_NAMESPACE}"
assert_tree_excludes "${SCENARIO_DIR}/artifacts" "${HC_NAME}"
assert_tree_excludes "${SCENARIO_DIR}/artifacts" "mcidsentinel"
assert_tree_excludes "${SCENARIO_DIR}/artifacts" "apiVersion: v1"
pass "messages, specs, object names, namespaces and kubeconfig content stay out of the artifacts"

# ---- test 3: every read is confined to this job's own namespaces -----------

assert_file_equals "${SCENARIO_DIR}/state/hc-namespaces" "${HC_NAMESPACE}"
assert_file_equals "${SCENARIO_DIR}/state/hcp-namespaces" "${HC_NAMESPACE}-${HC_NAME}"
assert_file_equals "${SCENARIO_DIR}/state/np-namespaces" "${HC_NAMESPACE}"
pass "HostedCluster, HostedControlPlane and NodePool reads all target this job's namespaces"

# Proof there is no broad read: the mock refuses -A / --all-namespaces and
# records any attempt, and every recorded get must carry an explicit -n.
assert_file_absent "${SCENARIO_DIR}/state/cluster-wide-reads"
while IFS= read -r call; do
  [[ "${call}" == get\ * ]] || continue
  [[ "${call}" == *" -n "* ]] ||
    fail "a management-cluster read was not namespace-scoped: ${call}"
done < "${SCENARIO_DIR}/state/oc-calls"
pass "no cluster-wide read is attempted and every read is namespace-scoped"

# The namespace is derived from job metadata: nothing in the fixtures tells the
# step what namespace to use.
assert_file_equals "${SCENARIO_DIR}/state/hc-namespaces" "ocm-staging-${JOB_CLUSTER_ID}"
pass "the target namespace is derived as ocm-<OCM_LOGIN_ENV>-<cluster-id>, not discovered"

assert_jq "${CONDITIONS}" '.hosted_clusters | length' '1'
assert_jq "${CONDITIONS}" '.hosted_control_planes | length' '1'
assert_jq "${CONDITIONS}" '.node_pools | length' '2'
assert_jq "${CONDITIONS}" '[.node_pools[].conditions[].type] | join(",")' 'UpdatingVersion,Ready'
pass "this job's HostedCluster, HostedControlPlane and NodePools are summarized"

# ---- test 4: fail closed when the provisioned access or scope is missing ----

setup_scenario no-mgmt-access
rm -f "${SCENARIO_DIR}/shared/hs-mc.kubeconfig"
exec_scenario
assert_file_absent "${SCENARIO_DIR}/artifacts/hcp-conditions/conditions.json"
assert_file_equals "${SCENARIO_DIR}/artifacts/hcp-conditions/collection-status.txt" \
  "skipped: management cluster access unavailable"
assert_file_absent "${SCENARIO_DIR}/state/oc-calls"
pass "without the provisioned management kubeconfig the step skips and reads nothing"

setup_scenario no-cluster-id
rm -f "${SCENARIO_DIR}/shared/cluster-id"
exec_scenario
assert_file_absent "${SCENARIO_DIR}/artifacts/hcp-conditions/conditions.json"
assert_file_equals "${SCENARIO_DIR}/artifacts/hcp-conditions/collection-status.txt" \
  "skipped: no cluster-id for this job"
assert_file_absent "${SCENARIO_DIR}/state/oc-calls"
pass "without a job cluster-id there is no namespace to scope to, so the step skips"

# ---- test 5: fail closed when identity or permissions are missing -----------

run_scenario no-identity MOCK_WHOAMI_FAIL=true
assert_file_absent "${SCENARIO_DIR}/artifacts/hcp-conditions/conditions.json"
assert_file_equals "${SCENARIO_DIR}/artifacts/hcp-conditions/collection-status.txt" \
  "skipped: management cluster identity unavailable"
pass "an unusable management kubeconfig publishes a status only"

run_scenario namespace-not-readable MOCK_HC_GET_FAIL=true
assert_file_absent "${SCENARIO_DIR}/artifacts/hcp-conditions/conditions.json"
assert_file_equals "${SCENARIO_DIR}/artifacts/hcp-conditions/collection-status.txt" \
  "skipped: job namespace not readable"
assert_file_absent "${SCENARIO_DIR}/state/hcp-namespaces"
pass "a denied read of this job's namespace publishes a status only"

run_scenario partial-reads MOCK_NP_GET_FAIL=true
assert_jq "${SCENARIO_DIR}/artifacts/hcp-conditions/conditions.json" '.reads.node_pools' 'false'
assert_jq "${SCENARIO_DIR}/artifacts/hcp-conditions/conditions.json" '.node_pools | length' '0'
assert_file_equals "${SCENARIO_DIR}/artifacts/hcp-conditions/collection-status.txt" \
  "partial: hosted_control_plane=true node_pools=false"
pass "a partially denied capture is published as partial, not as an empty success"

# ---- test 6: ambiguous target ----------------------------------------------

run_scenario empty-namespace MOCK_HC_FIXTURE=hc-empty.json
assert_file_absent "${SCENARIO_DIR}/artifacts/hcp-conditions/conditions.json"
assert_file_equals "${SCENARIO_DIR}/artifacts/hcp-conditions/collection-status.txt" \
  "skipped: ambiguous HostedCluster target"
assert_file_absent "${SCENARIO_DIR}/state/hcp-namespaces"
pass "an empty job namespace is an ambiguous target and stops before any further read"

run_scenario two-hostedclusters MOCK_HC_FIXTURE=hc-two.json
assert_file_absent "${SCENARIO_DIR}/artifacts/hcp-conditions/conditions.json"
assert_file_equals "${SCENARIO_DIR}/artifacts/hcp-conditions/collection-status.txt" \
  "skipped: ambiguous HostedCluster target"
assert_file_absent "${SCENARIO_DIR}/state/hcp-namespaces"
pass "two HostedClusters in the job namespace abort before any further read"

# ---- test 7: the derived control plane namespace stays under the job prefix -

run_scenario hostile-hc-name MOCK_HC_FIXTURE=hc-hostile-name.json
assert_file_absent "${SCENARIO_DIR}/state/cluster-wide-reads"
while IFS= read -r ns; do
  [[ "${ns}" == "${HC_NAMESPACE}-"* ]] ||
    fail "a control plane namespace escaped this job's prefix: ${ns}"
done < "${SCENARIO_DIR}/state/hcp-namespaces"
assert_tree_excludes "${SCENARIO_DIR}/artifacts" "${FOREIGN_SENTINEL}"
pass "a hostile HostedCluster name cannot move reads outside this job's namespace prefix"

# ---- test 8: a truncated management kubeconfig is not trusted ---------------
#
# A failed credentials fetch must not leave a kubeconfig that oc would resolve
# to the pod's in-cluster service account, which would aim management-cluster
# reads at the CI build cluster.

setup_scenario empty-mgmt-kubeconfig
: > "${SCENARIO_DIR}/shared/hs-mc.kubeconfig"
exec_scenario
assert_file_absent "${SCENARIO_DIR}/artifacts/hcp-conditions/conditions.json"
assert_file_equals "${SCENARIO_DIR}/artifacts/hcp-conditions/collection-status.txt" \
  "skipped: management cluster access unavailable"
assert_file_absent "${SCENARIO_DIR}/state/oc-calls"
assert_file_absent "${SCENARIO_DIR}/artifacts/management"
pass "an empty management kubeconfig is rejected and issues no reads at all"

# ---- test 9: the capture stays opt-in ---------------------------------------

setup_scenario opt-out-by-default
unset CAPTURE_HCP_CONDITION_SUMMARY
exec_scenario
assert_file_absent "${SCENARIO_DIR}/artifacts/hcp-conditions"
assert_file_absent "${SCENARIO_DIR}/state/oc-calls"
pass "the capture is off when the step is not opted in, and issues no reads"

run_scenario opt-in-ignored-on-classic HOSTED_CP=false
assert_file_absent "${SCENARIO_DIR}/artifacts/hcp-conditions"
assert_file_absent "${SCENARIO_DIR}/state/oc-calls"
pass "the opt-in is ignored on non-HCP topologies"

# ---- test 10: the opt-in does not perturb the shared snapshot path ---------
#
# The capture reuses resolve_management_kubeconfig, which the pre-existing
# management snapshot also uses, so an end-to-end run with a usable guest
# kubeconfig must produce byte-identical pre-existing artifacts whether the
# opt-in is on or off, and must leave ${SHARED_DIR}/hs-mc.kubeconfig alone.

run_full_scenario() {
  local status=0
  printf 'apiVersion: v1\nkind: Config\n' > "${SCENARIO_DIR}/shared/kubeconfig"
  PATH="${SCENARIO_DIR}/bin:${PATH}" bash "${COMMAND_SCRIPT}" \
    > "${SCENARIO_DIR}/stdout.log" 2> "${SCENARIO_DIR}/stderr.log" || status=$?
  [[ "${status}" == "0" ]] || {
    sed -n '1,60p' "${SCENARIO_DIR}/stderr.log" >&2
    fail "${SCENARIO_NAME}: expected the step to succeed, got exit ${status}"
  }
}

normalize_artifacts() {
  local dir="$1" out="$2"
  : > "${out}"
  while IFS= read -r f; do
    printf '=== %s\n' "${f#"${dir}/"}" >> "${out}"
    if [[ "${f}" == *.json ]]; then
      jq -S 'if type == "object" then del(.captured_at) else . end' "${f}" >> "${out}" 2>/dev/null ||
        cat "${f}" >> "${out}"
    else
      cat "${f}" >> "${out}"
    fi
  done < <(find "${dir}" -type f | sort)
}

setup_scenario shared-path-opt-out
unset CAPTURE_HCP_CONDITION_SUMMARY
MC_BEFORE="$(sha256sum < "${SCENARIO_DIR}/shared/hs-mc.kubeconfig")"
run_full_scenario
assert_file_exists "${SCENARIO_DIR}/artifacts/api-resources.json"
assert_file_exists "${SCENARIO_DIR}/artifacts/crds.json"
assert_file_exists "${SCENARIO_DIR}/artifacts/metadata.json"
assert_file_exists "${SCENARIO_DIR}/artifacts/management/metadata.json"
assert_file_absent "${SCENARIO_DIR}/artifacts/hcp-conditions"
[[ "$(sha256sum < "${SCENARIO_DIR}/shared/hs-mc.kubeconfig")" == "${MC_BEFORE}" ]] ||
  fail "the opt-out run modified the shared management kubeconfig"
if compgen -G "${SCENARIO_DIR}/shared/.hs-mc.kubeconfig.*" > /dev/null; then
  fail "a staged kubeconfig was left in SHARED_DIR"
fi
normalize_artifacts "${SCENARIO_DIR}/artifacts" "${TEST_ROOT}/artifacts-off.txt"
cp "${SCENARIO_DIR}/stderr.log" "${TEST_ROOT}/stderr-off.log"
pass "with the opt-in off the step still produces the pre-existing snapshot artifacts only"

setup_scenario shared-path-opt-in
run_full_scenario
cp "${SCENARIO_DIR}/stderr.log" "${TEST_ROOT}/stderr-on.log"
normalize_artifacts "${SCENARIO_DIR}/artifacts/management" "${TEST_ROOT}/mgmt-on.txt"
assert_file_exists "${SCENARIO_DIR}/artifacts/hcp-conditions/conditions.json"
rm -rf "${SCENARIO_DIR}/artifacts/hcp-conditions"
normalize_artifacts "${SCENARIO_DIR}/artifacts" "${TEST_ROOT}/artifacts-on.txt"
if ! diff -u "${TEST_ROOT}/artifacts-off.txt" "${TEST_ROOT}/artifacts-on.txt" > "${TEST_ROOT}/artifacts.diff"; then
  sed -n '1,60p' "${TEST_ROOT}/artifacts.diff" >&2
  fail "enabling the opt-in changed the pre-existing snapshot artifacts"
fi
pass "enabling the opt-in adds hcp-conditions and changes nothing else"

# ---- test 11: no tracing and no new credential route -----------------------

if grep -Eq '^[[:space:]]*set[[:space:]]+-o?[[:space:]]*x|^[[:space:]]*set[[:space:]]+-[a-z]*x' "${COMMAND_SCRIPT}"; then
  fail "the step must not enable shell tracing: it would echo credentials into the public build log"
fi
# Only the lines the opt-in adds are in scope here: the pre-existing snapshot
# already logs the management cluster id, and this change does not alter that.
normalize_log() {
  sed -e 's/\x1b\[[0-9;]*m//g' \
      -e 's/^[0-9]\{2\}-[0-9]\{2\}-[0-9]\{4\}T[0-9:]\{8\} *//' \
      -e "s#${TEST_ROOT}/[^/ ]*#SCENARIO#g" "$1" | sort -u
}
comm -13 <(normalize_log "${TEST_ROOT}/stderr-off.log") \
         <(normalize_log "${TEST_ROOT}/stderr-on.log") > "${TEST_ROOT}/log-delta.txt"
[[ -s "${TEST_ROOT}/log-delta.txt" ]] ||
  fail "expected the opt-in to add at least one log line"
while IFS= read -r line; do
  for sentinel in "${MESSAGE_SENTINEL}" "${SPEC_SENTINEL}" "${TOKEN_SHAPED_TYPE}" \
                  "${TOKEN_SHAPED_REASON}" "${HC_NAMESPACE}" "${HC_NAME}" \
                  "${JOB_CLUSTER_ID}" "mcidsentinel" "${FOREIGN_SENTINEL}"; do
    if [[ "${line}" == *"${sentinel}"* ]]; then
      fail "the opt-in added a log line carrying '${sentinel}': ${line}"
    fi
  done
done < "${TEST_ROOT}/log-delta.txt"
grep -q "credentials:" "${REF_FILE}" &&
  fail "the step must not gain a credential mount; it reuses the cluster profile only"
pass "no shell tracing, no sentinel in the build log, and no new credential route"

# ---- test 12: registry wiring -------------------------------------------------

grep -q 'name: CAPTURE_HCP_CONDITION_SUMMARY' "${REF_FILE}" ||
  fail "CAPTURE_HCP_CONDITION_SUMMARY is not declared in ${REF_FILE}"
yq -e '.ref.env[] | select(.name == "CAPTURE_HCP_CONDITION_SUMMARY") | select(.default == "false")' \
  "${REF_FILE}" > /dev/null || fail "CAPTURE_HCP_CONDITION_SUMMARY must default to \"false\""
yq -e '.workflow.steps.env.CAPTURE_HCP_CONDITION_SUMMARY == "true"' "${WORKFLOW_FILE}" > /dev/null ||
  fail "the ho-upgrade workflow must opt in to CAPTURE_HCP_CONDITION_SUMMARY"
yq -e '[.workflow.steps.post[] | (.ref // .chain)] | join(",")
       | test("rosa-gap-analysis-api-resources-and-crd.*rosa-cluster-deprovision")' \
  "${WORKFLOW_FILE}" > /dev/null ||
  fail "the gap-analysis step must still run before rosa-cluster-deprovision"
pass "the opt-in is declared, defaults off, and is enabled on a pre-deprovision step"

# ---- test 13: the real staging consumer inherits the opt-in -----------------
#
# ci-operator resolves a test's env over the workflow's, so a consumer that set
# CAPTURE_HCP_CONDITION_SUMMARY itself would silently override the workflow.

yq -e '[.tests[] | select(.steps.workflow == "rosa-e2e-hcp-ho-upgrade") | .as] | length >= 1' \
  "${CONSUMER_CONFIG}" > /dev/null ||
  fail "${CONSUMER_CONFIG} no longer drives the rosa-e2e-hcp-ho-upgrade workflow"
assert_yq() {
  local expr="$1" want="$2" desc="$3" got
  got="$(yq "${expr}" "${CONSUMER_CONFIG}")"
  [[ "${got}" == "${want}" ]] || fail "${desc}: expected '${want}', got '${got}'"
}
STAGING='[.tests[] | select(.as == "rosa-hcp-ho-upgrade-staging")]'
assert_yq "${STAGING} | length" "1" "exactly one staging HO upgrade test"
assert_yq "${STAGING} | .[0].steps.workflow" "rosa-e2e-hcp-ho-upgrade" \
  "the staging test must run the ho-upgrade workflow"
assert_yq "${STAGING} | .[0].steps.env.HOSTED_CP" "true" \
  "the staging test must be an HCP job for the opt-in to apply"
assert_yq "${STAGING} | .[0].steps.env.OCM_LOGIN_ENV" "staging" \
  "the staging test must target the staging OCM environment"
assert_yq '[.tests[] | select(.steps.workflow == "rosa-e2e-hcp-ho-upgrade")
            | .steps.env | has("CAPTURE_HCP_CONDITION_SUMMARY")] | map(select(.)) | length' \
  "0" "no consumer may override CAPTURE_HCP_CONDITION_SUMMARY and mask the workflow opt-in"
# A test-level post: replaces the workflow's post phase outright, which would
# drop the gap-analysis step and with it the capture.
assert_yq '[.tests[] | select(.steps.workflow == "rosa-e2e-hcp-ho-upgrade")
            | .steps | has("post")] | map(select(.)) | length' \
  "0" "no consumer may define a test-level post: that replaces the workflow post phase"
pass "the staging HO upgrade job inherits the workflow opt-in and does not override it"

echo
echo "All ${PASSED} checks passed."
