#!/usr/bin/env bash

set -Eeuo pipefail

# Expose credentials for the openstack client
export OS_CLIENT_CONFIG_FILE="${SHARED_DIR}/clouds.yaml"

if [[ -z "$OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE" ]]; then
  echo "OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE is an empty string, exiting"
  exit 1
fi
echo "Installing from release ${OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}"
export OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE

export OPENSTACK_EXTERNAL_NETWORK="${OPENSTACK_EXTERNAL_NETWORK:-$(<"${SHARED_DIR}/OPENSTACK_EXTERNAL_NETWORK")}"

if test -f "${SHARED_DIR}/proxy-conf.sh"
then
	# shellcheck disable=SC1090
	source "${SHARED_DIR}/proxy-conf.sh"
fi

# This ref cannot source a sibling ref's commands: keep the watcher in this command file.
function openstack_job_lookup_register() {
  local metadata="$1/metadata.json" attempted_file="$2" max_attempts="$3"
  local cluster_id job_type username password url body status attempt
  if [[ ! -f "$metadata" ]] ||
     ! cluster_id="$(jq -ser 'if length == 1 and (.[0] | type) == "object" then .[0].infraID | select(type == "string" and length > 0) else empty end' "$metadata" 2>/dev/null)"; then
    return 0
  fi
  job_type="$(jq -er '.type | select(type == "string")' <<< "${JOB_SPEC:-}" 2>/dev/null)" || {
    echo 'OpenStack job lookup: invalid JOB_SPEC' >&2
    return 0
  }
  case "$job_type" in periodic|presubmit|postsubmit|batch) ;; *)
    echo 'OpenStack job lookup: unsupported job type' >&2; return 0;; esac
  username="$(<"${CLUSTER_PROFILE_DIR}/prow-job-lookup-username")"
  password="$(<"${CLUSTER_PROFILE_DIR}/prow-job-lookup-password")"
  url="$(<"${CLUSTER_PROFILE_DIR}/prow-job-lookup-url")"
  if [[ -z "$username" || -z "$password" || -z "$url" || "$username" == *:* ||
        "$username" =~ [[:cntrl:]] || "$password" =~ [[:cntrl:]] ]]; then
    echo 'OpenStack job lookup: invalid credentials' >&2
    return 0
  fi
  body="$(jq -n --arg cluster "$cluster_id" --arg prow "${PROW_JOB_ID:-}" \
    --arg name "${JOB_NAME:-}" --arg build "${BUILD_ID:-}" --arg kind "$job_type" \
    '{openshift_cluster_id:$cluster,prow_job_id:$prow,job_name:$name,build_id:$build,job_type:$kind}')" || return 0
  printf 1 > "$attempted_file"
  for ((attempt = 1; attempt <= max_attempts; attempt++)); do
    # Curl's stderr and response body may contain credentials, URL, or payload.
    status="$(curl --silent --proto '=https' --basic --user "$username:$password" \
      --connect-timeout 5 --max-time 15 --output /dev/null --write-out '%{http_code}' \
      --header 'Content-Type: application/json' --data-binary "$body" "$url" 2>/dev/null)" || status=000
    [[ "$status" =~ ^[0-9]{3}$ ]] || status=000
    if [[ "$status" =~ ^2[0-9][0-9]$ ]]; then
      echo "OpenStack job lookup: registered (HTTP $status, attempt $attempt)"
      return 0
    fi
    if [[ "$status" != 000 && "$status" != 429 && ! "$status" =~ ^5[0-9][0-9]$ ]]; then
      echo "OpenStack job lookup: registration rejected (HTTP $status, attempt $attempt)" >&2
      return 0
    fi
    echo "OpenStack job lookup: transient failure (HTTP $status, attempt $attempt/$max_attempts)" >&2
    if (( attempt < max_attempts )); then sleep "$attempt"; fi
  done
  echo "OpenStack job lookup: registration failed after $max_attempts attempts" >&2
}

