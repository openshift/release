#!/bin/bash
set -euo pipefail
umask 077
# Runs before setup: resolve the lease and reach the host on its own instead of
# sharing the qe-ssh.sh helper that setup installs for the later steps.
host_alias=${ASSISTED_QE_HOST:?No host lease}
[[ "$host_alias" =~ ^[a-z0-9][a-z0-9-]*$ ]] || { echo "Unsafe Boskos lease name: $host_alias" >&2; exit 1; }
host_file="/var/run/assisted-qe-host-mappings/$host_alias/$host_alias"
[[ -s "$host_file" ]] || { echo "Missing host mapping secret for $host_alias (expected at $host_file)" >&2; exit 1; }
host=$(cat "$host_file")
[[ "$host" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]+$ ]]
[[ "$QE_SSH_USER" =~ ^[a-z_][a-z0-9_-]*$ ]]
key=$(mktemp)
trap 'rm -f "$key"' EXIT
cp /var/run/assisted-qe/ssh-privatekey "$key"
chmod 600 "$key"
ssh_options=(-i "$key" -o BatchMode=yes -o IdentitiesOnly=yes
    -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o GlobalKnownHostsFile=/dev/null
    -o ConnectTimeout=30 -o ServerAliveInterval=30 -o ServerAliveCountMax=6)
# Commands are constructed locally with quoted, validated paths.
# shellcheck disable=SC2029
ssh "${ssh_options[@]}" "${QE_SSH_USER}@${host}" 'bash -s' <<'REMOTE'
# Equivalent of the Jenkins Infra/cleanup-all-terraform sweep
# (clean_all_virsh_resources.sh): this host is dedicated to the assisted
# QE flow, so the sweep is a full brute-force reset, not a scoped one.
# Best effort per item; the step fails only on lock or SSH errors.
set -uo pipefail
exec 200>/tmp/assisted-qe-cleanup.lock
if ! flock -x -w 300 200; then echo 'cleanup: another sweep holds the lock' >&2; exit 1; fi
warn=0
note() { echo "cleanup: $*"; }
bad() { echo "cleanup: WARNING: $*" >&2; warn=$((warn + 1)); }
user=$(id -un)

# Jenkins/RHEL runs QEMU with the logd backend so VM console output goes to
# virtlogd instead of an unmonitored console; do it idempotently, before
# the libvirt daemons are restarted at the end of this sweep.
if ! sudo -n grep -qE '^\s*stdio_handler\s*=\s*"?logd"?' /etc/libvirt/qemu.conf 2>/dev/null; then
    if sudo -n sed -i -E '/^\s*stdio_handler\s*=/d' /etc/libvirt/qemu.conf 2>/dev/null \
        && printf 'stdio_handler = "logd"\n' | sudo -n tee -a /etc/libvirt/qemu.conf >/dev/null 2>&1; then
        note 'set stdio_handler=logd in /etc/libvirt/qemu.conf'
    else
        bad 'could not set stdio_handler=logd in /etc/libvirt/qemu.conf'
    fi
fi

# Jenkins strips the LIBVIRT_FWI/LIBVIRT_FWO REJECT rules before every run;
# the test networks rely on that FORWARD policy. Mirror it under the same
# lock the Jenkins job uses.
(
    flock 3
    sudo -n iptables -S 2>/dev/null \
        | grep -E "LIBVIRT_FW[IO] .* REJECT" \
        | sed -e 's/^-A/iptables -D/g' -e 's/$/ || true/g' \
        | sudo -n sh
) 3>/tmp/iptables.lock && note 'removed libvirt REJECT rules' \
    || bad 'could not remove libvirt REJECT rules'

