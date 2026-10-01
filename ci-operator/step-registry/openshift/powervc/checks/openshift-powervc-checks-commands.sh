#!/bin/bash

# Exit on errors, unset variables, and failed pipelines.
set -o nounset
set -o errexit
set -o pipefail

# @TEST
# PowerVC helper release to download for this step.
readonly POWERVC_TOOL_VERSION="v2.4.10"

# Secrets directory mounted by the CI infrastructure.
export SECRETS_DIR="/var/run/powervc-ipi-cicd-secrets/powervc-creds"
readonly SECRETS_DIR

# Private HOME directory created by install_required_tools; it holds copies of
# the credentials and is removed on exit by cleanup_on_exit.
PRIVATE_HOME=""

#######################################
# Log an informational message with a timestamp.
# Arguments:
#   Message text.
#######################################
function log_info() {
	echo "[$(date +'%Y-%m-%d %H:%M:%S')] INFO: $*"
}

#######################################
# Log an error message with a timestamp.
# Arguments:
#   Message text.
#######################################
function log_error() {
	echo "[$(date +'%Y-%m-%d %H:%M:%S')] ERROR: $*" >&2
}

#######################################
# Log a warning message with a timestamp.
# Arguments:
#   Message text.
#######################################
function log_warning() {
	echo "[$(date +'%Y-%m-%d %H:%M:%S')] WARNING: $*" >&2
}

#######################################
# Print a visually distinct banner that separates the main phases of the step
# in the CI log.
# Arguments:
#   Section title.
#######################################
function log_section() {
	local line
	line="$(printf '=%.0s' {1..70})"
	echo ""
	echo "${line}"
	echo "== $*"
	echo "${line}"
}

#######################################
# Remove the private HOME directory (it holds copies of clouds.yaml and the SSH
# key) and log a final failure message when the script exits non-zero.
# Arguments:
#   Exit code.
# Globals:
#   PRIVATE_HOME – (in) directory to remove; ignored when empty.
#######################################
function cleanup_on_exit() {
	local rc="${1:-0}"

	if [[ -n "${PRIVATE_HOME}" && -d "${PRIVATE_HOME}" ]]; then
		rm -rf "${PRIVATE_HOME}"
	fi

	if [[ "${rc}" -eq 0 ]]; then
		return 0
	fi

	log_warning "PowerVC checks failed with exit code ${rc}"
}

# On exit, remove the private HOME directory. On any non-zero exit also log a
# warning; cleanup_on_exit suppresses the message for a clean (rc=0) exit so it
# only fires on genuine failures.
trap 'cleanup_on_exit $?' EXIT