function openstack_job_lookup_watch() {
  local metadata="$1/metadata.json" cluster_id
  trap 'exit 0' TERM
  while true; do
    if [[ -f "$metadata" ]] && cluster_id="$(jq -ser 'if length == 1 and (.[0] | type) == "object" then .[0].infraID | select(type == "string" and length > 0) else empty end' "$metadata" 2>/dev/null)"; then
      break
    fi
    sleep 2
  done
  openstack_job_lookup_register "$1" "$2" 4
}

function start_openstack_job_lookup() {
  [[ -s "${CLUSTER_PROFILE_DIR}/prow-job-lookup-username" &&
     -s "${CLUSTER_PROFILE_DIR}/prow-job-lookup-password" &&
     -s "${CLUSTER_PROFILE_DIR}/prow-job-lookup-url" ]] || return 0
  openstack_job_lookup_dir="$1"
  openstack_job_lookup_attempted="$(mktemp)" || return 0
  openstack_job_lookup_watch "$1" "$openstack_job_lookup_attempted" &
  openstack_job_lookup_pid=$!
}

function stop_openstack_job_lookup() {
  if [[ -n "${openstack_job_lookup_pid:-}" ]]; then
    kill "$openstack_job_lookup_pid" 2>/dev/null || true
    wait "$openstack_job_lookup_pid" 2>/dev/null || true
    unset openstack_job_lookup_pid
    # If the watcher was still asleep, check once before the installer exits.
    # One 15s request fits the 20s EXIT cleanup budget; never repeat a request
    # that the watcher has already started, even if its result was a failure.
    if [[ ! -s "$openstack_job_lookup_attempted" ]]; then
      openstack_job_lookup_register "$openstack_job_lookup_dir" "$openstack_job_lookup_attempted" 1 || true
    fi
    rm -f "$openstack_job_lookup_attempted"
    unset openstack_job_lookup_attempted openstack_job_lookup_dir
  fi
}

function populate_artifact_dir() {
	set +e
	echo "Copying log bundle..."
	cp log-bundle-*.tar.gz "${ARTIFACT_DIR}/" 2>/dev/null
	echo "Removing REDACTED info from log..."
	sed '
		s/password: .*/password: REDACTED/;
		s/X-Auth-Token.*/X-Auth-Token REDACTED/;
		s/UserData:.*,/UserData: REDACTED,/;
		' ".openshift_install.log" > "${ARTIFACT_DIR}/.openshift_install.log"

	cp inventory.yaml "${ARTIFACT_DIR}/inventory.yaml"

	# Make install-config.yaml available for debugging purposes
	openshift-install create install-config
	python - 'install-config.yaml' <<-EOF > "${ARTIFACT_DIR}/install-config.yaml"
		import yaml;
		import sys
		data = yaml.safe_load(open(sys.argv[1]))
		data["pullSecret"] = "redacted"
		if "proxy" in data:
		    data["proxy"] = "redacted"
		print(yaml.dump(data))
		EOF
}

function prepare_next_steps() {
	local installer_status=$?
	stop_openstack_job_lookup
	#Save exit code for must-gather to generate junit
	echo "$installer_status" > "${SHARED_DIR}/install-status.txt"
	set +e
	#Signal termination to approve_csrs in case it started
	touch 'install-complete'
	date +%s > "${SHARED_DIR}/TEST_TIME_INSTALL_END"
	date "+%F %X" > "${SHARED_DIR}/CLUSTER_INSTALL_END_TIME"
	echo "Setup phase finished, prepare env for next steps"
	populate_artifact_dir
	echo "Copying required artifacts to shared dir"
	#Copy the auth artifacts to shared dir for the next steps
	cp -t "${SHARED_DIR}" \
		"auth/kubeconfig" \
		"auth/kubeadmin-password" \
		"metadata.json"
}

cd "$(mktemp -d)"

trap 'prepare_next_steps' EXIT
trap 'exit 143' TERM
start_openstack_job_lookup "$PWD"

