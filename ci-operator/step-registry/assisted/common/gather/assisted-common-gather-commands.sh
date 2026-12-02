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

    - name: Collect bootstrap VM debug info for VIP diagnostics
      block:
      - name: Get list of running libvirt VMs
        ansible.builtin.shell: |
          echo "=== LIBVIRT VMs ==="
          virsh list --all
          echo ""
          for vm in $(virsh list --name); do
            echo "=== VM: $vm - Network info ==="
            virsh domifaddr "$vm" 2>/dev/null || echo "(no address info)"
          done
        register: vm_list

      - name: Print VM listing
        ansible.builtin.debug:
          msg: "{{ vm_list.stdout }}"

      - name: Get libvirt VM names
        ansible.builtin.command: virsh list --name
        register: vm_names

      - name: Collect debug info from each VM via SSH
        ansible.builtin.shell: |
          echo "========================================"
          echo "=== BOOTSTRAP DEBUG: {{ item }} ==="
          echo "========================================"
          IP=$(virsh domifaddr "{{ item }}" | grep -oE '192\.168\.[0-9]+\.[0-9]+' | head -1)
          if [ -z "$IP" ]; then
            echo "Could not determine IP for {{ item }}, skipping"
            exit 0
          fi
          echo "--- IP: $IP ---"
          SSH="ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 core@$IP"

          echo "=== ip addr show ==="
          $SSH ip addr show 2>&1 || echo "(failed)"

          echo "=== ip route show ==="
          $SSH ip route show 2>&1 || echo "(failed)"

          echo "=== Listening ports (ss -tlnp) ==="
          $SSH sudo ss -tlnp 2>&1 || echo "(failed)"

          echo "=== All containers (crictl ps -a) ==="
          $SSH sudo crictl ps -a 2>&1 || echo "(failed)"

          echo "=== ARP table ==="
          $SSH arp -n 2>&1 || echo "(failed)"

          echo "=== ARP for VIP (L2 reachability test) ==="
          $SSH arping -c 3 -I ens3 192.168.127.100 2>&1 || \
          $SSH arping -c 3 -I br-ex 192.168.127.100 2>&1 || echo "(arping failed)"

          echo "=== ARP sysctls ==="
          $SSH sysctl net.ipv4.conf.all.arp_ignore \
            net.ipv4.conf.all.arp_filter \
            net.ipv4.conf.all.arp_announce 2>&1 || echo "(failed)"

          echo "=== Static pod manifests ==="
          $SSH sudo ls -la /etc/kubernetes/manifests/ 2>&1 || echo "(failed)"
          $SSH sudo head -30 /etc/kubernetes/manifests/keepalived.yaml 2>&1 || echo "(no keepalived manifest)"
          $SSH sudo head -30 /etc/kubernetes/manifests/haproxy.yaml 2>&1 || echo "(no haproxy manifest)"

          echo "=== Full boot journal ==="
          $SSH sudo journalctl -b --no-pager 2>&1 || echo "(failed)"

          echo "=== dmesg ==="
          $SSH dmesg 2>&1 || echo "(failed)"

          echo "=== Release image ==="
          $SSH cat /opt/openshift/.release-image-url 2>&1 || echo "(not found)"

          echo "=== OS release ==="
          $SSH cat /etc/os-release 2>&1 || echo "(failed)"

          echo "=== Disk usage ==="
          $SSH df -h 2>&1 || echo "(failed)"

          echo "=== Failed systemd units ==="
          $SSH systemctl list-units --failed --no-pager 2>&1 || echo "(failed)"

          echo "=== rpm-ostree status ==="
          $SSH rpm-ostree status 2>&1 || echo "(failed)"
        loop: "{{ vm_names.stdout_lines | select('match', '\\S') | list }}"
        loop_control:
          label: "{{ item }}"
      ignore_errors: yes
      when: "'primary' in group_names"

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
