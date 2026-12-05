#!/bin/bash
set -xeuo pipefail

# shellcheck disable=SC1091
source "${SHARED_DIR}/ci-functions.sh"
ci_script_prologue
trap_subprocesses_on_term

# Write the opt-in, read-only RHEL EUS diagnostics script (see the
# MICROSHIFT_EUS_DIAGNOSTICS variable documentation in the step reference).
write_eus_diag_script() {
cat <<'EOF_EUS_DIAG' > "$1"
#!/bin/bash
#
# Read-only RHEL EUS DNF/RPM diagnostics for MicroShift ISO builds.
# - Never installs, removes or updates packages and never changes the
#   repository or subscription configuration. The EUS repositories and the
#   release version are only selected on the command line of the probes.
# - Only allowlisted fields are reported: repository IDs, package versions,
#   counts and outcome codes. Raw tool output is kept in a private temporary
#   directory, which is deleted on exit.
# - Always exits 0 so that diagnostics never override the job status.
# - Every dnf, rpm and sudo call is time-bounded (about 12 minutes per run
#   at most).
# - As with any dnf run, the subscription-manager plugin may refresh the
#   managed repository file and dnf writes its log files; configure-vm.sh
#   runs dnf right before and after, with the same effect.
set -uo pipefail
set +x

CHECKPOINT="${1:-unknown}"
RELEASEVER="${2:-}"
OUTDIR="${EUS_DIAG_OUTDIR:-}"
DNF_TIMEOUT="${EUS_DIAG_DNF_TIMEOUT:-180}"
SUDO="${EUS_DIAG_REAL_SUDO:-sudo}"
PACKAGES=(redhat-release kernel-core glibc systemd openssl-libs selinux-policy dnf rpm subscription-manager NetworkManager firewalld podman osbuild osbuild-composer)
TAB=$'\t'

[[ "${CHECKPOINT}" =~ ^[a-z0-9-]{1,32}$ ]] || CHECKPOINT=unknown
[[ "${DNF_TIMEOUT}" =~ ^[1-9][0-9]{0,3}$ ]] || DNF_TIMEOUT=180
if [ -z "${OUTDIR}" ] ; then
    echo "eus-diag: EUS_DIAG_OUTDIR is not set, skipping"
    exit 0
fi

if ! RAW="$(mktemp -d "${TMPDIR:-/tmp}/eus-diag-raw.XXXXXXXX" 2>/dev/null)" ; then
    echo "eus-diag: cannot create a temporary directory, skipping"
    exit 0
fi
trap 'timeout -k 5 60 "${SUDO}" -n rm -rf "${RAW}" >/dev/null 2>&1 || rm -rf "${RAW}" >/dev/null 2>&1 ; exit 0' EXIT
trap 'exit 0' HUP INT TERM
# Controlled stderr: shell and tool messages never reach the job log
exec 2>"${RAW}/shell.err"

if ! mkdir -p "${OUTDIR}" ; then
    echo "eus-diag: cannot create the output directory, skipping"
    exit 0
fi
SUMMARY="${OUTDIR}/${CHECKPOINT}-summary.tsv"
: > "${SUMMARY}"

# Drop anything resembling a location, a configuration entry or a credential,
# restrict the character set and cap the line length
sanitize() {
    grep -Eiv '://|/content/|/etc/|/var/|\.pem|\.repo|baseurl|mirrorlist|metalink|sslclient|sslca|gpgkey|entitlement|certificate|consumer|activation|password|passwd|secret|token|proxy|username' \
        | LC_ALL=C tr -cd 'A-Za-z0-9._:+~^,<>=\t\n -' \
        | cut -c1-240
}

# Report one tab-separated record prefixed with the checkpoint name
emit() {
    local IFS="${TAB}"
    printf '%s\t%s\n' "${CHECKPOINT}" "$*" | sanitize | tee -a "${SUMMARY}"
}
trap 'emit outcome interrupted ; exit 0' HUP INT TERM

# Run a dnf command with private output files and a bounded run time
run_dnf() {
    local -r name="$1"
    shift
    timeout -k 15 "${DNF_TIMEOUT}" "${SUDO}" -n dnf "$@" </dev/null >"${RAW}/${name}.out" 2>"${RAW}/${name}.err"
}

# Classify a failed probe from its private output without printing it
classify_failure() {
    local -r name="$1"
    local -r rc="$2"
    local -r files=("${RAW}/${name}.out" "${RAW}/${name}.err")

    if [ "${rc}" -eq 124 ] || [ "${rc}" -eq 137 ] ; then
        echo "timeout"
    elif grep -qiE 'unknown repo|no matching repo' "${files[@]}" ; then
        echo "repo_undefined"
    elif grep -qiE 'curl error|cannot download|failed to download|status code' "${files[@]}" ; then
        echo "metadata_unavailable"
    elif grep -qiE 'problem|conflict|nothing provides|cannot install' "${files[@]}" ; then
        echo "depsolve_problem"
    else
        echo "other_rc_${rc}"
    fi
}

ARCH="$(uname -m)"
# shellcheck source=/dev/null
OS_VERSION_ID="$(source /etc/os-release && echo "${VERSION_ID:-unknown}")"
emit context arch "${ARCH}" os_version_id "${OS_VERSION_ID:-unknown}" probe_releasever "${RELEASEVER}"
if [ "${CHECKPOINT}" = "post" ] ; then
    state=not_run
    [ -s "${OUTDIR}/before-update-summary.tsv" ] && state=ran
    emit before_update_checkpoint "${state}"
fi

if ! [[ "${RELEASEVER}" =~ ^([0-9]+)\.[0-9]+$ ]] ; then
    emit outcome skipped_invalid_releasever
    exit 0
fi
MAJOR="${BASH_REMATCH[1]}"
if ! [[ "${ARCH}" =~ ^(x86_64|aarch64)$ ]] ; then
    emit outcome skipped_unsupported_arch
    exit 0
fi

# Restrict the probes, for that command only, to the architecture-specific
# EUS BaseOS and AppStream repositories of the requested release. A private
# metadata cache leaves the system DNF cache untouched.
EUS_REPOS=("rhel-${MAJOR}-for-${ARCH}-baseos-eus-rpms" "rhel-${MAJOR}-for-${ARCH}-appstream-eus-rpms")
RESTRICT=(--releasever="${RELEASEVER}" --disablerepo='*' --enablerepo="${EUS_REPOS[0]}" --enablerepo="${EUS_REPOS[1]}" --setopt=cachedir="${RAW}/cache")

# 1. Repository IDs actually enabled on the host (IDs only)
if run_dnf repolist -q --setopt=cachedir="${RAW}/cache-host" repolist --enabled ; then
    mapfile -t ENABLED < <(awk '{print $1}' "${RAW}/repolist.out" | grep -E '^[A-Za-z0-9_.:-]+$' | grep -vx 'repo' | sort -u)
    emit enabled_repo_ids "$(IFS=, ; echo "${ENABLED[*]:-none}")"
    for repo in "${EUS_REPOS[@]}" ; do
        state=no
        printf '%s\n' "${ENABLED[@]}" | grep -qxF "${repo}" && state=yes
        emit expected_repo_enabled "${repo}" "${state}"
    done
    other="$(printf '%s\n' "${ENABLED[@]}" | grep -E '^rhel-' | grep -vxF -e "${EUS_REPOS[0]}" -e "${EUS_REPOS[1]}" | paste -sd, -)"
    emit other_rhel_repo_ids_enabled "${other:-none}"
else
    rc=$?
    emit probe_failed repolist "$(classify_failure repolist "${rc}")"
fi

# 2. Installed versions of the RPM families of interest (local RPM database)
timeout -k 5 60 rpm -q --qf "%{NAME}${TAB}%{EPOCHNUM}:%{VERSION}-%{RELEASE}.%{ARCH}\n" "${PACKAGES[@]}" </dev/null >"${RAW}/installed.out"
rc=$?
if [ "${rc}" -eq 124 ] || [ "${rc}" -eq 137 ] ; then
    emit probe_failed installed timeout
fi
while IFS= read -r line ; do
    if [[ "${line}" == *"${TAB}"* ]] ; then
        emit installed "${line%%"${TAB}"*}" "${line#*"${TAB}"}"
    elif [[ "${line}" =~ ^package\ ([A-Za-z0-9._+-]+)\ is\ not\ installed$ ]] ; then
        emit installed "${BASH_REMATCH[1]}" not-installed
    fi
done < "${RAW}/installed.out"

# 3. Latest versions available in the restricted EUS repositories
if run_dnf available -q "${RESTRICT[@]}" repoquery --latest-limit=1 --arch="${ARCH},noarch" \
        --qf "%{name}${TAB}%{epoch}:%{version}-%{release}.%{arch}${TAB}%{repoid}" "${PACKAGES[@]}" ; then
    awk -F'\t' 'NF == 3' "${RAW}/available.out" | sort -u | while IFS="${TAB}" read -r name ver repo ; do
        emit available "${name}" "${ver}" "${repo}"
    done
else
    rc=$?
    emit probe_failed available "$(classify_failure available "${rc}")"
fi

# 4. No-apply update preview against the restricted EUS repositories. The
# transaction is resolved and listed, then declined by --assumeno. The test
# transaction flag is an additional safeguard against any package change.
rc=0
run_dnf preview "${RESTRICT[@]}" --assumeno --setopt=tsflags=test update || rc=$?
if grep -qs 'Operation aborted' "${RAW}/preview.out" "${RAW}/preview.err" ; then
    result=would_change
elif grep -qsE '^Nothing to do' "${RAW}/preview.out" "${RAW}/preview.err" ; then
    result=no_change
else
    result="failed_$(classify_failure preview "${rc}")"
fi
emit preview_result "${result}"
grep -hE '^(Install|Upgrade|Remove|Downgrade|Reinstall)[[:space:]]+[0-9]+[[:space:]]+Package' "${RAW}/preview.out" \
    | while read -r op count _ ; do
        emit preview_count "${op}" "${count}"
    done
awk -v pkgs="$(IFS='|' ; echo "${PACKAGES[*]}")" '
    /^[A-Z][a-z]+( [a-z]+)*:$/ { section = $0 ; sub(/:$/, "", section) ; next }
    section != "" && NF >= 4 && $2 ~ /^(x86_64|aarch64|noarch|i686)$/ && $1 ~ ("^(" pkgs ")$") {
        print section "\t" $1 "." $2 "\t" $3 "\t" $4
    }' "${RAW}/preview.out" | head -n 100 | while IFS="${TAB}" read -r section name ver repo ; do
        emit preview_package "${section}" "${name}" "${ver}" "${repo}"
    done
grep -hE '^[[:space:]]*Problem|^[[:space:]]*- (package|nothing provides|cannot install|conflicting requests|installed package|problem with installed package)' \
    "${RAW}/preview.out" "${RAW}/preview.err" | head -n 50 | while IFS= read -r line ; do
        emit preview_problem "${line}"
    done

emit outcome completed
exit 0
EOF_EUS_DIAG
}

