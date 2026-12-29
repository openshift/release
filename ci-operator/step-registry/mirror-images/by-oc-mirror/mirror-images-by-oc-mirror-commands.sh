#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# save the exit code for junit xml file generated in step gather-must-gather
# pre configuration steps before running installation, exit code 100 if failed,
# save to install-pre-config-status.txt
# post check steps after cluster installation, exit code 101 if failed,
# save to install-post-check-status.txt
EXIT_CODE=100
trap 'if [[ "$?" == 0 ]]; then EXIT_CODE=0; fi; echo "${EXIT_CODE}" > "${SHARED_DIR}/install-pre-config-status.txt"' EXIT TERM

if [[ "${MIRROR_BIN}" != "oc-mirror" ]]; then
  echo "users specifically do not use oc-mirror to run mirror"
  exit 0
fi

export HOME="${HOME:-/tmp/home}"
export XDG_RUNTIME_DIR="${HOME}/run"
export REGISTRY_AUTH_PREFERENCE=podman # TODO: remove later, used for migrating oc from docker to podman
mkdir -p "${XDG_RUNTIME_DIR}"

function run_command() {
    local CMD="$1"
    echo "Running command: ${CMD}"
    eval "${CMD}"
}

function check_signed() {
    local digest algorithm hash_value response try max_retries payload="${1}"
    if [[ "${payload}" =~ "@sha256:" ]]; then
        digest="$(echo "${payload}" | cut -f2 -d@)"
        echo "The target image is using digest pullspec, its digest is ${digest}"
    else
        digest="$(oc image info "${payload}" -o json | python3 -c 'import json,sys;j=json.load(sys.stdin);print(j["digest"])')"
        echo "The target image is using tagname pullspec, its digest is ${digest}"
    fi
    algorithm="$(echo "${digest}" | cut -f1 -d:)"
    hash_value="$(echo "${digest}" | cut -f2 -d:)"
    try=0
    max_retries=3
    response=0
    while (( try < max_retries && response != 200 )); do
        echo "Trying #${try}"
        response=$(https_proxy="" HTTPS_PROXY="" curl -L --silent --output /dev/null --write-out %"{http_code}" "https://mirror.openshift.com/pub/openshift-v4/signatures/openshift/release/${algorithm}=${hash_value}/signature-1")
        (( try += 1 ))
        sleep 60
    done
    if (( response == 200 )); then
        echo "${payload} is signed" && return 0
    else
        echo "Seem like ${payload} is not signed" && return 1
    fi
}

# private mirror registry host
# <public_dns>:<port>
MIRROR_REGISTRY_HOST=$(head -n 1 "${SHARED_DIR}/mirror_registry_url")
echo "MIRROR_REGISTRY_HOST: $MIRROR_REGISTRY_HOST"

echo "OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE: ${OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}"
if [[ -n "${CUSTOM_OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE:-}" ]]; then
  echo "User specified a custom payload for cluster install, overwrite OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE to ${CUSTOM_OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}"
  export OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE=${CUSTOM_OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}
elif [[ "${USE_ORIGINAL_OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE:-}" == "true" ]]; then
  ORIGINAL_OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE=$(KUBECONFIG="" oc get is release -o jsonpath='{range .status.tags[*].items[*]}{.image}{" "}{.dockerImageReference}{"\n"}{end}' | grep "^$(echo "$OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE" | sed 's/.*@//')" | awk '{print $2}')
  echo "User want the original payload for cluster install, overwrite OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE to ${ORIGINAL_OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}"
  export OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE=${ORIGINAL_OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}
fi

if [[ -z "$OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE" ]]; then
  echo "OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE is an empty string, exiting"
  exit 1
fi

# target release
target_release_image="${MIRROR_REGISTRY_HOST}/${OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE#*/}"
target_release_image_repo="${target_release_image%:*}"
target_release_image_repo="${target_release_image_repo%@sha256*}"
echo "target_release_image_repo: $target_release_image_repo"