# Expose the UPI playbooks to the script
cp /var/lib/openshift-install/upi/*.yaml .

# Expose configuration files to the script
cp -t . \
	"${SHARED_DIR}/install-config.yaml" \
	"${SHARED_DIR}/inventory.yaml"

# Extract OS_CACERT from clouds.yaml because that's how the UPI script expects it.
OS_CACERT="$(yq -r ".clouds.${OS_CLOUD}.cacert" "$OS_CLIENT_CONFIG_FILE")"
if [ -n "$OS_CACERT" ] && [ "$OS_CACERT" != "null" ]; then
	export OS_CACERT
else
	unset OS_CACERT
fi

# The cluster name is used to give a unique name to the RHCOS image in Glance
CLUSTER_NAME="$(yq -r '.metadata.name' "${SHARED_DIR}/install-config.yaml")"
export CLUSTER_NAME

# move private key to ~/.ssh/ so that installer can use it to gather logs on
# bootstrap failure
mkdir -p ~/.ssh
cp "${CLUSTER_PROFILE_DIR}/ssh-privatekey" ~/.ssh/

date +%s > "${SHARED_DIR}/TEST_TIME_INSTALL_START"

mkdir manifests

# Collect the additional manifests prepared in previous steps
while IFS= read -r -d '' item; do
	manifest="$( basename "${item}" )"
	cp "${item}" "manifests/${manifest##manifest_}"
done <   <( find "${SHARED_DIR}" \( -name "manifest_*.yml" -o -name "manifest_*.yaml" \) -print0)


# UPI_DOCS is the Markdown documentation for UPI. We read it and copy its scripts to UPI_SCRIPT
UPI_DOCS='/var/lib/openshift-install/docs/install_upi.md'
UPI_SCRIPT="${ARTIFACT_DIR}/upi-install.sh"

sed '
	# Add a bash shebang and appropriate flags at the beginning of the target script
	1i #!/usr/bin/env bash
	1i set -Eeuo pipefail
	1i

	# Only pick up labelled lines from the documentation file
	1,/e2e-openstack-upi: INCLUDE START/d
	/e2e-openstack-upi: INCLUDE END/,/e2e-openstack-upi: INCLUDE START/d
	/e2e-openstack-upi: INCLUDE END/,$d

	# shell commands can be used directly (minus the leading PS1)
	/^```sh/,/^```/ {
		/^```sh/d
		s/^$ //
		/^```/c
	}

	# python scripts are passed as heredocs to the python interpreter
	/^```python/,/^```/ {
		/^```python/cpython <<EOF
		/^```/cEOF\n
	}

	# when the markdown triple-backtick-tag ends in ".json", interpret it as
	# a path where to put that JSON file
	/^```.*\.json$/,/^```/ {
		s/^```\(.*\.json\)$/cat <<EOF > "\1"/
		/^```/cEOF\n
	}
	' "$UPI_DOCS" > "$UPI_SCRIPT"


if ! whoami &> /dev/null; then
	if [[ -w /etc/passwd ]]; then
		echo "${USER_NAME:-default}:x:$(id -u):0:${USER_NAME:-default} user:${HOME}:/sbin/nologin" >> /etc/passwd
	fi
fi

date "+%F %X" > "${SHARED_DIR}/CLUSTER_INSTALL_START_TIME"
${SHELL} "$UPI_SCRIPT"

approve_csrs() {
	export KUBECONFIG="$PWD/auth/kubeconfig"
	while [[ ! -f 'install-complete' ]]; do
		oc get csr -o jsonpath='{.items[*].metadata.name}' | xargs --no-run-if-empty oc adm certificate approve || true
		sleep 15
	done
}

approve_csrs &
openshift-install wait-for install-complete 2>&1 | grep --line-buffered -v 'password\|X-Auth-Token\|UserData:'

# Save console URL in `console.url` file so that ci-chat-bot could report success
echo "https://$(env KUBECONFIG=${PWD}/auth/kubeconfig oc -n openshift-console get routes console -o=jsonpath='{.spec.host}')" > "${SHARED_DIR}/console.url"

if [[ -e "netid.json" ]]; then
    cp netid.json "${SHARED_DIR}/"
fi
