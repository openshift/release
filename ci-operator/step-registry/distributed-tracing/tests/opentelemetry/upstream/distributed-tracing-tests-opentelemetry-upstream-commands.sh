#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# Write a flat context file to SHARED_DIR so the qe-agent post-step can detect failures.
# SHARED_DIR only supports flat files (no subdirectories); subdirs are not propagated between steps.
function notify_qe_agent() {
    # The exit status of the step, before anything else runs: the step can fail before any JUnit file exists (a failed
    # clone, a missing image variable, the operator rollout timing out).
    local rc=$?
    local has_failures=false
    grep -rqE --include='*.xml' '<(failure|error)[ >]' "${ARTIFACT_DIR}" 2>/dev/null && has_failures=true
    [[ "${rc}" -ne 0 ]] && has_failures=true

    local i=0
    while IFS= read -r xml; do
        cp "${xml}" "${SHARED_DIR}/qe-agent-junit-${i}.xml" 2>/dev/null || true
        i=$((i + 1))
    done < <(find "${ARTIFACT_DIR}" -name "*.xml" 2>/dev/null)

    cat > "${SHARED_DIR}/qe-agent-context.json" <<CONTEXT
{
  "step_script_ref": "distributed-tracing/tests/opentelemetry/upstream/distributed-tracing-tests-opentelemetry-upstream-commands.sh",
  "has_test_failures": ${has_failures},
  "env": {
    "OPERATOR_IMG": "${OPERATOR_IMG:-}",
    "TARGETALLOCATOR_IMG": "${TARGETALLOCATOR_IMG:-}",
    "OPERATOROPAMPBRIDGE_IMG": "${OPERATOROPAMPBRIDGE_IMG:-}",
    "OPAMP_BRIDGE_SERVER": "${OPAMP_BRIDGE_SERVER:-}",
    "INSTRUMENTATION_JAVA_IMG": "${INSTRUMENTATION_JAVA_IMG:-}",
    "INSTRUMENTATION_NODEJS_IMG": "${INSTRUMENTATION_NODEJS_IMG:-}",
    "INSTRUMENTATION_PYTHON_IMG": "${INSTRUMENTATION_PYTHON_IMG:-}",
    "INSTRUMENTATION_DOTNET_IMG": "${INSTRUMENTATION_DOTNET_IMG:-}",
    "INSTRUMENTATION_APACHE_HTTPD_IMG": "${INSTRUMENTATION_APACHE_HTTPD_IMG:-}",
    "OTLPSINK_IMG": "${OTLPSINK_IMG:-}",
    "RUN_TESTS": "${RUN_TESTS:-}",
    "SKIP_TESTS": "${SKIP_TESTS:-}"
  }
}
CONTEXT
    echo "QE agent context and ${i} JUnit XML(s) written to SHARED_DIR (has_test_failures=${has_failures})"
}
trap notify_qe_agent EXIT

OPERATOR_NAMESPACE="opentelemetry-operator-system"
OPERATOR_DEPLOYMENT="opentelemetry-operator-controller-manager"
WEBHOOK_DEPLOYMENT="opentelemetry-operator-webhook"
# The full suite. Four directories run on their own: tests/e2e-instrumentation-go and tests/e2e-ta-standalone are Go
# test suites, not chainsaw tests (see below), tests/e2e-metadata-filters needs the metadata filter variables set on the
# operator first, and tests/e2e-openshift-tls-profile changes the cluster-wide TLS profile, which rolls out a
# MachineConfig update that disrupts any test running next to it, so it runs last.
FULL_SUITE="tests/e2e tests/e2e-autoscale tests/e2e-crd-validations tests/e2e-openshift tests/e2e-instrumentation
tests/e2e-instrumentation-go tests/e2e-pdb tests/e2e-opampbridge tests/e2e-otel tests/e2e-multi-instrumentation
tests/e2e-targetallocator-cr tests/e2e-targetallocator tests/e2e-ta-collector-mtls tests/e2e-ta-standalone
tests/e2e-prometheuscr tests/e2e-sidecar tests/e2e-metadata-filters tests/e2e-openshift-tls-profile"
METADATA_FILTERS_DIR="tests/e2e-metadata-filters"
# The instrumentation tests run twice in the full suite: first with the default auto-instrumentation images of the
# operator, then with the images built in this CI run (see below).
INSTRUMENTATION_DIRS=("tests/e2e-instrumentation" "tests/e2e-multi-instrumentation")
# The Go auto-instrumentation suite: each test deploys an OTLP sink (OTLPSINK_IMG), a collector and an instrumented app
# into a namespace of its own, and asserts on the telemetry the sink received. It runs through the make targets of the
# repository, which write a JUnit report: e2e-instrumentation-go-default with the default auto-instrumentation images
# of the operator, e2e-instrumentation-go with the images built in this CI run.
GO_INSTRUMENTATION_DIR="tests/e2e-instrumentation-go"
# The standalone target allocator suite deploys the target allocator built in this CI run (TARGETALLOCATOR_IMG) and
# collectors directly, not through the operator, into a namespace of its own per test, and asserts on how the target
# allocator assigns the targets. The collector image is the default of the make target, the core collector release that
# the repository pins. It runs through the make target e2e-ta-standalone, which writes a JUnit report.
TA_STANDALONE_DIR="tests/e2e-ta-standalone"
TLS_PROFILE_DIR="tests/e2e-openshift-tls-profile"

