#!/bin/bash

# Offline behavioral tests for the rosa-gather-hcp-cr-status step.
#
# Everything the step shells out to (curl, ocm, ocm-backplane, oc) is mocked, so
# the test needs no cloud account, no cluster and no credentials. The mocks
# reproduce the parts of ocm-backplane v0.12.0 the step depends on -- in
# particular that `elevate` reads $KUBECONFIG as its first action and fails with
# "no current kubeconfig context" when that file is empty.

set -o nounset
set -o errexit
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
COMMAND_SCRIPT="${SCRIPT_DIR}/../../ci-operator/step-registry/rosa/gather/hcp-cr-status/rosa-gather-hcp-cr-status-commands.sh"
REF_FILE="${SCRIPT_DIR}/../../ci-operator/step-registry/rosa/gather/hcp-cr-status/rosa-gather-hcp-cr-status-ref.yaml"

TEST_ROOT=$(mktemp -d)
CLUSTER_ID="2abcdefghijklmnopqrstuvwxyz01234"
HC_NAMESPACE="ocm-production-mock"

# The step falls back to this when BACKPLANE_CLI_VERSION is unset, which is what
# the test exercises. Read the ref's default so the two cannot drift apart
# unnoticed: the ref value is what actually governs CI.
BACKPLANE_VERSION=$(awk '
  /^  - name: BACKPLANE_CLI_VERSION$/ { found = 1; next }
  found && /^    default: / { gsub(/^    default: "?|"?$/, ""); print; exit }
' "${REF_FILE}")
if [[ -z "${BACKPLANE_VERSION}" ]]; then
  echo "FAIL: could not read the BACKPLANE_CLI_VERSION default from ${REF_FILE}" >&2
  exit 1
fi

# Sentinels that stand in for credential material. None of them may ever reach
# the step log or an artifact file.
LOGIN_TOKEN_SENTINEL="LOGIN_KUBECONFIG_TOKEN_SENTINEL"
ELEVATED_TOKEN_SENTINEL="ELEVATED_KUBECONFIG_TOKEN_SENTINEL"
GUEST_TOKEN_SENTINEL="GUEST_KUBECONFIG_TOKEN_SENTINEL"
SSO_SECRET_SENTINEL="SSO_CLIENT_SECRET_SENTINEL"

cleanup() {
  # The step creates its scratch directory from an absolute /tmp template, so
  # TMPDIR cannot contain it. Its own EXIT trap removes it; this is the safety
  # net for a case that died before that trap could run.
  local leaked
  if [[ -f "${TEST_ROOT}/bin-dirs" ]]; then
    while IFS= read -r leaked; do
      # Only ever remove a path shaped like the step's own scratch directory.
      case "${leaked}" in
        /tmp/backplane-bin.??????) rm -rf "${leaked}" ;;
      esac
    done < "${TEST_ROOT}/bin-dirs"
  fi
  rm -rf "${TEST_ROOT}"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_contains() {
  local file="$1" expected="$2"
  if ! grep -Fq -- "${expected}" "${file}" 2>/dev/null; then
    # Show context, but stay legible when the file was never written at all.
    [[ ! -f "${file}" ]] || sed -n '1,240p' "${file}" >&2
    fail "expected '${expected}' in ${file}"
  fi
}

assert_not_contains() {
  local file="$1" unexpected="$2"
  if grep -Fq -- "${unexpected}" "${file}" 2>/dev/null; then
    fail "did not expect '${unexpected}' in ${file}"
  fi
}

assert_file_is() {
  local file="$1" expected="$2"
  local actual=""
  [[ ! -f "${file}" ]] || actual=$(cat "${file}")
  [[ "${actual}" == "${expected}" ]] || fail "expected ${file} to be '${expected}', got '${actual}'"
}

assert_status() {
  local actual="$1" expected="$2" description="$3"
  [[ "${actual}" == "${expected}" ]] || fail "${description}: expected exit status ${expected}, got ${actual}"
}

# ---- mocks ------------------------------------------------------------------

# ocm-backplane is installed by the step from a tarball, so it has to arrive the
# same way here: build a real tar.gz once and let the mock curl serve it.
make_backplane_tarball() {
  local stage="${TEST_ROOT}/backplane-stage"
  mkdir -p "${stage}"

  cat > "${stage}/ocm-backplane" <<EOF
#!/bin/bash
# Stand-in for ocm-backplane v0.12.0.
state="\${MOCK_STATE_DIR}"
printf '%s\n' "\$(cd "\$(dirname "\${BASH_SOURCE[0]}")" && pwd)" >> "\${MOCK_BIN_DIR_LOG}"

has_current_context() {
  [[ -s "\${KUBECONFIG}" ]] && grep -Eq '^current-context: .+' "\${KUBECONFIG}"
}

case "\${1:-}" in
  login)
    printf '%s\n' "\$*" >> "\${state}/backplane-operations"
    printf '%s\n' "\${KUBECONFIG}" > "\${state}/login-kubeconfig-path"
    if [[ "\${MOCK_SCENARIO}" == "backplane_login_fails" ]]; then
      echo "failed to login to cluster \${2:-}" >&2
      exit 1
    fi
    # v0.12.0 loads the existing kubeconfig (an absent or empty one is fine),
    # adds the target context and writes it back with clientcmd.ModifyConfig.
    cat > "\${KUBECONFIG}" <<YAML
apiVersion: v1
kind: Config
current-context: login-mc
clusters:
- name: mc
  cluster:
    server: https://api.mock-mc.example.com:6443
contexts:
- name: login-mc
  context:
    cluster: mc
    user: login-user
users:
- name: login-user
  user:
    token: ${LOGIN_TOKEN_SENTINEL}
YAML
    exit 0
    ;;
  elevate)
    # RunElevate's first action is ReadKubeconfigRaw() on \$KUBECONFIG; an empty
    # file parses into an empty api.Config, and SaveElevateContextReasons then
    # returns "no current kubeconfig context".
    printf '%s\n' "\${KUBECONFIG}" >> "\${state}/elevate-input-path"
    if has_current_context; then
      printf 'yes\n' >> "\${state}/elevate-input-nonempty"
    else
      printf 'no\n' >> "\${state}/elevate-input-nonempty"
      echo "Error: no current kubeconfig context" >&2
      exit 1
    fi
    case "\${MOCK_SCENARIO}" in
      elevate_fails)
        echo "Error: failed to elevate: forbidden" >&2
        exit 1
        ;;
      elevate_empty_output)
        exit 0
        ;;
      elevate_contextless_output)
        printf 'apiVersion: v1\nkind: Config\nclusters: []\n'
        exit 0
        ;;
      elevate_not_elevated)
        # Parses fine and has a context, but carries no impersonation, so every
        # management-cluster read would come back Forbidden.
        cat <<YAML