virsh_del_by_net() {
    local net=$1
    local ips prefix ip6s subnet6 line vm vm_nets bridge
    ips=$(sudo -n virsh net-dumpxml "$net" 2>/dev/null | sed -n -E "s/.*<ip[^>]*address='([0-9.]+)'.*/\1/p")
    ip6s=$(sudo -n virsh net-dumpxml "$net" 2>/dev/null | sed -n -E "s/.*family='ipv6'[^>]*address='([^']+)'.*/\1/p")

    for vm in $(sudo -n virsh list --all --name 2>/dev/null || true); do
        vm_nets=$(sudo -n virsh dumpxml "$vm" 2>/dev/null | sed -n -E "s/.*(network|bridge)='([^']+)'.*/\2/p" | sort -u)
        if [[ -z "$vm_nets" ]] || echo "$vm_nets" | grep -qxF "$net"; then
            sudo -n virsh destroy "$vm" 2>/dev/null || true
            sudo -n virsh undefine "$vm" --nvram --remove-all-storage 2>/dev/null \
                || sudo -n virsh undefine "$vm" --remove-all-storage 2>/dev/null \
                || sudo -n virsh undefine "$vm" 2>/dev/null \
                || bad "could not undefine domain $vm"
            note "undefined domain $vm (network $net)"
        fi
    done

    for ip in $ips; do
        prefix=${ip%.*}
        # Delete FORWARD rules for these subnets, highest line first.
        for line in $(sudo -n iptables -L FORWARD --line-numbers 2>/dev/null | grep -F "${prefix}." | awk '{print $1}' | sort -rn); do
            sudo -n iptables -D FORWARD "$line" 2>/dev/null || true
        done
        sudo -n sed -i -e "/${prefix}/d" /etc/NetworkManager/dnsmasq.d/openshift.conf 2>/dev/null || true
    done
    if [[ -n "$ip6s" ]]; then
        for ip in $ip6s; do
            subnet6=$(echo "$ip" | cut -d: -f1-3)
            for line in $(sudo -n ip6tables -L FORWARD --line-numbers 2>/dev/null | grep -F "$subnet6" | awk '{print $1}' | sort -rn); do
                sudo -n ip6tables -D FORWARD "$line" 2>/dev/null || true
            done
            sudo -n sed -i -e "/${subnet6}/d" /etc/NetworkManager/dnsmasq.d/openshift.conf 2>/dev/null || true
        done
    fi

    sudo -n rm -f "/etc/NetworkManager/dnsmasq.d/${net}.conf" || true

    bridge=$(sudo -n virsh net-dumpxml "$net" 2>/dev/null | sed -n -E "s/.*<bridge name='([^']+)'.*/\1/p" | head -1)
    sudo -n virsh net-destroy "$net" 2>/dev/null || true
    if sudo -n virsh net-undefine "$net"; then
        note "undefined network $net"
        [[ -n "$bridge" ]] && sudo -n ip link delete "$bridge" 2>/dev/null || true
    else
        bad "could not undefine network $net"
    fi
}

# 1. Delete every non-default, non-baremetal network and the VMs on them.
for net in $(sudo -n virsh net-list --all --name 2>/dev/null || true); do
    case "$net" in
        ''|default|baremetal) continue ;;
    esac
    virsh_del_by_net "$net"
done

# 2. Orphan VMs whose network is gone (except baremetal).
netx_remaining=$(sudo -n virsh net-list --all --name 2>/dev/null || true)
for vm in $(sudo -n virsh list --all --name 2>/dev/null || true); do
    vm_net=$(sudo -n virsh dumpxml "$vm" 2>/dev/null | sed -n -E "s/.*(network|bridge)='([^']+)'.*/\2/p" | head -1)
    if [[ -n "$vm_net" && "$vm_net" != 'baremetal' ]] && ! echo "$netx_remaining" | grep -qxF "$vm_net"; then
        sudo -n virsh destroy "$vm" 2>/dev/null || true
        sudo -n virsh undefine "$vm" --nvram --remove-all-storage 2>/dev/null \
            || sudo -n virsh undefine "$vm" --remove-all-storage 2>/dev/null \
            || sudo -n virsh undefine "$vm" 2>/dev/null \
            || bad "could not undefine orphan domain $vm"
        note "undefined orphan domain $vm"
    fi
done