for required in OPERATOR_IMG TARGETALLOCATOR_IMG OPERATOROPAMPBRIDGE_IMG OPAMP_BRIDGE_SERVER INSTRUMENTATION_JAVA_IMG \
  INSTRUMENTATION_NODEJS_IMG INSTRUMENTATION_PYTHON_IMG INSTRUMENTATION_DOTNET_IMG INSTRUMENTATION_APACHE_HTTPD_IMG \
  OTLPSINK_IMG; do
  if [[ -z "${!required:-}" ]]; then
    echo "ERROR: ${required} must be set. The image variables are filled from the pipeline images that the ci-operator config builds."
    exit 1
  fi
done
if [[ -n "${RUN_TESTS:-}" && -n "${SKIP_TESTS:-}" ]]; then
  echo "ERROR: RUN_TESTS and SKIP_TESTS cannot both be set. A job either names the tests to run or the tests to skip from the full suite."
  exit 1
fi
if [[ -z "${RUN_TESTS:-}" && -z "${SKIP_TESTS:-}" ]]; then
  echo "ERROR: neither RUN_TESTS nor SKIP_TESTS is set. A job names either the tests to run or the tests to skip from the full suite; a job config that sets neither is stale."
  exit 1
fi
echo "Operator image under test: ${OPERATOR_IMG}"
echo "Target allocator image under test: ${TARGETALLOCATOR_IMG}"

# Copy the operator repository (the pull request source baked into the obs-tests-runner image) to a writable directory.
cp -R /tmp/opentelemetry-operator /tmp/otel-tests
cd /tmp/otel-tests

# The upstream repository does not have the additional OpenTelemetry tests (tests/e2e-otel): take them from the main
# branch of the QE repository.
git clone --depth 1 --branch main https://github.com/openshift/distributed-tracing-qe.git /tmp/distributed-tracing-qe
rm -rf tests/e2e-otel
mv /tmp/distributed-tracing-qe/tests/e2e-otel tests/

# Set the OpAMP bridge server image of the tests to the image built in this CI run. Any tag is replaced: the tests used
# the ve2e tag, and use main since the e2e test apps were moved to tests/test-e2e-apps.
find . -path ./.git -prune -o -type f -exec sed -i -E "s|ghcr.io/open-telemetry/opentelemetry-operator/e2e-test-app-bridge-server:[A-Za-z0-9._-]+|${OPAMP_BRIDGE_SERVER}|g" {} +

# Skipped in every job: the must-gather test, until the jobs pass it a must-gather image with the fix for TRACING-7108
# (open-telemetry/opentelemetry-operator#6042). The released image stops gathering at a collector pod whose logs cannot
# be read yet, such as a pod of another test that is still starting, so the test fails on that known bug. To re-enable
# the test, remove this block and set MUSTGATHER_IMG to an image with the fix.
MUSTGATHER_TEST_DIR="tests/e2e-openshift/must-gather"
if [[ -d "${MUSTGATHER_TEST_DIR}" ]]; then
  echo "Skipping ${MUSTGATHER_TEST_DIR} in every job until the test uses a must-gather image with the fix (TRACING-7108)."
  rm -rf -- "${MUSTGATHER_TEST_DIR}"
fi