apiVersion: v1
kind: Config
current-context: plain-mc
clusters:
- name: mc
  cluster:
    server: https://api.mock-mc.example.com:6443
contexts:
- name: plain-mc
  context:
    cluster: mc
    user: plain-user
users:
- name: plain-user
  user:
    token: ${ELEVATED_TOKEN_SENTINEL}
YAML
        exit 0
        ;;
    esac
    cat <<YAML
apiVersion: v1
kind: Config
current-context: elevated-mc
clusters:
- name: mc
  cluster:
    server: https://api.mock-mc.example.com:6443
contexts:
- name: elevated-mc
  context:
    cluster: mc
    user: backplane-cluster-admin
users:
- name: backplane-cluster-admin
  user:
    token: ${ELEVATED_TOKEN_SENTINEL}
YAML
    exit 0
    ;;
esac
exit 0
EOF
  chmod 0755 "${stage}/ocm-backplane"
  tar -czf "${TEST_ROOT}/ocm-backplane.tar.gz" -C "${stage}" ocm-backplane
}

make_mocks() {
  local mock_dir="$1"
  mkdir -p "${mock_dir}"

  cat > "${mock_dir}/curl" <<'EOF'
#!/bin/bash
args=("$@")
out=""
url=""
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[i]}" in
    -o) out="${args[i + 1]}" ;;
    http*) url="${args[i]}" ;;
  esac
done
printf '%s\n' "${url}" >> "${MOCK_STATE_DIR}/curl-urls"

if [[ "${MOCK_SCENARIO}" == "backplane_download_fails" ]]; then
  exit 22
fi

case "${url}" in
  *backplane-cli*) cp "${MOCK_BACKPLANE_TARBALL}" "${out}" ;;
  *) exit 22 ;;
esac
EOF

  cat > "${mock_dir}/ocm" <<'EOF'