run_command "which oc"
run_command "oc version --client"

# Create combined pull secret early (needed to access private mirror for version detection)
combined_pull_secret_tmp=$(mktemp)
registry_cred=$(head -n 1 "/var/run/vault/mirror-registry/registry_creds" | tr -d '\n' | base64 -w 0)
cat "${CLUSTER_PROFILE_DIR}/pull-secret" | python3 -c 'import json,sys;j=json.load(sys.stdin);a=j["auths"];a["'${MIRROR_REGISTRY_HOST}'"]={"auth":"'${registry_cred}'"};j["auths"]=a;print(json.dumps(j))' > "${combined_pull_secret_tmp}"
# Merge build-farm credentials into the explicit auth file used for mirroring.
KUBECONFIG="" oc registry login --to "${combined_pull_secret_tmp}"

# Extract the full OCP version from the target release (using combined pull secret to access mirror)
ocp_full_version=$(oc adm release info --registry-config ${combined_pull_secret_tmp} ${OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE} -o jsonpath='{.metadata.version}')
echo "Target OCP version: ${ocp_full_version}"

if [[ "${USE_OC_MIRROR_IMAGE:-false}" == "true" ]]; then
    oc_mirror_download_dir=$(mktemp -d)
    KUBECONFIG='' oc image extract "${OC_MIRROR_IMAGE}" \
        --registry-config="${combined_pull_secret_tmp}" \
        --path="/usr/bin/oc-mirror:${oc_mirror_download_dir}" --confirm
    chmod +x "${oc_mirror_download_dir}/oc-mirror"
    oc_mirror_bin="${oc_mirror_download_dir}/oc-mirror"
else
    # Detect architecture for oc-mirror download
    ARCH=$(uname -m)
    case ${ARCH} in
        x86_64) ARCH="amd64" ;;
        aarch64) ARCH="arm64" ;;
    esac

    # oc-mirror is now distributed via CGW which only publishes "latest"
    oc_mirror_version="latest"

    # CGW ships the client as both rhel8 and rhel9 builds of the same version.
    # Pick the one that can run in this container: the rhel9 build requires
    # GLIBC_2.34+ and fails to start on RHEL 8 based step containers (e.g. the
    # cli image of 4.14/4.15 payloads) with "GLIBC_2.34 not found", while the
    # rhel8 build only requires GLIBC_2.28+ and also runs on RHEL 9+ hosts.
    glibc_version="$(getconf GNU_LIBC_VERSION 2>/dev/null | awk '{print $2}' || true)"
    if [[ -n "${glibc_version}" ]] &&
        [[ "$(printf '%s\n' "2.34" "${glibc_version}" | sort -V | head -n1)" == "2.34" ]]; then
        oc_mirror_platform="rhel9"
    else
        oc_mirror_platform="rhel8"
    fi
    echo "Container glibc version: ${glibc_version:-unknown}; downloading the ${oc_mirror_platform} oc-mirror build"

    # Download oc-mirror from CGW (Content Gateway)
    CGWURL="https://mirror.openshift.com/pub/cgw"
    oc_mirror_download_dir=$(mktemp -d)
    pushd "${oc_mirror_download_dir}"
    echo "Downloading oc-mirror from ${CGWURL}/oc-mirror/${oc_mirror_version}/"
    curl -fL --retry 5 --connect-timeout 30 -o oc-mirror.tar.gz \
        "${CGWURL}/oc-mirror/${oc_mirror_version}/oc-mirror-${oc_mirror_platform}-linux-${ARCH}.tar.gz"

    # Verify the integrity of the downloaded tarball
    echo "Verifying oc-mirror.tar.gz integrity..."
    curl -fL --retry 5 --connect-timeout 30 -o sha256sum.txt \
        "${CGWURL}/oc-mirror/${oc_mirror_version}/sha256sum.txt"
    grep "oc-mirror-${oc_mirror_platform}-linux-${ARCH}.tar.gz" sha256sum.txt | sed "s/oc-mirror-${oc_mirror_platform}-linux-${ARCH}.tar.gz/oc-mirror.tar.gz/" | sha256sum -c - || {
        echo "ERROR: oc-mirror.tar.gz checksum verification failed"
        exit 1
    }
    echo "Checksum verification passed"

    tar -xzf oc-mirror.tar.gz
    chmod +x oc-mirror
    oc_mirror_bin="${oc_mirror_download_dir}/oc-mirror"
    popd
