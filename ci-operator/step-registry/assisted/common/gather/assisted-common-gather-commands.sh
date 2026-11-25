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

          echo "=== keepalived container logs ==="
          KA=$($SSH sudo crictl ps -a --name keepalived -q 2>/dev/null | head -1)
          if [ -n "$KA" ]; then
            $SSH sudo crictl logs "$KA" 2>&1 | tail -100
          else
            echo "(no keepalived container found)"
          fi

          # 1. ARP diagnostics — the key missing test
          echo "=== ARP table ==="
          $SSH arp -n 2>&1 || echo "(failed)"

          echo "=== ARP for VIP (L2 reachability test) ==="
          $SSH arping -c 3 -I ens3 192.168.127.100 2>&1 || \
          $SSH arping -c 3 -I br-ex 192.168.127.100 2>&1 || echo "(arping failed)"

          # 2. ARP sysctl settings on bootstrap — could suppress ARP replies
          echo "=== ARP sysctls ==="
          $SSH sysctl net.ipv4.conf.all.arp_ignore \
            net.ipv4.conf.all.arp_filter \
            net.ipv4.conf.all.arp_announce 2>&1 || echo "(failed)"

          # 3. Static pod manifests — are keepalived/haproxy even configured?
          echo "=== Static pod manifests ==="
          $SSH sudo ls -la /etc/kubernetes/manifests/ 2>&1 || echo "(failed)"
          $SSH sudo cat /etc/kubernetes/manifests/keepalived.yaml 2>&1 || echo "(no keepalived manifest)"
          $SSH sudo cat /etc/kubernetes/manifests/haproxy.yaml 2>&1 || echo "(no haproxy manifest)"

          # 4. How the VIP is managed — systemd units
          echo "=== VIP-related systemd units ==="
          $SSH systemctl list-units --no-pager '*vip*' '*keepalived*' '*haproxy*' 2>&1 || echo "(failed)"
          $SSH sudo journalctl --no-pager -n 50 -u vip-manager.service 2>&1 || echo "(no vip-manager)"

          # 5. Firewall rules — could block port 22623
          echo "=== nftables rules ==="
          $SSH sudo nft list ruleset 2>&1 | head -50 || echo "(no nft)"

          # 6. Bootstrap ignition check — was keepalived configured?
          echo "=== Bootstrap marker files ==="
          $SSH ls -la /opt/openshift/ 2>&1 || echo "(failed)"
          $SSH sudo cat /etc/kubernetes/bootstrap-configs/ 2>&1 || echo "(failed)"

          # 7. Disk I/O — relevant to OCPBUGS-132798 (keepalived disk thrashing)
          echo "=== Disk usage ==="
          $SSH df -h 2>&1 || echo "(failed)"
          echo "=== Recent disk I/O errors ==="
          $SSH dmesg 2>&1 | grep -iE 'I/O error|ext4|xfs|blk_update' | tail -20 || echo "(none)"

          echo "=== VIP timing: keepalived/runtimecfg journal (full) ==="
          $SSH sudo journalctl --no-pager -u keepalived.service 2>&1 | tail -100 || echo "(no keepalived service)"
          $SSH sudo journalctl --no-pager --grep="VIP|vip|192.168.127.100" 2>&1 | tail -50 || echo "(no VIP journal entries)"

          echo "=== VIP timing: baremetal-runtimecfg container logs ==="
          RC=$($SSH sudo crictl ps -a --name baremetal-runtimecfg -q 2>/dev/null | head -1)
          if [ -n "$RC" ]; then
            $SSH sudo crictl logs "$RC" 2>&1 | tail -200
          else
            echo "(no baremetal-runtimecfg container)"
            # Try podman (bootstrap uses podman, not CRI-O)
            $SSH sudo podman logs \$(sudo podman ps -a --format '{% raw %}{{.ID}} {{.Names}}{% endraw %}' 2>/dev/null | grep -i runtimecfg | head -1 | awk '{print \$1}') 2>&1 | tail -200 || echo "(no podman runtimecfg either)"
          fi

          echo "=== VIP timing: ip addr history (dmesg network events) ==="
          $SSH dmesg 2>&1 | grep -iE 'ens3|br-ex|vip|link.*up|carrier' | tail -30 || echo "(failed)"

          echo "=== VIP timing: when was the VIP interface created? ==="
          $SSH ip -d addr show label '*vip*' 2>&1 || echo "(no vip label found)"
          $SSH sudo journalctl --no-pager -k --grep="ens3|vip" 2>&1 | tail -20 || echo "(failed)"

          echo "=== installer.logs timestamps (ignition fetch attempts) ==="
          $SSH sudo cat /var/log/installer.logs 2>&1 | grep -E 'config/master|22623|no route' | head -20 || \
          $SSH sudo find /var/log /opt -name 'installer.logs' -exec grep -l '22623' {} \; 2>/dev/null | head -1 | xargs head -50 2>&1 || echo "(no installer.logs)"

          echo "=== haproxy container logs ==="
          HA=$($SSH sudo crictl ps -a --name haproxy -q 2>/dev/null | head -1)
          if [ -n "$HA" ]; then
            $SSH sudo crictl logs "$HA" 2>&1 | tail -100
          else
            echo "(no haproxy container found)"
          fi

          echo "=== kubelet logs (last 200 lines) ==="
          $SSH sudo journalctl -u kubelet --no-pager -n 200 2>&1 || echo "(failed)"

          echo "=== bootkube logs (last 200 lines) ==="
          $SSH sudo journalctl -u bootkube.service --no-pager -n 200 2>&1 || echo "(no bootkube service)"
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
