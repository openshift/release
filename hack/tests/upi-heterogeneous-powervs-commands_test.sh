#!/bin/bash
# Offline tests for two PowerVS UPI step scripts. No IBM Cloud API, Terraform or network access:
# the functions under test are extracted from the real scripts and run against a fake "ibmcloud".
#   - install:     SSH key lookup in append_required_tfvars (0, 1 and several matches, malformed entries)
#   - deprovision: transit gateway VPC connection deletion in cleanup_ibmcloud_powervs
# Requires bash and jq.

set -o nounset
set -o errexit
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
INSTALL_SCRIPT="${SCRIPT_DIR}/../../ci-operator/step-registry/upi/install/heterogeneous/powervs/upi-install-heterogeneous-powervs-commands.sh"
DEPROVISION_SCRIPT="${SCRIPT_DIR}/../../ci-operator/step-registry/upi/deprovision/heterogeneous/powervs/upi-deprovision-heterogeneous-powervs-commands.sh"
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "${TEST_ROOT}"' EXIT

command -v jq >/dev/null || { echo "FAIL: jq is required" >&2; exit 1; }

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_contains() {
  local file="$1" expected="$2"
  grep -Fq -- "${expected}" "${file}" || { sed -n '1,80p' "${file}" >&2; fail "expected '${expected}' in ${file}"; }
}

assert_not_contains() {
  local file="$1" unexpected="$2"
  ! grep -Fq -- "${unexpected}" "${file}" || { sed -n '1,80p' "${file}" >&2; fail "did not expect '${unexpected}' in ${file}"; }
}

assert_status() {
  [[ "$1" == "$2" ]] || fail "$3: expected status $2, got $1"
}

# extract_function <script> <name>: prints the top-level "function <name>() {" ... "}" block.
extract_function() {
  awk -v name="$2" '$0 ~ "^function " name "\\(\\) \\{" {p=1} p {print} p && /^}/ {exit}' "$1"
}

# ---------------------------------------------------------------------------------------------
# Install: SSH key lookup
# ---------------------------------------------------------------------------------------------
KEY_A="ssh-rsa AAAAB3NzaC1yc2EAAAAtestkeyA"
KEY_B="ssh-rsa AAAAB3NzaC1yc2EAAAAotherkeyB"

# run_install_case <name> <ssh-key-ls-json>: runs the real append_required_tfvars with a fake
# ibmcloud; the remaining workspace lookups are stubbed. Sets CASE_STATUS, CASE_OUT, CASE_TFVARS.
run_install_case() {
  local name="$1" ssh_keys_json="$2" dir
  dir="${TEST_ROOT}/install-${name}"
  mkdir -p "${dir}/bin" "${dir}/shared"
  CASE_OUT="${dir}/out.log"
  CASE_TFVARS="${dir}/var.tfvars"

  printf '%s\n' "${ssh_keys_json}" > "${dir}/ssh-keys.json"
  echo "${KEY_A} cluster-profile-comment" > "${dir}/id_rsa.pub"
  echo 'rhcos_image_name = "rhcos"' > "${CASE_TFVARS}"

  cat > "${dir}/bin/ibmcloud" <<EOF
#!/bin/bash
if [ "\$1 \$2 \$3" = "pi ssh-key ls" ]; then cat "${dir}/ssh-keys.json"; exit 0; fi
if [ "\$1 \$2" = "pi instance" ]; then echo '{}'; exit 0; fi
echo "unexpected ibmcloud call: \$*" >&2; exit 99
EOF
  cat > "${dir}/bin/yq-v4" <<'EOF'
#!/bin/bash
echo "test-cluster"
EOF
  chmod +x "${dir}/bin/ibmcloud" "${dir}/bin/yq-v4"

  {
    echo "JQ_DEFS='"
    awk '/^JQ_DEFS=/ {p=1; next} p && /^'"'"'$/ {exit} p' "${INSTALL_SCRIPT}"
    echo "'"
    for f in die run_ibmcloud_json jq_checked get_ssh_key_names append_tfvar append_required_tfvars; do
      extract_function "${INSTALL_SCRIPT}" "${f}"
    done
    # Stubs for the workspace lookups that are not under test
    cat <<'EOF'
get_workspace_pvm_instances() { echo '[{"id":"b1","name":"bastion-0","is_bastion":true}]'; }
get_public_network_ids() { echo '["pub1"]'; }
get_bastion_network_details() { printf 'net1\tfa:16:3e:00:00:01\t10.0.0.1\n'; }
get_image_ids() { echo '["img1"]'; }
EOF
    echo "set -euo pipefail"
    echo "export PATH='${dir}/bin':\"\${PATH}\""
    echo "export SHARED_DIR='${dir}/shared' POWERVS_SERVICE_INSTANCE_ID=ws-1234 PUBLIC_KEY_FILE='${dir}/id_rsa.pub'"
    echo "append_required_tfvars '${CASE_TFVARS}'"
  } > "${dir}/run.sh"

  CASE_STATUS=0
  bash "${dir}/run.sh" > "${CASE_OUT}" 2>&1 || CASE_STATUS=$?
}

