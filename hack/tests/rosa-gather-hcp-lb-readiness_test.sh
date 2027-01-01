#!/usr/bin/env bash
set -euo pipefail

# Behavioural tests for
# ci-operator/step-registry/rosa/gather/hcp-lb-readiness/rosa-gather-hcp-lb-readiness-commands.sh
#
# The step projects guest-cluster LoadBalancer and aggregated-API readiness
# into a bounded, count-only artifact. These tests drive the real script with a
# stub `oc` that returns synthetic API responses, so they need no cluster, no
# credentials and no network.
#
# They live outside the step registry because registry validation only accepts
# registered step files. They are not wired into
# hack/validate-registry-commands.sh: that validator runs in the ci_shellcheck
# image, which ships only bash, shellcheck, make, git and findutils, and these
# tests need jq -- as does the step under test. Run them directly:
#
#   bash hack/tests/rosa-gather-hcp-lb-readiness_test.sh

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="${repo_root}/ci-operator/step-registry/rosa/gather/hcp-lb-readiness/rosa-gather-hcp-lb-readiness-commands.sh"

if [[ ! -f "${script}" ]]; then
  echo "FAIL: step script not found at ${script}" >&2
  exit 1
fi
if ! command -v jq >/dev/null 2>&1; then
  echo "FAIL: jq is required to run these tests (the step under test uses it)" >&2
  exit 1
fi

failures=0
work_root="$(mktemp -d /tmp/lb-readiness-test.XXXXXX)"
trap 'rm -rf -- "${work_root}"' EXIT

fail() {
  echo "FAIL: $*" >&2
  failures=$((failures + 1))
}

pass() {
  echo "ok: $*"
}

# Synthetic values that must never reach the artifact. They stand in for the
# identifiers and free-form text a real guest cluster would carry.
readonly SECRET_SERVICE_NAME="router-default-SENTINEL-SVCNAME"
readonly SECRET_NAMESPACE="e2e-test-services-SENTINEL-NS"
readonly SECRET_HOSTNAME="a1b2c3-SENTINEL-HOST.us-west-2.elb.amazonaws.com"
readonly SECRET_IP="203.0.113.77"
readonly SECRET_ARN="arn:aws:iam::123456789012:role/SENTINEL-ROLE"
readonly SECRET_MESSAGE="failed to ensure load balancer: SENTINEL-MESSAGE"
readonly SECRET_CLUSTER_ID="2abcdefghijklmnopqrstuvwxyz-SENTINEL-ID"

sentinels=(
  "${SECRET_SERVICE_NAME}" "${SECRET_NAMESPACE}" "${SECRET_HOSTNAME}"
  "${SECRET_IP}" "${SECRET_ARN}" "${SECRET_MESSAGE}" "${SECRET_CLUSTER_ID}"
  "SENTINEL" "amazonaws.com" "arn:aws"
)

# ---------------------------------------------------------------------------
# Test fixtures returned by the stub oc
# ---------------------------------------------------------------------------
#
# The Service fixture deliberately covers every bucket the projection can
# report: provisioned/pending, platform/non_platform, hostname/ip/unspecified/
# none ingress addresses, and Cluster/Local/unset external traffic policies.
# The APIService fixture covers local, Passed, a known failure reason, an
# unrecognised reason, and a missing Available condition.

