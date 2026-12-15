#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail
export PS4='+ $(date "+%T.%N") \011'

SSHOPTS=(-o 'ConnectTimeout=5'
  -o 'StrictHostKeyChecking=no'
  -o 'UserKnownHostsFile=/dev/null'
  -o 'ServerAliveInterval=90'
  -o LogLevel=ERROR
  -i "${CLUSTER_PROFILE_DIR}/ssh-privatekey")

remote_workdir=$(cat ${SHARED_DIR}/remote_workdir)
PULL_SECRET_FILE=$(cat ${SHARED_DIR}/pull_secret_file)
BACKUP_SECRET_FILE=$(cat ${SHARED_DIR}/backup_secret_file)
SEED_VM_NAME="seed-sno-node"
instance_ip=$(cat ${SHARED_DIR}/public_address)
host=$(cat ${SHARED_DIR}/ssh_user)
ssh_host_ip="$host@$instance_ip"

seed_kubeconfig=${remote_workdir}/ib-orchestrate-vm/bip-orchestrate-vm/workdir-${SEED_VM_NAME}/auth/kubeconfig

base_info=""

findImage() {
    case ${2} in
      "ci")
      base_info="$(curl -s "https://amd64.ocp.releases.ci.openshift.org/graph?arch=amd64&channel=stable" | jq -r '.nodes[] | .version + " " + .payload' | sort -V | grep -F "${1}" | tail -n1)"
      ;;
      "release")
      base_info="$(curl -s "https://api.openshift.com/api/upgrades_info/graph?arch=amd64&channel=stable-${1}" | jq -r '.nodes[] | .version + " " + .payload' | sort -V | tail -n1)"
      ;;
      *)
      echo "Unknown OCP image source '${2}'"
      exit 1
      ;;
    esac
}

findImage ${OCP_BASE_VERSION} ${OCP_BASE_IMAGE_SOURCE}
SEED_VERSION="$(echo ${base_info} | cut -d " " -f 1)"
RELEASE_IMAGE="$(echo ${base_info} | cut -d " " -f 2)"
# Save off the seed version and the target version for upgrades
echo "${SEED_VERSION}" > "${SHARED_DIR}/seed_version"

findImage ${OCP_TARGET_VERSION} ${OCP_TARGET_IMAGE_SOURCE}
target_version="$(echo ${base_info} | cut -d " " -f 1)"
target_image="$(echo ${base_info} | cut -d " " -f 2)"
echo "${target_version}" > "${SHARED_DIR}/target_version"
echo "${target_image}" > "${SHARED_DIR}/target_image"

# Calculate the tag for the seed
# Prow does not set PULL_PULL_SHA when tide tests several PRs together in a batch job.
pull_sha="${PULL_PULL_SHA:-batch}"
SEED_IMAGE_TAG="unknown"
case $SEED_IMAGE_TAG_FORMAT in
  "latest")
    SEED_IMAGE_TAG="latest"
    ;;
  "nightly")
    SEED_IMAGE_TAG="nightly-${SEED_VERSION}-$(date +%F)"
    ;;
  "e2e")
    SEED_IMAGE_TAG="e2e-${SEED_VERSION}-$(date +%F)"
    ;;
  "presubmit")
    SEED_IMAGE_TAG="pre-${SEED_VERSION}-${pull_sha}"
    ;;
  "release")
    SEED_IMAGE_TAG="rel-${SEED_VERSION}-${pull_sha}"
    ;;
  *)
    echo "Unknown image tag format specified ${SEED_IMAGE_TAG_FORMAT}"
    exit 1
    ;;
esac

# Add a prefix if necessary
if [[ ! -z "${SEED_IMAGE_TAG_PREFIX}" ]]; then
  SEED_IMAGE_TAG="${SEED_IMAGE_TAG_PREFIX}-${SEED_IMAGE_TAG}"
fi

# Jobs with the same format, prefix and seed version would otherwise push the same tag and
# install each other's seed. The Prow build ID is different for every job run.
if [[ "${SEED_IMAGE_TAG_FORMAT}" != "latest" ]]; then
  SEED_IMAGE_TAG="${SEED_IMAGE_TAG}-${BUILD_ID}"