ssh_keys() {
  # ssh_keys <name> <sshKey> [<name> <sshKey> ...]
  local args=() entries
  while [ $# -gt 0 ]; do args+=("{\"name\":\"$1\",\"sshKey\":\"$2\"}"); shift 2; done
  entries=$(IFS=,; echo "${args[*]:-}")
  echo "{\"sshKeys\":[${entries}]}"
}

# 1. Zero matching keys: fatal, with the existing message (a different key must not be selected)
run_install_case zero "$(ssh_keys other "${KEY_B} c")"
assert_status "${CASE_STATUS}" 1 "zero matches"
assert_contains "${CASE_OUT}" "no SSH key matching"
assert_contains "${CASE_OUT}" "ws-1234"
assert_not_contains "${CASE_TFVARS}" "key_name"

# 2. One matching key: selected, no ambiguity message
run_install_case one "$(ssh_keys zzz "${KEY_B} c" only-match "${KEY_A} some-comment")"
assert_status "${CASE_STATUS}" 0 "one match"
assert_contains "${CASE_TFVARS}" 'key_name = "only-match"'
assert_not_contains "${CASE_OUT}" "INFO:"

# 3. Several matching names (same key material, different names/comments, unsorted input):
#    first sorted name selected, informational message logged, non-matching key never chosen
run_install_case multi "$(ssh_keys zeta "${KEY_A} z" aaa-other "${KEY_B} a" beta "${KEY_A}" alpha "${KEY_A} a")"
assert_status "${CASE_STATUS}" 0 "multiple matches"
assert_contains "${CASE_TFVARS}" 'key_name = "alpha"'
assert_contains "${CASE_OUT}" "INFO: 3 SSH keys"
assert_contains "${CASE_OUT}" "ws-1234"
assert_contains "${CASE_OUT}" "selecting the first sorted name: alpha"
assert_not_contains "${CASE_TFVARS}" "aaa-other"

# 4. Malformed entries: schema validation still fails
run_install_case no-name '{"sshKeys":[{"sshKey":"'"${KEY_A}"'"}]}'
assert_status "${CASE_STATUS}" 1 "entry without name"
assert_contains "${CASE_OUT}" 'must be an object with a non-empty "name" and "sshKey"'
assert_not_contains "${CASE_TFVARS}" "key_name"

run_install_case no-sshkey '{"sshKeys":[{"name":"x"}]}'
assert_status "${CASE_STATUS}" 1 "entry without sshKey"
assert_contains "${CASE_OUT}" 'must be an object with a non-empty "name" and "sshKey"'
assert_not_contains "${CASE_TFVARS}" "key_name"

run_install_case bad-malformed-among-valid '{"sshKeys":[{"name":"ok","sshKey":"'"${KEY_A}"'"},{"name":"x"}]}'
assert_status "${CASE_STATUS}" 1 "malformed entry next to a valid match"
assert_not_contains "${CASE_TFVARS}" "key_name"

# ---------------------------------------------------------------------------------------------
# Deprovision: transit gateway connection deletion
# ---------------------------------------------------------------------------------------------
# run_deprovision_case <name> <"tg connections" output>: runs the real cleanup_ibmcloud_powervs under
# "set -u" with a fake ibmcloud that records its calls. Sets CASE_STATUS, CASE_OUT, CASE_CALLS.
run_deprovision_case() {
  local name="$1" connections_output="$2" dir
  dir="${TEST_ROOT}/deprovision-${name}"
  mkdir -p "${dir}/bin" "${dir}/shared"
  CASE_OUT="${dir}/out.log"
  CASE_CALLS="${dir}/calls.log"
  : > "${CASE_CALLS}"

  echo "dal10" > "${dir}/shared/POWERVS_REGION"
  printf '%s\n' "${connections_output}" > "${dir}/connections.txt"

  cat > "${dir}/bin/ibmcloud" <<EOF
#!/bin/bash
echo "\$*" >> "${CASE_CALLS}"
case "\$1 \$2" in
  "resource groups") echo '[{"id":"rg-id","name":"test-rg"}]' ;;
  "tg gateways") echo '[{"id":"gw-1","name":"multi-arch-x-px-dal10-1-tg","resource_group":{"id":"rg-id"}}]' ;;
  "is vpcs") echo '[{"name":"test-cluster-abc"}]' ;;
  "tg connections") cat "${dir}/connections.txt" ;;
  "tg gws") echo '{}' ;;
  "pi workspace") exit 0 ;;
