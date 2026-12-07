#!/bin/bash

# Offline behavioral tests for the rosa-operator-install step.
#
# These cases run the real command script against mocked `oc` and `sleep`
# binaries on PATH. No cluster, cloud account, or network access is involved.
# They pin the diagnostic evidence artifact added for the production
# ClusterPackage baseline, and they pin that the diagnostics changed nothing
# about the step's exit status, mutation order, or success path.

set -o nounset
set -o errexit
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
COMMAND_SCRIPT="${SCRIPT_DIR}/../../ci-operator/step-registry/rosa/operator/install/rosa-operator-install-commands.sh"
EVIDENCE_FILE="rosa-operator-install-package-evidence.txt"
TEST_ROOT=$(mktemp -d)
STASH_DIR="${TEST_ROOT}/host-stash"

# The command script reads and writes two paths that are hardcoded in it, so
# this suite cannot redirect them. Move anything already there out of the way
# and put it back afterwards, so running the suite never destroys a
# developer's real files. The suite is serial, so no other case races this.
HOST_PATHS=(/tmp/ci-registry-creds.json /tmp/operator-cr-backup)

restore_host_paths() {
  local host_path stashed
  for host_path in "${HOST_PATHS[@]}"; do
    stashed="${STASH_DIR}/$(basename "${host_path}")"
    if [[ -e "${stashed}" ]]; then
      rm -rf "${host_path}"
      mv "${stashed}" "${host_path}"
    fi
  done
  rm -rf "${TEST_ROOT}"
}
trap restore_host_paths EXIT

mkdir -p "${STASH_DIR}"
for host_path in "${HOST_PATHS[@]}"; do
  if [[ -e "${host_path}" ]]; then
    mv "${host_path}" "${STASH_DIR}/$(basename "${host_path}")"
  fi
done

OPERATOR="example-operator"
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

case "${verb}" in
  registry)
    # Report no CI registry credentials so the step takes its documented
    # "could not get CI registry credentials" path. Clear the fixed output
    # path the step reads so a stale file cannot change the result.
    for argument in "$@"; do
      if [[ "${argument}" == --to=* ]]; then
        rm -f "${argument#--to=}"
      fi
    done
    exit 0
    ;;
  delete)
    if [[ "${kind}" == "clusterpackage" ]]; then
      touch "${MOCK_STATE_DIR}/deleted-${name}"
    fi
    exit 0
    ;;
  apply)
    cat > /dev/null
    printf 'apply\n' >> "${MOCK_STATE_DIR}/mutations"
    exit 0
    ;;
  patch|label|create|wait|rollout|logs)
    printf '%s %s\n' "${verb}" "${kind}" >> "${MOCK_STATE_DIR}/mutations"
    exit 0
    ;;
  get) ;;
  *) exit 0 ;;
esac