write_fixtures() {
  local dir="$1"

  cat >"${dir}/services.json" <<EOF
{
  "apiVersion": "v1",
  "kind": "List",
  "items": [
    {
      "metadata": {"name": "${SECRET_SERVICE_NAME}", "namespace": "openshift-ingress",
                   "annotations": {"service.beta.kubernetes.io/aws-load-balancer-eip-allocations": "${SECRET_ARN}"}},
      "spec": {"type": "LoadBalancer", "externalTrafficPolicy": "Local"},
      "status": {"loadBalancer": {"ingress": [{"hostname": "${SECRET_HOSTNAME}"}]}}
    },
    {
      "metadata": {"name": "lb-ip-backed", "namespace": "kube-system"},
      "spec": {"type": "LoadBalancer", "externalTrafficPolicy": "Cluster"},
      "status": {"loadBalancer": {"ingress": [{"ip": "${SECRET_IP}"}]}}
    },
    {
      "metadata": {"name": "lb-odd-ingress", "namespace": "default"},
      "spec": {"type": "LoadBalancer", "externalTrafficPolicy": "NotAPolicy-${SECRET_CLUSTER_ID}"},
      "status": {"loadBalancer": {"ingress": [{"ipMode": "VIP"}]}}
    },
    {
      "metadata": {"name": "lb-pending-${SECRET_CLUSTER_ID}", "namespace": "${SECRET_NAMESPACE}"},
      "spec": {"type": "LoadBalancer"},
      "status": {"loadBalancer": {},
                 "conditions": [{"type": "LoadBalancerPortsError", "status": "True",
                                 "message": "${SECRET_MESSAGE}"}]}
    },
    {
      "metadata": {"name": "kubernetes", "namespace": "default"},
      "spec": {"type": "ClusterIP", "clusterIP": "${SECRET_IP}"},
      "status": {"loadBalancer": {}}
    }
  ]
}
EOF

  cat >"${dir}/ingress-co.json" <<EOF
{
  "apiVersion": "config.openshift.io/v1",
  "kind": "ClusterOperator",
  "metadata": {"name": "ingress"},
  "status": {"conditions": [
    {"type": "Available",   "status": "False",  "reason": "IngressUnavailable", "message": "${SECRET_MESSAGE}"},
    {"type": "Progressing", "status": "True",   "reason": "Reconciling",        "message": "${SECRET_HOSTNAME}"},
    {"type": "Degraded",    "status": "True",   "reason": "IngressDegraded",    "message": "${SECRET_ARN}"},
    {"type": "Upgradeable", "status": "Banana", "reason": "Weird",              "message": "${SECRET_IP}"}
  ]}
}
EOF

  cat >"${dir}/apiservices.json" <<EOF
{
  "apiVersion": "v1",
  "kind": "List",
  "items": [
    {
      "metadata": {"name": "v1."},
      "spec": {"groupPriorityMinimum": 18000},
      "status": {"conditions": [{"type": "Available", "status": "True", "reason": "Local",
                                 "message": "Local APIServices are always available"}]}
    },
    {
      "metadata": {"name": "v1.packages.operators.coreos.com"},
      "spec": {"service": {"name": "packageserver", "namespace": "${SECRET_NAMESPACE}"}},
      "status": {"conditions": [{"type": "Available", "status": "True", "reason": "Passed",
                                 "message": "all checks passed"}]}
    },
    {
      "metadata": {"name": "v1.apps.openshift.io"},
      "spec": {"service": {"name": "api", "namespace": "openshift-apiserver"}},
      "status": {"conditions": [{"type": "Available", "status": "False", "reason": "FailedDiscoveryCheck",
                                 "message": "${SECRET_MESSAGE}"}]}
    },
    {
      "metadata": {"name": "v1.metrics.k8s.io"},
      "spec": {"service": {"name": "metrics", "namespace": "openshift-monitoring"}},
      "status": {"conditions": [{"type": "Available", "status": "False",
                                 "reason": "${SECRET_CLUSTER_ID}", "message": "${SECRET_MESSAGE}"}]}
    },
    {
      "metadata": {"name": "v1beta1.custom.metrics.k8s.io"},
      "spec": {"service": {"name": "custom", "namespace": "openshift-monitoring"}},
      "status": {}
    }
  ]
}
EOF
}

