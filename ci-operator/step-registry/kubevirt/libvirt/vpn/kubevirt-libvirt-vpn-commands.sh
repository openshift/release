#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# curl a lightweight :7001 server on external + internal IP
# Expected body is configured on the OZ web server
#
# Vault (selfservice/libvirt-s390x-vpn-virt/leases): external_ip, internal_ip
EXPECTED_BODY="Hello, the connection is working. Have a nice day!"

if [[ -e /tmp/vpn/up ]]; then
  echo "VPN readiness marker present"
else
  echo "VPN readiness marker absent"
fi

response=$(mktemp)
trap 'rm -f "$response"' EXIT
# Compare the installer GET with and without the pod's proxy settings.
# Log transport metrics only; the status body can contain installer details.
probe_status() {
  local target=$1 mode=$2 result=0 metrics
  shift 2
  metrics=$(curl -q --silent --proto '=https' --tlsv1.2 --insecure "$@" \
    --header 'Accept: application/json' --request GET --connect-timeout 15 --max-time 60 \
    --output /dev/null --write-out 'http=%{http_code} connect_s=%{time_connect} total_s=%{time_total}' \
    "https://${target}:8000/status") || result=$?
  echo "$(date -u +%FT%TZ) internal GET :8000/status mode=$mode curl_exit=$result $metrics"
}

rc=0
for label in external internal; do
  target=$(cat "${CLUSTER_PROFILE_DIR}/${label}_ip")
  if [[ -z $target ]]; then
    echo "$label address missing"
    rc=1
    continue
  fi

  # Only print the interface, never the addresses from the route lookup.
  interface=$(ip route get "$target" 2>/dev/null | awk '{for (i=1; i<NF; i++) if ($i=="dev") {print $(i+1); exit}}') || interface=""
  echo "$(date -u +%FT%TZ) $label TCP/7001 interface=${interface:-unknown}"
  result=0
  metrics=$(curl -q -fs --noproxy '*' --connect-timeout 10 --max-time 20 \
    --output "$response" --write-out 'http=%{http_code} connect_s=%{time_connect} total_s=%{time_total}' \
    "http://${target}:7001/") || result=$?
  echo "$label curl_exit=$result $metrics"
  if (( result != 0 )); then
    rc=1
  elif ! grep -Fq "$EXPECTED_BODY" "$response"; then
    echo "$label unexpected response body"
    rc=1
  fi

  if [[ $label == internal ]]; then
    probe_status "$target" default
    probe_status "$target" direct --noproxy '*'
  fi
done

if [[ "${rc}" -eq 0 ]]; then
  echo "$(date +%H:%M:%S) port 7001 connectivity ok"
else
  echo "$(date +%H:%M:%S) port 7001 connectivity check failed"
fi

# Keep the pod available for live VPN inspection after the probes.
echo "Sleeping 10m for debug window..."
sleep 10m

echo "Ending test of the SSP s390x VPN environment..."
exit "${rc}"
