#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

echo "************ assisted common gather command ************"

# shellcheck disable=SC2154
cat > gather_logs.yaml <<-'EOF'
- name: Gather logs and debug information and save them for debug purpose
  hosts: all
  vars:
    LOGS_DIR: /tmp/artifacts
    GATHER_CAPI_LOGS: "{{ lookup('env', 'GATHER_CAPI_LOGS') }}"
    CLUSTER_GATHER:
      - "{{ (lookup('env', 'SOSREPORT') == 'true') | ternary('--sosreport','', '') }}"
      - "{{ (lookup('env', 'MUST_GATHER') == 'true') | ternary('--must-gather','', '') }}"
      - "{{ (lookup('env', 'GATHER_ALL_CLUSTERS') == 'true') | ternary('--download-all','', '') }}"
  tasks:
    - name: Gather logs and debug information from all hosts
      block:
      - name: Ensure LOGS_DIR exists
        ansible.builtin.file:
          path: "{{ LOGS_DIR }}"
          state: directory
          mode: '0755'

      # setsid is there to workaround an issue with virsh hanging when running in background
      # https://serverfault.com/questions/1105733/virsh-command-hangs-when-script-runs-in-the-background
      - name: Gather sosreport from all hosts
        ansible.builtin.command: >-
          setsid sos report --batch --tmp-dir "{{ LOGS_DIR }}" --all-logs
            -o memory,container_log,filesys,kvm,libvirt,logs,networkmanager,networking,podman,processor,rpm,sar,virsh,dnf
            -k podman.all -k podman.logs
        ignore_errors: true

      # Strip libvirt auth token from sosreport archives. The libvirt plugin
      # collects /run/libvirt/ which includes the daemon authentication token
      # at /run/libvirt/common/system.token — sensitive data that must not
      # appear in CI artifacts.
      - name: Strip libvirt system.token from sosreport archives
        ansible.builtin.shell: |
          for sos_tar in {{ LOGS_DIR }}/sosreport-*.tar.xz; do
            [ -f "$sos_tar" ] || continue
            if tar tf "$sos_tar" | grep -F "run/libvirt/common/system.token" >/dev/null; then
              tmpdir=$(mktemp -d)
              tar xf "$sos_tar" -C "$tmpdir"
              find "$tmpdir" -path "*/run/libvirt/common/system.token" -delete
              tar cf - -C "$tmpdir" . | xz > "${sos_tar}.new" && mv "${sos_tar}.new" "$sos_tar"
              rm -rf "$tmpdir"
              echo "Stripped system.token from $sos_tar"
            fi
          done
        ignore_errors: true

    - name: Gather logs and debug information from primary host
      block:
      - name: Copy terraform log
        ansible.builtin.copy:
          remote_src: true
          src: /home/assisted/build/terraform/
          dest: "{{ LOGS_DIR }}"

      - name: Copy junit report files
        ansible.builtin.copy:
          remote_src: true
          src: /home/assisted/reports
          dest: "{{ LOGS_DIR }}"

      - name: Check minikube kubeconfig file existence
        ansible.builtin.stat:
          path: /root/.kube/config
        register: kubeconfig

      - name: Extract assisted service logs
        ansible.builtin.shell: |
          source /root/config.sh
          make download_service_logs
        environment:
          KUBECONFIG: "/root/.kube/config"
          LOGS_DEST: "{{ LOGS_DIR }}"
        args:
          chdir: /home/assisted
        when: kubeconfig.stat.exists

      - name: Extract capi logs
        ansible.builtin.shell: |
          source /root/config.sh
          make download_capi_logs
        environment:
          KUBECONFIG: "/root/.kube/config"
          LOGS_DEST: "{{ LOGS_DIR }}"
        args:
          chdir: /home/assisted
        when: kubeconfig.stat.exists and GATHER_CAPI_LOGS == "true"

      - name: Print CLUSTER_GATHER value
        ansible.builtin.debug:
          msg: "CLUSTER_GATHER = {{ CLUSTER_GATHER }}"

      - name: Download cluster logs
        ansible.builtin.shell: |
          source /root/config.sh
          make download_cluster_logs
        environment:
          ADDITIONAL_PARAMS: "{{ CLUSTER_GATHER | join(' ') }}"
          KUBECONFIG: "/root/.kube/config"
          LOGS_DEST: "{{ LOGS_DIR }}"
        args:
          chdir: /home/assisted

      - name: Find spoke cluster kubeconfig files
        ansible.builtin.find:
          paths: "{{ LOGS_DIR }}"
          patterns: "*_kubeconfig.yaml"
          recurse: true
        register: spoke_kubeconfig_files

      - name: Collect spoke cluster operator logs
        ansible.builtin.shell: |
          set +e
          KUBECONFIG="{{ item.path }}"
          CLUSTER_NAME=$(basename "{{ item.path }}" _kubeconfig.yaml)
          DEST="{{ LOGS_DIR }}/spoke_logs_${CLUSTER_NAME}"
          mkdir -p "${DEST}"

          echo "=== Collecting operator logs for ${CLUSTER_NAME} ==="

          # --- /etc/hosts setup ---
          # The download_cluster_logs Python script calls config_etc_hosts()
          # inside a skipper container, so those entries are not visible here.
          # Extract the API VIP from the AgentClusterInstall JSON artifact
          # and the API hostname from the kubeconfig, then write /etc/hosts.
          API_VIP=$(python3 -c "
          import json, glob, sys
          for f in glob.glob('{{ LOGS_DIR }}/agentclusterinstall_*${CLUSTER_NAME}*.json'):
              with open(f) as fh:
                  aci = json.load(fh)
                  vip = aci.get('status', {}).get('apiVIP')
                  if not vip:
                      vips = aci.get('spec', {}).get('apiVIPs', [])
                      vip = vips[0] if vips else None
                  if vip:
                      print(vip)
                      sys.exit(0)
          sys.exit(1)
          " 2>/dev/null)

          API_HOST=$(grep -oP 'server:\s+https://\K[^:]+' "${KUBECONFIG}" 2>/dev/null)

          if [[ -n "${API_HOST}" && -n "${API_VIP}" ]]; then
              echo "${API_VIP} ${API_HOST}" >> /etc/hosts
              echo "Added /etc/hosts entry: ${API_VIP} ${API_HOST}"
          else
              echo "WARNING: Could not resolve API VIP or hostname for ${CLUSTER_NAME}"
              echo "  API_VIP=${API_VIP:-<empty>} API_HOST=${API_HOST:-<empty>}"
          fi

          # --- Cluster-wide resources ---
          kubectl --kubeconfig="${KUBECONFIG}" get clusterversion version -o yaml \
            > "${DEST}/clusterversion.yaml" 2>&1 || true

          kubectl --kubeconfig="${KUBECONFIG}" get co -o yaml \
            > "${DEST}/clusteroperators.yaml" 2>&1 || true

          kubectl --kubeconfig="${KUBECONFIG}" get routes -A -o wide \
            > "${DEST}/routes.txt" 2>&1 || true

          kubectl --kubeconfig="${KUBECONFIG}" get ingresscontroller \
            -n openshift-ingress-operator -o yaml \
            > "${DEST}/ingresscontrollers.yaml" 2>&1 || true

          kubectl --kubeconfig="${KUBECONFIG}" get nodes -o wide \
            > "${DEST}/nodes.txt" 2>&1 || true

          kubectl --kubeconfig="${KUBECONFIG}" describe nodes \
            > "${DEST}/nodes_describe.txt" 2>&1 || true

          # --- Per-namespace pod logs and events ---
          for ns in openshift-ingress \
                    openshift-ingress-operator \
                    openshift-console \
                    openshift-console-operator \
                    openshift-cluster-version \
                    openshift-authentication \
                    openshift-monitoring; do
            ns_dest="${DEST}/${ns}"
            mkdir -p "${ns_dest}"

            kubectl --kubeconfig="${KUBECONFIG}" get pods -n "${ns}" -o wide \
              > "${ns_dest}/pods.txt" 2>&1 || true

            kubectl --kubeconfig="${KUBECONFIG}" get events -n "${ns}" \
              --sort-by='.lastTimestamp' \
              > "${ns_dest}/events.txt" 2>&1 || true

            for pod in $(kubectl --kubeconfig="${KUBECONFIG}" get pods \
              -n "${ns}" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
              kubectl --kubeconfig="${KUBECONFIG}" logs "${pod}" -n "${ns}" \
                --all-containers --tail=5000 \
                > "${ns_dest}/${pod}.log" 2>&1 || true
              kubectl --kubeconfig="${KUBECONFIG}" logs "${pod}" -n "${ns}" \
                --all-containers --tail=2000 --previous \
                > "${ns_dest}/${pod}_previous.log" 2>/dev/null || true
            done
          done

          echo "=== Done collecting logs for ${CLUSTER_NAME} ==="
        loop: "{{ spoke_kubeconfig_files.files }}"
        loop_control:
          label: "{{ item.path }}"
        ignore_errors: true

      - name: Find kubeconfig files
        ansible.builtin.find:
          paths: /home/assisted/build/kubeconfig
          patterns: "*kubeconfig*"
          recurse: true
        register: kubeconfig_files

      - name: Print kubeconfig file names
        ansible.builtin.debug:
          msg: "{{ item.path | basename }}"
        loop: "{{ kubeconfig_files.files }}"
        loop_control:
          label: "{{ item.path }}"

      - name: Download service logs
        ansible.builtin.shell: |
          make download_service_logs
        environment:
          KUBECONFIG: "{{ item.path }}"
          LOGS_DEST: "{{ LOGS_DIR }}/new_cluster_{{ item.path | basename }}"
        args:
          chdir: /home/assisted
        loop: "{{ kubeconfig_files.files }}"
        loop_control:
          label: "{{ item.path }}"
      ignore_errors: yes
      when: "'primary' in group_names"

    - name: Collect and download logs from primary host
      block:
      - name: Find all log files
        ansible.builtin.find:
          paths: /home/assisted/
          patterns: "*.log"
          recurse: true
        register: log_files

      - name: Print log file names
        ansible.builtin.debug:
          msg: "{{ item.path | basename }}"
        loop: "{{ log_files.files }}"
        loop_control:
          label: "{{ item.path }}"

      - name: Copy log files
        ansible.builtin.copy:
          remote_src: true
          src: "{{ item.path }}"
          dest: "{{ LOGS_DIR }}/{{ item.path | basename }}"
        loop: "{{ log_files.files }}"
        loop_control:
          label: "{{ item.path }}"
      ignore_errors: yes
      when: "'primary' in group_names"

    - name: Collect and download logs from all hosts
      block:
      - name: Download log files
        ansible.builtin.synchronize:
          src: "{{ LOGS_DIR }}/"
          dest: "{{ lookup('env', 'ARTIFACT_DIR') }}"
          mode: pull
      ignore_errors: yes
EOF

export ANSIBLE_CONFIG="${SHARED_DIR}/ansible.cfg"
ansible-playbook gather_logs.yaml -i "${SHARED_DIR}/inventory"