#!/bin/bash
printf '%s\n' "${1:-}" >> "${MOCK_STATE_DIR}/ocm-operations"
if [[ "${1:-}" == "login" && "${MOCK_SCENARIO}" == "ocm_login_fails" ]]; then
  echo "login failed" >&2
  exit 1
fi
exit 0
EOF

  cat > "${mock_dir}/oc" <<EOF
#!/bin/bash
state="\${MOCK_STATE_DIR}"
kubeconfig="\${KUBECONFIG:-}"
explicit=false
# Leading global flags come before the verb (oc --kubeconfig=... get nodes).
while [[ \$# -gt 0 ]]; do
  case "\${1}" in
    --kubeconfig=*)
      kubeconfig="\${1#--kubeconfig=}"
      explicit=true
      shift
      ;;
    -*) shift ;;
    *) break ;;
  esac
done

mode="missing"
context="none"
if [[ -f "\${kubeconfig}" ]]; then
  mode=\$(stat -c '%a' "\${kubeconfig}")
  context=\$(sed -n 's/^current-context: //p' "\${kubeconfig}")
  [[ -n "\${context}" ]] || context="none"
fi
login_path_exists="unknown"
if [[ -f "\${state}/login-kubeconfig-path" ]]; then
  login_path_exists=false
  [[ ! -e "\$(cat "\${state}/login-kubeconfig-path")" ]] || login_path_exists=true
fi
printf '%s\t%s\t%s\t%s\t%s\n' "\${1:-}:\${2:-}" "\${kubeconfig}" "\${mode}" "\${context}" \
  "login_present=\${login_path_exists}" >> "\${state}/oc-calls"

# Without a usable kubeconfig every real oc call fails; the step must never
# reach this point with an empty or context-less one.
if [[ "\${context}" == "none" ]]; then
  echo "error: no configuration has been provided, try setting KUBERNETES_MASTER" >&2
  exit 1
fi

case "\${1:-}" in
  config)
    case "\${2:-}" in
      current-context) printf '%s\n' "\${context}" ; exit 0 ;;
      view) printf 'apiVersion: v1\nkind: Config\ncurrent-context: %s\n' "\${context}" ; exit 0 ;;
    esac
    exit 0
    ;;
  whoami)
    printf 'backplane-cluster-admin\n'
    exit 0
    ;;
  get)
    if [[ "\${MOCK_SCENARIO}" == "mc_dumps_fail" && "\${explicit}" != true ]]; then
      echo "Error from server (Forbidden): \${2:-} is forbidden" >&2
      exit 1
    fi
    if [[ "\$*" == *"-o json"* ]]; then
      cat <<JSON
{"items":[{"metadata":{"name":"mock-hc","namespace":"${HC_NAMESPACE}"},
  "spec":{"infraID":"mock-hc-abcde","clusterID":"${CLUSTER_ID}"}}]}
JSON
      exit 0
    fi
    printf 'apiVersion: v1\nitems:\n- kind: %s\n  metadata:\n    name: mock\nkind: List\n' "\${2:-}"
    exit 0
    ;;
esac
exit 0
EOF

  chmod 0755 "${mock_dir}/curl" "${mock_dir}/ocm" "${mock_dir}/oc"
}

# ---- harness ----------------------------------------------------------------

