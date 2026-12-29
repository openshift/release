#!/bin/bash
set -euo pipefail
source "${SHARED_DIR}/qe-ssh.sh"
[[ "$ASSISTED_TEST_INFRA_MARKER" =~ ^[a-z0-9_]+$ ]]
[[ "$ASSISTED_FUNCTIONAL_API_TESTS_PARALLEL" =~ ^[0-9]+$ ]]
[[ "$ASSISTED_API_ENDPOINT" =~ ^https:// ]]
[[ "$ASSISTED_TEST_INFRA_BRANCH" =~ ^[a-zA-Z0-9][a-zA-Z0-9._/-]*$ ]]
[[ "$KNI_ASSISTED_INSTALLER_AUTO_BRANCH" =~ ^[a-zA-Z0-9][a-zA-Z0-9._/-]*$ ]]
[[ "$BASE_DOMAIN" =~ ^[a-z0-9][a-z0-9.-]+$ ]]
for name in MASTER_DISK_SIZE WORKER_DISK_SIZE MASTER_MEMORY WORKER_MEMORY MASTER_VCPUS WORKER_VCPUS; do
    [[ "${!name}" =~ ^[0-9]+$ ]]
done
qe_export ASSISTED_TEST_INFRA_BRANCH KNI_ASSISTED_INSTALLER_AUTO_BRANCH ASSISTED_API_ENDPOINT BASE_DOMAIN \
    ASSISTED_TEST_INFRA_MARKER ASSISTED_FUNCTIONAL_API_TESTS_PARALLEL \
    MASTER_DISK_SIZE WORKER_DISK_SIZE MASTER_MEMORY WORKER_MEMORY MASTER_VCPUS WORKER_VCPUS
work=$(cat "${SHARED_DIR}/qe-workspace")
[[ "$work" =~ ^/var/tmp/assisted-qe/run\.[[:alnum:]]+$ ]]
for name in ocm-offline-token second-ocm-offline-token; do
    credential="/var/run/assisted-qe-vault/$name/$name"
    [[ -s "$credential" ]] || { echo "Missing required workload credential: $name" >&2; exit 1; }
    qe_ssh "umask 077; cat > '$work/secrets/$name'" < "$credential"
done
qe_remote prepare "$QE_PREPARE_TIMEOUT" <<'REMOTE'
for tool in git podman make curl timeout setsid; do command -v "$tool"; done
sudo -n true
printf 'export OCM_BASE_URL=%q\n' "$ASSISTED_API_ENDPOINT" >> "$WORKSPACE/job.env"
git clone --depth 1 --branch "$ASSISTED_TEST_INFRA_BRANCH" https://github.com/openshift/assisted-test-infra.git "$WORKSPACE/assisted-test-infra"
git clone --depth 1 --branch "$KNI_ASSISTED_INSTALLER_AUTO_BRANCH" https://gitlab.cee.redhat.com/ocp-edge-qe/kni-assisted-installer-auto.git "$WORKSPACE/kni-assisted-installer-auto"
service_ref=$(curl -fsSL 'https://gitlab.cee.redhat.com/service/app-interface/-/raw/master/data/services/assisted-installer/cicd/target/stage/assisted-service.yaml' | grep -E '^ref:' | awk '{print $2}' || true)
cat > "$WORKSPACE/derive-pull-secret.py" <<'PYTHON'
import json
import sys
import urllib.parse
import urllib.request

token_path, service_url, out_path = sys.argv[1:4]
token = open(token_path).read().strip()
sso = 'https://sso.redhat.com/auth/realms/redhat-external/protocol/openid-connect/token'
body = urllib.parse.urlencode({'grant_type': 'refresh_token', 'client_id': 'cloud-services',
                               'refresh_token': token}).encode()
request = urllib.request.Request(sso, data=body, method='POST',
                                 headers={'Content-Type': 'application/x-www-form-urlencoded',
                                          'accept': 'application/json'})
access_token = json.load(urllib.request.urlopen(request, timeout=180))['access_token']
request = urllib.request.Request(service_url.rstrip('/') + '/api/accounts_mgmt/v1/access_token', data=b'',
                                 method='POST',
                                 headers={'Content-Type': 'application/json',
                                          'accept': 'application/json',
                                          'Authorization': 'Bearer ' + access_token})
pull_secret = urllib.request.urlopen(request, timeout=180).read().decode()
json.loads(pull_secret)
with open(out_path, 'w') as out:
    out.write(pull_secret)
PYTHON
"$QE_PYTHON" "$WORKSPACE/derive-pull-secret.py" "$QE_SECRETS_DIR/ocm-offline-token" "$ASSISTED_API_ENDPOINT" "$QE_SECRETS_DIR/pull-secret"
"$QE_PYTHON" "$WORKSPACE/derive-pull-secret.py" "$QE_SECRETS_DIR/second-ocm-offline-token" "$ASSISTED_API_ENDPOINT" "$QE_SECRETS_DIR/second-pull-secret"
{
    printf 'export PULL_SECRET=%q\n' "$(cat "$QE_SECRETS_DIR/pull-secret")"
    printf 'export SECOND_PULL_SECRET=%q\n' "$(cat "$QE_SECRETS_DIR/second-pull-secret")"
    printf 'export OFFLINE_TOKEN=%q\n' "$(cat "$QE_SECRETS_DIR/ocm-offline-token")"
    printf 'export SECOND_OFFLINE_TOKEN=%q\n' "$(cat "$QE_SECRETS_DIR/second-ocm-offline-token")"
} > "$QE_SECRETS_DIR/test.env"
chmod 600 "$QE_SECRETS_DIR/test.env"
"$QE_PYTHON" -m venv "$WORKSPACE/venv"
"$WORKSPACE/venv/bin/pip" install --quiet --upgrade pip strato-skipper==2.0.2 setuptools==80.9.0
cd "$WORKSPACE/assisted-test-infra"
export PATH="$WORKSPACE/venv/bin:$PATH"
# The image build and the tests run as root: that is how Jenkins runs the
# same flow (become: true), and it is what makes libvirt's iptables writes
# work. Root uses the system podman socket, so point skipper.yaml at it.
sudo -n systemctl enable --now podman.socket || true
sed -i "s|\$XDG_RUNTIME_DIR/podman/podman.sock|/run/podman/podman.sock|" skipper.yaml
{
    export -p
    printf 'export HOME=/root\n'
    printf 'export SERVICE_COMMIT_REF=%q\n' "$service_ref"
} > "$QE_SECRETS_DIR/root.env"
chmod 600 "$QE_SECRETS_DIR/root.env"
sudo -n chown -R root:root "$WORKSPACE"
sudo -n env ROOT_ENV="$QE_SECRETS_DIR/root.env" bash -c 'umask 022; set -a; . "$ROOT_ENV"; set +a; cd "$WORKSPACE/assisted-test-infra" && make image_build && ./scripts/install_environment.sh config_nginx' || echo 'config_nginx failed; continuing (matches Jenkins behavior)'
sudo -n chown -R kni:kni "$WORKSPACE"
REMOTE
qe_remote test "$QE_TEST_TIMEOUT" <<'REMOTE'
# qemu (uid 107) must traverse the workspace path to reach the storage pool
# and the ISO; keep it world-executable (secrets stay in the 700 dir).
for d in "$WORKSPACE" "$WORKSPACE/assisted-test-infra" "$WORKSPACE/kni-assisted-installer-auto"; do
    [[ -d "$d" ]] && chmod 755 "$d"
done
mkdir -p "$WORKSPACE/assisted-test-infra/storage_pool"
chmod 755 "$WORKSPACE/assisted-test-infra/storage_pool"
source "$QE_SECRETS_DIR/test.env"
export REMOTE_SERVICE_URL="$ASSISTED_API_ENDPOINT"
export OPENSHIFT_VERSION="$QE_OCP_VERSION"
export NUM_MASTERS=3
export NUM_WORKERS=2
export MASTER_DISK=$((MASTER_DISK_SIZE * 1000000000))
export WORKER_DISK=$((WORKER_DISK_SIZE * 1000000000))
export MASTER_MEMORY="$MASTER_MEMORY"
export WORKER_MEMORY="$WORKER_MEMORY"
export MASTER_CPU="$MASTER_VCPUS"
export WORKER_CPU="$WORKER_VCPUS"
export BASE_DOMAIN="$BASE_DOMAIN"
export ISO_IMAGE_TYPE=full-iso
export VIP_DHCP_ALLOCATION=false
export VERIFY_DOWNLOAD_ISO_SSL=true
export TEST_MARKER="$ASSISTED_TEST_INFRA_MARKER"
export TEST_WORKERS_NUM="$ASSISTED_FUNCTIONAL_API_TESTS_PARALLEL"
export TEST="$WORKSPACE/kni-assisted-installer-auto/api_tests"
export PYTHONPATH="$WORKSPACE/assisted-test-infra/src"
export LOG_FOLDER="$WORKSPACE/assisted-test-infra/assisted_test_infra_logs"
export TEST_TEARDOWN=true
cd "$WORKSPACE/assisted-test-infra"
export PATH="$WORKSPACE/venv/bin:$PATH"
{
    export -p
    printf 'export HOME=/root\n'
} > "$QE_SECRETS_DIR/root.env"
chmod 600 "$QE_SECRETS_DIR/root.env"
sudo -n chown -R root:root "$WORKSPACE"
status=0
sudo -n env ROOT_ENV="$QE_SECRETS_DIR/root.env" bash -c 'umask 022; set -a; . "$ROOT_ENV"; set +a; cd "$WORKSPACE/assisted-test-infra" && make test_parallel' || status=$?
sudo -n chown -R kni:kni "$WORKSPACE"
shopt -s nullglob
reports=(./reports/unittest_*.xml)
for report in "${reports[@]}"; do
    sudo -n cat "$report" > "$WORKSPACE/results/${report##*/}"
done
if [ "$status" -ne 0 ]; then
    touch "$WORKSPACE/results/failed"
fi
"$QE_PYTHON" "$WORKSPACE/results.py" check "$WORKSPACE" || status=1
exit "$status"
REMOTE
