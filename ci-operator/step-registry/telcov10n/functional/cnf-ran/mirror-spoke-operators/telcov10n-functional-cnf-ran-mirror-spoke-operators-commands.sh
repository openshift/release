#!/bin/bash
set -e
set -o pipefail

if [ -f "${SHARED_DIR}/skip.txt" ]; then
  echo "Detected skip.txt — skipping"
  exit 0
fi

echo "Copying inventory from SHARED_DIR"
mkdir -p /eco-ci-cd/inventories/ocp-deployment/group_vars

cp "${SHARED_DIR}/all" /eco-ci-cd/inventories/ocp-deployment/group_vars/all
cp "${SHARED_DIR}/bastions" /eco-ci-cd/inventories/ocp-deployment/group_vars/bastions
cp "${SHARED_DIR}/hypervisors" /eco-ci-cd/inventories/ocp-deployment/group_vars/hypervisors
cp "${SHARED_DIR}/nodes" /eco-ci-cd/inventories/ocp-deployment/group_vars/nodes
cp "${SHARED_DIR}/masters" /eco-ci-cd/inventories/ocp-deployment/group_vars/masters

mkdir -p /eco-ci-cd/inventories/ocp-deployment/host_vars

cp "${SHARED_DIR}/bastion" /eco-ci-cd/inventories/ocp-deployment/host_vars/bastion
cp "${SHARED_DIR}/hypervisor" /eco-ci-cd/inventories/ocp-deployment/host_vars/hypervisor
cp "${SHARED_DIR}/master0" /eco-ci-cd/inventories/ocp-deployment/host_vars/master0

KUBECONFIG_PATH="/home/telcov10n/project/generated/${CLUSTER_NAME}/auth/kubeconfig"

cd /eco-ci-cd

# Temporary IBI 4.22 workaround, applied only inside this CI step container.
# Remove this function and the job's pin after signed v4.22 pulls work again.
apply_catalog_pin() {
  local digest="${SPOKE_PROD_CATALOG_DIGEST:-}"
  [[ -n "${digest}" ]] || return 0
  if [[ "${VERSION}" != "4.22" || ! "${digest}" =~ ^sha256:[a-f0-9]{64}$ ]]; then
    echo "The temporary catalog pin requires VERSION=4.22 and a sha256 digest." >&2
    return 1
  fi

  local role_file=./playbooks/roles/ocp_operator_mirror/tasks/mirror_operators_prod.yaml
  local content rest count=0 temporary guard
  local tagged='{{ ocp_operator_mirror_prod_catalog_image_name }}:v{{ production_catalog_version | default(catalog_version) }}'
  local catalog="{'catalog': catalog_index_map[ocp_operator_mirror_prod_redhat_catalog_name], 'packages': pkgs_redhat}"
  local anchor='- name: Extract lockdown FBC digests from operators (spoke lockdown validation mode)'
  content=$(<"${role_file}")
  rest="${content}"
  while [[ "${rest}" == *"${tagged}"* ]]; do
    count=$((count + 1))
    rest="${rest#*"${tagged}"}"
  done
  if [[ "${count}" != 3 || "${content}" != *"${catalog}"* || "${content#*"${catalog}"}" == *"${catalog}"* ||
        "${content}" != *"${anchor}"* || "${content#*"${anchor}"}" == *"${anchor}"* ]]; then
    echo "Production catalog role changed; review the temporary pin before mirroring." >&2
    return 1
  fi

  guard=$(cat <<'YAML'
- name: Validate temporary IBI catalog pin scope
  ansible.builtin.assert:
    that:
      - catalog_version == '4.22'
      - (production_catalog_version | default(catalog_version)) == '4.22'
      - not (telco_kpis_lockdown_feature_enabled | default(false) | bool)
    fail_msg: The temporary IBI catalog pin requires 4.22 without catalog version overrides or lockdown mode.

YAML
  )
  # Pin all three consumers: catalog mapping, image removal and rendering.
  content="${content//"${tagged}"/"registry.redhat.io/redhat/redhat-operator-index@${digest}"}"
  content="${content/"${catalog}"/"${catalog%\}}, 'targetTag': 'v4.22'}"}"
  content="${content/"${anchor}"/"${guard}"$'\n\n'"${anchor}"}"
  temporary=$(mktemp "${role_file}.XXXXXX")
  if ! { printf '%s\n' "${content}" >"${temporary}" &&
         chmod --reference="${role_file}" "${temporary}" &&
         mv -- "${temporary}" "${role_file}"; }; then
    rm -f -- "${temporary}"
    return 1
  fi
  echo "Temporary IBI catalog pin applied; signature policy and destination tag v4.22 are preserved."
}

apply_catalog_pin

seed_catalog_args=()
if [[ "${IBU_SAVE_SEED_OADP_CATALOG_DIGEST:-false}" == "true" ]]; then
  seed_catalog_args=(--extra-vars "ocp_operator_mirror_oadp_digest_file=${SHARED_DIR}/seed-oadp-catalog.json")
fi

echo "Mirroring spoke operators (VERSION=${VERSION})"
ansible-playbook ./playbooks/deploy-ocp-operators.yml \
  -i ./inventories/ocp-deployment/build-inventory.py \
  --extra-vars "kubeconfig=${KUBECONFIG_PATH} version=${VERSION} \
  disconnected=true mirror_only=true operators='$SPOKE_OPERATORS' ocp_operator_mirror_skip_internal_registry_cleanup=true \
  arch=${SPOKE_ARCH}" \
  "${seed_catalog_args[@]}"
