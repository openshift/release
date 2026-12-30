#!/bin/bash
set -euo pipefail
export KUBECONFIG="${SHARED_DIR}/kubeconfig"
# shellcheck disable=SC1091
source "${SHARED_DIR}/packet-conf.sh"
# shellcheck disable=SC1091
source "${SHARED_DIR}/proxy-conf.sh"
[[ $PROXYPORT =~ ^[0-9]{1,5}$ ]]
connect() { timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/$2"' -- "$IP" "$PROXYPORT" 2>/dev/null; }
if ! connect; then
  printf -v remote '%q ' bash -s -- "$PROXYPORT"
  ssh "${SSHOPTS[@]}" "root@$IP" "$remote" <<'REMOTE'
set -euo pipefail
port=$1
# The stock workflow owns Squid and its ACLs. Only adjust the ingress
# firewall if its listener works on the host and is on the stock port.
[[ $port == 8213 ]] || { echo 'SNO proxy: broker port differs from stock listener; not changing firewall.' >&2; exit 1; }
timeout 5 bash -c 'exec 3<>"/dev/tcp/127.0.0.1/$1"' -- "$port" ||
  { echo 'SNO proxy: no working listener on the leased host.' >&2; exit 1; }
read -r peer _ local_addr _ <<< "$SSH_CONNECTION"
[[ $peer =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ && $local_addr =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]
iface=$(ip -o -4 addr show | awk -v addr="$local_addr" '{split($4,a,"/"); if (a[1]==addr) {print $2; exit}}')
[[ -n $iface ]] || { echo 'SNO proxy: cannot locate SSH ingress interface.' >&2; exit 1; }
zone=$(firewall-cmd --get-zone-of-interface="$iface" 2>/dev/null) || zone=$(firewall-cmd --get-default-zone)
[[ -n $zone && $zone != 'no zone' ]] || zone=$(firewall-cmd --get-default-zone)
rule="rule family=ipv4 source address=$peer/32 port port=$port protocol=tcp accept"
firewall-cmd --zone="$zone" --add-rich-rule="$rule" --timeout=6h >/dev/null
printf '%s\n' 'SNO proxy: added a temporary rule limited to this CI step’s observed IPv4 egress.'
REMOTE
  connect || { echo 'SNO proxy: CI still cannot reach the stock listener after scoped host firewall check.' >&2; exit 1; }
fi
oc --request-timeout=15s get --raw=/readyz >/dev/null
printf '%s\n' 'SNO proxy: stock kubeconfig reached a ready API.'
