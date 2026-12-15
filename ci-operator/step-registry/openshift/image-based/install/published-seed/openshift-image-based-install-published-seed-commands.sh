#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

SSHOPTS=(-o 'ConnectTimeout=5'
  -o 'StrictHostKeyChecking=no'
  -o 'UserKnownHostsFile=/dev/null'
  -o 'ServerAliveInterval=90'
  -o LogLevel=ERROR
  -i "${CLUSTER_PROFILE_DIR}/ssh-privatekey")

remote_workdir=$(cat "${SHARED_DIR}/remote_workdir")
PULL_SECRET_FILE=$(cat "${SHARED_DIR}/pull_secret_file")
instance_ip=$(cat "${SHARED_DIR}/public_address")
host=$(cat "${SHARED_DIR}/ssh_user")
ssh_host_ip="$host@$instance_ip"

# Same lookup as the seed-create step: the newest payload of the requested
# minor. Only the oc and kubectl clients are taken from it.
release_info=""
case "${OCP_BASE_IMAGE_SOURCE}" in
  "ci")
    release_info="$(curl -s "https://amd64.ocp.releases.ci.openshift.org/graph?arch=amd64&channel=stable" | jq -r '.nodes[] | .version + " " + .payload' | sort -V | grep -F "${OCP_BASE_VERSION}" | tail -n1 || true)"
    ;;
  "release")
    release_info="$(curl -s "https://api.openshift.com/api/upgrades_info/graph?arch=amd64&channel=stable-${OCP_BASE_VERSION}" | jq -r '.nodes[] | .version + " " + .payload' | sort -V | tail -n1 || true)"
    ;;
  *)
    echo "Unknown OCP image source '${OCP_BASE_IMAGE_SOURCE}'"
    exit 1
    ;;
esac
RELEASE_IMAGE="$(echo "${release_info}" | cut -d " " -f 2)"
if [[ -z "${RELEASE_IMAGE}" ]]; then
  echo "No ${OCP_BASE_VERSION} payload found in the '${OCP_BASE_IMAGE_SOURCE}' graph"
  exit 1
fi

script_dir=$(mktemp -d)

echo "Creating published seed script..."
cat <<EOF > "${script_dir}/published_seed.sh"
#!/bin/bash
set -euo pipefail

cd ${remote_workdir}

# Sets oc and kubectl from the specified OCP release version.
set_openshift_clients() {
  local release_image=\${1}

  mkdir tools && cd tools
  oc adm release -a ${PULL_SECRET_FILE} extract --tools \${release_image}
  tar xzf openshift-client-linux-\$(oc adm release -a ${PULL_SECRET_FILE} info \${release_image} -ojson | jq -r .metadata.version).tar.gz
  sudo mv oc kubectl /usr/local/bin
  cd -
  rm -rf ./tools
}

set_openshift_clients ${RELEASE_IMAGE}

# Read the seed's OCP version from the label the lifecycle agent puts on every
# seed image. Only the manifest and config are fetched, not the layers.
seed_info=\$(skopeo inspect --no-tags --authfile ${PULL_SECRET_FILE} "docker://${SEED_IMAGE}:${SEED_IMAGE_TAG}")
seed_version=\$(echo "\${seed_info}" | jq -r '.Labels["com.openshift.lifecycle-agent.seed_cluster_info"] // "{}" | fromjson | .seed_cluster_ocp_version // empty')
seed_digest=\$(echo "\${seed_info}" | jq -r '.Digest')
seed_created=\$(echo "\${seed_info}" | jq -r '.Created')

if [[ -z "\${seed_version}" ]]; then
  echo "${SEED_IMAGE}:${SEED_IMAGE_TAG} has no seed_cluster_ocp_version in its seed_cluster_info label"
  exit 1
fi

seed_age_days=\$(( (\$(date +%s) - \$(date -d "\${seed_created}" +%s)) / 86400 ))
echo "Published seed ${SEED_IMAGE}:${SEED_IMAGE_TAG}"
echo "  digest:  \${seed_digest}"
echo "  version: \${seed_version}"
echo "  created: \${seed_created} (\${seed_age_days} days ago)"

if [[ "${SEED_MAX_AGE_DAYS}" -gt 0 && "\${seed_age_days}" -gt "${SEED_MAX_AGE_DAYS}" ]]; then
  echo "The published seed is older than ${SEED_MAX_AGE_DAYS} days. Check the seedgen job that pushes the '${SEED_IMAGE_TAG}' tag."
  exit 1
fi

echo "\${seed_version}" > ${remote_workdir}/published_seed_version
EOF

chmod +x "${script_dir}/published_seed.sh"

echo "Transferring published seed script..."
scp "${SSHOPTS[@]}" "${script_dir}/published_seed.sh" "${ssh_host_ip}:${remote_workdir}"

echo "Resolving the published seed..."
ssh "${SSHOPTS[@]}" "${ssh_host_ip}" "${remote_workdir}/published_seed.sh"

# The install step reads the seed coordinates from these two files, which the
# seed-create step writes in the workflows that build their own seed.
ssh "${SSHOPTS[@]}" "${ssh_host_ip}" "cat ${remote_workdir}/published_seed_version" > "${SHARED_DIR}/seed_version"
echo "${SEED_IMAGE_TAG}" > "${SHARED_DIR}/seed_tag"

echo "Using seed ${SEED_IMAGE}:${SEED_IMAGE_TAG}, OCP $(cat "${SHARED_DIR}/seed_version")"
