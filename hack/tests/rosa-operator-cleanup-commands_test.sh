#!/bin/bash

# Offline behavioral tests for the rosa-operator-cleanup step.
#
# These cases run the real command script against mocked `oc` and `sleep`
# binaries on PATH. No cluster, cloud account, or network access is involved.
# They pin the diagnostic evidence artifact added for the production
# ClusterPackage restore, and they pin that the diagnostics changed nothing
# about the step's exit status, mutation order, or success path.

set -o nounset
set -o errexit
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
COMMAND_SCRIPT="${SCRIPT_DIR}/../../ci-operator/step-registry/rosa/operator/cleanup/rosa-operator-cleanup-commands.sh"
EVIDENCE_FILE="rosa-operator-cleanup-package-evidence.txt"
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "${TEST_ROOT}"' EXIT

OPERATOR="example-operator"
E2E_PACKAGE="${OPERATOR}-e2e-test"
# Sentinel-bearing references. No test ever expects these in the artifact.
CI_IMAGE="registry.buildFAKE.ci.openshift.org/ci-op-EVIDENCESENTINEL/pipeline:operator-package"
OTHER_IMAGE="quay.example.invalid/managed/EVIDENCESENTINEL-package@sha256:0123456789abcdef"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_contains() {
  local file="$1" expected="$2"
  [[ -f "${file}" ]] || fail "expected file ${file} to exist"
  if ! grep -Fqx -- "${expected}" "${file}"; then
    cat "${file}" >&2
    fail "expected line '${expected}' in ${file}"
  fi
}

assert_not_contains() {
  local file="$1" unexpected="$2"
  [[ -f "${file}" ]] || return 0
  if grep -Fq -- "${unexpected}" "${file}"; then
    fail "did not expect '${unexpected}' in ${file}"
  fi
}

assert_status() {
  local actual="$1" expected="$2" description="$3"
  [[ "${actual}" == "${expected}" ]] || fail "${description}: expected status ${expected}, got ${actual}"
}

make_mocks() {
  local mock_dir="$1"
  mkdir -p "${mock_dir}"

  cat > "${mock_dir}/sleep" <<'EOF'
#!/bin/bash
printf '%s\n' "${1:-}" >> "${MOCK_STATE_DIR}/sleep-delays"
exit 0
EOF

  cat > "${mock_dir}/oc" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${MOCK_STATE_DIR}/oc-calls"

verb="${1:-}"
kind="${2:-}"
name="${3:-}"

cod_absent_error() {
  printf 'Error from server (NotFound): clusterobjectdeployments.package-operator.run "%s" not found\n' \
    "${name}" >&2
}

cod_server_error() {
  printf 'Error from server: etcdserver: request timed out\n' >&2
}

case "${verb}" in
  delete)
    if [[ "${kind}" == "clusterpackage" ]]; then
      touch "${MOCK_STATE_DIR}/clusterpackage-deleted"
    fi
    exit 0
    ;;
  apply)
    cat > /dev/null
    printf 'apply\n' >> "${MOCK_STATE_DIR}/mutations"
    if [[ "${MOCK_SCENARIO}" == "restore_apply_fails" ]]; then
      printf 'Error from server (Forbidden): clusterpackages.package-operator.run is forbidden\n' >&2
      exit 1
    fi
    exit 0
    ;;
  patch|label|wait|logs)
    printf '%s %s\n' "${verb}" "${kind}" >> "${MOCK_STATE_DIR}/mutations"
    exit 0
    ;;
  get) ;;
  *) exit 0 ;;
esac