case "${kind}" in
  namespace|secret)
    # Nothing pre-exists, so no log collection or ServiceAccount patch runs.
    exit 1
    ;;
  deployment)
    if [[ "$*" == *--no-headers* ]]; then
      exit 0
    fi
    exit 0
    ;;
  events|clusterobjectset)
    exit 0
    ;;
  clusterobjectdeployment)
    if [[ "$*" == *--ignore-not-found* ]]; then
      case "${MOCK_SCENARIO}" in
        cod_absent) exit 0 ;;
        cod_lookup_error) printf 'Error from server: etcdserver: request timed out\n' >&2; exit 1 ;;
        *) printf 'clusterobjectdeployment.package-operator.run/%s\n' "${name}"; exit 0 ;;
      esac
    fi
    case "${MOCK_SCENARIO}" in
      cod_absent)
        printf 'Error from server (NotFound): clusterobjectdeployments.package-operator.run "%s" not found\n' \
          "${name}" >&2
        exit 1
        ;;
      cod_lookup_error)
        printf 'Error from server: etcdserver: request timed out\n' >&2
        exit 1
        ;;
      *) printf 'deadbeef'; exit 0 ;;
    esac
    ;;
  clusterpackage)
    exists=false
    if [[ "${name}" == "${MOCK_PRODUCTION_PACKAGE}" ]]; then
      if [[ "${MOCK_PRODUCTION_CP}" == "lookup-error" ]]; then
        printf 'Error from server: etcdserver: request timed out\n' >&2
        exit 1
      fi
      [[ "${MOCK_PRODUCTION_CP}" == "absent" ]] || exists=true
    else
      [[ "${MOCK_E2E_CP}" != "present" ]] || exists=true
    fi
    if [[ -e "${MOCK_STATE_DIR}/deleted-${name}" ]]; then
      exists=false
    fi
    if [[ "${exists}" != true ]]; then
      if [[ "$*" == *--ignore-not-found* ]]; then
        exit 0
      fi
      printf 'Error from server (NotFound): clusterpackages.package-operator.run "%s" not found\n' \
        "${name}" >&2
      exit 1
    fi
    if [[ "$*" == *"-o json"* ]]; then
      jq -n --arg image "${MOCK_PRODUCTION_IMAGE}" --arg name "${name}" \
        '{apiVersion:"package-operator.run/v1alpha1",kind:"ClusterPackage",metadata:{name:$name},status:{phase:"Available"},spec:{image:$image,paused:false}}'
      exit 0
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
  local scenario="$1" case_dir="$2" production_cp="${3:-present}" production_image="${4:-${CI_IMAGE}}"
  local artifact_mode="${5:-writable}" e2e_cp="${6:-absent}"
  local artifact_dir="${case_dir}/artifacts"
  local shared_dir="${case_dir}/shared"
  local mock_dir="${case_dir}/bin"

  mkdir -p "${case_dir}/state" "${shared_dir}" "${mock_dir}"
  make_mocks "${mock_dir}"
  # Start each case from a clean copy of the fixed paths the step uses, so one
  # case cannot feed stale input to the next.
  rm -rf /tmp/operator-cr-backup /tmp/ci-registry-creds.json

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
    MOCK_PRODUCTION_CP="${production_cp}" \
    MOCK_E2E_CP="${e2e_cp}" \
    MOCK_PRODUCTION_IMAGE="${production_image}" \
    ARTIFACT_DIR="${artifact_dir}" \
    SHARED_DIR="${shared_dir}" \
    OPERATOR_NAME="${OPERATOR}" \
    OPERATOR_IMAGE="${CI_IMAGE}" \
    OPERATOR_PKO_IMAGE="${CI_IMAGE}" \
    OPERATOR_CRDS="" \
    bash "${COMMAND_SCRIPT}" < /dev/null > "${case_dir}/output.log" 2>&1
}

assert_evidence_is_sanitized() {
  local artifact="$1"
  assert_not_contains "${artifact}" "EVIDENCESENTINEL"
  assert_not_contains "${artifact}" "openshift.org"
  assert_not_contains "${artifact}" "quay"
  assert_not_contains "${artifact}" "sha256"
  assert_not_contains "${artifact}" "Error from server"
  assert_contains "${artifact}" "step=rosa-operator-install"
}

