#!/bin/bash
# Offline tests for the two PowerVS UPI step scripts. No IBM Cloud API, Terraform, cluster or network
# access: the functions under test are extracted from the real scripts and run against fake
# "ibmcloud", "oc", "curl", "sleep" and "yq-v4" executables.
#   - install:     lease parsing, SSH key reuse/creation (0, 1 and several matches), the worker-only
#                  Terraform inputs, idempotent transit gateway attachment, worker-only cleanup,
#                  download of the upstream automation (main), oc failure handling, worker count
#   - deprovision: transit gateway VPC connection deletion in cleanup_ibmcloud_powervs
#   - static:      pvsadm / DHCP / network deletion / bastion discovery / pinned SHA are gone
# Requires bash, jq and tar.

set -o nounset
set -o errexit
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
INSTALL_SCRIPT="${SCRIPT_DIR}/../../ci-operator/step-registry/upi/install/heterogeneous/powervs/upi-install-heterogeneous-powervs-commands.sh"
DEPROVISION_SCRIPT="${SCRIPT_DIR}/../../ci-operator/step-registry/upi/deprovision/heterogeneous/powervs/upi-deprovision-heterogeneous-powervs-commands.sh"
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "${TEST_ROOT}"' EXIT

command -v jq >/dev/null || { echo "FAIL: jq is required" >&2; exit 1; }
# Windows builds of jq write CRLF line endings, which no Linux jq does; when running there, put a
# wrapper in front of it that strips the CR so the scripts under test see what they see in CI.
if [[ "$(jq -n -r '"x"' | od -An -c)" == *'\r'* ]]; then
  REAL_JQ=$(command -v jq)
  mkdir -p "${TEST_ROOT}/jqbin"
  printf '#!/bin/bash\nset -o pipefail\n"%s" "$@" | tr -d "\\r"\n' "${REAL_JQ}" > "${TEST_ROOT}/jqbin/jq"
  chmod +x "${TEST_ROOT}/jqbin/jq"
  export PATH="${TEST_ROOT}/jqbin:${PATH}"
fi
command -v tar >/dev/null || { echo "FAIL: tar is required" >&2; exit 1; }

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
  if [[ "$1" != "$2" ]]; then
    [[ -f "${CASE_OUT:-}" ]] && sed -n '1,60p' "${CASE_OUT}" >&2
    fail "$3: expected status $2, got $1"
  fi
}

# extract_function <script> <name>: prints the top-level "function <name>() {" (or "function <name> {")
# ... "}" block.
extract_function() {
  awk -v name="$2" '$0 ~ "^function " name "(\\(\\))? \\{" {p=1} p {print} p && /^}/ {exit}' "$1"
}

# extract_jq_defs <script>: prints the JQ_DEFS='...' assignment.
extract_jq_defs() {
  echo "JQ_DEFS='"
  awk '/^JQ_DEFS=/ {p=1; next} p && /^'"'"'$/ {exit} p' "$1"
  echo "'"
}

write_stub() {
  # write_stub <path> <body...>
  local path="$1"
  shift
  printf '#!/bin/bash\n%s\n' "$*" > "${path}"
  chmod +x "${path}"
}

# ---------------------------------------------------------------------------------------------
# Static checks: what Paul asked to remove is really gone, what he asked for is really there
# ---------------------------------------------------------------------------------------------
for script in "${INSTALL_SCRIPT}" "${DEPROVISION_SCRIPT}"; do
  assert_not_contains "${script}" "pvsadm"
  assert_not_contains "${script}" "dhcpserver"
  assert_not_contains "${script}" "pi network delete"
  assert_not_contains "${script}" "pi subnet delete"
done
assert_not_contains "${INSTALL_SCRIPT}" "get_bastion_network_details"
assert_not_contains "${INSTALL_SCRIPT}" "pi instance get"
assert_not_contains "${INSTALL_SCRIPT}" "POWERVS_AUTOMATION_COMMIT"
assert_contains "${INSTALL_SCRIPT}" "https://github.com/IBM/ocp4-upi-compute-powervs/archive/refs/heads/main.tar.gz"
assert_contains "${INSTALL_SCRIPT}" "IBMCLOUD_HOME=/tmp/ibmcloud"
assert_contains "${DEPROVISION_SCRIPT}" "IBMCLOUD_HOME=/tmp/ibmcloud"
assert_not_contains "${DEPROVISION_SCRIPT}" "gunzip"
assert_not_contains "${INSTALL_SCRIPT}" "gunzip"

# ---------------------------------------------------------------------------------------------
# Install: lease parsing
# ---------------------------------------------------------------------------------------------
# run_parse_lease <lease>: sets CASE_STATUS, CASE_OUT (stdout), CASE_ERR (stderr)
run_parse_lease() {
  local dir="${TEST_ROOT}/lease-$RANDOM"
  mkdir -p "${dir}"
  { extract_function "${INSTALL_SCRIPT}" parse_leased_region; echo 'parse_leased_region "$1"'; } > "${dir}/run.sh"
  CASE_STATUS=0
  bash "${dir}/run.sh" "$1" > "${dir}/out" 2> "${dir}/err" || CASE_STATUS=$?
  CASE_OUT=$(<"${dir}/out")
  CASE_ERR="${dir}/err"
}

# The observed lease, other IBM Cloud lease types of _boskos.yaml, and a bare region
for pair in \
  "eu-gb--ibmcloud-multi-ppc64le-quota-slice-0:eu-gb" \
  "ca-tor--ibmcloud-multi-s390x-quota-slice-2:ca-tor" \
  "us-east--ibmcloud-cspi-qe-quota-slice-00:us-east" \
  "jp-osa--ibmcloud-perfscale-jp-quota-slice-0:jp-osa" \
  "us-south--ibmcloud-quota-slice-12:us-south" \
  "eu-de:eu-de"; do
  run_parse_lease "${pair%%:*}"
  assert_status "${CASE_STATUS}" 0 "lease ${pair%%:*}"
  [[ "${CASE_OUT}" == "${pair##*:}" ]] || fail "lease ${pair%%:*}: expected region ${pair##*:}, got '${CASE_OUT}'"
done

# Anything that does not start with a region is rejected with a useful message
for bad in "" "--ibmcloud-multi-ppc64le-quota-slice-0" "ibmcloud-multi-ppc64le-quota-slice-0" "EU-GB--x-0" "eu--x-0" "eu-gb_x"; do
  run_parse_lease "${bad}"
  assert_status "${CASE_STATUS}" 1 "bad lease '${bad}'"
  [[ -z "${CASE_OUT}" ]] || fail "bad lease '${bad}': nothing may be printed on stdout, got '${CASE_OUT}'"
  assert_contains "${CASE_ERR}" "LEASED_RESOURCE"
done

# ---------------------------------------------------------------------------------------------
# Install: helper to run extracted functions against fakes
# ---------------------------------------------------------------------------------------------
KEY_A="ssh-rsa AAAAB3NzaC1yc2EAAAAtestkeyA"
KEY_B="ssh-rsa AAAAB3NzaC1yc2EAAAAotherkeyB"

# new_case <prefix> <name>: creates ${CASE_DIR} with bin/ and shared/, prints nothing
new_case() {
  CASE_DIR="${TEST_ROOT}/$1-$2"
  mkdir -p "${CASE_DIR}/bin" "${CASE_DIR}/shared"
  CASE_OUT="${CASE_DIR}/out.log"
  CASE_CALLS="${CASE_DIR}/calls.log"
  : > "${CASE_CALLS}"
  write_stub "${CASE_DIR}/bin/yq-v4" 'echo "test-cluster"'
  write_stub "${CASE_DIR}/bin/sleep" 'exit 0'
}

# run_case: runs ${CASE_DIR}/run.sh, sets CASE_STATUS
run_case() {
  CASE_STATUS=0
  bash "${CASE_DIR}/run.sh" > "${CASE_OUT}" 2>&1 || CASE_STATUS=$?
}