# Populates case_dir and runs the step. Sets RUN_STATUS.
run_script() {
  local scenario="$1" case_dir="$2"
  local mock_dir="${case_dir}/bin"

  mkdir -p "${case_dir}/state" "${case_dir}/artifacts" "${case_dir}/shared" \
    "${case_dir}/home" "${case_dir}/creds"
  make_mocks "${mock_dir}"

  if [[ "${RUN_WITH_CLUSTER_ID-true}" == "true" ]]; then
    printf '%s\n' "${CLUSTER_ID}" > "${case_dir}/shared/cluster-id"
  fi
  if [[ "${RUN_WITH_CREDENTIALS-true}" == "true" ]]; then
    printf 'mock-client-id' > "${case_dir}/creds/backplane_client_id"
    printf '%s' "${SSO_SECRET_SENTINEL}" > "${case_dir}/creds/backplane_client_secret"
  fi
  if [[ "${RUN_WITH_GUEST_KUBECONFIG-true}" == "true" ]]; then
    cat > "${case_dir}/shared/guest-kubeconfig" <<EOF
apiVersion: v1
kind: Config
current-context: guest
clusters:
- name: guest
  cluster:
    server: https://api.guest.example.com:6443
contexts:
- name: guest
  context:
    cluster: guest
    user: guest-user
users:
- name: guest-user
  user:
    token: ${GUEST_TOKEN_SENTINEL}
EOF
  fi

  RUN_STATUS=0
  env \
    PATH="${mock_dir}:${PATH}" \
    HOME="${case_dir}/home" \
    MOCK_SCENARIO="${scenario}" \
    MOCK_STATE_DIR="${case_dir}/state" \
    MOCK_BACKPLANE_TARBALL="${TEST_ROOT}/ocm-backplane.tar.gz" \
    MOCK_BIN_DIR_LOG="${TEST_ROOT}/bin-dirs" \
    HCP_CR_STATUS_CRED_DIR="${case_dir}/creds" \
    ARTIFACT_DIR="${case_dir}/artifacts" \
    SHARED_DIR="${case_dir}/shared" \
    OCM_LOGIN_ENV=integration \
    bash "${COMMAND_SCRIPT}" < /dev/null > "${case_dir}/output.log" 2>&1 || RUN_STATUS=$?
}

# No credential material may appear in the step log or in any artifact.
assert_no_secrets() {
  local case_dir="$1" file
  while IFS= read -r file; do
    assert_not_contains "${file}" "${LOGIN_TOKEN_SENTINEL}"
    assert_not_contains "${file}" "${ELEVATED_TOKEN_SENTINEL}"
    assert_not_contains "${file}" "${GUEST_TOKEN_SENTINEL}"
    assert_not_contains "${file}" "${SSO_SECRET_SENTINEL}"
  done < <(printf '%s\n' "${case_dir}/output.log"
           find "${case_dir}/artifacts" -type f)
}

# Echoes the tab-separated record of the first post-elevate `oc whoami` call:
# kubeconfig path, file mode, current context, login-kubeconfig presence.
collection_oc_call() {
  local case_dir="$1" line
  line=$(awk -F'\t' '$1 == "whoami:" { print; exit }' "${case_dir}/state/oc-calls" 2>/dev/null)
  [[ -n "${line}" ]] || fail "no post-elevate oc call was recorded"
  printf '%s\n' "${line}"
}

# Every kubeconfig the step created for itself must be gone when it exits. Only
# the step's own /tmp/bp-* files qualify: the guest kubeconfig belongs to
# SHARED_DIR and to the step that produced it, so it must survive untouched.
assert_kubeconfigs_removed() {
  local case_dir="$1" path
  while IFS= read -r path; do
    case "${path}" in
      /tmp/bp-*) ;;
      *) continue ;;
    esac
    [[ ! -e "${path}" ]] || fail "step left a kubeconfig behind: ${path}"
  done < <(cut -f2 "${case_dir}/state/oc-calls" 2>/dev/null | sort -u
           cat "${case_dir}/state/elevate-input-path" 2>/dev/null
           cat "${case_dir}/state/login-kubeconfig-path" 2>/dev/null)

  if [[ "${RUN_WITH_GUEST_KUBECONFIG-true}" == "true" ]]; then
    [[ -s "${case_dir}/shared/guest-kubeconfig" ]] \
      || fail "step removed or emptied the shared guest kubeconfig"
  fi

  # The scratch directory holding the downloaded CLIs goes too.
  if [[ -f "${TEST_ROOT}/bin-dirs" ]]; then
    while IFS= read -r path; do
      [[ -z "${path}" ]] || [[ ! -e "${path}" ]] \
        || fail "step left its CLI directory behind: ${path}"
    done < "${TEST_ROOT}/bin-dirs"
  fi
}

# ---- tests ------------------------------------------------------------------