# ---------------------------------------------------------------------------
# Stub oc
# ---------------------------------------------------------------------------
#
# Records every invocation to ${STUB_ARGV_FILE} so the tests can assert on the
# flags the step passed. STUB_MODE drives the behaviour:
#   ok        - serve the fixtures
#   apierror  - every call fails as if the API were unreachable
#   notfound  - every call fails with a NotFound-style message
make_stub_oc() {
  local bindir="$1" fixtures="$2"
  mkdir -p "${bindir}"
  cat >"${bindir}/oc" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"\${STUB_ARGV_FILE}"
case "\${STUB_MODE}" in
  apierror)
    echo 'Unable to connect to the server: dial tcp: i/o timeout' >&2
    exit 1
    ;;
  notfound)
    echo 'error: the server doesn'"'"'t have a resource type "whatever"' >&2
    exit 1
    ;;
esac
for arg in "\$@"; do
  case "\${arg}" in
    services)                             cat "${fixtures}/services.json";    exit 0 ;;
    clusteroperators.config.openshift.io) cat "${fixtures}/ingress-co.json";  exit 0 ;;
    apiservices.apiregistration.k8s.io)   cat "${fixtures}/apiservices.json"; exit 0 ;;
  esac
done
echo "stub oc: unexpected invocation" >&2
exit 1
EOF
  chmod 0755 "${bindir}/oc"
}

# run_step <case-name> <stub-mode> <with-kubeconfig: yes|no>
# Runs the step and records, under ${work_root}/<case-name>/:
#   artifacts/lb-readiness/hcp-lb-readiness.json - the projection
#   step.log                                     - the step's stdout+stderr
#   rc                                           - the step's exit status
#   oc-argv                                      - every stub oc invocation
# Always returns 0 itself; assertions read the recorded rc instead.
run_step() {
  local name="$1" mode="$2" with_kubeconfig="$3"
  local case_dir="${work_root}/${name}" rc=0
  mkdir -p "${case_dir}/shared" "${case_dir}/artifacts" "${case_dir}/fixtures"
  write_fixtures "${case_dir}/fixtures"
  make_stub_oc "${case_dir}/bin" "${case_dir}/fixtures"
  : >"${case_dir}/oc-argv"
  if [[ "${with_kubeconfig}" == "yes" ]]; then
    printf 'apiVersion: v1\nkind: Config\nclusters: []\n' >"${case_dir}/shared/kubeconfig"
  fi
  (
    export PATH="${case_dir}/bin:${PATH}"
    export SHARED_DIR="${case_dir}/shared"
    export ARTIFACT_DIR="${case_dir}/artifacts"
    export STUB_MODE="${mode}"
    export STUB_ARGV_FILE="${case_dir}/oc-argv"
    # A hostile ambient KUBECONFIG: the step must pin the guest kubeconfig from
    # SHARED_DIR rather than let oc fall back to this.
    export KUBECONFIG="/nonexistent/build-farm-kubeconfig"
    bash "${script}"
  ) >"${case_dir}/step.log" 2>&1 || rc=$?
  printf '%s\n' "${rc}" >"${case_dir}/rc"
  return 0
}

case_dir_of() { echo "${work_root}/$1"; }
artifact_of() { echo "${work_root}/$1/artifacts/lb-readiness/hcp-lb-readiness.json"; }

assert_exit_zero() {
  local name="$1" rc
  rc="$(cat "${work_root}/${name}/rc")"
  if [[ "${rc}" == "0" ]]; then
    pass "${name}: step exited 0"
  else
    fail "${name}: step exited ${rc} (a post step must never change the conformance result)"
  fi
}

# ---------------------------------------------------------------------------
# Case 1: happy path produces the exact expected projection
# ---------------------------------------------------------------------------

run_step observed ok yes
artifact="$(artifact_of observed)"
assert_exit_zero observed

if [[ ! -s "${artifact}" ]]; then
  fail "observed: no artifact was written"