case "${kind}" in
  deployment|events|clusterobjectset)
    exit 0
    ;;
  configmap)
    # No reconcile-interval override to restore.
    exit 1
    ;;
  clusterobjectdeployment)
    if [[ "$*" == *--ignore-not-found* ]]; then
      case "${MOCK_SCENARIO}" in
        cod_absent) exit 0 ;;
        cod_lookup_error|cod_probe_only_fails) cod_server_error; exit 1 ;;
        *) printf 'clusterobjectdeployment.package-operator.run/%s\n' "${name}"; exit 0 ;;
      esac
    fi
    case "${MOCK_SCENARIO}" in
      cod_absent) cod_absent_error; exit 1 ;;
      cod_lookup_error) cod_server_error; exit 1 ;;
      *) printf 'deadbeef'; exit 0 ;;
    esac
    ;;
  clusterpackage)
    if [[ "${name}" == "${MOCK_PRODUCTION_PACKAGE}" ]]; then
      # Only the post-restore verification reads the production package.
      if [[ "${MOCK_SCENARIO}" == "restore_unverified" ]]; then
        exit 0
      fi
      printf 'clusterpackage.package-operator.run/%s\n' "${name}"
      exit 0
    fi
    if [[ -e "${MOCK_STATE_DIR}/clusterpackage-deleted" ]]; then
      if [[ "$*" == *--ignore-not-found* ]]; then
        exit 0
      fi
      printf 'Error from server (NotFound): clusterpackages.package-operator.run "%s" not found\n' \
        "${name}" >&2
      exit 1
    fi
    if [[ "$*" == *--ignore-not-found* ]]; then
      printf 'clusterpackage.package-operator.run/%s\n' "${name}"
    fi
    exit 0
    ;;