fi

echo "${SEED_IMAGE_TAG}" > "${SHARED_DIR}/seed_tag"
echo "${SEED_VM_NAME}" > "${SHARED_DIR}/seed_vm_name"

# Check if we should replace the pipeline pull specs with promoted ones
# that are hosted on quay. This is required for the IBIO CI jobs that use the seed
# images generated from this script.
if [[ ! -z "${OO_BUNDLE_OVERRIDE}" ]]; then
  OO_BUNDLE=$OO_BUNDLE_OVERRIDE
fi
if [[ ! -z "${RECERT_IMAGE_OVERRIDE}" ]]; then
  RECERT_IMAGE=$RECERT_IMAGE_OVERRIDE
fi

# Export lifecycle-agent git coordinates for ib-orchestrate-vm.
# - lifecycle-agent presubmit: pin to the PR commit (CI_LCA_GIT_REF/PULL).
# - openshift/release rehearsal of lifecycle-agent jobs: branch checkout only
#   (main or release-4.x); CI_LCA_GIT_* stay empty.
# - Other jobs: leave CI_LCA_GIT_* empty; ib-orchestrate-vm uses defaults.
CI_LCA_GIT_REF=""
CI_LCA_GIT_PULL=""
if [[ "${REPO_OWNER:-}/${REPO_NAME:-}" == "openshift-kni/lifecycle-agent" ]]; then
  CI_LCA_GIT_REF="${PULL_PULL_SHA:-}"
  CI_LCA_GIT_PULL="${PULL_NUMBER:-}"
  LCA_GIT_BRANCH="${PULL_BASE_REF:-${LCA_GIT_BRANCH:-}}"
elif [[ "${JOB_NAME}" == rehearse-* ]] && [[ "${JOB_NAME}" == *lifecycle-agent* ]]; then
  LCA_GIT_BRANCH="$(echo "${JOB_SPEC}" | jq -r '[.extra_refs[]? | select(.org == "openshift-kni" and .repo == "lifecycle-agent") | .base_ref][0] // empty')"
  if [[ -z "${LCA_GIT_BRANCH}" ]]; then
    if [[ "${JOB_NAME}" =~ lifecycle-agent-release-([0-9]+\.[0-9]+) ]]; then
      LCA_GIT_BRANCH="release-${BASH_REMATCH[1]}"
    elif [[ "${JOB_NAME}" == *lifecycle-agent-main-* ]]; then
      LCA_GIT_BRANCH="main"
    else
      LCA_GIT_BRANCH="main"
    fi
  fi
fi

echo "Creating seed script..."
cat <<EOF > ${SHARED_DIR}/create_seed.sh
#!/bin/bash
set -euo pipefail

export PULL_SECRET=\$(<${PULL_SECRET_FILE})
export BACKUP_SECRET=\$(<${BACKUP_SECRET_FILE})
export SEED_VM_NAME="${SEED_VM_NAME}"
export SEED_VERSION="${SEED_VERSION}"
export LCA_OPERATOR_BUNDLE_IMAGE="${OO_BUNDLE}"
export CI_LCA_GIT_REF="${CI_LCA_GIT_REF}"
export CI_LCA_GIT_PULL="${CI_LCA_GIT_PULL}"
export LCA_GIT_REPO="https://github.com/openshift-kni/lifecycle-agent"
export LCA_GIT_BRANCH="${LCA_GIT_BRANCH:-main}"
export SEED_RELEASE_IMAGE="${RELEASE_IMAGE}"
export RECERT_IMAGE="${RECERT_IMAGE}"
export SEED_FLOATING_TAG="${SEED_FLOATING_TAG}"
export REGISTRY_AUTH_FILE="${BACKUP_SECRET_FILE}"
export IP_STACK="${IP_STACK}"
export OADP_FBC_IMAGE="${OADP_FBC_IMAGE}"
# Default capacity is 140GB and disk pressure is observed, which leads to pods
# pending, both during installation and e2e tests.
export DISK_GB=200