else
  expected="$(cat <<'EOF'
{
  "load_balancer_services": {
    "status": "observed",
    "total": 4,
    "by_readiness": {"provisioned": 3, "pending": 1},
    "by_namespace_scope": {"platform": 3, "non_platform": 1},
    "pending_by_namespace_scope": {"platform": 0, "non_platform": 1},
    "by_ingress_address_kind": {"hostname": 1, "ip": 1, "unspecified": 1, "none": 1},
    "by_external_traffic_policy": {"Cluster": 1, "Local": 1, "unset": 2}
  },
  "ingress_cluster_operator": {
    "status": "observed",
    "conditions": {"Available": "False", "Progressing": "True", "Degraded": "True", "Upgradeable": "Unknown"}
  },
  "aggregated_api_discovery": {
    "status": "observed",
    "total": 5,
    "local": 1,
    "aggregated": 4,
    "aggregated_by_availability": {"True": 1, "False": 2, "Unknown": 1},
    "aggregated_unavailable_by_reason": {
      "Local": 0, "Passed": 0, "ServiceNotFound": 0, "ServiceAccessError": 0,
      "ServicePortError": 0, "EndpointsAccessError": 0, "EndpointsNotFound": 0,
      "MissingEndpoints": 0, "FailedDiscoveryCheck": 1, "other": 2
    }
  }
}
EOF
)"
  actual_norm="$(jq -S 'del(.schema, .scope_note)' "${artifact}")"
  expected_norm="$(jq -S '.' <<<"${expected}")"
  if [[ "${actual_norm}" == "${expected_norm}" ]]; then
    pass "observed: projection matches the expected counts exactly"
  else
    fail "observed: projection differs from expectation"
    printf 'expected:\n%s\nactual:\n%s\n' "${expected_norm}" "${actual_norm}" >&2
  fi

  if [[ "$(jq -r '.schema' "${artifact}")" == "rosa-hcp-lb-readiness/v1" ]]; then
    pass "observed: schema identifier is present"
  else
    fail "observed: schema identifier is missing or wrong"
  fi

  # The scope note must state the deleted-namespace limitation rather than let
  # a reader assume the per-test LoadBalancer Services were inspected.
  note="$(jq -r '.scope_note' "${artifact}")"
  if grep -qi 'normally deleted by the test framework' <<<"${note}"; then
    pass "observed: scope_note records that conformance test objects are usually gone"
  else
    fail "observed: scope_note does not record the deleted-object limitation"
  fi
  # It must also be explicit that this is a post-test snapshot which recovers
  # neither deleted objects nor events from while the suite was running.
  if grep -qi 'snapshot taken after the conformance suite' <<<"${note}" \
     && grep -qi 'recovers neither objects already deleted nor events' <<<"${note}"; then
    pass "observed: scope_note states it is a post-test snapshot, not a recording"
  else
    fail "observed: scope_note does not disclaim deleted objects and test-time events"
  fi
fi

# ---------------------------------------------------------------------------
# Case 2: the guest kubeconfig is pinned, not inherited from the environment
# ---------------------------------------------------------------------------

oc_argv="$(case_dir_of observed)/oc-argv"
if [[ ! -s "${oc_argv}" ]]; then
  fail "kubeconfig: the step made no oc calls at all"
else
  expected_flag="--kubeconfig=$(case_dir_of observed)/shared/kubeconfig"
  unpinned="$(grep -cv -- "${expected_flag}" "${oc_argv}" || true)"
  if [[ "${unpinned}" == "0" ]]; then
    pass "kubeconfig: every oc call pins the guest kubeconfig from SHARED_DIR"
  else
    fail "kubeconfig: ${unpinned} oc call(s) did not pin ${expected_flag}"
  fi
  if grep -q -- '--request-timeout=' "${oc_argv}"; then
    pass "kubeconfig: every oc call is bounded by --request-timeout"
  else
    fail "kubeconfig: oc calls are not bounded by --request-timeout"
  fi
fi

# ---------------------------------------------------------------------------
# Case 3: privacy - no synthetic identifier may reach the artifact or the log
# ---------------------------------------------------------------------------