#######################################
# Confirm that all environment variables required by the checks step are
# non-empty before any work begins.
#
# The function iterates over a list of required variable names and collects
# any that are unset or empty. If any are missing it logs the full list and
# exits immediately, preventing downstream functions from running with an
# incomplete configuration.
#
# Currently required variables:
#   CLOUD – name of the target OpenStack/PowerVC cloud passed to
#           PowerVC-Tool and current-servers.sh.
#
# Globals:
#   CLOUD – (in) must be non-empty; validated but not modified.
# Returns:
#   0 if all required variables are set; exits non-zero listing every missing
#   variable if any are absent.
#######################################
function validate_environment() {
	log_info "Validating environment variables..."

	local required_vars=(
		"CLOUD"
	)

	local missing_vars=()
	for var in "${required_vars[@]}"; do
		if [[ -z "${!var:-}" ]]; then
			missing_vars+=("${var}")
		fi
	done

	if [[ ${#missing_vars[@]} -gt 0 ]]; then
		log_error "Missing required environment variables: ${missing_vars[*]}"
		exit 1
	fi

	log_info "All required environment variables are set"
}

#######################################
# Retry a command a fixed number of times with a constant delay between
# attempts.
#
# The function logs every attempt, returns immediately on the first success,
# and emits a final error after the last failure.
#
# Arguments:
#   $1 - Maximum number of attempts.
#   $2 - Delay in seconds between attempts.
#   $3 - Description of the operation for log messages.
#   $@ - Command and arguments to execute after the first three parameters.
# Returns:
#   0 if the command succeeds within the allowed attempts.
#   1 if the command fails on every attempt.
#######################################
function retry_command() {
	local max_attempts="${1}"
	local delay="${2}"
	local description="${3}"
	shift 3
	local cmd=("$@")

	local attempt=1
	while (( attempt <= max_attempts )); do
		log_info "Attempt ${attempt}/${max_attempts}: ${description}"
		if "${cmd[@]}"; then
			log_info "Success: ${description}"
			return 0
		fi

		if (( attempt < max_attempts )); then
			log_warning "Failed, retrying in ${delay}s..."
			sleep "${delay}"
		fi
		((attempt++))
	done

	log_error "Failed after ${max_attempts} attempts: ${description}"
	return 1
}

#######################################
# Download a helper binary, optionally verify its SHA256 checksum, and mark it
# executable.
#
# When SHA verification is enabled (the default) the function downloads both the
# target file and its matching .sha256 file, verifies the checksum, and then
# removes the .sha256 file; the executable is left in place only when
# verification succeeds.  When disabled the SHA download and check are skipped
# entirely.
#
# Arguments:
#   $1 - Source URL.
#   $2 - Destination path for the downloaded file.
#   $3 - Human-readable description used in log messages.
#   $4 - (optional) Whether to download and verify the SHA256 checksum.
#        Must be exactly "true" or "false". Defaults to "true". Any other
#        value is treated as an error rather than silently skipping verification.
# Returns:
#   0 if the file is downloaded (and checksum verification passes when enabled).
#   1 if a download fails or checksum verification fails.
# Side Effects:
#   Writes the binary at the destination path and marks it executable.
#   The .sha256 file is a transient intermediary and is removed after
#   verification (success or failure).
#######################################
function download_tool_w_sha() {
	local url="${1}"
	local output="${2}"
	local description="${3}"
	local verify_sha="${4:-true}"
	local rc=0

	if [[ "${verify_sha}" != "true" && "${verify_sha}" != "false" ]]; then
		log_error "download_tool_w_sha: verify_sha must be 'true' or 'false', got '${verify_sha}'"
		return 1
	fi

	log_info "Downloading ${description} from ${url}"
	if ! retry_command 3 5 "Download ${description}" \
		curl --fail --location --silent \
			--show-error --connect-timeout 30 --max-time 120 \
			--output "${output}" "${url}"; then
		log_error "Could not download ${url}"
		return 1
	fi

	if [[ "${verify_sha}" == "true" ]]; then
		local sha_url="${url}.sha256"
		local sha_output="${output}.sha256"
		log_info "Downloading ${description} SHA256 from ${sha_url}"
		if ! retry_command 3 5 "Download ${description} SHA256" \
			curl --fail --location --silent \
				--show-error --connect-timeout 30 --max-time 120 \
				--output "${sha_output}" "${sha_url}"; then
			log_error "Could not download ${sha_url}"
			return 1
		fi

		pushd "$(dirname "${sha_output}")" > /dev/null || {
			log_error "Failed to change directory to $(dirname "${sha_output}")"
			return 1
		}
		if ! sha256sum --check "$(basename "${sha_output}")"; then
			log_error "sha256 sum failed verification"
			rm -f "${sha_output}" "${output}"
			popd > /dev/null || true
			return 1
		fi
		rm -f "${sha_output}"
		popd > /dev/null || rc=$?
	fi

	chmod +x "${output}"

	log_info "Successfully installed ${description}"

	return ${rc}
}

#######################################
# Make sure the current UID has an /etc/passwd entry.
#
# OpenShift runs the step pod under a random UID that has no passwd entry, and
# OpenSSH refuses to start in that case ("No user exists for uid N"), which
# would make every bastion SSH probe fail instantly. The CI images make
# /etc/passwd group-writable for exactly this purpose, so append an entry for
# the current UID, using HOME as its home directory.
#
# Globals:
#   HOME – (in) home directory recorded in the new passwd entry.
# Returns:
#   0 when the UID resolves to a user afterwards (or already did); 1 with a
#   warning when /etc/passwd is not writable and no entry exists.
#######################################
function ensure_passwd_entry() {
	if whoami &>/dev/null; then
		return 0
	fi

	if [[ ! -w /etc/passwd ]]; then
		log_warning "UID $(id -u) has no /etc/passwd entry and /etc/passwd is not writable; ssh will not work"
		return 1
	fi

	echo "default:x:$(id -u):0:default user:${HOME}:/sbin/nologin" >> /etc/passwd
	log_info "Added /etc/passwd entry for UID $(id -u)"
}

#######################################
# Download helper binaries, configure a private HOME directory, and install
# OpenStack credentials so subsequent steps can reach the PowerVC cloud.
#
# The function performs the following steps in order:
#   1. Verifies that clouds.yaml, ocp-ci-ca.pem, and bastion-ssh-privatekey exist in
#      SECRETS_DIR, before anything is downloaded, so a missing secret fails
#      the step immediately.
#   2. Changes to /tmp and creates a private, mode-0700 HOME directory under
#      /var/tmp/powervc-checks.XXXXXX so secrets written there are not world-
#      readable. The directory is removed on exit by cleanup_on_exit.
#      Adds an /etc/passwd entry for the random pod UID if it has none, which
#      OpenSSH requires in order to run.
#   3. Creates /tmp/bin and prepends it to PATH.
#   4. Detects the host architecture (x86_64 → amd64, ppc64le stays as-is)
#      and downloads the matching ocp-ipi-powervc binary together with
#      current-servers.sh and list-bastions.sh from the GitHub release at
#      POWERVC_TOOL_VERSION. Each download is retried up to 3 times with a
#      constant 5-second delay before the function exits non-zero.
#   5. Copies clouds.yaml (to both $HOME and $HOME/.config/openstack/),
#      ocp-ci-ca.pem, and bastion-ssh-privatekey from SECRETS_DIR, adds the missing
#      trailing newline to the SSH key so OpenSSH accepts it, then rewrites
#      any hardcoded /tmp/ocp-ci-ca.pem path in both clouds.yaml copies to the
#      real $HOME path.
#   6. Verifies that PowerVC-Tool, current-servers.sh, list-bastions.sh, jq,
#      openstack, and ssh are resolvable on PATH.
#
# Globals:
#   POWERVC_TOOL_VERSION – (in)  GitHub release tag used to build the download
#                                URL.
#   SECRETS_DIR          – (in)  directory containing clouds.yaml,
#                                ocp-ci-ca.pem, and bastion-ssh-privatekey mounted from
#                                the CI secret.
#   HOME                 – (out) overwritten with the newly created private
#                                temp directory.
#   PRIVATE_HOME         – (out) set to the private temp directory so it can be
#                                removed on exit.
#   PATH                 – (out) /tmp/bin prepended so downloaded tools are
#                                found first.
#   BASTION_RSA          – (out) exported path to the installed SSH private key,
#                                read by list-bastions.sh.
# Returns:
#   0 on success; exits non-zero if any download (after all retries), copy,
#   or tool-check fails.
#######################################
function install_required_tools() {
	log_info "Installing required tools..."

	# Fail fast: confirm every secret is present before downloading anything.
	local secret_file
	for secret_file in clouds.yaml ocp-ci-ca.pem bastion-ssh-privatekey; do
		if [[ ! -f "${SECRETS_DIR}/${secret_file}" ]]; then
			log_error "${secret_file} not found at ${SECRETS_DIR}/${secret_file}"
			exit 1
		fi
	done

	local tmp_bin_dir="/tmp/bin"

	cd /tmp || {
		log_error "Failed to change directory to /tmp"
		exit 1
	}

	# Make a private directory that is only readable by us.
	HOME="$(mktemp -d /var/tmp/powervc-checks.XXXXXX)"
	chmod 0700 "${HOME}"
	PRIVATE_HOME="${HOME}"
	# Non-fatal: ensure_passwd_entry already warns, and only the bastion SSH
	# probes depend on it.
	ensure_passwd_entry || true
	log_info "HOME is now ${HOME}"
	export HOME

	mkdir -p "${tmp_bin_dir}" || {
		log_error "Failed to create ${tmp_bin_dir} directory"
		exit 1
	}

	PATH="${tmp_bin_dir}:${PATH}"
	log_info "PATH is now ${PATH}"
	export PATH

	log_info "Installing PowerVC-Tool version ${POWERVC_TOOL_VERSION}"
	local machine
	machine=$(uname -m)
	case "${machine}" in
		x86_64)
			machine="amd64"
			;;
		ppc64le|amd64)
			;;
		*)
			log_error "Unsupported architecture: ${machine}"
			exit 1
			;;
	esac

	local tool_bin="ocp-ipi-powervc-linux-${machine}"
	local powervc_url="https://github.com/IBM/ocp-ipi-powervc/releases/download/${POWERVC_TOOL_VERSION}/${tool_bin}"
	if ! download_tool_w_sha "${powervc_url}" "${tmp_bin_dir}/${tool_bin}" "${tool_bin} ${POWERVC_TOOL_VERSION}"; then
		log_error "Could not download ${powervc_url}"
		exit 1
	fi
	mv "${tmp_bin_dir}/${tool_bin}" "${tmp_bin_dir}/PowerVC-Tool"

	local current_servers_url="https://github.com/IBM/ocp-ipi-powervc/releases/download/${POWERVC_TOOL_VERSION}/current-servers.sh"
	if ! download_tool_w_sha "${current_servers_url}" "${tmp_bin_dir}/current-servers.sh" "current-servers ${POWERVC_TOOL_VERSION}"; then
		log_error "Could not download ${current_servers_url}"
		exit 1
	fi

	local list_bastions_url="https://github.com/IBM/ocp-ipi-powervc/releases/download/${POWERVC_TOOL_VERSION}/list-bastions.sh"
	if ! download_tool_w_sha "${list_bastions_url}" "${tmp_bin_dir}/list-bastions.sh" "list-bastions ${POWERVC_TOOL_VERSION}"; then
		log_error "Could not download ${list_bastions_url}"
		exit 1
	fi

	# Install the OpenStack credentials.
	log_info "Setting up OpenStack credentials..."
	mkdir -p "${HOME}/.config/openstack/" || {
		log_error "Failed to create OpenStack config directory"
		exit 1
	}

	install -m 0600 "${SECRETS_DIR}/clouds.yaml" "${HOME}/.config/openstack/clouds.yaml" || {
		log_error "Failed to copy clouds.yaml to .config/openstack/"
		exit 1
	}

	install -m 0600 "${SECRETS_DIR}/clouds.yaml" "${HOME}/clouds.yaml" || {
		log_error "Failed to copy clouds.yaml to HOME"
		exit 1
	}

	install -m 0600 "${SECRETS_DIR}/ocp-ci-ca.pem" "${HOME}/ocp-ci-ca.pem" || {
		log_error "Failed to copy ocp-ci-ca.pem"
		exit 1
	}

	# Install the bastion SSH key where list-bastions.sh will find it.
	install -m 0600 "${SECRETS_DIR}/bastion-ssh-privatekey" "${HOME}/bastion-ssh-privatekey" || {
		log_error "Failed to copy bastion-ssh-privatekey"
		exit 1
	}
	# The secret's key has no trailing newline after the END line; OpenSSH
	# rejects such a key as "invalid format". Append one only if it is missing
	# (sed '$a\' is a no-op on a key that already ends in a newline).
	sed -i -e '$a\' "${HOME}/bastion-ssh-privatekey" || {
		log_error "Failed to normalize bastion-ssh-privatekey"
		exit 1
	}
	BASTION_RSA="${HOME}/bastion-ssh-privatekey"
	export BASTION_RSA

	# The secret's clouds.yaml hard-codes /tmp/ocp-ci-ca.pem as the CA path,
	# but the CA file is installed under HOME (set earlier in this function),
	# not /tmp. Rewrite both installed copies so the tools find the CA file at
	# its real location.
	sed -i -e "s|/tmp/ocp-ci-ca.pem|${HOME}/ocp-ci-ca.pem|" "${HOME}/clouds.yaml"
	sed -i -e "s|/tmp/ocp-ci-ca.pem|${HOME}/ocp-ci-ca.pem|" "${HOME}/.config/openstack/clouds.yaml"

	# Verify all required tools are available.
	log_info "Verifying installed tools..."
	local tools=("PowerVC-Tool" "current-servers.sh" "list-bastions.sh" "jq" "openstack" "ssh")
	for tool in "${tools[@]}"; do
		if ! command -v "${tool}" &>/dev/null; then
			log_error "Required tool '${tool}' is not available"
			exit 1
		fi
		log_info "✓ ${tool} is available at $(command -v "${tool}")"
	done

	log_info "All required tools installed successfully"
}