# Write the diagnostics-only, pass-through sudo wrapper. It runs the
# 'before-update' checkpoint once, right before the first 'sudo dnf update -y'
# issued by dnf_retry.sh, which is the update run by configure-vm.sh after it
# sets the RHEL release and enables the EUS BaseOS/AppStream repositories
# (product repositories are enabled later). It then executes the real sudo with the
# original arguments, so the update command, its environment and its exit
# status are unchanged.
write_eus_diag_sudo_wrapper() {
cat <<'EOF_EUS_DIAG_SUDO' > "$1"
#!/bin/bash
real_sudo="${EUS_DIAG_REAL_SUDO:-/usr/bin/sudo}"
if [ ! -x "${real_sudo}" ] || [ "${real_sudo}" -ef "$0" ] ; then
    real_sudo=/usr/bin/sudo
fi
if [ $# -eq 3 ] && [ "$1" = "dnf" ] && [ "$2" = "update" ] && [ "$3" = "-y" ] && \
   [ -n "${EUS_DIAG_SCRIPT:-}" ] && grep -qa dnf_retry "/proc/${PPID}/cmdline" 2>/dev/null && \
   mkdir "$(dirname "$0")/.before-update-done" 2>/dev/null ; then
    PATH="${EUS_DIAG_ORIG_PATH:-${PATH}}" bash "${EUS_DIAG_SCRIPT}" before-update "${EUS_DIAG_RELEASEVER:-}" </dev/null 2>/dev/null || true
fi
exec "${real_sudo}" "$@"
EOF_EUS_DIAG_SUDO
}

# Opt-in, read-only RHEL EUS diagnostics. Disabled by default, in which case
# the generated build script and the commands run on the host are unchanged.
# The scripts are copied to the same paths on the host.
EUS_DIAG=false
EUS_DIAG_SCRIPT=/tmp/eus-diag.sh
EUS_DIAG_SUDO_WRAPPER=/tmp/eus-diag-sudo
EUS_DIAG_HOST_OUTDIR=/tmp/microshift-eus-diagnostics
if [[ "${MICROSHIFT_EUS_DIAGNOSTICS:-false}" == "true" ]] ; then
    if [[ "${MICROSHIFT_EUS_DIAG_RELEASEVER:-}" =~ ^[0-9]+\.[0-9]+$ ]] ; then
        if write_eus_diag_script "${EUS_DIAG_SCRIPT}" && write_eus_diag_sudo_wrapper "${EUS_DIAG_SUDO_WRAPPER}" ; then
            EUS_DIAG=true
        else
            echo "WARNING: Failed to write the EUS diagnostics scripts, skipping EUS diagnostics"
        fi
    else
        echo "WARNING: Invalid MICROSHIFT_EUS_DIAG_RELEASEVER value, skipping EUS diagnostics"
    fi
fi

cat <<EOF > /tmp/iso.sh
#!/bin/bash
set -xeuo pipefail

source /tmp/ci-functions.sh
ci_subscription_register

download_microshift_scripts
"\${DNF_RETRY}" "install" "pcp-zeroconf jq sos"
ci_copy_secrets "${CACHE_REGION}"

sudo systemctl start pmcd
sudo systemctl start pmlogger

tar -xf /tmp/microshift.tgz -C ~ --strip-components 4
cd ~/microshift
EOF

if ${EUS_DIAG} ; then
    # The build phase runs configure-vm.sh, which sets the RHEL release, enables
    # the EUS BaseOS/AppStream repositories and then runs 'dnf update' through
    # dnf_retry.sh. Put the pass-through
    # sudo wrapper first in PATH so the 'before-update' checkpoint runs right
    # before that update. The 'post' checkpoint runs on exit and preserves the
    # exit status. If the wrapper cannot be installed, the build runs as usual.
    cat <<EOF >> /tmp/iso.sh

export EUS_DIAG_SCRIPT="${EUS_DIAG_SCRIPT}" EUS_DIAG_RELEASEVER="${MICROSHIFT_EUS_DIAG_RELEASEVER}"
export EUS_DIAG_OUTDIR="\${EUS_DIAG_OUTDIR:-${EUS_DIAG_HOST_OUTDIR}}" EUS_DIAG_ORIG_PATH="\${PATH}"
if EUS_DIAG_REAL_SUDO="\$(command -v sudo)" && rm -rf /tmp/eus-diag-shim && \\
   install -D -m 0755 "${EUS_DIAG_SUDO_WRAPPER}" /tmp/eus-diag-shim/sudo ; then
    export EUS_DIAG_REAL_SUDO PATH="/tmp/eus-diag-shim:\${PATH}"
fi
trap 'rc=\$?; PATH="\${EUS_DIAG_ORIG_PATH}" bash "\${EUS_DIAG_SCRIPT}" post "\${EUS_DIAG_RELEASEVER}" || true; exit \${rc}' EXIT
EOF
fi

cat <<EOF >> /tmp/iso.sh

export CI_JOB_NAME="${JOB_NAME}"
export GITHUB_TOKEN="\$(cat /tmp/token-git 2>/dev/null || echo '')"
if [[ "${JOB_NAME}" =~ .*-cache.* ]] ; then
    ./test/bin/ci_phase_iso_build.sh -update_cache
else
    ./test/bin/ci_phase_iso_build.sh
fi
EOF
chmod +x /tmp/iso.sh

# To clone a private branch for testing cross-repository source changes, comment
# out the 'ci_clone_src' function call and add the following commands instead.
#
# GUSR=myuser
# GBRN=mybranch
# git clone "https://github.com/${GUSR}/microshift.git" -b "${GBRN}" /go/src/github.com/openshift/microshift
#
ci_clone_src

download_brew_rpms() {
    # See BREW_RPM_SOURCE variable definition in test/bin/common.sh
    src_path="/go/src/github.com/openshift/microshift"
    out_path="${src_path}/_output/test-images/brew-rpms"
    pushd "${src_path}" &>/dev/null

    # Check if the manage_brew_rpms.sh script exists.
    # Do not fail to support older branches (release-4.18 and previous).
    if [ ! -e ./test/bin/manage_brew_rpms.sh ] ; then
        echo "./test/bin/manage_brew_rpms.sh not found - RPM download from brew is not possible"
        return 0
    fi

    # Check if brew hub site is accessible
    bash -x ./scripts/fetch_tools.sh brew
    if ! bash -x ./test/bin/manage_brew_rpms.sh access; then
        echo "ERROR: Brew Hub site is not accessible"
        return 1
    fi

    # Download the latest RPMs from brew: latest release (ec, rc and zstream), nightly, Y-1 zstream and Y-2 zstream
    # Extract version variables from common_versions.sh to handle cross-major boundaries (e.g. 5.0 -> Y-1=4.22, Y-2=4.21)
    eval "$(grep -E '^export (MAJOR_VERSION|MINOR_VERSION|PREVIOUS_MAJOR_VERSION|PREVIOUS_MINOR_VERSION|YMINUS2_MAJOR_VERSION|YMINUS2_MINOR_VERSION)=' ./test/bin/common_versions.sh | sed 's/^export /local /')"
    # Default major versions to 4 for branches that predate the cross-major version split
    local MAJOR_VERSION="${MAJOR_VERSION:-4}"
    local PREVIOUS_MAJOR_VERSION="${PREVIOUS_MAJOR_VERSION:-4}"
    local YMINUS2_MAJOR_VERSION="${YMINUS2_MAJOR_VERSION:-4}"
    local release_y="${MAJOR_VERSION}.${MINOR_VERSION}"
    local release_y1="${PREVIOUS_MAJOR_VERSION}.${PREVIOUS_MINOR_VERSION}"
    local release_y2="${YMINUS2_MAJOR_VERSION}.${YMINUS2_MINOR_VERSION}"
    bash -x ./test/bin/manage_brew_rpms.sh download "${release_y}" "${out_path}" "ec" || echo "WARNING: Failed to download EC RPMs for ${release_y}"
    bash -x ./test/bin/manage_brew_rpms.sh download "${release_y}" "${out_path}" "rc" || echo "WARNING: Failed to download RC RPMs for ${release_y}"
    bash -x ./test/bin/manage_brew_rpms.sh download "${release_y}" "${out_path}" "zstream" || echo "WARNING: Failed to download zstream RPMs for ${release_y}"
    bash -x ./test/bin/manage_brew_rpms.sh download "${release_y}" "${out_path}" "nightly" || echo "WARNING: Failed to download nightly RPMs for ${release_y}"
    bash -x ./test/bin/manage_brew_rpms.sh download "${release_y1}" "${out_path}" "zstream" || echo "WARNING: Failed to download zstream RPMs for ${release_y1}"
    bash -x ./test/bin/manage_brew_rpms.sh download "${release_y2}" "${out_path}" "zstream" || ( echo "WARNING: Failed to download zstream RPMs for ${release_y2}" && return 1 )

    popd &>/dev/null
    return 0
}

# Attempt downloading latest MicroShift RPMs from brew.
# This requires VPN access, which is only enabled for the cache jobs.
if [[ "${JOB_NAME}" =~ .*-cache.* ]] ; then
    download_brew_rpms
fi

# Archive the sources, potentially including MicroShift RPMs from brew
tar czf /tmp/microshift.tgz /go/src/github.com/openshift/microshift

scp \
    "${SHARED_DIR}/ci-functions.sh" \
    /tmp/iso.sh \
    /var/run/rhsm/subscription-manager-org \
    /var/run/rhsm/subscription-manager-act-key \
    /var/run/vault/tests-private-account/token-git \
    "${CLUSTER_PROFILE_DIR}/pull-secret" \
    "${CLUSTER_PROFILE_DIR}/ssh-privatekey" \
    "${CLUSTER_PROFILE_DIR}/ssh-publickey" \
    /tmp/microshift.tgz \
    "${INSTANCE_PREFIX}:/tmp"

if ${EUS_DIAG} ; then
    scp "${EUS_DIAG_SCRIPT}" "${EUS_DIAG_SUDO_WRAPPER}" "${INSTANCE_PREFIX}:/tmp" || echo "WARNING: Failed to copy the EUS diagnostics scripts"
fi

if [ -e /var/run/microshift-dev-access-keys/aws_access_key_id ] && \
   [ -e /var/run/microshift-dev-access-keys/aws_secret_access_key ] ; then
    scp \
        /var/run/microshift-dev-access-keys/aws_access_key_id \
        /var/run/microshift-dev-access-keys/aws_secret_access_key \
        "${INSTANCE_PREFIX}:/tmp"
fi

if [ -e /var/run/microshift-dev-access-keys/registry.stage.redhat.io ] ; then
    scp /var/run/microshift-dev-access-keys/registry.stage.redhat.io \
        "${INSTANCE_PREFIX}:/tmp"
fi

if [ -e /var/run/microshift-dev-access-keys/ocp_mirror_username ] && \
   [ -e /var/run/microshift-dev-access-keys/ocp_mirror_password ] ; then
    scp /var/run/microshift-dev-access-keys/ocp_mirror_username \
        /var/run/microshift-dev-access-keys/ocp_mirror_password \
        "${INSTANCE_PREFIX}:/tmp"
fi

finalize() {
  scp -r "${INSTANCE_PREFIX}:/home/${HOST_USER}/microshift/_output/test-images/build-logs" "${ARTIFACT_DIR}" || true
  scp -r "${INSTANCE_PREFIX}:/home/${HOST_USER}/microshift/_output/test-images/nginx_error.log" "${ARTIFACT_DIR}" || true
  scp -r "${INSTANCE_PREFIX}:/home/${HOST_USER}/microshift/_output/test-images/nginx.log" "${ARTIFACT_DIR}" || true
  if ${EUS_DIAG} ; then
    scp -r "${INSTANCE_PREFIX}:${EUS_DIAG_HOST_OUTDIR}" "${ARTIFACT_DIR}" || true
  fi
}
trap 'finalize' EXIT

# Run in background to allow trapping signals before the command ends. If running in foreground
# then TERM is queued until the ssh completes. This might be too long to fit in the grace period
# and get abruptly killed, which prevents gathering logs.
ssh "${INSTANCE_PREFIX}" "/tmp/iso.sh" &
# Run wait -n since we only have one background command. Should this change, please update the exit
# status handling.
wait -n