# The tests to run: exactly RUN_TESTS, or the full suite minus SKIP_TESTS.
if [[ -n "${RUN_TESTS:-}" ]]; then
  echo "Running the tests of RUN_TESTS: ${RUN_TESTS}"
  # shellcheck disable=SC2206 # RUN_TESTS is a space separated list
  requested=(${RUN_TESTS})
  selected=()
  for dir in "${requested[@]}"; do
    # A trailing slash is removed: the directories that run on their own are told apart by their exact names.
    dir="${dir%/}"
    # The must-gather test stays skipped when RUN_TESTS names it; the other tests of RUN_TESTS still run.
    if [[ "${dir}" == "${MUSTGATHER_TEST_DIR}" || "${dir}" == "${MUSTGATHER_TEST_DIR}"/* ]]; then
      echo "Not running ${dir} of RUN_TESTS: the must-gather test is skipped in every job (TRACING-7108)."
      continue
    fi
    if [[ ! -d "${dir}" ]]; then
      echo "ERROR: the test directory ${dir} of RUN_TESTS does not exist in the repository."
      exit 1
    fi
    selected+=("${dir}")
  done
  if [[ ${#selected[@]} -eq 0 ]]; then
    echo "ERROR: RUN_TESTS names no test that runs: the must-gather test is skipped in every job (TRACING-7108)."
    exit 1
  fi
else
  echo "Running the full suite: ${FULL_SUITE}"
  # Remove the tests that cannot run on this OpenShift version, platform or architecture. Only paths under tests/
  # without a ".." component are accepted, so that nothing outside tests/ can be removed; globs are expanded by the
  # shell. The paths that exist and get removed are recorded, so that a suite directory removed as a whole (also
  # through a glob) is told apart from one that never existed.
  IFS=' ' read -ra SKIP_TEST_ARRAY <<< "${SKIP_TESTS}"
  INVALID_TESTS=""
  removed=()
  for test in "${SKIP_TEST_ARRAY[@]}"; do
    if [[ "${test}" != tests/* || "${test}" == *..* ]]; then
      INVALID_TESTS+=" ${test}"
      continue
    fi
    # shellcheck disable=SC2086 # the entry may be a glob
    for path in ${test}; do
      [[ -e "${path}" ]] && removed+=("${path}")
    done
  done
  if [[ -n "${INVALID_TESTS}" ]]; then
    echo "These test cases are not valid to be skipped:${INVALID_TESTS}"
  fi
  if [[ ${#removed[@]} -gt 0 ]]; then
    echo "Skipping tests: ${removed[*]}"
    rm -rf -- "${removed[@]}"
  fi
  # A suite directory that SKIP_TESTS removed as a whole is left out; a suite directory that does not exist on the
  # branch is an error of the suite list, not something to skip silently.
  selected=()
  for dir in ${FULL_SUITE}; do
    if [[ -d "${dir}" ]]; then
      selected+=("${dir}")
    elif [[ " ${removed[*]:-} " == *" ${dir} "* ]]; then
      echo "Suite directory ${dir} skipped as a whole."
    else
      echo "ERROR: the suite directory ${dir} does not exist in the repository; update the full suite list in this step."
      exit 1
    fi
  done
fi

# The standalone target allocator suite, the Go instrumentation suite, the metadata filters and the TLS profile tests
# run on their own after the rest, in that order (see FULL_SUITE).
main_dirs=()
run_ta_standalone=false
run_go_instrumentation=false
run_metadata_filters=false
run_tls_profile=false
for dir in "${selected[@]}"; do
  case "${dir}" in
    "${TA_STANDALONE_DIR}") run_ta_standalone=true ;;
    "${GO_INSTRUMENTATION_DIR}") run_go_instrumentation=true ;;
    "${METADATA_FILTERS_DIR}") run_metadata_filters=true ;;
    "${TLS_PROFILE_DIR}") run_tls_profile=true ;;
    *) main_dirs+=("${dir}") ;;
  esac
done

# Enable user workload monitoring
oc apply -f tests/e2e-openshift/otlp-metrics-traces/01-workload-monitoring.yaml

# Install Prometheus ScrapeConfig CRD, unless the cluster already has it. The version is the one the operator is built with.
if ! oc get crd scrapeconfigs.monitoring.coreos.com > /dev/null 2>&1; then
  oc create -f https://raw.githubusercontent.com/prometheus-operator/prometheus-operator/v0.92.0/example/prometheus-operator-crd/monitoring.coreos.com_scrapeconfigs.yaml
fi

# NAMESPACE conflicts with chainsaw.
unset NAMESPACE
oc get nodes -l node-role.kubernetes.io/worker -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | xargs -I {} oc label nodes {} ingress-ready=true --overwrite

# The tests are only meaningful if the installed operator is the image built from the PR. The bundle references it
# through the ci-operator substitution, so fail loudly when the substitution did not apply.
# An image built for more than one architecture is a manifest list. Every ci-operator run that shares the test
# namespace pushes that list again, and the pushes can get different digests for the same per-architecture images, so
# the bundle can reference another list digest than OPERATOR_IMG. When the digests differ, every per-architecture
# image of the installed image must be one of OPERATOR_IMG. Reading the build farm registry needs a login: with an
# empty KUBECONFIG, oc logs in to the registry of OPERATOR_IMG with the service account of this step.

# Prints the digests of the per-architecture images of an image: the members of a manifest list, or the image itself.
image_digests() {
  oc image info --registry-config "${registry_config}" --show-multiarch -o json "$1" |
    jq -r 'if type == "array" then .[].digest // empty else .digest // empty end' | sort -u
}

registry_config=""
operator_digests=""
for deployment in "${OPERATOR_DEPLOYMENT}" "${WEBHOOK_DEPLOYMENT}"; do
  installed_image=$(oc -n "${OPERATOR_NAMESPACE}" get deployment "${deployment}" -o jsonpath='{.spec.template.spec.containers[0].image}')
  echo "Image of ${deployment}: ${installed_image}"
  if [[ "${installed_image##*@}" == "${OPERATOR_IMG##*@}" ]]; then
    continue
  fi
  if [[ -z "${registry_config}" ]]; then
    registry_config=$(mktemp)
    echo '{}' > "${registry_config}"
    if ! KUBECONFIG="" oc registry login --registry "${OPERATOR_IMG%%/*}" --to "${registry_config}"; then
      echo "ERROR: could not log in to the build farm registry to compare ${installed_image} with ${OPERATOR_IMG}."
      exit 1
    fi
    if ! operator_digests=$(image_digests "${OPERATOR_IMG}") || [[ -z "${operator_digests}" ]]; then
      echo "ERROR: could not read the per-architecture images of ${OPERATOR_IMG}."
      exit 1
    fi
  fi
  if ! installed_digests=$(image_digests "${installed_image}") || [[ -z "${installed_digests}" ]] ||
    [[ -n "$(comm -23 <(echo "${installed_digests}") <(echo "${operator_digests}"))" ]]; then
    echo "ERROR: ${deployment} does not run the operator image built from the PR (${OPERATOR_IMG})."
    exit 1
  fi
  echo "The per-architecture images of ${deployment} are images of ${OPERATOR_IMG}."
done
if [[ -n "${registry_config}" ]]; then
  rm -f "${registry_config}"
fi

# If cert-manager CRDs are installed (from install-operators), grant the operator cert-manager RBAC and restart it
# so it detects cert-manager at startup. The operator checks for cert-manager CRDs only once, at startup.
# Also download cmctl, which the e2e-ta-collector-mtls tests use to renew certificates.
if oc get crd certificates.cert-manager.io > /dev/null 2>&1; then
  echo "Cert-manager CRDs detected, granting the operator cert-manager RBAC and restarting."
  for _ in $(seq 1 60); do
    oc -n cert-manager get deployment cert-manager-webhook > /dev/null 2>&1 && break
    sleep 5
  done
  oc -n cert-manager wait --for=condition=Available deployment --all --timeout=5m
  # cmctl moved to github.com/cert-manager/cmctl after cert-manager v1.14. The cert-manager v1.10.0 build (Go 1.19)
  # crashes under x86 emulation (fatal error: lfstack.push); a current release runs there and natively. The binary
  # follows the architecture of the runner.
  if [[ ! -x bin/cmctl ]]; then
    case "$(uname -m)" in
      x86_64) cmctl_arch=amd64 ;;
      aarch64 | arm64) cmctl_arch=arm64 ;;
      ppc64le | s390x) cmctl_arch=$(uname -m) ;;
      *) echo "ERROR: no cmctl build for the runner architecture $(uname -m)."; exit 1 ;;
    esac
    mkdir -p bin
    curl -fSL --retry 5 --retry-delay 2 --retry-all-errors -o bin/cmctl \
      "https://github.com/cert-manager/cmctl/releases/download/v2.6.2/cmctl_linux_${cmctl_arch}"
    chmod +x bin/cmctl
  fi
  sa=$(oc -n "${OPERATOR_NAMESPACE}" get deployment "${OPERATOR_DEPLOYMENT}" -o jsonpath='{.spec.template.spec.serviceAccountName}')
  jq -n --arg sa "${sa}" --arg ns "${OPERATOR_NAMESPACE}" '{
    apiVersion: "v1",
    kind: "List",
    items: [
      {apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRole", metadata: {name: "opentelemetry-operator-cert-manager-permissions"},
       rules: [{apiGroups: ["cert-manager.io"], resources: ["issuers", "certificaterequests", "certificates"],
                verbs: ["create", "get", "list", "watch", "update", "patch", "delete"]}]},
      {apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRoleBinding", metadata: {name: "opentelemetry-operator-cert-manager-permissions"},
       roleRef: {apiGroup: "rbac.authorization.k8s.io", kind: "ClusterRole", name: "opentelemetry-operator-cert-manager-permissions"},
       subjects: [{kind: "ServiceAccount", name: $sa, namespace: $ns}]}
    ]}' | oc apply -f -
  oc -n "${OPERATOR_NAMESPACE}" delete pods -l app.kubernetes.io/name=opentelemetry-operator
  for operator_deployment in "${OPERATOR_DEPLOYMENT}" "${WEBHOOK_DEPLOYMENT}"; do
    pod_selector=$(oc -n "${OPERATOR_NAMESPACE}" get deployment "${operator_deployment}" -o json |
      jq -r '.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(",")')
    deadline=$((SECONDS + 300))
    pods_ready=false
    while (( SECONDS < deadline )); do
      if oc -n "${OPERATOR_NAMESPACE}" wait --for=condition=Ready pod -l "${pod_selector}" --timeout=10s 2>/dev/null; then
        pods_ready=true
        break
      fi
      sleep 5
    done
    if [[ "${pods_ready}" != "true" ]]; then
      echo "ERROR: the replacement pods of ${operator_deployment} did not become ready after cert-manager RBAC grant."
      exit 1
    fi
    oc -n "${OPERATOR_NAMESPACE}" rollout status "deployment/${operator_deployment}" --timeout=300s
  done
fi

# Sets environment variables on the operator: set_operator_env NAME=VALUE [NAME=VALUE ...]
# The product CSV (bundle/art.yaml) sets the RELATED_IMAGE_* variables on the manager and on the webhook deployment,
# so both deployments are patched. The env of each container is rebuilt without any existing entry of the given
# variables, so the patch never creates duplicates, whether or not the installed bundle already carries them.
# Returns once OLM rolled out the patched deployments: each must carry exactly one entry of every variable with
# the requested value, and must be Available.
function set_operator_env() {
  local names='[]' entries='[]' pair csv_list csv_name patch deployment patched
  for pair in "$@"; do
    names=$(jq -c --arg n "${pair%%=*}" '. + [$n]' <<< "${names}")
    entries=$(jq -c --arg n "${pair%%=*}" --arg v "${pair#*=}" '. + [{"name": $n, "value": $v}]' <<< "${entries}")
  done
  echo "Setting the operator environment variables: $(jq -r 'map(.name) | join(" ")' <<< "${entries}")"

  # List the CSVs first: with pipefail, "grep -m1" closing the pipe early can fail "oc get" with SIGPIPE while the CSV exists.
  csv_list=$(oc get csv -n "${OPERATOR_NAMESPACE}" -o name)
  csv_name=$(grep -m1 "opentelemetry-operator" <<< "${csv_list}" | cut -d/ -f2 || true)
  if [[ -z "${csv_name}" ]]; then
    echo "ERROR: no opentelemetry-operator CSV found in namespace ${OPERATOR_NAMESPACE}."
    exit 1
  fi
  patch=$(oc get csv "${csv_name}" -n "${OPERATOR_NAMESPACE}" -o json | jq -c \
    --arg manager "${OPERATOR_DEPLOYMENT}" \
    --arg webhook "${WEBHOOK_DEPLOYMENT}" \
    --argjson names "${names}" \
    --argjson entries "${entries}" '
    [.spec.install.spec.deployments | to_entries[] | select(.value.name == $manager or .value.name == $webhook) |
     {"op": "add",
      "path": "/spec/install/spec/deployments/\(.key)/spec/template/spec/containers/0/env",
      "value": (((.value.spec.template.spec.containers[0].env // [])
                 | map(select(.name as $n | ($names | index($n)) == null)))
                + $entries)}]')
  if [[ "$(jq length <<< "${patch}")" != "2" ]]; then
    echo "ERROR: expected the ${OPERATOR_DEPLOYMENT} and ${WEBHOOK_DEPLOYMENT} deployments in the CSV ${csv_name}."
    exit 1
  fi
  oc -n "${OPERATOR_NAMESPACE}" patch csv "${csv_name}" --type=json -p "${patch}"

  for deployment in "${OPERATOR_DEPLOYMENT}" "${WEBHOOK_DEPLOYMENT}"; do
    patched=false
    for _ in $(seq 1 30); do
      if oc -n "${OPERATOR_NAMESPACE}" get deployment "${deployment}" -o json | jq -e --argjson entries "${entries}" '
        (.spec.template.spec.containers[0].env // []) as $env
        | all($entries[]; . as $e | ([$env[] | select(.name == $e.name) | .value] == [$e.value]))' > /dev/null; then
        patched=true
        break
      fi
      sleep 10
    done
    if [[ "${patched}" != "true" ]]; then
      echo "ERROR: the deployment ${deployment} does not carry the requested environment variables."
      exit 1
    fi
    oc -n "${OPERATOR_NAMESPACE}" rollout status deployment "${deployment}" --timeout=5m
    oc -n "${OPERATOR_NAMESPACE}" wait --for=condition=Available deployment "${deployment}" --timeout=5m
  done
}

# The auto-instrumentation images built in this CI run.
instrumentation_env=(
  "RELATED_IMAGE_AUTO_INSTRUMENTATION_JAVA=${INSTRUMENTATION_JAVA_IMG}"
  "RELATED_IMAGE_AUTO_INSTRUMENTATION_NODEJS=${INSTRUMENTATION_NODEJS_IMG}"
  "RELATED_IMAGE_AUTO_INSTRUMENTATION_PYTHON=${INSTRUMENTATION_PYTHON_IMG}"
  "RELATED_IMAGE_AUTO_INSTRUMENTATION_DOTNET=${INSTRUMENTATION_DOTNET_IMG}"
  "RELATED_IMAGE_AUTO_INSTRUMENTATION_APACHE_HTTPD=${INSTRUMENTATION_APACHE_HTTPD_IMG}"
)

# Runs a Go test suite: go_suite DIR TARGET REPORT COMMAND... runs COMMAND, which runs the make target TARGET of the
# suite directory DIR, and copies the JUnit report of the target to ARTIFACT_DIR as REPORT.xml, also when tests failed.
# Returns non-zero when the tests failed or no report was written.
function go_suite() {
  local dir=$1 target=$2 report=$3 rc=0
  shift 3
  local junit=".testresults/e2e/${target}.xml"
  echo "=== Running: ${dir} (make ${target})"
  rm -f "${junit}"
  "$@" || rc=$?
  if [[ -s "${junit}" ]]; then
    cp "${junit}" "${ARTIFACT_DIR}/${report}.xml" || rc=1
  else
    echo "ERROR: make ${target} did not write the JUnit report ${junit}."
    rc=1
  fi
  return "${rc}"
}

# Runs the Go instrumentation suite through the make target $1 and copies its JUnit report to ARTIFACT_DIR as $2.xml.
# e2e-instrumentation-go sets the images built in this CI run in the Instrumentation CRs. The suite sets every
# INSTRUMENTATION_*_IMG variable of its environment in the CRs, so e2e-instrumentation-go-default runs without them, and
# the agents come from the operator.
function go_instrumentation_suite() {
  local target=$1 report=$2
  local make_env=(env)
  if [[ "${target}" == "e2e-instrumentation-go-default" ]]; then
    make_env+=(-u INSTRUMENTATION_JAVA_IMG -u INSTRUMENTATION_NODEJS_IMG -u INSTRUMENTATION_PYTHON_IMG
      -u INSTRUMENTATION_DOTNET_IMG -u INSTRUMENTATION_APACHE_HTTPD_IMG)
  fi
  go_suite "${GO_INSTRUMENTATION_DIR}" "${target}" "${report}" \
    "${make_env[@]}" make "${target}" OTLPSINK_IMG="${OTLPSINK_IMG}"
}

# Point the operator at the target allocator and OpAMP bridge images built in this CI run. The collector image is the
# default of the operator. PHP and Ruby auto-instrumentation are not enabled in the OpenShift bundle and the PHP and Ruby
# tests of tests/e2e-instrumentation fail without it, so enable them. A job that names its tests (RUN_TESTS) runs them
# once, with the auto-instrumentation images built in this CI run; the full suite runs the instrumentation tests twice
# (see below).
operator_env=(
  "RELATED_IMAGE_TARGET_ALLOCATOR=${TARGETALLOCATOR_IMG}"
  "RELATED_IMAGE_OPERATOR_OPAMP_BRIDGE=${OPERATOROPAMPBRIDGE_IMG}"
  "ENABLE_PHP_AUTO_INSTRUMENTATION=true"
  "ENABLE_RUBY_AUTO_INSTRUMENTATION=true"
)
if [[ -n "${RUN_TESTS:-}" ]]; then
  operator_env+=("${instrumentation_env[@]}")
fi
set_operator_env "${operator_env[@]}"

# The sidecar tests carry the label sidecar=native|legacy: native sidecars are used from OpenShift 4.16. The selector
# keeps the variant of this OpenShift version and every test without the label.
oc_version=$(oc get clusterversion version -o jsonpath='{.status.desired.version}' 2>/dev/null || true)
oc_version_major=$(echo "$oc_version" | cut -d . -f 1)
oc_version_minor=$(echo "$oc_version" | cut -d . -f 2)
selector="sidecar!=native"
if [[ -n "$oc_version_major" ]] && { [[ "$oc_version_major" -ge 5 ]] || { [[ "$oc_version_major" -eq 4 ]] && [[ "$oc_version_minor" -ge 16 ]]; }; }; then
  selector="sidecar!=legacy"
fi

any_errors=false

if [[ ${#main_dirs[@]} -gt 0 ]]; then
  echo "=== Running: ${main_dirs[*]} (selector ${selector})"
  chainsaw test \
    --quiet \
    --report-name "junit_otel_e2e" \
    --report-path "$ARTIFACT_DIR" \
    --report-format "XML" \
    --selector "${selector}" \
    --test-dir \
    "${main_dirs[@]}" || any_errors=true
fi

# The standalone target allocator suite does not use the operator, so the operator state of the later phases does not
# matter to it.
if [[ "${run_ta_standalone}" == "true" ]]; then
  go_suite "${TA_STANDALONE_DIR}" e2e-ta-standalone junit_otel_e2e_ta_standalone \
    make e2e-ta-standalone TARGETALLOCATOR_IMG="${TARGETALLOCATOR_IMG}" || any_errors=true
fi

# The Go instrumentation suite runs once for a job with RUN_TESTS, with the auto-instrumentation images built in this CI
# run, which are also the defaults of its operator. The full suite runs it here with the default images of the operator,
# and a second time with the images built in this CI run (see below).
if [[ "${run_go_instrumentation}" == "true" ]]; then
  if [[ -n "${RUN_TESTS:-}" ]]; then
    go_instrumentation_suite e2e-instrumentation-go junit_otel_e2e_instrumentation_go_pipeline_images || any_errors=true
  else
    go_instrumentation_suite e2e-instrumentation-go-default junit_otel_e2e_instrumentation_go_default || any_errors=true
  fi
fi

if [[ "${run_metadata_filters}" == "true" ]]; then
  set_operator_env "ANNOTATIONS_FILTER=.*filter.out,config.*.gke.io.*" "LABELS_FILTER=.*filter.out"
  echo "=== Running: ${METADATA_FILTERS_DIR} (selector ${selector})"
  chainsaw test \
    --quiet \
    --report-name "junit_otel_e2e_metadata_filters" \
    --report-path "$ARTIFACT_DIR" \
    --report-format "XML" \
    --selector "${selector}" \
    --test-dir \
    "${METADATA_FILTERS_DIR}" || any_errors=true
fi

# The instrumentation tests of the full suite, chainsaw and Go, run a second time with the auto-instrumentation images
# built in this CI run. The directories that SKIP_TESTS removed as a whole are left out.
if [[ -z "${RUN_TESTS:-}" ]]; then
  instrumentation_dirs=()
  for dir in "${INSTRUMENTATION_DIRS[@]}"; do
    [[ -d "${dir}" ]] && instrumentation_dirs+=("${dir}")
  done
  if [[ ${#instrumentation_dirs[@]} -gt 0 ]]; then
    set_operator_env "${instrumentation_env[@]}"
    echo "=== Running: ${instrumentation_dirs[*]} with the auto-instrumentation images of this CI run (selector ${selector})"
    chainsaw test \
      --quiet \
      --report-name "junit_otel_e2e_instrumentation_pipeline_images" \
      --report-path "$ARTIFACT_DIR" \
      --report-format "XML" \
      --selector "${selector}" \
      --test-dir \
      "${instrumentation_dirs[@]}" || any_errors=true
  fi
  if [[ "${run_go_instrumentation}" == "true" ]]; then
    go_instrumentation_suite e2e-instrumentation-go junit_otel_e2e_instrumentation_go_pipeline_images || any_errors=true
  fi
fi

# The automatic RBAC tests run near the end: once the Operator can create the RBAC resources it adds a finalizer to the
# collectors, which affects other tests. Only the full suite runs them, a job with RUN_TESTS names its tests.
# The Operator creates the RBAC resources of the collectors only when its service account is allowed to manage cluster
# roles and cluster role bindings (the documented procedure), and it can only grant permissions that it holds itself,
# so the permissions that the tests make it grant are added as well. The rules are read from the test directory to
# stay in sync with the upstream tests.
RBAC_TEST_DIR="tests/e2e-automatic-rbac"
if [[ -z "${RUN_TESTS:-}" && -d "${RBAC_TEST_DIR}/extra-permissions-operator" ]]; then
  RBAC_RULES=$(for rules_file in "${RBAC_TEST_DIR}"/extra-permissions-operator/*.yaml; do yq -o=json '[.[].value]' "$rules_file"; done | jq -s -c 'add')
  jq -n --argjson rules "$RBAC_RULES" --arg sa "${OPERATOR_DEPLOYMENT}" --arg ns "${OPERATOR_NAMESPACE}" '{
    apiVersion: "v1",
    kind: "List",
    items: [
      {apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRole", metadata: {name: "generate-processors-rbac"}, rules: $rules},
      {apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRoleBinding", metadata: {name: "generate-processors-rbac"},
       roleRef: {apiGroup: "rbac.authorization.k8s.io", kind: "ClusterRole", name: "generate-processors-rbac"},
       subjects: [{kind: "ServiceAccount", name: $sa, namespace: $ns}]}
    ]}' | oc apply -f -

  # The Operator detects the permissions when it starts, restart the controller and the webhook. The pods are deleted
  # because OLM reverts a "rollout restart" of the deployments, which are managed by the CSV.
  oc -n "${OPERATOR_NAMESPACE}" delete pods -l app.kubernetes.io/name=opentelemetry-operator
  for operator_deployment in "${OPERATOR_DEPLOYMENT}" "${WEBHOOK_DEPLOYMENT}"; do
    # "oc wait" does not wait for pods to appear, so retry until the replacement pods exist and are Ready.
    pod_selector=$(oc -n "${OPERATOR_NAMESPACE}" get deployment "${operator_deployment}" -o json |
      jq -r '.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(",")')
    deadline=$((SECONDS + 300))
    pods_ready=false
    while (( SECONDS < deadline )); do
      if oc -n "${OPERATOR_NAMESPACE}" wait --for=condition=Ready pod -l "${pod_selector}" --timeout=10s; then
        pods_ready=true
        break
      fi
      sleep 5
    done
    if [[ "${pods_ready}" != "true" ]]; then
      echo "ERROR: the replacement pods of ${operator_deployment} did not become ready."
      exit 1
    fi
    oc -n "${OPERATOR_NAMESPACE}" rollout status "deployment/${operator_deployment}" --timeout=300s
  done

  echo "=== Running: ${RBAC_TEST_DIR} (selector ${selector})"
  chainsaw test \
    --quiet \
    --report-name "junit_otel_e2e_automatic_rbac" \
    --report-path "$ARTIFACT_DIR" \
    --report-format "XML" \
    --selector "${selector}" \
    --test-dir \
    "${RBAC_TEST_DIR}" || any_errors=true
fi

# Last: the TLS profile tests change the cluster-wide TLS profile and wait for the MachineConfig rollout.
if [[ "${run_tls_profile}" == "true" ]]; then
  echo "=== Running: ${TLS_PROFILE_DIR} (selector ${selector})"
  chainsaw test \
    --quiet \
    --report-name "junit_otel_e2e_tls_profile" \
    --report-path "$ARTIFACT_DIR" \
    --report-format "XML" \
    --selector "${selector}" \
    --test-dir \
    "${TLS_PROFILE_DIR}" || any_errors=true
fi

if $any_errors; then
  echo "Tests failed, check the logs for more details."
  exit 1
fi
echo "All the tests passed."