#######################################
# Query the OpenShift CI release-stream API and populate the global RELEASES
# array with every supported major.minor version.
#
# NOTE: RELEASES is not consumed by any later step yet (current-servers.sh does
# not take a releases argument). This function is intentionally kept for future
# use. Bash cannot export arrays, so RELEASES is left as a plain global rather
# than exported.
#
# When a consumer is added, pass RELEASES to it with one of these approaches
# (do NOT rely on `export RELEASES` — exporting an array is a silent no-op):
#
#   1. Pass as arguments (preferred when you control the callee). Element
#      boundaries are preserved exactly with no quoting/escaping issues:
#        current-servers.sh -c "${CLOUD}" --releases "${RELEASES[@]}"
#      The callee then reads them from "$@".
#
#   2. Export a delimited scalar and re-split in the child (when the interface
#      must be an env var). Safe here because elements are simple major.minor
#      strings that never contain the delimiter:
#        # parent:
#        IFS=',' RELEASES_CSV="${RELEASES[*]}"; export RELEASES_CSV
#        # child:
#        IFS=',' read -r -a RELEASES <<< "${RELEASES_CSV}"
#
#   (For passing the list to a separate CI step rather than a child process,
#   write it to "${SHARED_DIR}" instead, per this repo's conventions.)
#
# The function:
#   1. Fetches all release-stream tags from the ppc64le CI endpoint.
#   2. Extracts the major.minor prefix (e.g. "4.21") from each tag name.
#   3. Deduplicates the resulting list.
#   4. Filters out versions older than 4.21.
#   5. Sorts the remaining versions numerically (so 4.9 < 4.10).
#
# Globals:
#   RELEASES  – (out) indexed array of "major.minor" version strings.
# Returns:
#   0 on success; inherits any curl/jq non-zero exit on failure.
#######################################
function find_openshift_releases() {
	log_info "Finding OpenShift releases"

	# Capture jq output into a bash array using read -a to avoid word-splitting
	# issues with glob characters that RELEASES=($(…)) is susceptible to.
	# Note: The first PowerVC supported release is 4.21.
	IFS=$'\n' read -r -d '' -a RELEASES < <(
		curl --silent --connect-timeout 30 --max-time 120 \
			https://ppc64le.ocp.releases.ci.openshift.org/api/v1/releasestreams/all | \
		jq -r '
	   # 1. Flatten: collect all tag name strings from every stream into one array
	   [.[] | .[]?]

	   # 2. Extract major.minor: use regex to capture only the "x.y" prefix from each tag
	   | map(capture("^(?<v>[0-9]+\\.[0-9]+)") | .v)

	   # 3. Deduplicate: remove repeated "x.y" values
	   | unique

	   # 4. Filter: keep only versions >= 4.21
	   #    - split "4.21" into ["4","21"], convert to [4,21]
	   #    - keep if major > 4, or major == 4 and minor >= 21
	   | map(select(
	       split(".") | map(tonumber)
	       | .[0] > 4 or (.[0] == 4 and .[1] >= 21)
	     ))

	   # 5. Sort numerically: split and convert to numbers so 4.9 < 4.10
	   | sort_by(split(".") | map(tonumber))

	   # 6. Unwraps the array so each version prints on its own line
	   | .[]
	 '
	) || true

	if (( ${#RELEASES[@]} == 0 )); then
		log_error "Could not find any releases"
		return 1
	fi

	log_info "Found ${#RELEASES[@]} releases"
	log_info "First: ${RELEASES[0]}, Last: ${RELEASES[-1]}"
}

#######################################
# Run the PowerVC server inventory check against the target cloud.
#
# Invokes current-servers.sh for CLOUD with -s so that standalone and bastion
# VMs are included in the output alongside cluster nodes, giving CI logs a
# complete picture of the cloud's server state.
#
# Globals:
#   CLOUD – (in) name of the target cloud passed to current-servers.sh.
# Returns:
#   0 on success; inherits current-servers.sh's non-zero exit on failure.
#######################################
function check_current_servers() {
	current-servers.sh -c "${CLOUD}" -s
}

#######################################
# List the bastion (standalone) VMs on the target cloud.
#
# Invokes list-bastions.sh with --cloud so the script does not prompt
# interactively and --bastionRSA so bastion liveness is probed. The key file
# must be present before the script runs; the function exits otherwise.
#
# list-bastions.sh logs a warning and drops each bastion that fails its SSH
# probe or has no IP address, and still exits 0 (even when no bastion
# responds). The function therefore captures the helper's output and:
#   - fails if it reports any excluded, unreachable, or IP-less bastion, so the
#     job cannot pass with a dead bastion;
#   - also fails if the output contains none of the helper's known terminal
#     messages, so a changed message format in a newer helper version cannot
#     make the check pass silently. Review these patterns whenever
#     POWERVC_TOOL_VERSION is bumped.
#
# Globals:
#   CLOUD       – (in) name of the target cloud passed to list-bastions.sh.
#   BASTION_RSA – (in) path to the SSH private key; set by
#                      install_required_tools.
# Returns:
#   0 if list-bastions.sh succeeds and every bastion responded (or there are
#   no servers or bastions to check); exits non-zero if BASTION_RSA is unset or
#   the file is missing; returns non-zero if list-bastions.sh fails, reports an
#   unreachable or IP-less bastion, or prints output that is not recognized.
#######################################
function check_bastions() {
	if [[ -z "${BASTION_RSA:-}" || ! -f "${BASTION_RSA}" ]]; then
		log_error "BASTION_RSA is not set or the key file does not exist: ${BASTION_RSA:-<unset>}"
		exit 1
	fi

	local output_file
	output_file="$(mktemp)"

	local rc=0
	list-bastions.sh --cloud "${CLOUD}" --bastionRSA "${BASTION_RSA}" 2>&1 | tee "${output_file}" || rc=$?

	if (( rc != 0 )); then
		log_error "list-bastions.sh failed with exit code ${rc}"
		rm -f "${output_file}"
		return "${rc}"
	fi

	if grep -q -E 'did not respond|No reachable bastion VMs found|Skipping .*: no IP address' "${output_file}"; then
		log_error "One or more bastions did not respond to the SSH liveness probe or have no IP address"
		rm -f "${output_file}"
		return 1
	fi

	# Require a known terminal message: bastions were all verified, or there was
	# nothing to check.
	if ! grep -q -E 'reachable bastion VM\(s\) after liveness check|No servers found|No bastion VMs found' "${output_file}"; then
		log_error "Unrecognized list-bastions.sh output; cannot confirm that all bastions are alive (helper ${POWERVC_TOOL_VERSION})"
		rm -f "${output_file}"
		return 1
	fi

	rm -f "${output_file}"
}

#######################################
# Entry point for the PowerVC checks step.
#
# Orchestrates the full check sequence in order:
#   1. Verifies the SECRETS_DIR constant (set at module load) exists on disk;
#      exits if it is absent.
#   2. Calls validate_environment to confirm required variables are set.
#   3. Calls install_required_tools to download helper binaries and configure
#      OpenStack credentials.
#   4. Calls find_openshift_releases to populate RELEASES (non-fatal: a release
#      API outage will not prevent the server inventory from running).
#   5. Calls check_current_servers to list the servers currently running on the
#      target cloud.
#   6. Calls check_bastions to list the bastion VMs on the target cloud.
#
# Globals:
#   SECRETS_DIR – (in) top-level readonly constant set at module load;
#                      validated in main() and read by install_required_tools.
#   CLOUD       – (in) validated by validate_environment.
# Returns:
#   0 on success; non-zero (and logs an error) if any step fails.
#######################################
function main() {
	log_info "=== PowerVC Checks Script Started ==="

	# Verify the secrets directory set at the top of the script is present.
	if [[ ! -d "${SECRETS_DIR}" ]]; then
		log_error "Secrets directory does not exist: ${SECRETS_DIR}"
		exit 1
	fi

	# Validate required inputs.
	validate_environment

	# Download helper binaries.
	install_required_tools

	# Determine the OpenShift PowerVC supported releases.
	# Non-fatal: RELEASES has no consumer yet, so a release-API outage must not
	# block the server inventory check.
	find_openshift_releases || log_warning "Could not determine OpenShift releases; continuing"

	log_section "Check: Current servers"

	# Execute the server inventory check.
	check_current_servers

	log_section "Check: Bastions"

	# Execute the bastion listing.
	check_bastions

	log_info "=== PowerVC Checks Script Completed ==="
}

main