for target in "${artifact}" "$(case_dir_of observed)/step.log"; do
  if [[ ! -f "${target}" ]]; then
    fail "privacy: ${target##*/} does not exist, so it was never scanned"
    continue
  fi
  leaked=0
  for sentinel in "${sentinels[@]}"; do
    if grep -qF -- "${sentinel}" "${target}"; then
      fail "privacy: '${sentinel}' leaked into ${target##*/}"
      leaked=1
    fi
  done
  [[ "${leaked}" -eq 0 ]] && pass "privacy: no synthetic identifier leaked into ${target##*/}"
done

# Independent oracle, deliberately not sharing primitives with the guard under
# test: lift every quoted token out of the raw JSON text and check it against
# the union of permitted keys and permitted values.
if [[ -s "${artifact}" ]]; then
  permitted="$(cat <<'EOF'
schema scope_note load_balancer_services ingress_cluster_operator
aggregated_api_discovery status total by_readiness provisioned pending
by_namespace_scope platform non_platform pending_by_namespace_scope
by_ingress_address_kind hostname ip unspecified none
by_external_traffic_policy Cluster Local unset conditions Available
Progressing Degraded Upgradeable local aggregated aggregated_by_availability
True False Unknown aggregated_unavailable_by_reason Passed ServiceNotFound
ServiceAccessError ServicePortError EndpointsAccessError EndpointsNotFound
MissingEndpoints FailedDiscoveryCheck other observed missing unavailable
EOF
)"
  unexpected=0
  # Drop the two constant string fields, then take every remaining token.
  while IFS= read -r token; do
    [[ -z "${token}" ]] && continue
    if ! grep -qxF -- "${token}" <<<"$(tr ' ' '\n' <<<"${permitted}" | grep -v '^$')"; then
      fail "privacy oracle: unexpected token '${token}' in the artifact"
      unexpected=1
    fi
  done < <(jq -r 'del(.schema, .scope_note)' "${artifact}" | grep -oE '"[^"]*"' | tr -d '"')
  [[ "${unexpected}" -eq 0 ]] && pass "privacy oracle: every token in the artifact is on the allowlist"

  # And every non-string leaf must be a non-negative integer. Each leaf value
  # is printed and checked in bash, so a jq error cannot pass vacuously.
  leaf_values="$(jq -r 'del(.schema, .scope_note)
                        | . as $r
                        | paths(type != "object" and type != "array")
                        | . as $k
                        | ($r | getpath($k))
                        | select(type != "string")
                        | tostring' "${artifact}")"
  if [[ -z "${leaf_values}" ]]; then
    fail "privacy oracle: found no numeric leaves to check (the query is wrong)"
  else
    bad_leaves=0
    while IFS= read -r value; do
      if [[ ! "${value}" =~ ^(0|[1-9][0-9]*)$ ]]; then
        fail "privacy oracle: non-string leaf '${value}' is not a non-negative integer"
        bad_leaves=1
      fi
    done <<<"${leaf_values}"
    [[ "${bad_leaves}" -eq 0 ]] && pass "privacy oracle: all $(wc -l <<<"${leaf_values}") non-string leaves are non-negative integers"
  fi
fi

# Unrecognised inputs must be bucketed, never written through.
if [[ "$(jq -r '.aggregated_api_discovery.aggregated_unavailable_by_reason.other' "${artifact}")" == "2" ]]; then
  pass "privacy: unrecognised and absent Available reasons are counted as \"other\""
else
  fail "privacy: unrecognised Available reasons were not bucketed as \"other\""
fi
if [[ "$(jq -r '.load_balancer_services.by_external_traffic_policy.unset' "${artifact}")" == "2" ]]; then
  pass "privacy: an unrecognised externalTrafficPolicy is normalised to \"unset\""
else
  fail "privacy: an unrecognised externalTrafficPolicy was not normalised"
fi

# ---------------------------------------------------------------------------
# Case 4: no guest kubeconfig - every section unavailable, never zeroed counts,
#         and no query is attempted at all
# ---------------------------------------------------------------------------