# Sets oc and kubectl from the specified OCP release version.
set_openshift_clients() {
  local release_image=\${1}

  mkdir tools && cd tools && echo \${PULL_SECRET} > ./auth.json
  oc adm release -a ./auth.json extract --tools \${release_image}
  tar xzf openshift-client-linux-\$(oc adm release -a ./auth.json info \${release_image} -ojson | jq -r .metadata.version).tar.gz
  sudo mv oc kubectl /usr/local/bin
  cd -
  rm -rf ./tools
}

# Sets the docker config.json file from the PULL_SECRET_FILE, as it is used by
# operator-sdk to pull the pipeline's operator bundle image. More recent
# versions of the operator-sdk use the REGISTRY_AUTH_FILE environment variable,
# until then we can use the docker config file.
#
# https://github.com/operator-framework/operator-registry/blob/6c602841934d6e154e38c0574cc140471dc063e6/pkg/image/containerdregistry/resolver.go#L105-L115
# https://github.com/operator-framework/operator-registry/blob/5e23ef594a41e6c8ce843d48b22715319c684dff/pkg/image/containerdregistry/resolver.go#L45-L47
set_docker_config_file() {
  mkdir -p \${HOME}/.docker/ && cp ${PULL_SECRET_FILE} \${HOME}/.docker/config.json
}

set_openshift_clients \${SEED_RELEASE_IMAGE}

cd ${remote_workdir}/ib-orchestrate-vm

# Create the seed vm
# openshift-install prints the kubeadmin password when the install completes. The leak filter on
# the CI bucket then replaces this whole log with a placeholder, so mask it.
make seed-vm-create wait-for-seed 2>&1 | sed -u -E 's/(and password: [^A-Za-z0-9]*)[A-Za-z0-9]{5}(-[A-Za-z0-9]{5}){3}/\1REDACTED/'

if [[ "${CREATE_CLUSTER_ONLY}" == "true" ]]; then
  echo "CREATE_CLUSTER_ONLY was specified, exiting"
  exit 0
fi

set_docker_config_file

# Prepare the seed vm for seed image creation
make seed-cluster-prepare

# Create and push the seed image
echo "Generating the seed image using OCP ${SEED_VERSION} as ${SEED_IMAGE}:${SEED_IMAGE_TAG}"
SECONDS=0
make trigger-seed-image-create SEED_IMAGE=${SEED_IMAGE}:${SEED_IMAGE_TAG}

echo "Waiting 5 minutes for seed creation to finish"
# These timings are specific to this CI setup and subvert a bug that causes oc wait to never return
# This results in a timeout on the job even though the process may finish successfully
sleep 5m
until oc --kubeconfig ${seed_kubeconfig} wait --timeout 5m seedgenerator seedimage --for=condition=SeedGenCompleted=true; do \
  seedgen_conditions=\$(oc --kubeconfig ${seed_kubeconfig} get seedgenerator seedimage -o jsonpath='{range .status.conditions[*]}{.type}={.status} reason={.reason} message={.message}{"\n"}{end}' 2>/dev/null || true); \
  echo "\${seedgen_conditions}"; \
  if echo "\${seedgen_conditions}" | grep -q '^SeedGenCompleted=False reason=Failed'; then \
    echo "Seed generation failed, not waiting any longer"; \
    exit 1; \
  fi; \
  echo "Cluster unavailable. Waiting 5 minutes and then trying again..."; \
  sleep 1m; \
done;

t_seed_create=\$SECONDS
echo "Seed creation took \${t_seed_create} seconds"

if [[ ! -z "\${SEED_FLOATING_TAG}" ]]; then
  echo "Adding floating tag '${SEED_FLOATING_TAG}' to the seed image"
  skopeo copy "docker://${SEED_IMAGE}:${SEED_IMAGE_TAG}" "docker://${SEED_IMAGE}:${SEED_FLOATING_TAG}"
fi
EOF

chmod +x ${SHARED_DIR}/create_seed.sh

echo "Transfering seed script..."
echo ${SHARED_DIR}
scp "${SSHOPTS[@]}" ${SHARED_DIR}/create_seed.sh $ssh_host_ip:$remote_workdir

echo "Creating the seed..."
ssh "${SSHOPTS[@]}" $ssh_host_ip "${remote_workdir}/create_seed.sh"
