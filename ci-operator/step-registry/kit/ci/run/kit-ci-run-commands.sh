#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# Run kit-ci (https://github.com/openshift-eng/kit-ci) on the host the
# preceding steps exported in ${SHARED_DIR}, against the release image of
# the ci-operator run. kit-ci is downloaded on that host from its GitHub
# release and its sha256 is verified; no privileges are needed there.
# The pull secret (the CI registry credentials mounted by this step,
# merged with the cluster_profile pull secret) is pushed to the host
# with mode 0600 and removed at the end. What kit-ci does with all this
# is kit-ci's business: this step only drives it.

SSHOPTS=(-o 'ConnectTimeout=10'
  -o 'ConnectionAttempts=3'
  -o 'StrictHostKeyChecking=no'
  -o 'UserKnownHostsFile=/dev/null'
  -o 'ServerAliveInterval=90'
  -o LogLevel=ERROR
  -i "${CLUSTER_PROFILE_DIR}/ssh-privatekey")

host_address="$(cat "${SHARED_DIR}/public_address")"
ssh_user="$(cat "${SHARED_DIR}/ssh_user")"

pull_secret_upload_started=false
pull_secret_pushed=false
local_pull_secret=""

function cleanup() {
  local status=$?

  trap - EXIT TERM
  set +o errexit
  if [[ -n "${local_pull_secret}" ]]; then
    rm -f -- "${local_pull_secret}"
  fi
  # Cleaning up as soon as the upload starts: a transfer that fails half
  # way can leave a partial file on the host.
  if [[ "${pull_secret_upload_started}" == true ]]; then
    ssh "${SSHOPTS[@]}" "${ssh_user}@${host_address}" \
      "rm -f \${HOME}/.kit-ci-pull-secret" >/dev/null 2>&1
  fi
  # Collect the kit-ci outputs whatever the step result is; the remote
  # script archives them at a known path through its own EXIT trap, so
  # they are there however far the flow got.
  if ssh "${SSHOPTS[@]}" "${ssh_user}@${host_address}" \
    "test -f \${HOME}/kit-ci-outputs.tar.gz" >/dev/null 2>&1; then
    mkdir -p "${ARTIFACT_DIR}/kit-ci"
    ssh "${SSHOPTS[@]}" "${ssh_user}@${host_address}" \
      "cat \${HOME}/kit-ci-outputs.tar.gz" \
      | tar -xzf - -C "${ARTIFACT_DIR}/kit-ci"
    # The jUnit reports go where the CI tooling looks for them.
    if [[ -d "${ARTIFACT_DIR}/kit-ci/junit" ]]; then
      mkdir -p "${ARTIFACT_DIR}/junit"
      cp -a "${ARTIFACT_DIR}/kit-ci/junit/." "${ARTIFACT_DIR}/junit/"
      rm -rf "${ARTIFACT_DIR}/kit-ci/junit"
    fi
  fi
  if [[ "${status}" -ne 0 ]]; then
    ssh "${SSHOPTS[@]}" "${ssh_user}@${host_address}" \
      "journalctl --user --no-pager -o short-precise | gzip -c" \
      > "${ARTIFACT_DIR}/kit-user-journal.log.gz" 2>/dev/null
    ssh "${SSHOPTS[@]}" "${ssh_user}@${host_address}" \
      "if test -f \${HOME}/.local/share/openshift-kit/daemon.log; then cat \${HOME}/.local/share/openshift-kit/daemon.log; else echo 'kit daemon.log not found'; fi" \
      > "${ARTIFACT_DIR}/kit-daemon.log" 2>/dev/null
    ssh "${SSHOPTS[@]}" "${ssh_user}@${host_address}" \
      "podman ps -a; systemctl --user status podman.socket --no-pager" \
      > "${ARTIFACT_DIR}/kit-host-diagnostics.txt" 2>&1
    ssh "${SSHOPTS[@]}" "${ssh_user}@${host_address}" bash -s \
      > "${ARTIFACT_DIR}/kit-controllers.log" 2>&1 <<'GATHER'
# The kit controllers run as Podman containers labelled kit.role=controller;
# the cluster they reconcile is identified by the kit.cluster label.
set -o nounset
controllers="$(podman ps -a --filter label=kit.role=controller --format '{{.Names}}')"
if [[ -z "${controllers}" ]]; then
  echo "No kit controller containers found"
  exit 0
fi
while read -r container; do
  cluster="$(podman inspect --format '{{index .Config.Labels "kit.cluster"}}' "${container}" 2>/dev/null || true)"
  echo ""
  echo "=== ${container} (kit.cluster: ${cluster:-unknown}) ==="
  podman logs "${container}" 2>&1
done <<< "${controllers}"
GATHER
  fi
  exit "${status}"
}

function terminate() {
  # Exit through the EXIT trap so diagnostics are still collected.
  exit 143
}

trap cleanup EXIT
trap terminate TERM

mkdir -p "${ARTIFACT_DIR}"