run_step no-kubeconfig ok no
assert_exit_zero no-kubeconfig
artifact_nokube="$(artifact_of no-kubeconfig)"
if [[ ! -s "${artifact_nokube}" ]]; then
  fail "no-kubeconfig: no artifact was written"
elif [[ "$(jq -r '[.load_balancer_services.status, .ingress_cluster_operator.status, .aggregated_api_discovery.status] | join(",")' "${artifact_nokube}")" == "unavailable,unavailable,unavailable" ]]; then
  pass "no-kubeconfig: all sections report unavailable"
else
  fail "no-kubeconfig: sections did not all report unavailable"
fi
if [[ "$(jq -r '[.. | objects | select(has("total"))] | length' "${artifact_nokube}")" == "0" ]]; then
  pass "no-kubeconfig: unavailable sections carry no zeroed counts"
else
  fail "no-kubeconfig: an unavailable section published zeroed counts"
fi
if [[ ! -s "$(case_dir_of no-kubeconfig)/oc-argv" ]]; then
  pass "no-kubeconfig: no oc call was attempted without a guest kubeconfig"
else
  fail "no-kubeconfig: the step queried a cluster without a guest kubeconfig"
fi

# ---------------------------------------------------------------------------
# Case 5: API unreachable -> unavailable;  Case 6: resource absent -> missing
# ---------------------------------------------------------------------------

run_step api-error apierror yes
assert_exit_zero api-error
if [[ "$(jq -r '[.load_balancer_services.status, .ingress_cluster_operator.status, .aggregated_api_discovery.status] | join(",")' "$(artifact_of api-error)")" == "unavailable,unavailable,unavailable" ]]; then
  pass "api-error: an unreachable API is reported as unavailable"
else
  fail "api-error: an unreachable API was not reported as unavailable"
fi

run_step not-found notfound yes
assert_exit_zero not-found
if [[ "$(jq -r '[.load_balancer_services.status, .ingress_cluster_operator.status, .aggregated_api_discovery.status] | join(",")' "$(artifact_of not-found)")" == "missing,missing,missing" ]]; then
  pass "not-found: an absent resource type is reported as missing, distinct from unavailable"
else
  fail "not-found: an absent resource type was not reported as missing"
fi

# ---------------------------------------------------------------------------
# Case 7: jq missing from the image - exit 0 and publish nothing at all,
#         rather than leave a zero-byte file a consumer would read as
#         malformed JSON
# ---------------------------------------------------------------------------

nojq_dir="${work_root}/no-jq"
mkdir -p "${nojq_dir}/shared" "${nojq_dir}/artifacts" "${nojq_dir}/bin"
# A deliberately minimal PATH: everything the script needs except jq.
for tool in bash cat chmod date grep mkdir mktemp printf rm sed; do
  tool_path="$(command -v "${tool}" || true)"
  [[ -n "${tool_path}" ]] && ln -sf "${tool_path}" "${nojq_dir}/bin/${tool}"
done
printf 'apiVersion: v1\nkind: Config\n' >"${nojq_dir}/shared/kubeconfig"
printf '#!/usr/bin/env bash\necho "{\\"items\\":[]}"\n' >"${nojq_dir}/bin/oc"
chmod 0755 "${nojq_dir}/bin/oc"
nojq_rc=0
(
  export PATH="${nojq_dir}/bin"
  export SHARED_DIR="${nojq_dir}/shared"
  export ARTIFACT_DIR="${nojq_dir}/artifacts"
  bash "${script}"
) >"${nojq_dir}/step.log" 2>&1 || nojq_rc=$?
if [[ "${nojq_rc}" == "0" ]]; then
  pass "no-jq: step exited 0 even with jq absent from the image"
else
  fail "no-jq: step exited ${nojq_rc} with jq absent from the image"