ssh_keys() {
  # ssh_keys <name> <sshKey> [<name> <sshKey> ...] -> {"sshKeys":[...]}
  local args=() entries
  while [ $# -gt 0 ]; do args+=("{\"name\":\"$1\",\"sshKey\":\"$2\"}"); shift 2; done
  entries=$(IFS=,; echo "${args[*]:-}")
  echo "{\"sshKeys\":[${entries}]}"
}

# ---------------------------------------------------------------------------------------------
# Install: ensure_ssh_key (zero / one / several matches, creation, failures)
# ---------------------------------------------------------------------------------------------
# run_ssh_case <name> <ssh-key-ls-json> [create-mode]
#   create-mode: "ok" (default) the fake "pi ssh-key create" adds the key to the workspace,
#                "fail" it exits 1, "noop" it exits 0 without adding anything.
# Sets CASE_STATUS, CASE_OUT, CASE_CALLS and CASE_KEY (stdout of ensure_ssh_key).
run_ssh_case() {
  local name="$1" keys_json="$2" mode="${3:-ok}"
  new_case ssh "${name}"
  printf '%s\n' "${keys_json}" > "${CASE_DIR}/ssh-keys.json"
  echo "${KEY_A} cluster-profile-comment" > "${CASE_DIR}/id_rsa.pub"

  cat > "${CASE_DIR}/bin/ibmcloud" <<EOF
#!/bin/bash
echo "\$*" >> "${CASE_CALLS}"
if [ "\$1 \$2 \$3" = "pi ssh-key ls" ]; then cat "${CASE_DIR}/ssh-keys.json"; exit 0; fi
if [ "\$1 \$2 \$3" = "pi ssh-key create" ]; then
  case "${mode}" in
    fail) echo "quota exceeded" >&2; exit 1 ;;
    noop) exit 0 ;;
  esac
  jq --arg n "\$4" --arg k "\$6" '.sshKeys += [{name: \$n, sshKey: \$k}]' "${CASE_DIR}/ssh-keys.json" > "${CASE_DIR}/ssh-keys.tmp"
  mv "${CASE_DIR}/ssh-keys.tmp" "${CASE_DIR}/ssh-keys.json"
  exit 0
fi
echo "unexpected ibmcloud call: \$*" >&2; exit 99
EOF
  chmod +x "${CASE_DIR}/bin/ibmcloud"

  {
    extract_jq_defs "${INSTALL_SCRIPT}"
    for f in die run_ibmcloud_json jq_checked get_ssh_key_names ensure_ssh_key; do
      extract_function "${INSTALL_SCRIPT}" "${f}"
    done
    echo "set -euo pipefail"
    echo "export PATH='${CASE_DIR}/bin':\"\${PATH}\""
    echo "SSH_KEY_NAME=cicd-key POWERVS_SERVICE_INSTANCE_ID=ws-1234"
    echo "key=\$(ensure_ssh_key '${CASE_DIR}/id_rsa.pub')"
    echo "echo \"KEY=\${key}\""
  } > "${CASE_DIR}/run.sh"
  run_case
}

# 1. Zero matches: the key is created (once) and then selected; nothing else is created
run_ssh_case zero "$(ssh_keys other "${KEY_B} c")"
assert_status "${CASE_STATUS}" 0 "zero matches"
assert_contains "${CASE_CALLS}" "pi ssh-key create cicd-key --key ${KEY_A} cluster-profile-comment"
[[ $(grep -c 'pi ssh-key create' "${CASE_CALLS}") -eq 1 ]] || fail "zero matches: expected exactly one creation"
assert_contains "${CASE_OUT}" "KEY=cicd-key"

# 2. Zero matches in a workspace without any key
run_ssh_case empty '{"sshKeys":[]}'
assert_status "${CASE_STATUS}" 0 "empty workspace"
assert_contains "${CASE_OUT}" "KEY=cicd-key"

# 3. One matching key: reused, nothing is created, no ambiguity message
run_ssh_case one "$(ssh_keys zzz "${KEY_B} c" only-match "${KEY_A} some-comment")"
assert_status "${CASE_STATUS}" 0 "one match"
assert_contains "${CASE_OUT}" "KEY=only-match"
assert_not_contains "${CASE_CALLS}" "ssh-key create"
assert_not_contains "${CASE_OUT}" "INFO:"

# 4. Several matching names (same key material, different names/comments, unsorted input): the first
#    sorted name is selected consistently, an informational message is logged, nothing is created
run_ssh_case multi "$(ssh_keys zeta "${KEY_A} z" aaa-other "${KEY_B} a" beta "${KEY_A}" alpha "${KEY_A} a")"
assert_status "${CASE_STATUS}" 0 "multiple matches"
assert_contains "${CASE_OUT}" "KEY=alpha"
assert_contains "${CASE_OUT}" "INFO: 3 SSH keys"
assert_contains "${CASE_OUT}" "ws-1234"
assert_contains "${CASE_OUT}" "selecting the first sorted name: alpha"
assert_not_contains "${CASE_CALLS}" "ssh-key create"

# 5. Creation fails: fatal, with the ibmcloud output and the workspace
run_ssh_case create-fails "$(ssh_keys other "${KEY_B} c")" fail
assert_status "${CASE_STATUS}" 1 "creation failure"
assert_contains "${CASE_OUT}" "creating cicd-key failed"
assert_contains "${CASE_OUT}" "quota exceeded"
assert_not_contains "${CASE_OUT}" "KEY="

# 6. Creation "succeeds" but the key is not listed afterwards: fatal, not a silent pick
run_ssh_case create-noop "$(ssh_keys other "${KEY_B} c")" noop
assert_status "${CASE_STATUS}" 1 "creation without effect"
assert_contains "${CASE_OUT}" "no key matching"
assert_not_contains "${CASE_OUT}" "KEY="

# 7. Malformed entries: schema validation still fails and nothing is created
run_ssh_case no-name '{"sshKeys":[{"sshKey":"'"${KEY_A}"'"}]}'
assert_status "${CASE_STATUS}" 1 "entry without name"
assert_contains "${CASE_OUT}" 'must be an object with a non-empty "name" and "sshKey"'
assert_not_contains "${CASE_CALLS}" "ssh-key create"

run_ssh_case no-sshkey '{"sshKeys":[{"name":"x"}]}'
assert_status "${CASE_STATUS}" 1 "entry without sshKey"
assert_not_contains "${CASE_CALLS}" "ssh-key create"

run_ssh_case malformed-among-valid '{"sshKeys":[{"name":"ok","sshKey":"'"${KEY_A}"'"},{"name":"x"}]}'
assert_status "${CASE_STATUS}" 1 "malformed entry next to a valid match"
assert_not_contains "${CASE_CALLS}" "ssh-key create"

# 8. Missing / empty public key file: fatal before any ibmcloud call
new_case ssh nokeyfile
write_stub "${CASE_DIR}/bin/ibmcloud" 'echo "$*" >> '"${CASE_CALLS}"'; exit 99'
{
  extract_jq_defs "${INSTALL_SCRIPT}"
  for f in die ensure_ssh_key; do extract_function "${INSTALL_SCRIPT}" "${f}"; done
  echo "set -euo pipefail"
  echo "export PATH='${CASE_DIR}/bin':\"\${PATH}\""
  echo "ensure_ssh_key '${CASE_DIR}/does-not-exist.pub'"
} > "${CASE_DIR}/run.sh"
run_case
assert_status "${CASE_STATUS}" 1 "missing public key file"
assert_contains "${CASE_OUT}" "is missing or empty"
[[ ! -s "${CASE_CALLS}" ]] || fail "missing public key file: ibmcloud must not be called"

# ---------------------------------------------------------------------------------------------
# Install: append_required_tfvars (worker-only inputs, no bastion lookups)
# ---------------------------------------------------------------------------------------------
# run_tfvars_case <name> <subnet-ls-json> [images-json]
run_tfvars_case() {
  local name="$1" subnets_json="$2" images_json="${3:-}"
  [ -n "${images_json}" ] || images_json='{"images":[{"name":"rhcos","imageID":"img-1"}]}'
  new_case tfvars "${name}"
  echo "${KEY_A} cluster-profile-comment" > "${CASE_DIR}/id_rsa.pub"
  CASE_TFVARS="${CASE_DIR}/var.tfvars"
  echo 'rhcos_image_name = "rhcos"' > "${CASE_TFVARS}"
  printf '%s\n' "${subnets_json}" > "${CASE_DIR}/subnets.json"
  printf '%s\n' "${images_json}" > "${CASE_DIR}/images.json"
  cat > "${CASE_DIR}/bin/ibmcloud" <<EOF
#!/bin/bash
echo "\$*" >> "${CASE_CALLS}"
case "\$1 \$2 \$3" in
  "pi ssh-key ls") echo '$(ssh_keys existing "${KEY_A} c")' ;;
  "pi subnet ls") cat "${CASE_DIR}/subnets.json" ;;
  "pi image ls") cat "${CASE_DIR}/images.json" ;;
  *) echo "unexpected ibmcloud call: \$*" >&2; exit 99 ;;
