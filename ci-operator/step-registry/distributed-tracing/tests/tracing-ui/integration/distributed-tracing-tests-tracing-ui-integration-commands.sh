#!/bin/bash
set -o nounset
set -o pipefail

# This script is designed to run as a step in Prow CI (OpenShift CI) jobs.
# We intentionally use 'exit 0' instead of 'exit 1' for failures to prevent
# blocking subsequent test steps in the CI pipeline. When a step exits with
# a non-zero code, the job stops and doesn't proceed to run subsequent steps.
# Since we're adding multiple test steps for different components, we want
# all steps to run regardless of individual step failures. Test failures
# can still be identified and analyzed through junit reports which are
# stored in the artifact directory and job status. A final step can be added 
# to parse the junit reports and fail the job if any tests fail.

# List of variables to check.
vars=(
  CYPRESS_SKIP_COO_INSTALL
  CYPRESS_COO_UI_INSTALL
  CYPRESS_KONFLUX_COO_BUNDLE_IMAGE
  CYPRESS_CUSTOM_COO_BUNDLE_IMAGE
  CYPRESS_DT_CONSOLE_IMAGE
  CYPRESS_COO_NAMESPACE
  CYPRESS_LIGHTSPEED_CONSOLE_IMAGE
  CYPRESS_LIGHTSPEED_PROVIDER_URL
  CYPRESS_LIGHTSPEED_PROVIDER_TOKEN
  CYPRESS_SKIP_TESTS
)

# Loop through each variable.
for var in "${vars[@]}"; do
  if [[ -z "${!var}" ]]; then
    unset "$var"
    echo "Unset variable: $var"
  else
    echo "$var is set to '${!var}'"
  fi
done

# Read kubeadmin password from file
if [[ -z "${KUBEADMIN_PASSWORD_FILE:-}" ]]; then
  echo "Error: KUBEADMIN_PASSWORD_FILE variable is not set"
  exit 0
fi

if [[ ! -f "${KUBEADMIN_PASSWORD_FILE}" ]]; then
  echo "Error: Kubeadmin password file ${KUBEADMIN_PASSWORD_FILE} does not exist"
  exit 0
fi

kubeadmin_password=$(cat "${KUBEADMIN_PASSWORD_FILE}")
echo "Successfully read kubeadmin password from ${KUBEADMIN_PASSWORD_FILE}"

# Read Lightspeed credentials from vault if not already set
LIGHTSPEED_PROVIDER_TOKEN_FILE="/var/run/vault/dt-secrets/lightspeed-provider-token"
LIGHTSPEED_PROVIDER_URL_FILE="/var/run/vault/dt-secrets/lightspeed-provider-url"

if [[ -z "${CYPRESS_LIGHTSPEED_PROVIDER_TOKEN:-}" ]]; then
  if [[ -f "${LIGHTSPEED_PROVIDER_TOKEN_FILE}" ]]; then
    CYPRESS_LIGHTSPEED_PROVIDER_TOKEN=$(cat "${LIGHTSPEED_PROVIDER_TOKEN_FILE}")
    export CYPRESS_LIGHTSPEED_PROVIDER_TOKEN
    echo "Successfully read Lightspeed provider token from ${LIGHTSPEED_PROVIDER_TOKEN_FILE}"
  else
    echo "Warning: Lightspeed provider token file ${LIGHTSPEED_PROVIDER_TOKEN_FILE} does not exist"
  fi
fi

if [[ -z "${CYPRESS_LIGHTSPEED_PROVIDER_URL:-}" ]]; then
  if [[ -f "${LIGHTSPEED_PROVIDER_URL_FILE}" ]]; then
    CYPRESS_LIGHTSPEED_PROVIDER_URL=$(cat "${LIGHTSPEED_PROVIDER_URL_FILE}")
    export CYPRESS_LIGHTSPEED_PROVIDER_URL
    echo "Successfully read Lightspeed provider URL from ${LIGHTSPEED_PROVIDER_URL_FILE}"
  else
    echo "Warning: Lightspeed provider URL file ${LIGHTSPEED_PROVIDER_URL_FILE} does not exist"
  fi
fi

# Set proxy vars.
if [ -f "${SHARED_DIR}/proxy-conf.sh" ] ; then
  source "${SHARED_DIR}/proxy-conf.sh"
fi