fi

run_command "'${oc_mirror_bin}' version --output=yaml"

oc_mirror_dir=$(mktemp -d)
pushd "${oc_mirror_dir}"
new_pull_secret="${oc_mirror_dir}/new_pull_secret"

# Reuse the combined pull secret created earlier
cp "${combined_pull_secret_tmp}" "${new_pull_secret}"
rm -f "${combined_pull_secret_tmp}"

# This is required by oc-mirror since 4.18, refer to OCPBUGS-43986.
#if ! whoami &> /dev/null; then
#    user_name=$(id -u)
#else
#    user_name=$(whoami)
#fi
#for file in /etc/subuid /etc/subgid; do
#    if grep -q "$user_name" $file; then
#        echo "$user_name is already set in $file"
#    else
#        last_line=$(tail -1 $file)
#        if [[ -n "$last_line" ]]; then
#            n=$(echo "$last_line" | awk -F: '{print $2}')
#            m=$(echo "$last_line" | awk -F: '{print $3}')
#            start_id=$((n + m))
#        else
#            echo "no any existing users in $file"
#            start_id="100000"
#        fi
#        if [[ -w $file ]]; then
#            echo "${user_name}:${start_id}:65536" >> $file
#            echo "successfully updated $file"
#        else
#            echo "$file is not writeable, and user matching this uid is not found."
#            exit 1
#        fi
#    fi
#done


# set the imagesetconfigure
image_set_config="image_set_config.yaml"
cat <<END | tee "${image_set_config}"
kind: ImageSetConfiguration
apiVersion: mirror.openshift.io/v2alpha1
mirror:
  platform:
    release: ${OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}
END

# https://github.com/openshift/oc-mirror/blob/main/docs/usage.md#authentication
# oc-mirror only respect ~/.docker/config.json -> ${XDG_RUNTIME_DIR}/containers/auth.json
mkdir -p "${XDG_RUNTIME_DIR}/containers/"
cp -rf "${new_pull_secret}" "${XDG_RUNTIME_DIR}/containers/auth.json"

unset REGISTRY_AUTH_PREFERENCE

mirrorCmd="${oc_mirror_bin} -c ${image_set_config} docker://${target_release_image_repo} --dest-tls-verify=false --v2 --workspace file://${oc_mirror_dir}"

# Latest CGW oc-mirror needs this flag for unsigned payloads regardless of the
# oc client version (OCPBUGS-56009).
if ! check_signed "${OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}" ; then
    mirrorCmd="${mirrorCmd} --ignore-release-signature"
fi
# execute the oc-mirror command
run_command "${mirrorCmd}"

# Save output from oc-mirror
result_folder="${oc_mirror_dir}/working-dir"
idms_file="${result_folder}/cluster-resources/idms-oc-mirror.yaml"
itms_file="${result_folder}/cluster-resources/itms-oc-mirror.yaml"

if [ ! -s "${idms_file}" ]; then
    echo "${idms_file} not found, exit..."
    exit 1
else
    run_command "cat '${idms_file}'"
    run_command "cp -rf '${idms_file}' ${SHARED_DIR}"
fi

if [ -s "${itms_file}" ]; then
    echo "${itms_file} found"
    run_command "cat '${itms_file}'"
    run_command "cp -rf '${itms_file}' ${SHARED_DIR}"
fi

# Ending
rm -f "${new_pull_secret}"
