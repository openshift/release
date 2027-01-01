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
  if ! connect; then
    echo 'SNO proxy: CI still cannot reach the stock listener after scoped host firewall check.' >&2
    # Distinguish packets missing at the host from packets arriving but not
    # completing TCP. Never print headers, source addresses, or payloads.
    result=$(mktemp)
    trap 'rm -f -- "$result"' EXIT
    printf -v remote '%q ' bash -s -- "$PROXYPORT"
    timeout 50 ssh "${SSHOPTS[@]}" "root@$IP" "$remote" >"$result" 2>/dev/null <<'CAPTURE' &
set -euo pipefail
command -v tcpdump >/dev/null || timeout 30 dnf -q -y install tcpdump >/dev/null 2>&1 || exit 1
read -r _ _ local_addr _ <<< "$SSH_CONNECTION"
[[ $local_addr =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
port=$1
endpoint="${local_addr}.${port}"
timeout -s INT 12 tcpdump -i any -nn -q -l -s 64 \
  "tcp and ((dst host $local_addr and dst port $port and tcp[tcpflags] & (tcp-syn|tcp-ack) = tcp-syn) or (src host $local_addr and src port $port and tcp[tcpflags] & (tcp-syn|tcp-ack) = (tcp-syn|tcp-ack)))" >"$work/count" 2>"$work/status" &
observer=$!
for ((i=0; i<30; i++)); do
  if grep -q 'listening on ' "$work/status"; then echo READY; break; fi
  kill -0 "$observer" 2>/dev/null || exit 1
  sleep 0.1
done
rc=0
wait "$observer" || rc=$?
[[ $rc == 0 || $rc == 124 ]]
awk -v endpoint="$endpoint" '
    { for (i=2; i<NF; i++) if ($i==">") {
        if ($(i+1)==endpoint ":") syn++;
        else if ($(i-1)==endpoint) synack++;
        else unexpected++;
      }
    }
    END { if (!unexpected && NR==syn+synack) printf "HANDSHAKE %d %d\n", syn, synack }
' "$work/count"
CAPTURE
    observer=$!
    ready=false
    for ((i=0; i<38; i++)); do
      if ! kill -0 "$observer" 2>/dev/null; then break; fi
      if grep -qx READY "$result"; then ready=true; break; fi
      sleep 1
    done
    [[ $ready != true ]] || connect || true
    wait "$observer" || true
    if [[ $ready == true ]]; then
      counts=$(awk '/^HANDSHAKE [0-9]+ [0-9]+$/{syn=$2; synack=$3} END{if(syn!="") print syn, synack}' "$result")
      if [[ -n $counts ]]; then
        read -r syn synack <<< "$counts"
        printf 'SNO proxy: packets during probe: inbound SYN=%s outbound SYN-ACK=%s\n' "$syn" "$synack" >&2
      else
        echo 'SNO proxy: listener packet counts unavailable.' >&2
      fi
    else
      echo 'SNO proxy: inbound SYN observation unavailable.' >&2
    fi
    exit 1
  fi
fi
oc --request-timeout=15s get --raw=/readyz >/dev/null
printf '%s\n' 'SNO proxy: stock kubeconfig reached a ready API.'