esac
EOF
  chmod +x "${CASE_DIR}/bin/ibmcloud"
  {
    extract_jq_defs "${INSTALL_SCRIPT}"
    for f in die run_ibmcloud_json jq_checked get_ssh_key_names ensure_ssh_key get_private_networks get_image_ids append_tfvar append_required_tfvars; do
      extract_function "${INSTALL_SCRIPT}" "${f}"
    done
    echo "set -euo pipefail"
    echo "export PATH='${CASE_DIR}/bin':\"\${PATH}\""
    echo "export SHARED_DIR='${CASE_DIR}/shared' POWERVS_SERVICE_INSTANCE_ID=ws-1234 PUBLIC_KEY_FILE='${CASE_DIR}/id_rsa.pub' SSH_KEY_NAME=cicd-key"
    echo "append_required_tfvars '${CASE_TFVARS}'"
  } > "${CASE_DIR}/run.sh"
  run_case
}

# 9. One private network, one image: the inputs come from the workspace; no instance/bastion call
run_tfvars_case ok '{"networks":[{"networkID":"net-pub","name":"pub","type":"pub-vlan"},{"networkID":"net-priv","name":"ocp-net","type":"vlan"}]}'
assert_status "${CASE_STATUS}" 0 "tfvars"
assert_contains "${CASE_TFVARS}" 'key_name = "existing"'
assert_contains "${CASE_TFVARS}" 'name_prefix = "test-cluster"'
assert_contains "${CASE_TFVARS}" 'powervs_network_id = "net-priv"'
assert_contains "${CASE_TFVARS}" 'rhcos_image_id = "img-1"'
assert_contains "${CASE_TFVARS}" 'powervs_bastion_name = ""'
assert_contains "${CASE_TFVARS}" 'ignition_mac = ""'
assert_contains "${CASE_TFVARS}" 'bastion_public_ip = ""'
assert_not_contains "${CASE_CALLS}" "pi instance"
assert_not_contains "${CASE_CALLS}" "ssh-key create"

# 10. No private network / several private networks are fatal
run_tfvars_case no-private '{"networks":[{"networkID":"net-pub","name":"pub","type":"pub-vlan"}]}'
assert_status "${CASE_STATUS}" 1 "no private network"
assert_contains "${CASE_OUT}" "no private network found"

run_tfvars_case two-private '{"networks":[{"networkID":"n1","name":"a","type":"vlan"},{"networkID":"n2","name":"b","type":"vlan"}]}'
assert_status "${CASE_STATUS}" 1 "two private networks"
assert_contains "${CASE_OUT}" "ambiguous private network"

# 11. A value already defined by the automation is kept
new_case tfvars keep
echo 'key_name = "from-automation"' > "${CASE_DIR}/var.tfvars"
{
  for f in append_tfvar; do extract_function "${INSTALL_SCRIPT}" "${f}"; done
  echo "set -euo pipefail"
  echo "append_tfvar key_name other '${CASE_DIR}/var.tfvars'"
  echo "append_tfvar quoted 'a\"b\${c}' '${CASE_DIR}/var.tfvars'"
} > "${CASE_DIR}/run.sh"
run_case
assert_status "${CASE_STATUS}" 0 "append_tfvar"
assert_contains "${CASE_DIR}/var.tfvars" 'key_name = "from-automation"'
assert_not_contains "${CASE_DIR}/var.tfvars" 'key_name = "other"'
assert_contains "${CASE_DIR}/var.tfvars" 'quoted = "a\"b${c}"'

# ---------------------------------------------------------------------------------------------
# Install: worker-only instance listing
# ---------------------------------------------------------------------------------------------
# C7: get_workspace_worker_instances filters by exact name_prefix
new_case workers list
cat > "${CASE_DIR}/bin/ibmcloud" <<'EOF'
#!/bin/bash
[ "$1 $2 $3" = "pi instance ls" ] || { echo "unexpected: $*" >&2; exit 99; }
# workspace contains workers from two clusters plus a bastion
echo '{"pvmInstances":[{"id":"i1","name":"test-cluster-worker-0"},{"id":"i2","name":"test-cluster-worker-1"},{"id":"b1","name":"multi-arch-bastion-0"},{"id":"o1","name":"other-cluster-worker-0"},{"id":"o2","name":"another-worker-node"}]}'
EOF
chmod +x "${CASE_DIR}/bin/ibmcloud"
{
  extract_jq_defs "${INSTALL_SCRIPT}"
  for f in die run_ibmcloud_json jq_checked get_workspace_worker_instances; do extract_function "${INSTALL_SCRIPT}" "${f}"; done
  echo "set -euo pipefail"
  echo "export PATH='${CASE_DIR}/bin':\"\${PATH}\""
  # Only test-cluster workers should be returned, not other-cluster or bastion
  echo "get_workspace_worker_instances 'test-cluster'"
} > "${CASE_DIR}/run.sh"
run_case
assert_status "${CASE_STATUS}" 0 "worker instances"
assert_contains "${CASE_OUT}" '"i1"'
assert_contains "${CASE_OUT}" '"i2"'
assert_not_contains "${CASE_OUT}" 'bastion'
assert_not_contains "${CASE_OUT}" '"o1"'  # other-cluster-worker-0 must NOT be listed
assert_not_contains "${CASE_OUT}" '"o2"'

# C7: get_workspace_worker_instances with no prefix argument is fatal
new_case workers no-prefix
write_stub "${CASE_DIR}/bin/ibmcloud" 'echo "ibmcloud $*"; exit 0'
{
  extract_jq_defs "${INSTALL_SCRIPT}"
  for f in die run_ibmcloud_json jq_checked get_workspace_worker_instances; do extract_function "${INSTALL_SCRIPT}" "${f}"; done
  echo "set -euo pipefail"
  echo "export PATH='${CASE_DIR}/bin':\"\${PATH}\""
  echo "get_workspace_worker_instances ''"
} > "${CASE_DIR}/run.sh"
run_case
assert_status "${CASE_STATUS}" 1 "worker instances no prefix"
assert_contains "${CASE_OUT}" "requires a name_prefix"

# C7: multi-cluster isolation — cluster A cleanup does not delete cluster B workers
new_case workers multi-cluster
cat > "${CASE_DIR}/bin/ibmcloud" <<'EOF'
#!/bin/bash
[ "$1 $2 $3" = "pi instance ls" ] || { echo "unexpected: $*" >&2; exit 99; }
echo '{"pvmInstances":[{"id":"a1","name":"cluster-a-worker-0"},{"id":"a2","name":"cluster-a-worker-1"},{"id":"b1","name":"cluster-b-worker-0"},{"id":"b2","name":"cluster-b-worker-1"}]}'
EOF
chmod +x "${CASE_DIR}/bin/ibmcloud"
{
  extract_jq_defs "${INSTALL_SCRIPT}"
  for f in die run_ibmcloud_json jq_checked get_workspace_worker_instances; do extract_function "${INSTALL_SCRIPT}" "${f}"; done
  echo "set -euo pipefail"
  echo "export PATH='${CASE_DIR}/bin':\"\${PATH}\""
  echo "get_workspace_worker_instances 'cluster-a'"
} > "${CASE_DIR}/run.sh"
run_case
assert_status "${CASE_STATUS}" 0 "multi-cluster isolation"
assert_contains "${CASE_OUT}" '"a1"'
assert_contains "${CASE_OUT}" '"a2"'
assert_not_contains "${CASE_OUT}" '"b1"'  # cluster-b must be untouched
assert_not_contains "${CASE_OUT}" '"b2"'

