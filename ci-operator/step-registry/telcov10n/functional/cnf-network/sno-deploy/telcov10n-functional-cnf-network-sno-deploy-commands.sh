#!/bin/bash
set -euo pipefail
cd /eco-ci-cd
ansible_tmp=$(mktemp -d /tmp/sno-ansible.XXXXXXXX)
export ANSIBLE_HOME="$ansible_tmp" ANSIBLE_LOCAL_TEMP="$ansible_tmp" ANSIBLE_REMOTE_TEMP=/tmp ANSIBLE_SSH_CONTROL_PATH_DIR="$ansible_tmp/cp"
test -s /var/sno-ssh/known_hosts
ansible-playbook -i localhost, -c local playbooks/cnf/assemble-prow-sno-inventory.yaml \
  -e sno_inventory_include_master=true
inventory=./inventories/ocp-deployment/build-inventory.py
test "$CLUSTER_NAME" = kni-qe-136
test "$VERSION" = 5.0
test "$DISCONNECTED" = true
[[ "$MULTISTAGE_PARAM_OVERRIDE_RELEASE_AGE_MAX_DAYS" =~ ^[1-9][0-9]*$ ]]
ansible-playbook -i "$inventory" playbooks/cnf/preflight-prow-sno-install.yaml \
  -e "cluster_name=$CLUSTER_NAME" -e "release=$VERSION" -e disconnected=true \
  -e "release_age_max_days=$MULTISTAGE_PARAM_OVERRIDE_RELEASE_AGE_MAX_DAYS" \
  -e "sno_allow_reinstall=$SNO_ALLOW_REINSTALL" \
  -e sno_preserve_registry=true -e sno_prow_secure_manifests=true
resolved_release=$(cat "${SHARED_DIR}/sno_release_pullspec")
[[ "$resolved_release" =~ ^quay\.io/openshift-release-dev/ocp-release:[a-zA-Z0-9._-]+-x86_64$ ]]
ansible-playbook -i "$inventory" playbooks/deploy-ocp-sno.yml \
  -e "cluster_name=$CLUSTER_NAME" -e "release=$resolved_release" -e disconnected=true \
  -e "release_age_max_days=$MULTISTAGE_PARAM_OVERRIDE_RELEASE_AGE_MAX_DAYS" \
  -e sno_preserve_registry=true -e sno_prow_secure_manifests=true
cat /proc/sys/kernel/random/uuid > "${SHARED_DIR}/sno_run_id"