esac
exit 0
EOF

  chmod +x "${mock_dir}"/*
}

# Run the command script for one scenario. Returns the script's exit status.
run_script() {
  local scenario="$1" case_dir="$2" backup_mode="${3:-ci-image}" artifact_mode="${4:-writable}"
  local artifact_dir="${case_dir}/artifacts"
  local shared_dir="${case_dir}/shared"
  local mock_dir="${case_dir}/bin"

  mkdir -p "${case_dir}/state" "${shared_dir}" "${mock_dir}"
  make_mocks "${mock_dir}"
  printf '%s\n' "${E2E_PACKAGE}" > "${shared_dir}/operator-e2e-clusterpackage"
  printf '%s\n' "openshift-${OPERATOR}" > "${shared_dir}/operator-e2e-namespace"

  case "${backup_mode}" in
    ci-image)
      jq -n --arg image "${CI_IMAGE}" \
        '{apiVersion:"package-operator.run/v1alpha1",kind:"ClusterPackage",metadata:{name:"p"},spec:{image:$image,paused:false}}' \
        > "${shared_dir}/production-clusterpackage.yaml"
      ;;
    other-image)
      jq -n --arg image "${OTHER_IMAGE}" \
        '{apiVersion:"package-operator.run/v1alpha1",kind:"ClusterPackage",metadata:{name:"p"},spec:{image:$image,paused:false}}' \
        > "${shared_dir}/production-clusterpackage.yaml"
      ;;
    no-image)
      jq -n '{apiVersion:"package-operator.run/v1alpha1",kind:"ClusterPackage",metadata:{name:"p"},spec:{paused:false}}' \
        > "${shared_dir}/production-clusterpackage.yaml"
      ;;
    unreadable)
      printf 'this backup is not valid JSON\n' > "${shared_dir}/production-clusterpackage.yaml"
      ;;
    none) ;;
    *) fail "unknown backup mode ${backup_mode}" ;;
  esac

  if [[ "${artifact_mode}" == "writable" ]]; then
    mkdir -p "${artifact_dir}"
  else
    # A directory that does not exist makes every artifact write fail for any
    # user, including root.
    artifact_dir="${case_dir}/absent-parent/artifacts"
  fi

  env \
    PATH="${mock_dir}:${PATH}" \
    MOCK_SCENARIO="${scenario}" \
    MOCK_STATE_DIR="${case_dir}/state" \
    MOCK_PRODUCTION_PACKAGE="${OPERATOR}" \
    ARTIFACT_DIR="${artifact_dir}" \
    SHARED_DIR="${shared_dir}" \
    OPERATOR_NAME="${OPERATOR}" \
    OPERATOR_CRDS="" \
    OPERATOR_DEPLOYMENT_NAME="" \
    OPERATOR_WAIT_DEPLOYMENTS="" \
    bash "${COMMAND_SCRIPT}" < /dev/null > "${case_dir}/output.log" 2>&1
}

assert_evidence_is_sanitized() {
  local artifact="$1"
  assert_not_contains "${artifact}" "EVIDENCESENTINEL"
  assert_not_contains "${artifact}" "openshift.org"
  assert_not_contains "${artifact}" "quay"
  assert_not_contains "${artifact}" "sha256"
  assert_not_contains "${artifact}" "Error from server"
  assert_contains "${artifact}" "step=rosa-operator-cleanup"
}

# A missing ClusterObjectDeployment aborts cleanup before the restore. The
# artifact has to distinguish that from a failed lookup and show that no
# restore followed.
test_missing_clusterobjectdeployment_aborts_before_restore() {
  local case_dir="${TEST_ROOT}/cod-absent" status=0
  mkdir -p "${case_dir}"
  run_script cod_absent "${case_dir}" ci-image || status=$?

  assert_status "${status}" 1 "missing ClusterObjectDeployment"
  local artifact="${case_dir}/artifacts/${EVIDENCE_FILE}"
  assert_contains "${artifact}" "clusterobjectdeployment_lookup_e2e=absent"
  assert_contains "${artifact}" "production_backup_present=true"
  assert_contains "${artifact}" "production_backup_image_provenance=ci-pipeline"
  assert_contains "${artifact}" "production_restore_attempted=false"
  assert_contains "${artifact}" "production_restore_present_after_apply=not-attempted"
  assert_evidence_is_sanitized "${artifact}"
  # The original oc error still reaches the build log unchanged.
  assert_contains "${case_dir}/output.log" \
    "Error from server (NotFound): clusterobjectdeployments.package-operator.run \"${E2E_PACKAGE}\" not found"
  # Mutation ordering is preserved: nothing was patched or applied.
  assert_not_contains "${case_dir}/state/mutations" "apply"
  assert_not_contains "${case_dir}/state/mutations" "patch clusterpackage"
}

# A lookup that fails for any other reason must not be reported as a missing
# object, because the two have different causes.
test_clusterobjectdeployment_lookup_error_is_distinguished() {
  local case_dir="${TEST_ROOT}/cod-lookup-error" status=0
  mkdir -p "${case_dir}"
  run_script cod_lookup_error "${case_dir}" ci-image || status=$?

  assert_status "${status}" 1 "ClusterObjectDeployment lookup error"
  local artifact="${case_dir}/artifacts/${EVIDENCE_FILE}"
  assert_contains "${artifact}" "clusterobjectdeployment_lookup_e2e=lookup-error"
  assert_contains "${artifact}" "production_restore_attempted=false"
  assert_evidence_is_sanitized "${artifact}"
  assert_contains "${case_dir}/output.log" \
    "Error from server: etcdserver: request timed out"
}

# The success path still succeeds, and records a verified restore.
test_successful_restore_is_recorded_and_verified() {
  local case_dir="${TEST_ROOT}/restore-verified"
  mkdir -p "${case_dir}"
  run_script restore_verified "${case_dir}" ci-image || fail "success path did not succeed"

  local artifact="${case_dir}/artifacts/${EVIDENCE_FILE}"
  assert_contains "${artifact}" "clusterobjectdeployment_lookup_e2e=present"
  assert_contains "${artifact}" "production_backup_present=true"
  assert_contains "${artifact}" "production_backup_image_provenance=ci-pipeline"
  assert_contains "${artifact}" "production_restore_attempted=true"
  assert_contains "${artifact}" "production_restore_present_after_apply=true"
  assert_evidence_is_sanitized "${artifact}"
  assert_contains "${case_dir}/state/mutations" "apply"
  grep -Fq "Cleanup complete" "${case_dir}/output.log" || fail "cleanup did not run to completion"
}

# An applied backup that is not readable back afterwards is attempted but not
# verified, and that does not change the step outcome.
test_unverified_restore_does_not_change_outcome() {
  local case_dir="${TEST_ROOT}/restore-unverified"
  mkdir -p "${case_dir}"
  run_script restore_unverified "${case_dir}" other-image || fail "unverified restore changed the exit status"

  local artifact="${case_dir}/artifacts/${EVIDENCE_FILE}"
  assert_contains "${artifact}" "production_restore_attempted=true"
  assert_contains "${artifact}" "production_restore_present_after_apply=false"
  assert_contains "${artifact}" "production_backup_image_provenance=not-recognized"
  assert_evidence_is_sanitized "${artifact}"
}

# Provenance is a classification of the reference shape, so a backup that is
# absent or unparseable is reported as such rather than guessed at.
test_backup_provenance_classifications() {
  local case_dir status

  case_dir="${TEST_ROOT}/backup-absent"
  mkdir -p "${case_dir}"
  run_script restore_verified "${case_dir}" none || fail "missing backup changed the exit status"
  assert_contains "${case_dir}/artifacts/${EVIDENCE_FILE}" "production_backup_present=false"
  assert_contains "${case_dir}/artifacts/${EVIDENCE_FILE}" "production_backup_image_provenance=absent"
  assert_contains "${case_dir}/artifacts/${EVIDENCE_FILE}" "production_restore_attempted=false"

  case_dir="${TEST_ROOT}/backup-no-image"
  mkdir -p "${case_dir}"
  status=0
  run_script cod_absent "${case_dir}" no-image || status=$?
  assert_status "${status}" 1 "backup without an image on the abort path"
  assert_contains "${case_dir}/artifacts/${EVIDENCE_FILE}" "production_backup_image_provenance=unset"

  case_dir="${TEST_ROOT}/backup-unreadable"
  mkdir -p "${case_dir}"
  status=0
  run_script cod_absent "${case_dir}" unreadable || status=$?
  assert_status "${status}" 1 "unreadable backup on the abort path"
  assert_contains "${case_dir}/artifacts/${EVIDENCE_FILE}" "production_backup_present=true"
  assert_contains "${case_dir}/artifacts/${EVIDENCE_FILE}" "production_backup_image_provenance=unreadable"
}

# The classification probe runs only after the gating lookup has already
# failed. A probe that would fail on its own must never turn a healthy run
# into a logged error or a wrong evidence value.
test_probe_is_not_consulted_on_the_success_path() {
  local case_dir="${TEST_ROOT}/probe-not-consulted"
  mkdir -p "${case_dir}"
  run_script cod_probe_only_fails "${case_dir}" ci-image || fail "a failing probe changed the exit status"

  local artifact="${case_dir}/artifacts/${EVIDENCE_FILE}"
  assert_contains "${artifact}" "clusterobjectdeployment_lookup_e2e=present"
  assert_contains "${artifact}" "production_restore_present_after_apply=true"
  assert_not_contains "${case_dir}/output.log" "ERROR: ClusterObjectDeployment"
  assert_not_contains "${case_dir}/state/oc-calls" \
    "get clusterobjectdeployment ${E2E_PACKAGE} --ignore-not-found -o name"
  grep -Fq "Cleanup complete" "${case_dir}/output.log" || fail "cleanup did not run to completion"
}

# A restore that is applied but rejected keeps its original exit status and is
# recorded as attempted but not verified.
test_failed_restore_apply_is_attempted_but_not_verified() {
  local case_dir="${TEST_ROOT}/restore-apply-fails" status=0
  mkdir -p "${case_dir}"
  run_script restore_apply_fails "${case_dir}" ci-image || status=$?

  assert_status "${status}" 1 "rejected restore apply"
  local artifact="${case_dir}/artifacts/${EVIDENCE_FILE}"
  assert_contains "${artifact}" "production_restore_attempted=true"
  assert_contains "${artifact}" "production_restore_present_after_apply=false"
  assert_evidence_is_sanitized "${artifact}"
  assert_contains "${case_dir}/output.log" \
    "Error from server (Forbidden): clusterpackages.package-operator.run is forbidden"
}

# An artifact that cannot be written is reported, and leaves the step's exit
# status and output untouched.
test_artifact_write_failure_is_not_fatal() {
  local case_dir="${TEST_ROOT}/artifact-write-failure" status=0
  mkdir -p "${case_dir}"
  run_script cod_absent "${case_dir}" ci-image unwritable || status=$?

  assert_status "${status}" 1 "artifact write failure on the abort path"
  grep -Fq "WARNING: Could not write ${EVIDENCE_FILE}" "${case_dir}/output.log" \
    || fail "artifact write failure was not reported"
  assert_contains "${case_dir}/output.log" \
    "Error from server (NotFound): clusterobjectdeployments.package-operator.run \"${E2E_PACKAGE}\" not found"
  [[ ! -e "${case_dir}/absent-parent" ]] || fail "artifact write created an unexpected directory"
}

test_missing_clusterobjectdeployment_aborts_before_restore
test_clusterobjectdeployment_lookup_error_is_distinguished
test_successful_restore_is_recorded_and_verified
test_unverified_restore_does_not_change_outcome
test_backup_provenance_classifications
test_probe_is_not_consulted_on_the_success_path
test_failed_restore_apply_is_attempted_but_not_verified
test_artifact_write_failure_is_not_fatal

echo "PASS: $(basename "${BASH_SOURCE[0]}")"