for command in jq ssh tar; do
  if ! command -v "${command}" >/dev/null 2>&1; then
    echo "Required command ${command} is unavailable in the test step image." >&2
    exit 1
  fi
done

# Ensure our UID, which is randomly generated, is in /etc/passwd. This is
# required to be able to SSH.
if ! whoami &> /dev/null; then
  if [[ -w /etc/passwd ]]; then
    echo "${USER_NAME:-default}:x:$(id -u):0:${USER_NAME:-default} user:${HOME}:/sbin/nologin" >> /etc/passwd
  else
    echo "/etc/passwd is not writable and the current UID has no passwd entry." >&2
    exit 1
  fi
fi

if [[ -z "${RELEASE_IMAGE_LATEST:-}" ]]; then
  echo "RELEASE_IMAGE_LATEST is not set: the test needs a ci-operator run whose config defines a 'latest' release." >&2
  exit 1
fi

# Read the step configuration once. ci-operator provides the defaults of
# the step reference; the fallbacks only keep the script usable outside
# a run.
kit_ci_version="${KIT_CI_VERSION:-}"
kit_ci_sha256="${KIT_CI_SHA256:-}"
kit_ci_components="${KIT_CI_COMPONENTS:-}"
kit_ci_suites="${KIT_CI_SUITES:-}"
kit_ci_feature_set="${KIT_CI_FEATURE_SET:-}"
kit_ci_parallel_groups="${KIT_CI_PARALLEL_GROUPS:-}"
kit_ci_parallel_tests="${KIT_CI_PARALLEL_TESTS:-}"

# The values are sent to the host as shell assignments quoted with
# printf %q and used there as plain arguments, so they are not checked
# here: kit-ci, the download and the checksum report what is wrong.

# Build the pull secret kit-ci reads the payload registries with and push
# it to the host. RELEASE_IMAGE_LATEST points at the payload imported
# into the job namespace of the build farm registry, which only the CI
# registry credentials mounted by this step can pull; the cluster_profile
# pull secret is merged in to keep the credentials of the public
# registries for the images the payload references. umask 077 makes the
# file on the host readable only by the host user from creation, also
# protecting partial transfers, and the EXIT trap removes both copies.
ci_pull_secret="/var/run/registry-pull-credentials/.dockerconfigjson"
pull_secret_sources=()
if [[ -s "${ci_pull_secret}" ]]; then
  pull_secret_sources+=("${ci_pull_secret}")
fi
if [[ -s "${CLUSTER_PROFILE_DIR}/pull-secret" ]]; then
  pull_secret_sources+=("${CLUSTER_PROFILE_DIR}/pull-secret")
fi