# 3. Orphan volumes and empty pools (except the default pool).
for pool in $(sudo -n virsh pool-list --all --name 2>/dev/null || true); do
    [[ "$pool" == 'default' || -z "$pool" ]] && continue
    vols_used=0
    for vol in $(sudo -n virsh vol-list "$pool" 2>/dev/null | tail -n +3 | awk '{print $1}'); do
        vol_path=$(sudo -n virsh vol-path --pool "$pool" "$vol" 2>/dev/null || true)
        vol_used=false
        for vm in $(sudo -n virsh list --all --name 2>/dev/null || true); do
            vm_vols=$(sudo -n virsh dumpxml "$vm" 2>/dev/null | grep '<source.*volume=' | sed -E "s/.*volume='([^']+)'.*/\1/")
            vm_files=$(sudo -n virsh dumpxml "$vm" 2>/dev/null | grep '<source.*file=' | sed -E "s/.*file='([^']+)'.*/\1/")
            if [[ "$vm_vols" == *"$vol"* ]] || { [[ -n "$vol_path" ]] && [[ "$vm_files" == *"$vol_path"* ]]; }; then
                vol_used=true
                break
            fi
        done
        if $vol_used; then
            vols_used=$((vols_used + 1))
        else
            sudo -n virsh vol-delete --pool "$pool" "$vol" >/dev/null 2>&1 && note "deleted volume $vol from pool $pool" || bad "could not delete volume $vol from pool $pool"
        fi
    done
    remaining=$(sudo -n virsh vol-list "$pool" 2>/dev/null | tail -n +3 | awk '{print $1}' | wc -l)
    if (( remaining <= 1 )) && (( vols_used == 0 )); then
        sudo -n virsh pool-destroy "$pool" >/dev/null 2>&1 || true
        sudo -n virsh pool-delete "$pool" >/dev/null 2>&1 || true
        sudo -n virsh pool-undefine "$pool" >/dev/null 2>&1 && note "undefined pool $pool" || bad "could not undefine pool $pool"
    fi
done

# 4. Orphan *-iso-<uuid>.img files in the default pool.
for vol in $(sudo -n virsh vol-list default 2>/dev/null | tail -n +3 | awk '{print $1}' | grep -- '-iso-' || true); do
    uuid=$(echo "$vol" | sed -E 's/.*-iso-([0-9a-f-]+)\.img/\1/')
    if ! sudo -n virsh list --all --uuid 2>/dev/null | grep -qF "$uuid"; then
        sudo -n virsh vol-delete --pool default "$vol" >/dev/null 2>&1 && note "deleted orphan iso volume $vol" || bad "could not delete iso volume $vol"
    fi
done