# A ClusterPackage carrying a CI pipeline image is the backup candidate this
# step records as the production baseline. The artifact has to say so without
# naming the image, and the warning must not change the step's behavior.
test_ci_shaped_baseline_is_recorded_without_the_reference() {
  local case_dir="${TEST_ROOT}/ci-baseline" status=0
  mkdir -p "${case_dir}"
  run_script cod_absent "${case_dir}" present "${CI_IMAGE}" || status=$?

  assert_status "${status}" 1 "missing ClusterObjectDeployment"
  local artifact="${case_dir}/artifacts/${EVIDENCE_FILE}"
  assert_contains "${artifact}" "production_clusterpackage=present"
  assert_contains "${artifact}" "production_backup_written=true"
  assert_contains "${artifact}" "production_backup_image_provenance=ci-pipeline"
  assert_contains "${artifact}" "clusterobjectdeployment_lookup_production=absent"
  assert_contains "${artifact}" "clusterobjectdeployment_lookup_e2e=not-attempted"
  assert_evidence_is_sanitized "${artifact}"
  grep -Fq "points at a CI pipeline image" "${case_dir}/output.log" \
    || fail "CI-shaped baseline was not reported in the log"
  # The original oc error still reaches the build log unchanged.
  assert_contains "${case_dir}/output.log" \
    "Error from server (NotFound): clusterobjectdeployments.package-operator.run \"${OPERATOR}\" not found"
  # The backup is still written before any package is paused or deleted.
  [[ -s "${case_dir}/shared/production-clusterpackage.yaml" ]] || fail "backup was not written"
  assert_not_contains "${case_dir}/state/mutations" "apply"
}

# A lookup that fails for any other reason must not be reported as a missing
# object, because the two have different causes.
test_clusterobjectdeployment_lookup_error_is_distinguished() {
  local case_dir="${TEST_ROOT}/cod-lookup-error" status=0
  mkdir -p "${case_dir}"
  run_script cod_lookup_error "${case_dir}" present "${CI_IMAGE}" || status=$?

  assert_status "${status}" 1 "ClusterObjectDeployment lookup error"
  assert_contains "${case_dir}/artifacts/${EVIDENCE_FILE}" \
    "clusterobjectdeployment_lookup_production=lookup-error"
  assert_evidence_is_sanitized "${case_dir}/artifacts/${EVIDENCE_FILE}"
}

# A failed production ClusterPackage lookup keeps its original exit status and
# is not recorded as an absent package.
test_production_clusterpackage_lookup_error_is_recorded() {
  local case_dir="${TEST_ROOT}/cp-lookup-error" status=0
  mkdir -p "${case_dir}"
  run_script restore_ok "${case_dir}" lookup-error "${CI_IMAGE}" || status=$?

  assert_status "${status}" 1 "production ClusterPackage lookup error"
  local artifact="${case_dir}/artifacts/${EVIDENCE_FILE}"
  assert_contains "${artifact}" "production_clusterpackage=lookup-error"
  assert_contains "${artifact}" "production_backup_written=false"
  assert_contains "${artifact}" "production_backup_image_provenance=unknown"
  assert_evidence_is_sanitized "${artifact}"
  grep -Fq "Failed to look up production ClusterPackage" "${case_dir}/output.log" \
    || fail "the original lookup error message is missing"
}

# The success path still succeeds. A baseline whose image does not have the
# shape of a CI pipeline image is reported as not recognized, with no warning.
test_success_path_with_unrecognized_baseline() {
  local case_dir="${TEST_ROOT}/success-unrecognized"
  mkdir -p "${case_dir}"
  run_script restore_ok "${case_dir}" present "${OTHER_IMAGE}" || fail "success path did not succeed"

  local artifact="${case_dir}/artifacts/${EVIDENCE_FILE}"
  assert_contains "${artifact}" "production_clusterpackage=present"
  assert_contains "${artifact}" "production_backup_written=true"
  assert_contains "${artifact}" "production_backup_image_provenance=not-recognized"
  assert_contains "${artifact}" "clusterobjectdeployment_lookup_production=present"
  assert_evidence_is_sanitized "${artifact}"
  assert_not_contains "${case_dir}/output.log" "points at a CI pipeline image"
  assert_contains "${case_dir}/state/mutations" "apply"
  grep -Fq "installed and ready in" "${case_dir}/output.log" \
    || fail "install did not run to completion"
}