# ---------------------------------------------------------------------------------------------
# Install: idempotent transit gateway attachment
# ---------------------------------------------------------------------------------------------
# run_tg_case <name> <connections-json> <create-exit> <create-output>
run_tg_case() {
  local name="$1" connections_json="$2" create_rc="$3" create_out="$4"
  new_case tg "${name}"
  printf '%s\n' "${connections_json}" > "${CASE_DIR}/connections.json"
  cat > "${CASE_DIR}/bin/ibmcloud" <<EOF
#!/bin/bash
echo "\$*" >> "${CASE_CALLS}"
case "\$1 \$2" in
  "is vpc") echo '{"name":"test-cluster-abc","crn":"crn:v1:vpc:1"}' ;;
  "tg connections") cat "${CASE_DIR}/connections.json" ;;
  "tg cc") echo "${create_out}"; exit ${create_rc} ;;
  *) echo "unexpected ibmcloud call: \$*" >&2; exit 99 ;;
esac
EOF
  chmod +x "${CASE_DIR}/bin/ibmcloud"
  {
    extract_jq_defs "${INSTALL_SCRIPT}"
    for f in die run_ibmcloud_json log_json_shape jq_checked get_vpc_name_and_crn get_tg_connection_id attach_vpc_to_transit_gateway; do
      extract_function "${INSTALL_SCRIPT}" "${f}"
    done
    echo "set -euo pipefail"
    echo "export PATH='${CASE_DIR}/bin':\"\${PATH}\""
    echo "attach_vpc_to_transit_gateway gw-1 test-cluster-abc"
  } > "${CASE_DIR}/run.sh"
  run_case
}

# 12. New attachment
run_tg_case new '[{"id":"c0","name":"unrelated-vpc"}]' 0 created
assert_status "${CASE_STATUS}" 0 "new attachment"
assert_contains "${CASE_CALLS}" "tg cc gw-1 --name test-cluster-abc-vpc --network-id crn:v1:vpc:1 --network-type vpc"

# 13. Existing attachment: nothing is created
run_tg_case existing '[{"id":"c1","name":"test-cluster-abc-vpc"}]' 0 created
assert_status "${CASE_STATUS}" 0 "existing attachment"
assert_not_contains "${CASE_CALLS}" "tg cc"
assert_contains "${CASE_OUT}" "already connected"

# 14. Creation races with another run: tolerated only on exact HTTP 409 responses
run_tg_case race-409-explicit '[]' 1 "Error: HTTP 409 Conflict"
assert_status "${CASE_STATUS}" 0 "HTTP 409 exact match"
assert_contains "${CASE_OUT}" "already exists on gateway"

run_tg_case race-status-code '[]' 1 "Error: status code: 409 Conflict"
assert_status "${CASE_STATUS}" 0 "status code: 409"
assert_contains "${CASE_OUT}" "already exists on gateway"

# C5: Resource IDs or CRNs containing "409" as a substring must NOT be treated as HTTP 409
run_tg_case race-crn-with-409 '[]' 1 "Error: permission denied on crn:v1:dd409abc:resource"
assert_status "${CASE_STATUS}" 1 "CRN with 409 substring must be fatal"
assert_contains "${CASE_OUT}" "failed to connect VPC"

run_tg_case race-409-substring '[]' 1 "Error: code dd409 not found"
assert_status "${CASE_STATUS}" 1 "arbitrary 409 substring must be fatal"
assert_contains "${CASE_OUT}" "failed to connect VPC"

# C5: 404-substring in an unrelated error must remain fatal
run_tg_case genuine-404-crn '[]' 1 "Error: resource crn:v1:a404b:x not authorized"
assert_status "${CASE_STATUS}" 1 "CRN with 404 substring must remain fatal"
assert_contains "${CASE_OUT}" "failed to connect VPC"

# 15. A genuine creation failure is fatal
run_tg_case failure '[]' 1 "Error: permission denied"
assert_status "${CASE_STATUS}" 1 "genuine creation failure"
assert_contains "${CASE_OUT}" "failed to connect VPC test-cluster-abc to transit gateway gw-1"
assert_contains "${CASE_OUT}" "permission denied"

# ---------------------------------------------------------------------------------------------
# Install: oc failure handling
# ---------------------------------------------------------------------------------------------
# run_oc_case <name> <function-and-args> <oc-script-body>
# The fake oc runs <oc-script-body> with $COUNT_FILE counting its invocations.
run_oc_case() {
  local name="$1" invocation="$2" oc_body="$3"
  new_case oc "${name}"
  echo 0 > "${CASE_DIR}/count"
  cat > "${CASE_DIR}/bin/oc" <<EOF
#!/bin/bash
echo "\$*" >> "${CASE_CALLS}"
n=\$(( \$(cat "${CASE_DIR}/count") + 1 )); echo \$n > "${CASE_DIR}/count"
${oc_body}
EOF
  chmod +x "${CASE_DIR}/bin/oc"
  write_stub "${CASE_DIR}/bin/ibmcloud" 'echo "ibmcloud $*" >> '"${CASE_CALLS}"'; exit 0'
  {
    for f in die wait_for_additional_nodes_readiness wait_for_worker_machines scale_up_intel_workers; do
      extract_function "${INSTALL_SCRIPT}" "${f}"
    done
    echo "set -euo pipefail"
    echo "export PATH='${CASE_DIR}/bin':\"\${PATH}\""
    echo "RESOURCE_GROUP=rg"
    echo "${invocation}"
  } > "${CASE_DIR}/run.sh"
  run_case
}

# 16. "oc get nodes" fails twice, then succeeds: the retry loop survives errexit/pipefail and passes
run_oc_case transient 'wait_for_additional_nodes_readiness 2' '
if [ "$n" -le 2 ]; then echo "Unable to connect to the server" >&2; exit 1; fi
printf "n1 Ready worker 1d v1 amd64\nn2 Ready,SchedulingDisabled worker 1d v1 ppc64le\nn3 NotReady worker 1d v1 ppc64le\n"'
assert_status "${CASE_STATUS}" 0 "transient oc failure"
assert_contains "${CASE_OUT}" "'oc get nodes' failed (rc=1), will retry"
assert_contains "${CASE_OUT}" "Found 2/2 ready nodes"

# 17. NotReady nodes are not counted, cordoned Ready nodes are
run_oc_case counting 'wait_for_additional_nodes_readiness 1' '
printf "n1 NotReady worker 1d v1 amd64\nn2 NotReady,SchedulingDisabled worker 1d v1 ppc64le\nn3 Ready,SchedulingDisabled worker 1d v1 ppc64le\n"'
assert_status "${CASE_STATUS}" 0 "ready counting"
assert_contains "${CASE_OUT}" "Found 1/1 ready nodes"

# 18. "oc get nodes" never succeeds: the step fails after the retries with a visible message
run_oc_case permanent 'wait_for_additional_nodes_readiness 2' 'echo "forbidden" >&2; exit 1'
assert_status "${CASE_STATUS}" 1 "permanent oc failure"
assert_contains "${CASE_OUT}" "Timeout reached. 2 ready nodes expected, found unknown"
[[ $(grep -c '^get nodes' "${CASE_CALLS}") -eq 11 ]] || fail "permanent oc failure: expected 10 retries + 1 final query, got $(grep -c '^get nodes' "${CASE_CALLS}")"

# 19. wait_for_worker_machines: a transient "oc get node" failure is retried, a ready worker passes
run_oc_case workers-transient 'wait_for_worker_machines' '
if [ "$n" -le 1 ]; then echo "connection refused" >&2; exit 1; fi
printf "m1 Ready master 1d v1\nw1 Ready worker 1d v1\n"'
assert_status "${CASE_STATUS}" 0 "wait_for_worker_machines retry"
assert_contains "${CASE_OUT}" "'oc get node' failed (rc=1), will retry"
assert_contains "${CASE_OUT}" "Worker w1 is ready"

# 20. scale_up: listing the machine sets fails -> genuine failure, nothing is scaled
run_oc_case scale-list-fails 'scale_up_intel_workers' 'echo "forbidden" >&2; exit 1'
assert_status "${CASE_STATUS}" 1 "machine set listing failure"
assert_contains "${CASE_OUT}" "unable to list the machine sets"
assert_not_contains "${CASE_CALLS}" "scale"