## skip all tests when console is not installed.
if ! (oc get clusteroperator console --kubeconfig=${KUBECONFIG}) ; then
  echo "console is not installed, skipping all console tests."
  exit 0
fi

# Copies a file to SHARED_DIR. SHARED_DIR is limited to 1 MiB in total, for all steps of the job, and going over it
# loses everything this step shares: a file is copied only if the total stays below 700 KiB.
function share_file() {
    local size shared_size
    size=$(wc -c < "$1") || return 1
    shared_size=$(find -L "${SHARED_DIR}" -type f -exec cat {} + 2>/dev/null | wc -c) || true
    # 700 KiB, less 16 KiB for qe-agent-context.json, which is written last.
    if (( size + shared_size >= 700416 )); then
        echo "Not shared with the qe-agent: $1 (${size} bytes, SHARED_DIR already holds ${shared_size} bytes)."
        return 1
    fi
    cp "$1" "${SHARED_DIR}/$2" 2>/dev/null
}

TEST_OUTPUT="/tmp/qe-agent-test-output.log"
CYPRESS_FAILED=false
# Copies the output to TEST_OUTPUT too. A failed write must not fail the tests.
function keep_output() {
    tee -a "${TEST_OUTPUT}" || true
}

# Function to copy artifacts to the artifact directory and SHARED_DIR/qe-agent after test run.
function copyArtifacts {
  if [ -d "gui_test_screenshots" ]; then
    # Copy JUnit files directly to ARTIFACT_DIR with a unique name for BigQuery ingestion
    cp gui_test_screenshots/junit_cypress-*.xml "${ARTIFACT_DIR}/junit_distributed-tracing-console-plugin.xml" 2>/dev/null || true
    # Remove the duplicate junit file from gui_test_screenshots before copying to artifact dir
    rm -f gui_test_screenshots/junit_cypress-*.xml 2>/dev/null || true
    cp -r gui_test_screenshots "${ARTIFACT_DIR}/gui_test_screenshots"
    echo "Artifacts copied successfully."
  else
    echo "Directory gui_test_screenshots does not exist. Nothing to copy."
  fi

  # Write flat context file and the JUnit XMLs with a failure to SHARED_DIR for the qe-agent post-step.
  # SHARED_DIR only supports flat files (no subdirectories); subdirs are not propagated between steps.
  local has_failures=false
  grep -rqE '<(failure|error)[ >]' "${ARTIFACT_DIR}" 2>/dev/null && has_failures=true
  # Cypress can end before it writes a report.
  [[ "${CYPRESS_FAILED}" == "true" ]] && has_failures=true

  local i=0 junit_truncated=false xml
  if [[ "${has_failures}" == "true" ]]; then
      while IFS= read -r xml; do
          if share_file "${xml}" "qe-agent-junit-${i}.xml"; then i=$((i + 1)); else junit_truncated=true; fi
      done < <(grep -rlE --include='*.xml' '<(failure|error)[ >]' "${ARTIFACT_DIR}" 2>/dev/null)

      # The JUnit report holds only the assertion error. The Cypress output has what the test commands printed too.
      # Only the end of a long log is kept, and less of it when SHARED_DIR has no room.
      local test_output="/tmp/qe-agent-test-output.log.gz" bytes
      for bytes in 2097152 262144; do
          [[ -s "${TEST_OUTPUT}" ]] && tail -c "${bytes}" "${TEST_OUTPUT}" | gzip > "${test_output}" &&
              share_file "${test_output}" "qe-agent-test-output.log.gz" &&
              echo "Shared up to the last ${bytes} bytes of the test output with the qe-agent." && break
      done
  fi

  cat > "${SHARED_DIR}/qe-agent-context.json" <<EOF
{
  "step_script_ref": "distributed-tracing/tests/tracing-ui/integration/distributed-tracing-tests-tracing-ui-integration-commands.sh",
  "has_test_failures": ${has_failures},
  "junit_truncated": ${junit_truncated},
  "junit_full_report": "${ARTIFACT_DIR}",
  "env": {
    "CYPRESS_SKIP_TESTS": "${CYPRESS_SKIP_TESTS:-}"
  }
}
EOF
  echo "QE agent context and ${i} JUnit XML(s) written to SHARED_DIR (has_test_failures=${has_failures})"
}