# With no production ClusterPackage there is no baseline to classify.
test_absent_production_clusterpackage_has_no_baseline() {
  local case_dir="${TEST_ROOT}/no-production-cp"
  mkdir -p "${case_dir}"
  run_script restore_ok "${case_dir}" absent "${OTHER_IMAGE}" || fail "absent baseline changed the exit status"

  local artifact="${case_dir}/artifacts/${EVIDENCE_FILE}"
  assert_contains "${artifact}" "production_clusterpackage=absent"
  assert_contains "${artifact}" "production_backup_written=false"
  assert_contains "${artifact}" "production_backup_image_provenance=absent"
  assert_contains "${artifact}" "clusterobjectdeployment_lookup_production=not-attempted"
  assert_contains "${artifact}" "clusterobjectdeployment_lookup_e2e=not-attempted"
  [[ ! -e "${case_dir}/shared/production-clusterpackage.yaml" ]] || fail "an unexpected backup was written"
  [[ ! -e "${case_dir}/shared/had-production-cp" ]] || fail "an unexpected had-production-cp marker was written"
}

# A leftover e2e ClusterPackage from an earlier run is paused too, so the
# second ClusterObjectDeployment lookup is reached and recorded separately
# from the production one.
test_leftover_e2e_package_records_its_own_lookup() {
  local case_dir="${TEST_ROOT}/leftover-e2e"
  mkdir -p "${case_dir}"
  run_script restore_ok "${case_dir}" present "${CI_IMAGE}" writable present \
    || fail "a leftover e2e package changed the exit status"

  local artifact="${case_dir}/artifacts/${EVIDENCE_FILE}"
  assert_contains "${artifact}" "clusterobjectdeployment_lookup_production=present"
  assert_contains "${artifact}" "clusterobjectdeployment_lookup_e2e=present"
  assert_evidence_is_sanitized "${artifact}"
  grep -Fq "Removing leftover e2e ClusterPackage" "${case_dir}/output.log" \
    || fail "the leftover e2e package was not removed"
}

# The classification probe runs only after the gating lookup has already
# failed, so a probe that would fail on its own cannot affect a healthy run.
test_probe_is_not_consulted_on_the_success_path() {
  local case_dir="${TEST_ROOT}/probe-not-consulted"
  mkdir -p "${case_dir}"
  run_script restore_ok "${case_dir}" present "${CI_IMAGE}" || fail "success path did not succeed"

  assert_not_contains "${case_dir}/state/oc-calls" \
    "get clusterobjectdeployment ${OPERATOR} --ignore-not-found -o name"
  assert_not_contains "${case_dir}/output.log" "ERROR: ClusterObjectDeployment"
}

# An artifact that cannot be written is reported, and leaves the step's exit
# status and output untouched.
test_artifact_write_failure_is_not_fatal() {
  local case_dir="${TEST_ROOT}/artifact-write-failure" status=0
  mkdir -p "${case_dir}"
  run_script cod_absent "${case_dir}" present "${CI_IMAGE}" unwritable || status=$?

  assert_status "${status}" 1 "artifact write failure on the abort path"
  grep -Fq "WARNING: Could not write ${EVIDENCE_FILE}" "${case_dir}/output.log" \
    || fail "artifact write failure was not reported"
  assert_contains "${case_dir}/output.log" \
    "Error from server (NotFound): clusterobjectdeployments.package-operator.run \"${OPERATOR}\" not found"
  [[ ! -e "${case_dir}/absent-parent" ]] || fail "artifact write created an unexpected directory"
}

test_ci_shaped_baseline_is_recorded_without_the_reference
test_clusterobjectdeployment_lookup_error_is_distinguished
test_production_clusterpackage_lookup_error_is_recorded
test_success_path_with_unrecognized_baseline
test_absent_production_clusterpackage_has_no_baseline
test_leftover_e2e_package_records_its_own_lookup
test_probe_is_not_consulted_on_the_success_path
test_artifact_write_failure_is_not_fatal

echo "PASS: $(basename "${BASH_SOURCE[0]}")"