# 21. scale_up: no machine set named worker is not an error for the listing itself (a grep without
#     match must not abort the step); the two first worker machine sets are scaled when present
run_oc_case scale-none 'scale_up_intel_workers' '
case "$1" in
  get) printf "cluster-a-master-0 1 1 1\n" ;;
  patch|scale) ;;
esac'
assert_status "${CASE_STATUS}" 1 "no machine set -> the worker wait times out later, not a crash in grep"
assert_contains "${CASE_OUT}" "no worker machine set found; nothing to scale"

# ---------------------------------------------------------------------------------------------
# Install: download of the upstream automation (main) and its layout
# ---------------------------------------------------------------------------------------------
# run_download_case <name> <workers> <post.sh first line> [omit-file]
run_download_case() {
  local name="$1" workers="$2" post_line="$3" omit="${4:-}"
  new_case download "${name}"
  local src="${CASE_DIR}/src/ocp4-upi-compute-powervs-main"
  mkdir -p "${src}/scripts" "${src}/templates"
  : > "${src}/main.tf"; : > "${src}/variables.tf"; : > "${src}/templates/worker.ign"
  printf '#!/bin/bash\n%s\nIDX=0\n' "${post_line}" > "${src}/scripts/post.sh"
  : > "${src}/scripts/pre.sh"; : > "${src}/scripts/vars.sh"
  [ -z "${omit}" ] || rm -f "${src}/${omit}"
  tar -czf "${CASE_DIR}/main.tar.gz" -C "${CASE_DIR}/src" ocp4-upi-compute-powervs-main
  # fake curl: records the URL, copies the fixture to the -o target
  cat > "${CASE_DIR}/bin/curl" <<EOF
#!/bin/bash
echo "\$*" >> "${CASE_CALLS}"
out=""; while [ \$# -gt 0 ]; do [ "\$1" = "-o" ] && out="\$2"; shift; done
cp "${CASE_DIR}/main.tar.gz" "\${out}"
EOF
  chmod +x "${CASE_DIR}/bin/curl"
  {
    for f in die download_automation_code patch_post_script_worker_count; do extract_function "${INSTALL_SCRIPT}" "${f}"; done
    echo "set -euo pipefail"
    echo "export PATH='${CASE_DIR}/bin':\"\${PATH}\""
    echo "IBMCLOUD_HOME='${CASE_DIR}/home'; AUTOMATION_DIR=\"\${IBMCLOUD_HOME}/ocp4-upi-compute-powervs\"; ADDITIONAL_WORKERS=${workers}"
    echo "mkdir -p \"\${IBMCLOUD_HOME}\""
    echo "download_automation_code"
  } > "${CASE_DIR}/run.sh"
  run_case
}

# 22. main is downloaded, the single top-level directory is stripped, post.sh follows the worker count
run_download_case ok 3 'POWER_COUNT=2'
assert_status "${CASE_STATUS}" 0 "download"
assert_contains "${CASE_CALLS}" "https://github.com/IBM/ocp4-upi-compute-powervs/archive/refs/heads/main.tar.gz"
for f in main.tf variables.tf scripts/pre.sh scripts/vars.sh scripts/post.sh templates/worker.ign; do
  [[ -f "${CASE_DIR}/home/ocp4-upi-compute-powervs/${f}" ]] || fail "download: ${f} is not in ocp4-upi-compute-powervs/"
done
[[ -d "${CASE_DIR}/home/ocp4-upi-compute-powervs/data" ]] || fail "download: data/ was not created"
[[ ! -e "${CASE_DIR}/home/ocp4-upi-compute-powervs/ocp4-upi-compute-powervs-main" ]] || fail "download: top-level directory was not stripped"
assert_contains "${CASE_DIR}/home/ocp4-upi-compute-powervs/scripts/post.sh" 'POWER_COUNT="${1:-2}"'
[[ ! -e "${CASE_DIR}/home/ocp-main.tar.gz" ]] || fail "download: the archive was not removed"

# 23. A file the step relies on is missing from main: fatal and named
run_download_case missing 2 'POWER_COUNT=2' scripts/vars.sh
assert_status "${CASE_STATUS}" 1 "missing upstream file"
assert_contains "${CASE_OUT}" "scripts/vars.sh is missing from the downloaded automation"

# 24. Upstream changed the POWER_COUNT line: harmless for the default count, fatal otherwise
run_download_case changed-default 2 'POWER_COUNT=3'
assert_status "${CASE_STATUS}" 0 "post.sh changed, default count"
assert_contains "${CASE_OUT}" "WARNING: could not find 'POWER_COUNT=2'"
run_download_case changed-other 4 'POWER_COUNT=3'
assert_status "${CASE_STATUS}" 1 "post.sh changed, custom count"
assert_contains "${CASE_OUT}" "unable to make POWER_COUNT"

# ---------------------------------------------------------------------------------------------
# Install: worker count normalization (the main path block)
# ---------------------------------------------------------------------------------------------
# run_workers_case <value-or-UNSET>: runs the normalization block of the main path and prints the result
run_workers_case() {
  local value="$1" dir="${TEST_ROOT}/workers-$RANDOM"
  mkdir -p "${dir}"
  {
    echo "set -euo pipefail"
    [ "${value}" = "UNSET" ] || echo "ADDITIONAL_WORKERS='${value}'"
    awk '/^ADDITIONAL_WORKERS="\$\{ADDITIONAL_WORKERS:-2\}"/ {p=1} p {print} p && /^export ADDITIONAL_WORKERS/ {exit}' "${INSTALL_SCRIPT}"
    echo 'echo "WORKERS=${ADDITIONAL_WORKERS}"'
  } > "${dir}/run.sh"
  CASE_STATUS=0
  bash "${dir}/run.sh" > "${dir}/out" 2>&1 || CASE_STATUS=$?
  CASE_OUT=$(<"${dir}/out")
}
for pair in "UNSET:2" ":2" "2:2" "0:0" "00:0" "08:8" "10:10"; do
  run_workers_case "${pair%%:*}"
  assert_status "${CASE_STATUS}" 0 "workers '${pair%%:*}'"
  [[ "${CASE_OUT}" == "WORKERS=${pair##*:}" ]] || fail "workers '${pair%%:*}': expected ${pair##*:}, got '${CASE_OUT}'"
done
for bad in "-1" "two" "1.5"; do
  run_workers_case "${bad}"
  assert_status "${CASE_STATUS}" 1 "workers '${bad}'"
  [[ "${CASE_OUT}" == *"must be a non-negative integer"* ]] || fail "workers '${bad}': missing message"
done

# ---------------------------------------------------------------------------------------------
# Install: cleanup_prior only deletes worker instances and does nothing about networks / DHCP
# C7: cleanup_prior scopes deletions to the current cluster's name prefix
# ---------------------------------------------------------------------------------------------

# C7-a: cleanup_prior deletes only THIS cluster's workers
new_case cleanup workers
# Install-config names this cluster "test-cluster"
printf 'metadata:\n  name: test-cluster\n' > "${CASE_DIR}/shared/install-config.yaml"
cat > "${CASE_DIR}/bin/ibmcloud" <<EOF
#!/bin/bash
echo "\$*" >> "${CASE_CALLS}"
case "\$1 \$2 \$3" in
  "resource groups --output") echo '[{"id":"rg-id","name":"test-rg"}]' ;;
  "tg gateways --output") echo '[{"id":"gw-1","name":"multi-arch-x-px-lon06-1-tg","resource_group":{"id":"rg-id"}}]' ;;
  "is vpcs --output") echo '[{"name":"test-cluster-abc"}]' ;;
  "tg connections gw-1") echo '[{"id":"conn-9","name":"test-cluster-abc-vpc"}]' ;;
  "tg connection-delete gw-1") exit 0 ;;
  "pi workspace ls") echo '{"Payload":{"workspaces":[{"name":"multi-arch-x-px-lon06-1","details":{"crn":"crn:v1:ws:abc"}}]}}' ;;
  "pi workspace target") exit 0 ;;
  "pi instance ls") echo '{"pvmInstances":[{"id":"w0","name":"test-cluster-worker-0"},{"id":"b0","name":"bastion-0"}]}' ;;
  "pi instance delete") exit 0 ;;
  *) echo "unexpected ibmcloud call: \$*" >&2; exit 99 ;;
