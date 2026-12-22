#!/bin/bash
set -xeuo pipefail

# shellcheck disable=SC1091
source "${SHARED_DIR}/ci-functions.sh"
ci_script_prologue
trap_subprocesses_on_term

# With the 'ci' host PCP profile, a script switching the host's primary pmlogger to a reduced
# configuration is copied to the host and run by /tmp/iso.sh. It is generated from a quoted here
# document, so nothing in it is expanded here. The commands running it are added to /tmp/iso.sh
# only with this profile, so that /tmp/iso.sh is otherwise unchanged.
PCP_CI_SETUP=""
PCP_CI_SETUP_REMOTE=""
PCP_CI_SETUP_CMDS=""
case "${MICROSHIFT_HOST_PCP_PROFILE}" in
default)
    ;;
ci)
    PCP_CI_SETUP="$(mktemp --tmpdir pcp-ci-setup.XXXXXXXX.sh)"
    PCP_CI_SETUP_REMOTE="/tmp/$(basename "${PCP_CI_SETUP}")"
    PCP_CI_SETUP_CMDS="
bash ${PCP_CI_SETUP_REMOTE} || echo 'WARNING: Using the stock pmlogger configuration'
rm -f ${PCP_CI_SETUP_REMOTE}"
    cat <<'EOF_PCP_CI_SETUP' > "${PCP_CI_SETUP}"
#!/bin/bash
#
# Switch the primary pmlogger to a reduced configuration for MicroShift CI hosts: CPU, memory
# and network totals, and per-disk and per-filesystem usage, sampled every 5 minutes. The stock
# configuration records over a thousand metrics every 10 seconds, which produces archives too
# large to collect from long-running jobs.
#
# Installing the pcp-zeroconf package (re)starts pmlogger with the stock configuration, so the
# running logger is reconfigured in place. The new configuration is validated before the logger
# is touched, and any failure after that restores the previous configuration and logger.
# Exit status 0 means that the reduced configuration is active. Otherwise, the stock
# configuration remains in effect.
set -xeuo pipefail

readonly CONTROL=/etc/pcp/pmlogger/control.d/local
readonly CONFIG=/var/lib/pcp/config/pmlogger/config.microshift
readonly DEFAULT_ARG_RE='[[:space:]]-c[[:space:]]+config\.default([[:space:]]|$)'
readonly CI_ARG_RE='[[:space:]]-c[[:space:]]+config\.microshift([[:space:]]|$)'

WORK_DIR="$(mktemp -d /tmp/pcp-ci-setup.XXXXXXXX)"
readonly WORK_DIR
trap 'rm -rf "${WORK_DIR}"' EXIT
CHANGED=false

write_config() {
    cat > "$1" <<'EOF_CONFIG'
# MicroShift CI host pmlogger configuration
log mandatory on once {
    hinv.ncpu
    hinv.physmem
    kernel.uname.release
}

log mandatory on 5 minutes {
    kernel.all.cpu
    kernel.all.load
    mem.physmem
    mem.util.used
    mem.util.free
    mem.util.available
    mem.util.cached
    mem.util.bufmem
    swap.used
    swap.free
    disk.all.read
    disk.all.write
    disk.all.read_bytes
    disk.all.write_bytes
    disk.all.avactive
    disk.all.aveq
    disk.dev.read
    disk.dev.write
    disk.dev.total
    disk.dev.read_bytes
    disk.dev.write_bytes
    disk.dev.avactive
    disk.dev.aveq
    disk.dev.read_rawactive
    disk.dev.write_rawactive
    disk.dev.total_rawactive
    filesys.capacity
    filesys.used
    filesys.free
    filesys.mountdir
    network.all.in.bytes
    network.all.out.bytes
    network.all.in.packets
    network.all.out.packets
    network.all.in.errors
    network.all.out.errors
}

# Same access control as the stock pmlogconf configuration
[access]
disallow .* : all;
disallow :* : all;
allow local:* : enquire;
EOF_CONFIG
}

# Print the number of active lines in a control file matching an extended regular expression
count_control_lines() {
    grep -cE "^[^#].*$1" "$2" || true
}

# Wait for the primary pmlogger to run with arguments matching an extended regular expression
wait_for_primary_pmlogger() {
    local -r args_re="$1"
    local _
    for _ in $(seq 30) ; do
        if systemctl is-active --quiet pmlogger && \
           pgrep -u pcp -f -- "/pmlogger([[:space:]].*)?[[:space:]]-P([[:space:]].*)?${args_re}" >/dev/null ; then
            return 0
        fi
        sleep 1
    done
    return 1
}