## Add IDP for testing
# prepare users
users=""
htpass_file=/tmp/users.htpasswd

for i in $(seq 1 5); do
    username="uiauto-test-${i}"
    password=$(tr </dev/urandom -dc 'a-z0-9' | fold -w 12 | head -n 1 || true)
    users+="${username}:${password},"
    if [ -f "${htpass_file}" ]; then
        htpasswd -B -b ${htpass_file} "${username}" "${password}"
    else
        htpasswd -c -B -b ${htpass_file} "${username}" "${password}"
    fi
done

# remove trailing ',' for case parsing
users=${users%?}

# current generation
gen=$(oc get deployment oauth-openshift -n openshift-authentication -o jsonpath='{.metadata.generation}')

# add users to cluster
oc create secret generic uiauto-htpass-secret --from-file=htpasswd=${htpass_file} -n openshift-config
oc patch oauth cluster --type='json' -p='[{"op": "add", "path": "/spec/identityProviders", "value": [{"type": "HTPasswd", "name": "uiauto-htpasswd-idp", "mappingMethod": "claim", "htpasswd":{"fileData":{"name": "uiauto-htpass-secret"}}}]}]'

## wait for oauth-openshift to rollout
wait_auth=true
expected_replicas=$(oc get deployment oauth-openshift -n openshift-authentication -o jsonpath='{.spec.replicas}')
while $wait_auth; do
    available_replicas=$(oc get deployment oauth-openshift -n openshift-authentication -o jsonpath='{.status.availableReplicas}')
    new_gen=$(oc get deployment oauth-openshift -n openshift-authentication -o jsonpath='{.metadata.generation}')
    if [[ $expected_replicas == "$available_replicas" && $((new_gen)) -gt $((gen)) ]]; then
        wait_auth=false
    else
        sleep 10
    fi
done
echo "authentication operator finished updating"

# Copy the artifacts to the aritfact directory at the end of the test run.
trap copyArtifacts EXIT

# Validate KUBECONFIG
if [[ -z "${KUBECONFIG:-}" ]]; then
  echo "Error: KUBECONFIG variable is not set"
  exit 0
fi

if [[ ! -f "${KUBECONFIG}" ]]; then
  echo "Error: Kubeconfig file ${KUBECONFIG} does not exist"
  exit 0
fi

# Set Kubeconfig var for Cypress.
export CYPRESS_KUBECONFIG_PATH=$KUBECONFIG

# Set Cypress base URL var.
console_route=$(oc get route console -n openshift-console -o jsonpath='{.spec.host}')
export CYPRESS_BASE_URL=https://$console_route

# Set Cypress authentication username and password.
# Use the IDP once issue https://issues.redhat.com/browse/OCPBUGS-59366 is fixed.
#export CYPRESS_LOGIN_IDP=uiauto-htpasswd-idp
#export CYPRESS_LOGIN_USERS=${users}
export CYPRESS_LOGIN_IDP=kube:admin
export CYPRESS_LOGIN_USERS=kubeadmin:${kubeadmin_password}

# Run the Cypress tests.
export NO_COLOR=1
export CYPRESS_CACHE_FOLDER=/tmp/Cypress

# Define the repository URL and target directory
repo_url="https://github.com/openshift/distributed-tracing-console-plugin.git"
target_dir="/tmp/distributed-tracing-console-plugin"

# Clone the repository, explicitly selecting the main branch.
echo "Cloning the repository."
git clone --branch main --single-branch "$repo_url" "$target_dir"
if [ $? -eq 0 ]; then
  cd "$target_dir/tests" || exit 0
  echo "Successfully cloned the repository and changed directory to $target_dir/tests."
else
  echo "Error cloning the repository."
  exit 0
fi

# Install npm modules
npm install || true

# Run the Cypress tests with grep filter if CYPRESS_SKIP_TESTS is set
if [[ -n "${CYPRESS_SKIP_TESTS:-}" ]]; then
  echo "Running Cypress tests with grep pattern: ${CYPRESS_SKIP_TESTS}"
  npx cypress run --browser chrome --headless --env grep="${CYPRESS_SKIP_TESTS}",grepOmitFiltered=true 2>&1 | keep_output || CYPRESS_FAILED=true
else
  echo "Running all Cypress tests"
  npm run test-cypress-console-headless 2>&1 | keep_output || CYPRESS_FAILED=true
fi
