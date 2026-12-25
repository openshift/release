#!/bin/bash
set -euo pipefail
cd /eco-ci-cd
ansible_tmp=$(mktemp -d /tmp/sno-ansible.XXXXXXXX)
export ANSIBLE_HOME="$ansible_tmp" ANSIBLE_LOCAL_TEMP="$ansible_tmp" ANSIBLE_REMOTE_TEMP=/tmp ANSIBLE_SSH_CONTROL_PATH_DIR="$ansible_tmp/cp"
test -s /var/sno-ssh/known_hosts
ansible-playbook -i localhost, -c local playbooks/cnf/assemble-prow-sno-inventory.yaml
inventory=./inventories/ocp-deployment/build-inventory.py
test "$CNF_INTERFACES" = ens7f0np0,ens7f3np3
SNO_RUN_ID=$(cat "${SHARED_DIR}/sno_run_id")
[[ "${BUILD_ID}" =~ ^[1-9][0-9]*$ && "${SNO_RUN_ID}" =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]]
workdir="/home/telcov10n/project/sno-cnf-tests-prow/${BUILD_ID}-${SNO_RUN_ID}"
# Temporarily exclude DPDK in the SNO lane, preserving the CI-supplied skips.
sno_cnf_tests_skip="${CNF_TESTS_SKIP:+${CNF_TESTS_SKIP}|}[[]dpdk[]]"
ansible-playbook -i "$inventory" playbooks/cnf/deploy-run-cnf-tests-script.yaml \
  -e kubeconfig=/home/telcov10n/project/generated/kni-qe-136/auth/kubeconfig \
  -e "cnf_test_dir=${workdir}" -e "cnf_test_git_ref=${CNF_TEST_GIT_REF}" \
  -e "cnf_interfaces=${CNF_INTERFACES}" -e "features=${CNF_TESTS_FEATURES}" \
  -e "cnf_tests_skip=${sno_cnf_tests_skip}" \
  -e cnftests_git_dest=cnf-features-deploy \
  -e role_worker_cnf=workercnf -e sctp_host_non_cnf_workers=false \
  -e cnf_test_perf_test_profile=openshift-node-performance-profile \
  -e cluster_disconnected=true -e use_pull_secret=true -e dest_tls_verify=true \
  -e oo_install_ns=metallb-system -e cnf_execute_tests_in_playbook=true \
  -e cnf_isolate_multinetworkpolicy=true