# The regression this suite exists for. Before the fix the step redirected
# `ocm-backplane elevate` stdout into the very file $KUBECONFIG pointed at. The
# shell truncates a `>` target before exec'ing the command, so elevate read a
# zero-byte kubeconfig and failed on every single run.
test_elevate_input_is_not_truncated_by_its_own_output() {
  local case_dir="${TEST_ROOT}/elevate_input_preserved"
  run_script success "${case_dir}"
  assert_status "${RUN_STATUS}" 0 "step must always exit 0 (best_effort)"

  assert_file_is "${case_dir}/state/elevate-input-nonempty" "yes"
  assert_not_contains "${case_dir}/output.log" "no current kubeconfig context"
  assert_not_contains "${case_dir}/output.log" "ERROR: Failed to get elevated backplane kubeconfig"

  local elevate_input collection_kubeconfig mode context login_present
  elevate_input=$(head -n 1 "${case_dir}/state/elevate-input-path")
  IFS=$'\t' read -r _ collection_kubeconfig mode context login_present \
    < <(collection_oc_call "${case_dir}")

  [[ "${elevate_input}" != "${collection_kubeconfig}" ]] \
    || fail "elevate input and output are the same file: ${elevate_input}"

  # Collection must run against the elevated kubeconfig, kept private (0600),
  # and the spent login kubeconfig must already be gone.
  [[ "${context}" == "elevated-mc" ]] \
    || fail "collection used context '${context}', expected the elevated one"
  [[ "${mode}" == "600" ]] || fail "elevated kubeconfig is mode ${mode}, expected 600"
  [[ "${login_present}" == "login_present=false" ]] \
    || fail "login kubeconfig was not removed after elevate (${login_present})"

  # The reproduction is tied to the client version the ref pins.
  assert_contains "${case_dir}/state/curl-urls" "v${BACKPLANE_VERSION}/ocm-backplane_${BACKPLANE_VERSION}_"
}

# The whole point of the step: a successful run collects the CRs and says so.
test_successful_collection() {
  local case_dir="${TEST_ROOT}/success"
  run_script success "${case_dir}"
  assert_status "${RUN_STATUS}" 0 "successful collection"

  # HC namespace discovery parses the `oc get -o json` output with python3. The
  # step degrades to all-namespace collection when it is unavailable, and the
  # ShellCheck image does not install it explicitly, so accept either outcome
  # rather than turning a missing interpreter into a confusing red.
  if command -v python3 >/dev/null 2>&1; then
    assert_contains "${case_dir}/output.log" "Found HC namespace: ${HC_NAMESPACE}"
  else
    assert_contains "${case_dir}/output.log" "Could not determine HC namespace"
  fi
  # 9 management-cluster dumps (HyperShift + CAPI + Velero) and 2 guest dumps.
  assert_file_is "${case_dir}/artifacts/cr-status/collection-status.txt" \
    "success: 11 CR dumps collected (9 management-cluster)"

  # Pre-existing collection coverage must not regress.
  local artifact
  for artifact in hostedclusters.yaml hostedcontrolplanes.yaml nodepools.yaml \
    machines.yaml machinedeployments.yaml machinehealthchecks.yaml \
    backups.yaml restores.yaml volumesnapshots.yaml \
    guest-nodes.yaml guest-csrs.yaml whoami.txt; do
    [[ -s "${case_dir}/artifacts/cr-status/${artifact}" ]] \
      || fail "missing or empty artifact: ${artifact}"
  done

  assert_no_secrets "${case_dir}"
  assert_kubeconfigs_removed "${case_dir}"
}

# A genuine elevate failure must still be reported as incomplete, exit 0, and
# leave no credential files behind.
test_elevate_failure_is_reported_and_cleaned_up() {
  local case_dir="${TEST_ROOT}/elevate_fails"
  run_script elevate_fails "${case_dir}"
  assert_status "${RUN_STATUS}" 0 "elevate failure must not fail the step"

  assert_file_is "${case_dir}/state/elevate-input-nonempty" "yes"
  assert_contains "${case_dir}/output.log" "ERROR: Failed to get elevated backplane kubeconfig"
  assert_contains "${case_dir}/artifacts/cr-status/collection-status.txt" \
    "incomplete: 0 management-cluster CR dumps (backplane elevate failed for ${CLUSTER_ID})"
  assert_no_secrets "${case_dir}"
  assert_kubeconfigs_removed "${case_dir}"
}

# An elevate that "succeeds" but produces nothing usable must be rejected before
# it is adopted, rather than silently failing every later oc call.
test_unusable_elevate_output_is_rejected() {
  local scenario="$1"
  local case_dir="${TEST_ROOT}/${scenario}"
  run_script "${scenario}" "${case_dir}"
  assert_status "${RUN_STATUS}" 0 "unusable elevate output must not fail the step"

  assert_contains "${case_dir}/output.log" \
    "ERROR: elevated backplane kubeconfig is empty or has no current context"
  assert_contains "${case_dir}/artifacts/cr-status/collection-status.txt" \
    "incomplete: 0 management-cluster CR dumps (backplane elevate produced an unusable kubeconfig for ${CLUSTER_ID})"
  # Nothing may have been collected with the rejected kubeconfig.
  assert_not_contains "${case_dir}/output.log" "Dumping hostedclusters"
  assert_no_secrets "${case_dir}"
  assert_kubeconfigs_removed "${case_dir}"
}