# 5. Terraform state left by crashed runs (Jenkins kept it in ~/.tf_data).
shopt -s nullglob
for tf in "$HOME/.tf_data"/*.tfstate* /var/tmp/terraform-assisted.tfstate*; do
    sudo -n rm -f "$tf" && note "removed stale terraform state $tf" || bad "could not remove $tf"
done
shopt -u nullglob

# 6. Top-level /tmp and /var/tmp entries owned by this user or root.
# Jenkins removed all $USER-owned entries; we extend to root-owned debris
# from containerized runs, excluding systemd-private dirs, the network
# owner file, and our own lock file.
for fldr in /tmp /var/tmp; do
    while IFS= read -r -d '' p; do
        base=$(basename "$p")
        case "$base" in
            systemd-private-*|.X11-unix|.XIM-unix|.ICE-unix|.font-unix|factory_clusters_net_owner|assisted-qe-cleanup.lock) continue ;;
        esac
        if sudo -n rm -rf "$p"; then
            note "removed $p"
        else
            bad "could not remove $p"
        fi
    done < <(find "$fldr" -mindepth 1 -maxdepth 1 \( -user "$user" -o -user root \) -print0 2>/dev/null)
done

# 7. Baremetal/provisioning bridges left behind by containerized runs.
if [[ "$user" == 'kni' || "$user" == 'knm' || "$user" == 'root' ]]; then
    for net_bridge in $(ip link show 2>/dev/null | awk -F': ' '$1 ~ /^[0-9]+$/ {print $2}' | grep -E 'baremetal-|provision' || true); do
        con=$(sudo -n nmcli -t -f NAME,DEVICE conn show 2>/dev/null | grep ":${net_bridge}$" | cut -d: -f1 || true)
        [[ -n "$con" ]] && sudo -n nmcli con delete "$con" 2>/dev/null || true
        sudo -n ip link delete "$net_bridge" 2>/dev/null || true
        sudo -n rm -rf /etc/NetworkManager/dnsmasq.d/${net_bridge}*.conf 2>/dev/null || true
        stripped=${net_bridge%@*}
        sudo -n ip link delete "$stripped" 2>/dev/null || true
        sudo -n rm -rf /etc/NetworkManager/dnsmasq.d/${stripped}*.conf 2>/dev/null || true
    done
    sudo -n rm -f /etc/NetworkManager/dnsmasq.d/openshift.conf 2>/dev/null || true
fi

# 8. Podman: user cache, then root cache. Keep the infra sidecar images and
# containers Jenkins always preserved.
podman ps -a -q 2>/dev/null | xargs -r podman rm -f >/dev/null 2>&1 || true
podman images -q 2>/dev/null | xargs -r podman rmi -f >/dev/null 2>&1 || true
podman system prune -f -a --volumes >/dev/null 2>&1 || bad 'user podman prune failed'
sudo -n podman ps -a --format '{{.ID}} {{.Image}} {{.Names}}' 2>/dev/null \
    | grep -vE 'tinyproxy|sushy|httpd|minio|nexus|haproxy' | awk '{print $1}' \
    | xargs -r sudo -n podman rm -f >/dev/null 2>&1 || true
sudo -n podman images --format '{{.Repository}}:{{.Tag}} {{.ID}}' 2>/dev/null \
    | grep -vE 'proxy|sushy|httpd|minio|nexus|haproxy' | awk '{print $2}' \
    | xargs -r sudo -n podman rmi -f >/dev/null 2>&1 || true
sudo -n podman system prune -f -a --volumes >/dev/null 2>&1 || bad 'root podman prune failed'

# 9. $HOME sweep, mirroring the Jenkins job.
for target in "$HOME/${user}-registry" "$HOME"/clusterconfigs* "$HOME"/acm* \
              "$HOME"/assisted* "$HOME"/clusterimageset "$HOME"/nfs-pv-shares; do
    [[ -e "$target" ]] || continue
    sudo -n rm -rf "$target" && note "removed $target" || bad "could not remove $target"
done

# 10. Leaked pre-relocation run workspaces, older than a day. The fresh
# workspace for this run (now under /var/tmp/assisted-qe) is allocated by
# setup after cleanup finishes; artifacts archives are kept for forensics.
if [[ -d "$HOME/prow-assisted-qe" ]]; then
    find "$HOME/prow-assisted-qe" -maxdepth 1 -mindepth 1 -type d -name 'run.*' -mmin +1440 \
        -exec sudo -n rm -rf {} + || bad 'could not remove old workspaces'
fi

# 11. dnsmasq instances serving dead networks.
ps -ef 2>/dev/null | grep [d]nsmasq | awk '{print $2}' | xargs -r sudo -n kill -9 2>/dev/null || true

# 12. Restart the libvirt modular daemons (and libvirtd when it is in use).
sudo -n systemctl restart virtqemud virtnetworkd virtstoraged virtnodedevd virtproxyd virtinterfaced 2>/dev/null || true
if sudo -n systemctl is-active --quiet libvirtd 2>/dev/null; then
    sudo -n systemctl restart libvirtd 2>/dev/null || bad 'could not restart libvirtd'
fi
sudo -n virsh -c qemu:///system uri >/dev/null 2>&1 || bad 'virsh qemu:///system uri check failed'

# 13. NetworkManager picks up the removed dnsmasq config; haproxy (the old
# host-side LB) is stopped and disabled.
sudo -n systemctl restart NetworkManager 2>/dev/null || bad 'could not restart NetworkManager'
sudo -n systemctl stop haproxy 2>/dev/null || true
sudo -n systemctl disable haproxy 2>/dev/null || true

if (( warn > 0 )); then
    echo "cleanup: finished with $warn warning(s); see above"
else
    echo "cleanup: done"
fi
REMOTE