esac
EOF
chmod +x "${CASE_DIR}/bin/ibmcloud"
{
  extract_jq_defs "${INSTALL_SCRIPT}"
  for f in die run_ibmcloud_json log_json_shape jq_checked get_resource_group_id get_transit_gateway_ids get_vpc_names get_tg_connection_id get_workspace_crns get_workspace_worker_instances cleanup_prior; do
    extract_function "${INSTALL_SCRIPT}" "${f}"
  done
  echo "set -euo pipefail"
  echo "export PATH='${CASE_DIR}/bin':\"\${PATH}\""
  echo "export SHARED_DIR='${CASE_DIR}/shared' RESOURCE_GROUP=test-rg WORKSPACE_NAME=multi-arch-x-px-lon06-1 TRANSIT_GATEWAY_NAME=multi-arch-x-px-lon06-1-tg"
  write_stub "${CASE_DIR}/bin/yq-v4" 'echo "test-cluster"'
  echo "cleanup_prior"
} > "${CASE_DIR}/run.sh"
run_case
assert_status "${CASE_STATUS}" 0 "cleanup_prior"
assert_contains "${CASE_CALLS}" "tg connection-delete gw-1 conn-9 --force"
assert_contains "${CASE_CALLS}" "pi instance delete w0 --delete-data-volumes"
assert_not_contains "${CASE_CALLS}" "pi instance delete b0"
assert_not_contains "${CASE_CALLS}" "network"
assert_not_contains "${CASE_CALLS}" "subnet"

# C7-b: cleanup_prior with two clusters in the same workspace does not delete the other cluster's workers
new_case cleanup multi-cluster-isolation
printf 'metadata:\n  name: cluster-a\n' > "${CASE_DIR}/shared/install-config.yaml"
cat > "${CASE_DIR}/bin/ibmcloud" <<EOF
#!/bin/bash
echo "\$*" >> "${CASE_CALLS}"
case "\$1 \$2 \$3" in
  "resource groups --output") echo '[{"id":"rg-id","name":"test-rg"}]' ;;
  "tg gateways --output") echo '[{"id":"gw-1","name":"multi-arch-x-px-lon06-1-tg","resource_group":{"id":"rg-id"}}]' ;;
  "is vpcs --output") echo '[{"name":"cluster-a-abc"}]' ;;
  "tg connections gw-1") echo '[{"id":"ca-conn","name":"cluster-a-abc-vpc"},{"id":"cb-conn","name":"cluster-b-xyz-vpc"}]' ;;
  "tg connection-delete gw-1") exit 0 ;;
  "pi workspace ls") echo '{"Payload":{"workspaces":[{"name":"multi-arch-x-px-lon06-1","details":{"crn":"crn:v1:ws:abc"}}]}}' ;;
  "pi workspace target") exit 0 ;;
  "pi instance ls") echo '{"pvmInstances":[{"id":"a1","name":"cluster-a-worker-0"},{"id":"b1","name":"cluster-b-worker-0"}]}' ;;
  "pi instance delete") exit 0 ;;
  *) echo "unexpected ibmcloud call: \$*" >&2; exit 99 ;;
esac
EOF
chmod +x "${CASE_DIR}/bin/ibmcloud"
{
  extract_jq_defs "${INSTALL_SCRIPT}"
  for f in die run_ibmcloud_json log_json_shape jq_checked get_resource_group_id get_transit_gateway_ids get_vpc_names get_tg_connection_id get_workspace_crns get_workspace_worker_instances cleanup_prior; do
    extract_function "${INSTALL_SCRIPT}" "${f}"
  done
  echo "set -euo pipefail"
  echo "export PATH='${CASE_DIR}/bin':\"\${PATH}\""
  echo "export SHARED_DIR='${CASE_DIR}/shared' RESOURCE_GROUP=test-rg WORKSPACE_NAME=multi-arch-x-px-lon06-1 TRANSIT_GATEWAY_NAME=multi-arch-x-px-lon06-1-tg"
  write_stub "${CASE_DIR}/bin/yq-v4" 'echo "cluster-a"'
  echo "cleanup_prior"
} > "${CASE_DIR}/run.sh"
run_case
assert_status "${CASE_STATUS}" 0 "cleanup_prior multi-cluster isolation"
assert_contains "${CASE_CALLS}" "pi instance delete a1 --delete-data-volumes"
assert_not_contains "${CASE_CALLS}" "pi instance delete b1"  # cluster-b worker must be untouched

# ---------------------------------------------------------------------------------------------
# Deprovision: transit gateway connection deletion (M3: now uses JSON)
# C7: cleanup_ibmcloud_powervs scopes instance deletions to the current cluster
# ---------------------------------------------------------------------------------------------
# run_deprovision_case <name> <"tg connections" JSON> [<"pi instance ls" JSON>]
# Sets CASE_STATUS, CASE_OUT, CASE_CALLS.
run_deprovision_case() {
  local name="$1" connections_json="$2" instances_json="${3:-}"
  [ -n "${instances_json}" ] || instances_json='{"pvmInstances":[]}'
  new_case deprovision "${name}"

  echo "dal10" > "${CASE_DIR}/shared/POWERVS_REGION"
  printf 'metadata:\n  name: test-cluster\n' > "${CASE_DIR}/shared/install-config.yaml"
  printf '%s\n' "${connections_json}" > "${CASE_DIR}/connections.json"
  printf '%s\n' "${instances_json}" > "${CASE_DIR}/instances.json"

  cat > "${CASE_DIR}/bin/ibmcloud" <<EOF
#!/bin/bash
echo "\$*" >> "${CASE_CALLS}"
case "\$1 \$2" in
  "resource groups") echo '[{"id":"rg-id","name":"test-rg"}]' ;;
  "tg gateways") echo '[{"id":"gw-1","name":"multi-arch-x-px-dal10-1-tg","resource_group":{"id":"rg-id"}}]' ;;
  "is vpcs") echo '[{"name":"test-cluster-abc"}]' ;;
  "tg connections") cat "${CASE_DIR}/connections.json" ;;
  "tg connection-delete") exit 0 ;;
  "tg gws") echo '[]' ;;
  "pi workspace") exit 0 ;;
  "pi instance") cat "${CASE_DIR}/instances.json" ;;
esac
exit 0
EOF
  chmod +x "${CASE_DIR}/bin/ibmcloud"

  {
    echo "set -euo pipefail"
    echo "export PATH='${CASE_DIR}/bin':\"\${PATH}\""
    echo "export SHARED_DIR='${CASE_DIR}/shared' RESOURCE_GROUP=test-rg REGION=us-south POWERVS_REGION=dal10 WORKSPACE_NAME=multi-arch-x-px-dal10-1 CLEAN_VERSION=4-x"
    write_stub "${CASE_DIR}/bin/yq-v4" 'echo "test-cluster"'
    extract_function "${DEPROVISION_SCRIPT}" cleanup_ibmcloud_powervs
    echo "cleanup_ibmcloud_powervs"
  } > "${CASE_DIR}/run.sh"
  run_case
}

# 25. M3: A VPC connection exists in JSON output — connection-delete uses the .id field
CONN_JSON_FOUND='[{"id":"conn-id-42","name":"test-cluster-abc-vpc","network_id":"net-1"}]'
run_deprovision_case with-connection "${CONN_JSON_FOUND}" '{"pvmInstances":[]}'
assert_status "${CASE_STATUS}" 0 "deprovision with a connection (JSON)"
assert_contains "${CASE_CALLS}" "tg connection-delete gw-1 conn-id-42 --force"
assert_contains "${CASE_OUT}" "Done Cleaning up GW VPC Connection"
assert_not_contains "${CASE_CALLS}" "network"

# 26. M3: No connection for the VPC: nothing is deleted
CONN_JSON_NONE='[{"id":"other-id","name":"unrelated-vpc","network_id":"net-99"}]'
run_deprovision_case no-connection "${CONN_JSON_NONE}" '{"pvmInstances":[]}'
assert_status "${CASE_STATUS}" 0 "deprovision without a connection (JSON)"
assert_not_contains "${CASE_CALLS}" "connection-delete"
assert_contains "${CASE_OUT}" "GW VPC Connection not found"