if (( ${#pull_secret_sources[@]} > 0 )); then
  local_pull_secret=$(mktemp /tmp/kit-ci-run-pull-secret.XXXXXX)
  if (( ${#pull_secret_sources[@]} == 1 )); then
    cat "${pull_secret_sources[0]}" > "${local_pull_secret}"
  else
    jq -s '{auths: (.[0].auths + .[1].auths)}' \
      "${pull_secret_sources[0]}" "${pull_secret_sources[1]}" > "${local_pull_secret}"
  fi
  pull_secret_upload_started=true
  ssh "${SSHOPTS[@]}" "${ssh_user}@${host_address}" \
    "umask 077 && cat > \${HOME}/.kit-ci-pull-secret" \
    < "${local_pull_secret}"
  pull_secret_pushed=true
fi

# The remote script, a literal: the settings it works with are sent in
# front of it as named, quoted assignments (see the end of this file).
IFS= read -r -d '' remote_script <<'EOF' || true
set -o nounset
set -o errexit
set -o pipefail

read -r -a kit_ci_components <<< "${KIT_CI_COMPONENTS}"
read -r -a kit_ci_suites <<< "${KIT_CI_SUITES}"
kit_ci_version="${KIT_CI_VERSION}"
kit_ci_sha256="${KIT_CI_SHA256}"
kit_ci_release_image="${RELEASE_IMAGE}"
kit_ci_feature_set="${KIT_CI_FEATURE_SET}"
kit_ci_parallel_groups="${KIT_CI_PARALLEL_GROUPS}"
kit_ci_parallel_tests="${KIT_CI_PARALLEL_TESTS}"

kit_ci_repo="openshift-eng/kit-ci"
kit_ci_outputs="${HOME}/kit-ci-outputs.tar.gz"

# The kit-ci outputs are archived through the EXIT trap, so the step can
# collect them however far the flow got.
kit_ci_workdir="$(mktemp -d "${HOME}/kit-ci-run.XXXXXXXX")"

function finish() {
  trap - EXIT TERM
  set +o errexit
  tar -C "${kit_ci_workdir}" -czf "${kit_ci_outputs}" .
  rm -rf -- "${kit_ci_workdir}"
}

function terminate() {
  exit 143
}

trap finish EXIT
trap terminate TERM

log() {
  echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $*"
}

# The host can be x86_64 or arm64; the release asset follows the machine
# it runs on.
case "$(uname -m)" in
  x86_64) kit_ci_arch="amd64" ;;
  aarch64) kit_ci_arch="arm64" ;;
  *)
    log "ERROR: unsupported host architecture $(uname -m) for the kit-ci release assets"
    exit 1
    ;;
esac
kit_ci_asset="kit-ci-linux-${kit_ci_arch}"

log "Installing kit-ci ${kit_ci_version} (${kit_ci_arch})"
kit_ci_tmp="$(mktemp /tmp/kit-ci.XXXXXX)"
if [[ -z "${kit_ci_sha256}" ]]; then
  release_json="$(curl -fsSL --retry 5 --retry-delay 5 \
    "https://api.github.com/repos/${kit_ci_repo}/releases/tags/${kit_ci_version}")"
  kit_ci_url="$(printf '%s' "${release_json}" | jq -r --arg asset "${kit_ci_asset}" \
    '.assets[] | select(.name == $asset) | .browser_download_url')"
  kit_ci_sha256="$(printf '%s' "${release_json}" | jq -r --arg asset "${kit_ci_asset}" \
    '.assets[] | select(.name == $asset) | (.digest // "") | sub("^sha256:"; "")')"
  if [[ -z "${kit_ci_url}" || "${kit_ci_url}" == "null" ]] || [[ -z "${kit_ci_sha256}" ]]; then
    log "ERROR: the kit-ci release ${kit_ci_version} does not publish ${kit_ci_asset} with a sha256 digest"
    exit 1
  fi
else
  kit_ci_url="https://github.com/${kit_ci_repo}/releases/download/${kit_ci_version}/${kit_ci_asset}"
fi
curl -fsSL --retry 5 --retry-delay 5 -o "${kit_ci_tmp}" "${kit_ci_url}"
printf '%s  %s\n' "${kit_ci_sha256}" "${kit_ci_tmp}" | sha256sum --check
kit_ci_bin="${HOME}/.local/bin/kit-ci"
mkdir -p "$(dirname "${kit_ci_bin}")"
install -m 0755 "${kit_ci_tmp}" "${kit_ci_bin}"
rm -f -- "${kit_ci_tmp}"
"${kit_ci_bin}" version

# Everything kit-ci needs comes from the command line: it reads a
# kit-ci.yaml from the working directory when there is one, so run from
# the empty work directory instead of an ambient one.
cd "${kit_ci_workdir}"

kit_ci_args=(--release "${kit_ci_release_image}")
for component in "${kit_ci_components[@]}"; do
  kit_ci_args+=(--component "${component}")
done
if [[ "${PULL_SECRET_PUSHED}" == true ]]; then
  kit_ci_args+=(--pull-secret "${HOME}/.kit-ci-pull-secret")
fi

log "Running the suites: ${kit_ci_suites[*]}"
kit_ci_run_args=(run "${kit_ci_args[@]}"
  --artifacts "${kit_ci_workdir}/kit-ci-run"
  --junit-dir "${kit_ci_workdir}/junit")
if [[ -n "${kit_ci_parallel_groups}" ]]; then
  kit_ci_run_args+=(--parallel-groups "${kit_ci_parallel_groups}")
fi
if [[ -n "${kit_ci_parallel_tests}" ]]; then
  kit_ci_run_args+=(--parallel-tests "${kit_ci_parallel_tests}")
fi
if [[ -n "${kit_ci_feature_set}" ]]; then
  kit_ci_run_args+=(--feature-set "${kit_ci_feature_set}")
fi
kit_ci_run_args+=("${kit_ci_suites[@]}")
run_status=0
"${kit_ci_bin}" "${kit_ci_run_args[@]}" || run_status=$?
if [[ "${run_status}" -ne 0 ]]; then
  log "ERROR: kit-ci run failed (exit ${run_status})"
  exit "${run_status}"
fi

log "kit-ci flow completed"
EOF

# Send the settings as named assignments, quoted with %q, in front of the
# script. An empty value is just an empty variable.
{
  printf 'KIT_CI_VERSION=%q\n' "${kit_ci_version}"
  printf 'KIT_CI_SHA256=%q\n' "${kit_ci_sha256}"
  printf 'KIT_CI_COMPONENTS=%q\n' "${kit_ci_components}"
  printf 'KIT_CI_SUITES=%q\n' "${kit_ci_suites}"
  printf 'KIT_CI_FEATURE_SET=%q\n' "${kit_ci_feature_set}"
  printf 'KIT_CI_PARALLEL_GROUPS=%q\n' "${kit_ci_parallel_groups}"
  printf 'KIT_CI_PARALLEL_TESTS=%q\n' "${kit_ci_parallel_tests}"
  printf 'RELEASE_IMAGE=%q\n' "${RELEASE_IMAGE_LATEST}"
  printf 'PULL_SECRET_PUSHED=%q\n' "${pull_secret_pushed}"
  printf '%s\n' "${remote_script}"
} | ssh "${SSHOPTS[@]}" "${ssh_user}@${host_address}" "bash -s"