apply_ci_config() {
    local -r candidate="${WORK_DIR}/config.microshift"
    local -r control_orig="${WORK_DIR}/control.orig"
    local -r control_new="${WORK_DIR}/control.new"

    # Validate everything before touching the running logger
    sudo systemctl start pmcd || return 1
    write_config "${candidate}" || return 1
    if ! pmlogger -C -c "${candidate}" > "${WORK_DIR}/check.log" 2>&1 ; then
        cat "${WORK_DIR}/check.log"
        echo "ERROR: pmlogger rejected the CI configuration"
        return 1
    fi
    if grep -A1 "Problem with lookup" "${WORK_DIR}/check.log" ; then
        echo "WARNING: Some metrics in the CI configuration are not available on this host"
    fi

    sudo cp -p "${CONTROL}" "${control_orig}" || return 1
    if [ "$(sudo cat "${control_orig}" | count_control_lines "${DEFAULT_ARG_RE}" -)" -ne 1 ] ; then
        sudo cat "${control_orig}"
        echo "ERROR: Expected exactly one primary pmlogger line using config.default in ${CONTROL}"
        return 1
    fi
    sudo cat "${control_orig}" | \
        sed -E '/^#/!s/([[:space:]])-c([[:space:]]+)config\.default([[:space:]]|$)/\1-c\2config.microshift\3/' \
        > "${control_new}" || return 1
    if [ "$(count_control_lines "${CI_ARG_RE}" "${control_new}")" -ne 1 ] || \
       [ "$(count_control_lines "${DEFAULT_ARG_RE}" "${control_new}")" -ne 0 ] ; then
        echo "ERROR: Failed to prepare the pmlogger control file"
        return 1
    fi

    # Apply the configuration, keeping a backup of everything that is changed
    if sudo test -e "${CONFIG}" ; then
        sudo cp -p "${CONFIG}" "${WORK_DIR}/config.orig" || return 1
    fi
    CHANGED=true
    sudo install -m 0644 "${candidate}" "${CONFIG}" || return 1
    # Copying into the existing file keeps its owner and mode
    sudo cp "${control_new}" "${CONTROL}" || return 1
    sudo systemctl restart pmlogger || return 1
    if ! wait_for_primary_pmlogger "${CI_ARG_RE}" ; then
        echo "ERROR: The primary pmlogger is not running with the CI configuration"
        return 1
    fi
}

restore_stock_config() {
    local rc=0
    sudo cp -p "${WORK_DIR}/control.orig" "${CONTROL}" || rc=1
    if [ -e "${WORK_DIR}/config.orig" ] ; then
        sudo cp -p "${WORK_DIR}/config.orig" "${CONFIG}" || rc=1
    else
        sudo rm -f "${CONFIG}" || rc=1
    fi
    sudo systemctl restart pmlogger || rc=1
    if ! wait_for_primary_pmlogger "${DEFAULT_ARG_RE}" ; then
        rc=1
    fi
    return "${rc}"
}

if apply_ci_config ; then
    echo "The primary pmlogger is running with ${CONFIG}"
    exit 0
fi
if "${CHANGED}" ; then
    echo "WARNING: Restoring the stock pmlogger configuration"
    if restore_stock_config ; then
        echo "WARNING: The stock pmlogger configuration was restored"
    else
        echo "ERROR: Failed to restore the stock pmlogger configuration"
    fi
else
    echo "WARNING: The pmlogger configuration was not changed"
fi
exit 1
EOF_PCP_CI_SETUP
    ;;
*)
    echo "ERROR: Unsupported MICROSHIFT_HOST_PCP_PROFILE '${MICROSHIFT_HOST_PCP_PROFILE}', expected 'default' or 'ci'"
    exit 1
    ;;
esac

cat <<EOF > /tmp/iso.sh
#!/bin/bash
set -xeuo pipefail

source /tmp/ci-functions.sh
ci_subscription_register

download_microshift_scripts
"\${DNF_RETRY}" "install" "pcp-zeroconf jq sos"
ci_copy_secrets "${CACHE_REGION}"${PCP_CI_SETUP_CMDS}

sudo systemctl start pmcd
sudo systemctl start pmlogger

tar -xf /tmp/microshift.tgz -C ~ --strip-components 4
cd ~/microshift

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

if [ -e /var/run/microshift-dev-access-keys/aws_access_key_id ] && \
   [ -e /var/run/microshift-dev-access-keys/aws_secret_access_key ] ; then
    scp \
        /var/run/microshift-dev-access-keys/aws_access_key_id \
        /var/run/microshift-dev-access-keys/aws_secret_access_key \
        "${INSTANCE_PREFIX}:/tmp"
fi

if [ -n "${PCP_CI_SETUP}" ] ; then
    # Upload the setup script under a staging name and rename it to the path that /tmp/iso.sh runs
    # only once its content is verified, so that a partly copied script can never run. Without the
    # script, /tmp/iso.sh fails to run it and keeps the stock pmlogger configuration.
    pcp_ci_setup_staging="${PCP_CI_SETUP_REMOTE}.partial"
    pcp_ci_setup_sha256="$(sha256sum "${PCP_CI_SETUP}" | cut -d' ' -f1)"
    if ! scp "${PCP_CI_SETUP}" "${INSTANCE_PREFIX}:${pcp_ci_setup_staging}" || \
       ! ssh "${INSTANCE_PREFIX}" "echo '${pcp_ci_setup_sha256}  ${pcp_ci_setup_staging}' | sha256sum --check --quiet && mv -f '${pcp_ci_setup_staging}' '${PCP_CI_SETUP_REMOTE}'" ; then
        echo "WARNING: Failed to install the pmlogger setup script on the host"
        if ! ssh "${INSTANCE_PREFIX}" "rm -f '${pcp_ci_setup_staging}'" ; then
            echo "WARNING: Failed to remove '${pcp_ci_setup_staging}' from the host"
        fi
    fi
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
}
trap 'finalize' EXIT

# Run in background to allow trapping signals before the command ends. If running in foreground
# then TERM is queued until the ssh completes. This might be too long to fit in the grace period
# and get abruptly killed, which prevents gathering logs.
ssh "${INSTANCE_PREFIX}" "/tmp/iso.sh" &
# Run wait -n since we only have one background command. Should this change, please update the exit
# status handling.
wait -n