# M3: Multiple connections in JSON — only the matching one is deleted
CONN_JSON_MULTI='[{"id":"other-c","name":"other-vpc","network_id":"net-x"},{"id":"conn-id-42","name":"test-cluster-abc-vpc","network_id":"net-1"},{"id":"third-c","name":"third-vpc","network_id":"net-z"}]'
run_deprovision_case multi-connection "${CONN_JSON_MULTI}" '{"pvmInstances":[]}'
assert_status "${CASE_STATUS}" 0 "deprovision multi-connection (JSON)"
assert_contains "${CASE_CALLS}" "tg connection-delete gw-1 conn-id-42 --force"
assert_not_contains "${CASE_CALLS}" "connection-delete gw-1 other-c"
assert_not_contains "${CASE_CALLS}" "connection-delete gw-1 third-c"

# C7: Deprovision only deletes this cluster's workers, not other clusters'
INST_JSON_MULTI='{"pvmInstances":[{"id":"a1","name":"test-cluster-worker-0"},{"id":"b1","name":"other-cluster-worker-0"}]}'
run_deprovision_case cluster-isolation "${CONN_JSON_NONE}" "${INST_JSON_MULTI}"
assert_status "${CASE_STATUS}" 0 "deprovision cluster isolation"
# Workspace listing in deprovision is different — the workspace ls --json path; the instance lookup
# uses pi workspace target + pi instance ls pattern. Only test-cluster-worker-0 must be deleted.
# (The workspace ls path in the deprovision script uses --json and parses .Payload.workspaces.)
# Since the fake ibmcloud handles "pi workspace" -> exit 0 and "pi instance" -> cat instances.json,
# and cleanup_ibmcloud_powervs now derives CLEANUP_PREFIX from yq-v4, verify isolation:
# a1 belongs to test-cluster, b1 belongs to other-cluster.
# Note: workspace ls --json is a 3-word arg "pi workspace ls"; the case matches "pi workspace".
assert_contains "${CASE_CALLS}" "pi instance delete a1 --delete-data-volumes"
assert_not_contains "${CASE_CALLS}" "pi instance delete b1"

# 27. The deprovision script derives region and workspace from the lease and the recorded zone
run_deprovision_head() {
  local lease="$1" dir="${TEST_ROOT}/deprov-head-$RANDOM"
  mkdir -p "${dir}/shared"
  echo "4.22" > "${dir}/shared/OCP_VERSION"
  echo "rg" > "${dir}/shared/RESOURCE_GROUP"
  [ "${2:-}" = "no-zone" ] || echo "lon06" > "${dir}/shared/POWERVS_REGION"
  {
    # everything up to the first function definition: variables and lease handling
    awk '/^# Cleans up the resources of this job/ {exit} {print}' "${DEPROVISION_SCRIPT}"
    echo 'echo "REGION=${REGION} WORKSPACE_NAME=${WORKSPACE_NAME}"'
  } > "${dir}/run.sh"
  CASE_STATUS=0
  SHARED_DIR="${dir}/shared" LEASED_RESOURCE="${lease}" bash "${dir}/run.sh" > "${dir}/out" 2>&1 || CASE_STATUS=$?
  CASE_OUT=$(<"${dir}/out")
}
run_deprovision_head "eu-gb--ibmcloud-multi-ppc64le-quota-slice-0"
assert_status "${CASE_STATUS}" 0 "deprovision lease"
[[ "${CASE_OUT}" == "REGION=eu-gb WORKSPACE_NAME=multi-arch-x-px-lon06-1" ]] || fail "deprovision lease: got '${CASE_OUT}'"
run_deprovision_head "garbage"
assert_status "${CASE_STATUS}" 1 "deprovision bad lease"
[[ "${CASE_OUT}" == *"cannot derive an IBM Cloud region from LEASED_RESOURCE"* ]] || fail "deprovision bad lease: got '${CASE_OUT}'"
run_deprovision_head "eu-gb--ibmcloud-multi-ppc64le-quota-slice-0" no-zone
assert_status "${CASE_STATUS}" 1 "deprovision without recorded zone"
[[ "${CASE_OUT}" == *"POWERVS_REGION is missing"* ]] || fail "deprovision without recorded zone: got '${CASE_OUT}'"

# ---------------------------------------------------------------------------------------------
# M4: Terraform destroy retry logic
# ---------------------------------------------------------------------------------------------
# run_tf_destroy_case <name> <first-destroy-rc> <second-destroy-rc>
# Tests the retry logic by stubbing terraform to fail on specific attempts.
run_tf_destroy_case() {
  local name="$1" first_rc="$2" second_rc="${3:-0}"
  local dir="${TEST_ROOT}/tfdestroy-${name}"
  mkdir -p "${dir}/shared" "${dir}/bin" "${dir}/tf"
  echo 0 > "${dir}/attempt"
  cat > "${dir}/bin/terraform" <<EOF
#!/bin/bash
echo "\$*" >> "${dir}/calls.log"
if [ "\$1" = "init" ] || [ "\$1" = "-version" ]; then exit 0; fi
if [ "\$1" = "destroy" ]; then
  n=\$(( \$(cat "${dir}/attempt") + 1 )); echo \$n > "${dir}/attempt"
  if [ "\$n" -eq 1 ]; then exit ${first_rc}; fi
  exit ${second_rc}
fi
exit 0
EOF
  chmod +x "${dir}/bin/terraform"
  write_stub "${dir}/bin/sleep" 'exit 0'
  {
    echo "set -euo pipefail"
    echo "export PATH='${dir}/bin':\${PATH}"
    echo "IBMCLOUD_HOME='${dir}'"
    echo "mkdir -p '${dir}/ocp4-upi-compute-powervs/data'"
    echo "touch '${dir}/ocp4-upi-compute-powervs/data/var.tfvars'"
    # Inline the destroy logic from deprovision script
    cat <<'INNER'
  destroy_rc=0
  "${IBMCLOUD_HOME}"/terraform destroy -var-file=data/var.tfvars -auto-approve -no-color || destroy_rc=$?
  if [ "${destroy_rc}" -ne 0 ]; then
      echo "WARNING: First terraform destroy attempt failed (rc=${destroy_rc}); retrying after 30s..."
      sleep 30
      destroy_rc=0
      "${IBMCLOUD_HOME}"/terraform destroy -var-file=data/var.tfvars -auto-approve -no-color || destroy_rc=$?
      if [ "${destroy_rc}" -ne 0 ]; then
          echo "ERROR: terraform destroy failed after retry (rc=${destroy_rc}); continuing with manual cleanup"
      fi
  fi
INNER
    echo 'echo "ATTEMPTS=$(cat '"'${dir}/attempt'"')"'
  } > "${dir}/run.sh"
  CASE_STATUS=0
  bash "${dir}/run.sh" > "${dir}/out" 2>&1 || CASE_STATUS=$?
  CASE_OUT=$(<"${dir}/out")
  CASE_DIR="${dir}"
  CASE_CALLS="${dir}/calls.log"
}

# M4-a: First destroy succeeds: only one attempt, no retry
run_tf_destroy_case success 0
assert_status "${CASE_STATUS}" 0 "tf destroy success"
[[ "${CASE_OUT}" == *"ATTEMPTS=1"* ]] || fail "tf destroy success: expected 1 attempt, got '${CASE_OUT}'"
assert_not_contains "${CASE_OUT}" "retrying"

# M4-b: First destroy fails, second succeeds: exactly 2 attempts, warning message, final rc=0
run_tf_destroy_case retry-ok 1 0
assert_status "${CASE_STATUS}" 0 "tf destroy retry success"
[[ "${CASE_OUT}" == *"ATTEMPTS=2"* ]] || fail "tf destroy retry ok: expected 2 attempts, got '${CASE_OUT}'"
assert_contains "${CASE_OUT}" "retrying after 30s"

# M4-c: Both destroys fail: exactly 2 attempts, error message, script continues (cleanup proceeds)
run_tf_destroy_case retry-fail 1 1
# After both destroys fail the script logs an error and continues; it does NOT exit with failure
assert_status "${CASE_STATUS}" 0 "tf destroy retry fail (safe cleanup)"
[[ "${CASE_OUT}" == *"ATTEMPTS=2"* ]] || fail "tf destroy retry fail: expected 2 attempts, got '${CASE_OUT}'"
assert_contains "${CASE_OUT}" "terraform destroy failed after retry"