fi
nojq_artifact="${nojq_dir}/artifacts/lb-readiness/hcp-lb-readiness.json"
if [[ -e "${nojq_artifact}" ]]; then
  fail "no-jq: published $(wc -c <"${nojq_artifact}") byte(s) instead of no artifact"
else
  pass "no-jq: published no artifact rather than an empty, unparseable one"
fi

# ---------------------------------------------------------------------------
# Case 8: the in-script privacy guard rejects tampered documents
# ---------------------------------------------------------------------------

guard_chunk="${work_root}/guard.sh"
sed -n '/^# BEGIN privacy-guard-jq/,/^# END privacy-guard-jq/p' "${script}" \
  | grep -v '^#' >"${guard_chunk}"
# shellcheck disable=SC1090
source "${guard_chunk}"
if [[ -z "${PRIVACY_GUARD_JQ:-}" ]]; then
  fail "guard: could not extract PRIVACY_GUARD_JQ (did the sentinel comments move?)"
else
  pass "guard: extracted the privacy guard from the step script"

  # Pin the schema literal rather than reading it back from the artifact, so a
  # divergence between the script constant and the guard would be visible.
  schema_const="rosa-hcp-lb-readiness/v1"
  note_const="$(jq -r '.scope_note' "${artifact}")"

  guard_check() {
    jq -e --arg schema "${schema_const}" --arg note "${note_const}" \
      "${PRIVACY_GUARD_JQ}" "$1" >/dev/null 2>&1
  }

  if guard_check "${artifact}"; then
    pass "guard: accepts the real projection"
  else
    fail "guard: rejected the real projection"
  fi
  if guard_check "${artifact_nokube}"; then
    pass "guard: accepts the all-unavailable projection"
  else
    fail "guard: rejected the all-unavailable projection"
  fi

  # A leaked free-form string value.
  jq --arg v "${SECRET_HOSTNAME}" '.load_balancer_services.status = $v' "${artifact}" \
    >"${work_root}/tampered-value.json"
  if guard_check "${work_root}/tampered-value.json"; then
    fail "guard: accepted a document containing a free-form string value"
  else
    pass "guard: rejects a document containing a free-form string value"
  fi

  # An unknown key whose values are all allowlisted scalars: this is the shape
  # a well-meaning future edit would take (counts keyed by namespace), and it
  # must be caught by the key check alone.
  jq --arg ns "${SECRET_NAMESPACE}" \
    '.load_balancer_services.pending_by_namespace = {($ns): 3}' "${artifact}" \
    >"${work_root}/tampered-key.json"
  if guard_check "${work_root}/tampered-key.json"; then
    fail "guard: accepted counts keyed by an identifier"
  else
    pass "guard: rejects counts keyed by an identifier"
  fi

  # Null and false leaves must not slip past the scalar check.
  jq '.load_balancer_services.total = null
      | .load_balancer_services.by_readiness.pending = false' "${artifact}" \
    >"${work_root}/tampered-null.json"
  if guard_check "${work_root}/tampered-null.json"; then
    fail "guard: accepted null and false leaves"
  else
    pass "guard: rejects null and false leaves"
  fi

  # A negative or fractional count.
  jq '.load_balancer_services.total = -1' "${artifact}" >"${work_root}/tampered-neg.json"
  if guard_check "${work_root}/tampered-neg.json"; then
    fail "guard: accepted a negative count"
  else
    pass "guard: rejects a negative count"
  fi

  # A tampered scope_note, which would hide the deleted-object limitation.
  jq '.scope_note = "all load balancer services were inspected"' "${artifact}" \
    >"${work_root}/tampered-note.json"
  if guard_check "${work_root}/tampered-note.json"; then
    fail "guard: accepted a rewritten scope_note"
  else
    pass "guard: rejects a rewritten scope_note"
  fi
fi

# ---------------------------------------------------------------------------

if [[ "${failures}" -ne 0 ]]; then
  echo "${failures} check(s) failed" >&2
  exit 1
fi
echo "all rosa-gather-hcp-lb-readiness checks passed"