esac
exit 0
EOF
  cat > "${dir}/bin/yq-v4" <<'EOF'
#!/bin/bash
echo "test-cluster"
EOF
  cat > "${dir}/bin/sleep" <<'EOF'
#!/bin/bash
exit 0
EOF
  chmod +x "${dir}/bin/ibmcloud" "${dir}/bin/yq-v4" "${dir}/bin/sleep"

  {
    # the real script sets neither -e nor pipefail; -u reproduces the unbound-variable failure
    echo "set -u"
    echo "export PATH='${dir}/bin':\"\${PATH}\""
    echo "export SHARED_DIR='${dir}/shared' RESOURCE_GROUP=test-rg REGION=us-south WORKSPACE_NAME=ws CLEAN_VERSION=4-x"
    extract_function "${DEPROVISION_SCRIPT}" cleanup_ibmcloud_powervs
    echo "cleanup_ibmcloud_powervs"
  } > "${dir}/run.sh"

  CASE_STATUS=0
  bash "${dir}/run.sh" > "${CASE_OUT}" 2>&1 || CASE_STATUS=$?
}

# 5. A VPC connection exists: connection-delete receives the connection ID (field 3), no unbound variable
run_deprovision_case with-connection "conn-name  test-cluster-abc-vpc  conn-id-42  attached"
assert_status "${CASE_STATUS}" 0 "deprovision with a connection"
assert_contains "${CASE_CALLS}" "tg connection-delete gw-1 conn-id-42 --force"
assert_not_contains "${CASE_OUT}" "unbound variable"
assert_contains "${CASE_OUT}" "Done Cleaning up GW VPC Connection"

# 6. No connection for the VPC: nothing is deleted and the existing message is printed
run_deprovision_case no-connection "conn-name  unrelated-vpc  conn-id-99  attached"
assert_status "${CASE_STATUS}" 0 "deprovision without a connection"
assert_not_contains "${CASE_CALLS}" "connection-delete"
assert_contains "${CASE_OUT}" "GW VPC Connection not found. VPC Cleanup not needed."
assert_not_contains "${CASE_OUT}" "unbound variable"

echo "PASS: upi-heterogeneous-powervs-commands tests"