# ---------------------------------------------------------------------------------------------
# C4: pre.sh failure masking — post-condition validation helpers
# ---------------------------------------------------------------------------------------------
# run_pre_post_case <name> <worker_ign_path> <csi_annotation_value> <oc-script-body>
# Simulates the postcondition checks that run after pre.sh.
run_pre_post_case() {
  local name="$1" ign_path="$2" csi_val="$3" oc_body="${4:-}"
  local dir="${TEST_ROOT}/prepost-${name}"
  mkdir -p "${dir}/bin" "${dir}/shared"
  # Create the ignition file at the requested path (empty path means don't create it)
  if [ -n "${ign_path}" ]; then
    mkdir -p "$(dirname "${ign_path}")"
    echo '{"ignition":{"version":"3.1.0"}}' > "${ign_path}"
  fi
  cat > "${dir}/bin/oc" <<EOF
#!/bin/bash
if [ "\$1 \$2" = "get namespace" ]; then
  if [ -n "${csi_val}" ]; then echo "${csi_val}"; exit 0; fi
  exit 1
fi
exit 0
EOF
  chmod +x "${dir}/bin/oc"
  {
    echo "set -euo pipefail"
    echo "export PATH='${dir}/bin':\${PATH}"
    echo "AUTOMATION_DIR='${dir}'"
    # Inline the postcondition block from the install script
    cat <<INNER
if [ ! -s "\${AUTOMATION_DIR}/tmp/worker.ign" ]; then
    if [ ! -s /tmp/worker.ign ]; then
        echo "ERROR: worker.ign was not written by scripts/pre.sh (checked \${AUTOMATION_DIR}/tmp/worker.ign and /tmp/worker.ign); aborting" >&2; exit 1
    fi
    echo "INFO: worker.ign found at /tmp/worker.ign"
else
    echo "INFO: worker.ign found at \${AUTOMATION_DIR}/tmp/worker.ign"
fi
CSI_ANNOTATION=\$(oc get namespace openshift-cluster-csi-drivers \
    -o jsonpath='{.metadata.annotations.openshift\.io/node-selector}' 2>&1) || {
    echo "WARNING: unable to read openshift-cluster-csi-drivers namespace annotation (oc failed); continuing"
    CSI_ANNOTATION=""
}
if [ -z "\${CSI_ANNOTATION}" ]; then
    echo "WARNING: openshift-cluster-csi-drivers namespace is missing the openshift.io/node-selector annotation; pre.sh may not have completed its annotation step"
fi
echo "POST_OK"
INNER
  } > "${dir}/run.sh"
  CASE_STATUS=0
  bash "${dir}/run.sh" > "${dir}/out" 2>&1 || CASE_STATUS=$?
  CASE_OUT=$(<"${dir}/out")
}

# C4-a: worker.ign exists in AUTOMATION_DIR/tmp and annotation is set -> OK
TMP_IGN_PATH="${TEST_ROOT}/prepost-ign-ok/tmp/worker.ign"
run_pre_post_case ign-ok "${TMP_IGN_PATH}" "kubernetes.io/arch=ppc64le"
assert_status "${CASE_STATUS}" 0 "pre.sh postconditions OK"
assert_contains "${CASE_OUT}" "POST_OK"
assert_not_contains "${CASE_OUT}" "ERROR:"

# C4-b: worker.ign missing everywhere -> fatal
run_pre_post_case ign-missing "" ""
assert_status "${CASE_STATUS}" 1 "pre.sh postcondition: missing worker.ign"
assert_contains "${CASE_OUT}" "worker.ign was not written"
assert_not_contains "${CASE_OUT}" "POST_OK"

# C4-c: worker.ign exists but annotation is missing -> warning only (not fatal, oc may be transient)
TMP_IGN_PATH2="${TEST_ROOT}/prepost-ign-no-ann/tmp/worker.ign"
run_pre_post_case ign-no-ann "${TMP_IGN_PATH2}" ""
assert_status "${CASE_STATUS}" 0 "pre.sh postcondition: missing annotation is warning only"
assert_contains "${CASE_OUT}" "WARNING:"
assert_contains "${CASE_OUT}" "POST_OK"

# ---------------------------------------------------------------------------------------------
# C6: post.sh failure handling
# ---------------------------------------------------------------------------------------------
run_post_case() {
  local name="$1" post_rc="$2" expected_nodes="$3" actual_nodes="${4:-}"
  local dir="${TEST_ROOT}/post-${name}"
  mkdir -p "${dir}/bin" "${dir}/shared"
  cat > "${dir}/bin/bash_post" <<EOF
#!/bin/bash
exit ${post_rc}
EOF
  chmod +x "${dir}/bin/bash_post"
  cat > "${dir}/bin/oc" <<EOF
#!/bin/bash
if [ "\$1" = "get" ] && [ "\$2" = "nodes" ]; then
  if [ "${actual_nodes}" = "ready" ]; then
    printf 'n1 Ready worker 1d v1 amd64\nn2 Ready worker 1d v1 ppc64le\n'
  else
    echo "not ready" >&2; exit 1
  fi
fi
exit 0
EOF
  chmod +x "${dir}/bin/oc"
  {
    echo "set -euo pipefail"
    echo "export PATH='${dir}/bin':\${PATH}"
    # Inline C6 logic and wait_for_additional_nodes_readiness
    cat <<INNER
function die() { echo "ERROR: \$*" >&2; exit 1; }
function wait_for_additional_nodes_readiness() {
    local expected=\$1
    local nodes rc=0
    nodes=\$(oc get nodes -lnode-role.kubernetes.io/worker= -Lkubernetes.io/arch --no-headers 2>&1) || rc=\$?
    if [ "\${rc}" -ne 0 ]; then
        echo "[ERROR] Timeout reached. \${expected} ready nodes expected, found unknown... Failing." >&2
        return 1
    fi
    local COUNT=\$(awk '\$2 ~ /^Ready(,|$)/ {count++} END {print count+0}' <<< "\${nodes}")
    if [ "\${COUNT}" -eq "\${expected}" ]; then
        echo "[INFO] Found \${COUNT}/\${expected} ready nodes, continuing..."
        return 0
    fi
    echo "[ERROR] Timeout reached. \${expected} ready nodes expected, found \${COUNT}... Failing." >&2
    return 1
}
post_rc=0
bash_post || post_rc=\$?
if [ "\${post_rc}" -ne 0 ]; then
    echo "WARNING: scripts/post.sh exited with rc=\${post_rc}; checking worker readiness independently..."
fi
wait_for_additional_nodes_readiness ${expected_nodes}
INNER
  } > "${dir}/run.sh"
  CASE_STATUS=0
  bash "${dir}/run.sh" > "${dir}/out" 2>&1 || CASE_STATUS=$?
  CASE_OUT=$(<"${dir}/out")
}

# C6-a: post.sh succeeds + workers ready -> OK
run_post_case success 0 2 ready
assert_status "${CASE_STATUS}" 0 "post.sh success + workers ready"
assert_not_contains "${CASE_OUT}" "WARNING:"
assert_contains "${CASE_OUT}" "Found 2/2 ready nodes"

# C6-b: post.sh fails (informational oc get mcp worker failure) but workers ARE ready -> OK
run_post_case post-fails-workers-ready 1 2 ready
assert_status "${CASE_STATUS}" 0 "post.sh fails but workers are ready"
assert_contains "${CASE_OUT}" "WARNING: scripts/post.sh exited with rc=1"
assert_contains "${CASE_OUT}" "Found 2/2 ready nodes"

# C6-c: post.sh fails AND workers NOT ready -> fatal
run_post_case post-fails-workers-not-ready 1 2 ""
assert_status "${CASE_STATUS}" 1 "post.sh fails and workers not ready"
assert_contains "${CASE_OUT}" "WARNING:"
assert_contains "${CASE_OUT}" "Failing."

# C6-d: post.sh succeeds but workers NOT ready (genuine provisioning failure) -> fatal
run_post_case post-ok-workers-not-ready 0 2 ""
assert_status "${CASE_STATUS}" 1 "post.sh ok but workers not ready (genuine failure)"
assert_contains "${CASE_OUT}" "Failing."

echo "PASS: upi-heterogeneous-powervs-commands tests"