# A syntactically fine kubeconfig that was never actually elevated must be
# rejected up front rather than producing nine Forbidden artifact files.
test_non_elevated_kubeconfig_is_rejected() {
  local case_dir="${TEST_ROOT}/elevate_not_elevated"
  run_script elevate_not_elevated "${case_dir}"
  assert_status "${RUN_STATUS}" 0 "non-elevated kubeconfig must not fail the step"

  assert_contains "${case_dir}/output.log" \
    "ERROR: elevated backplane kubeconfig is missing backplane-cluster-admin impersonation"
  assert_contains "${case_dir}/artifacts/cr-status/collection-status.txt" \
    "incomplete: 0 management-cluster CR dumps (backplane elevate returned a non-elevated kubeconfig for ${CLUSTER_ID})"
  assert_not_contains "${case_dir}/output.log" "Dumping hostedclusters"
  assert_no_secrets "${case_dir}"
  assert_kubeconfigs_removed "${case_dir}"
}

# Existing best-effort behaviours that the fix must not disturb.
test_preserved_early_exits() {
  local label="$1" scenario="$2" expected="$3"
  local case_dir="${TEST_ROOT}/early_${label}"
  run_script "${scenario}" "${case_dir}"
  assert_status "${RUN_STATUS}" 0 "early exit ${scenario}"
  assert_contains "${case_dir}/artifacts/cr-status/collection-status.txt" "${expected}"
  assert_no_secrets "${case_dir}"
  assert_kubeconfigs_removed "${case_dir}"
}

# ROSAENG-75227: management-cluster dumps failing must never be logged as a
# success just because the guest cluster answered.
test_guest_only_collection_is_incomplete() {
  local case_dir="${TEST_ROOT}/mc_dumps_fail"
  run_script mc_dumps_fail "${case_dir}"
  assert_status "${RUN_STATUS}" 0 "guest-only collection"
  assert_file_is "${case_dir}/artifacts/cr-status/collection-status.txt" \
    "incomplete: 0 management-cluster CR dumps (all management-cluster dumps failed (guest-only collection))"
  assert_no_secrets "${case_dir}"
  assert_kubeconfigs_removed "${case_dir}"
}

# The credential-directory override must stay a test-only seam: declaring it in
# the ref would let job configuration redirect credential lookup.
test_cred_dir_override_is_not_job_configurable() {
  if grep -q 'name: HCP_CR_STATUS_CRED_DIR' "${REF_FILE}"; then
    fail "HCP_CR_STATUS_CRED_DIR must not be declared in ${REF_FILE}"
  fi
  assert_contains "${COMMAND_SCRIPT}" 'CRED_DIR="${HCP_CR_STATUS_CRED_DIR:-/usr/local/cs-qe-credentials}"'
}

make_backplane_tarball

test_elevate_input_is_not_truncated_by_its_own_output
test_successful_collection
test_elevate_failure_is_reported_and_cleaned_up
test_unusable_elevate_output_is_rejected elevate_empty_output
test_unusable_elevate_output_is_rejected elevate_contextless_output
test_non_elevated_kubeconfig_is_rejected
test_guest_only_collection_is_incomplete
test_cred_dir_override_is_not_job_configurable

RUN_WITH_CLUSTER_ID=false \
  test_preserved_early_exits no_cluster_id success "skipped: no cluster-id in SHARED_DIR"
RUN_WITH_CREDENTIALS=false \
  test_preserved_early_exits no_credentials success "no OCM credentials found in"
test_preserved_early_exits download_fails backplane_download_fails \
  "ocm-backplane CLI download failed"
test_preserved_early_exits ocm_login ocm_login_fails \
  "OCM login with SSO credentials failed"
test_preserved_early_exits backplane_login backplane_login_fails \
  "backplane login failed for ${CLUSTER_ID}"

echo "PASS: rosa-gather-hcp-cr-status elevate kubeconfig and collection-status tests"
