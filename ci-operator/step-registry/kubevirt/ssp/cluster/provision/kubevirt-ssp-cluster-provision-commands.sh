#!/bin/bash
# The service configures one target per base URL. Its POST replaces that cluster.
set +x
set -euo pipefail
umask 077
export LC_ALL=C

fail() { echo "$1" >&2; exit 1; }
action=${CLUSTER_API_ACTION:-disabled}
case "$action" in
  status|rebuild) ;;
  disabled) fail 'API step disabled. Select status or rebuild for the provisioning rehearsal.' ;;
  *) fail 'Unknown API action' ;;
esac
[[ ${CLUSTER_TYPE:-} == libvirt-s390x-vpn-virt ]] || fail 'Unexpected cluster profile'
credentials=${CLUSTER_API_CREDENTIALS_DIR:-/var/run/cluster-api}
for key in url slot ca.crt; do
  [[ -s $credentials/$key ]] || fail "Missing API credential field: $key"
done
# Never send a slot to this API. Check the leased resource locally before any call.
[[ -n ${LEASED_RESOURCE:-} && $(cat "$credentials/slot") == "$LEASED_RESOURCE" ]] || fail 'Lease does not match this API target'
url=$(cat "$credentials/url")
[[ $url =~ ^https://[a-zA-Z0-9.-]+(:[0-9]+)?(/[a-zA-Z0-9._~/-]*)?$ ]] || fail 'Expected an HTTPS base URL'
url=${url%/}
budget=${CLUSTER_API_TIMEOUT_SECONDS:-9000}
poll=${CLUSTER_API_POLL_SECONDS:-30}
[[ $budget =~ ^[1-9][0-9]{0,3}$ && $budget -le 9000 ]] || fail 'Invalid API deadline'
[[ $poll =~ ^[1-9][0-9]?$ && $poll -le 60 ]] || fail 'Invalid polling interval'

tmp=$(mktemp -d)
started=$SECONDS
outcome=failed
# shellcheck disable=SC2329 # Invoked by EXIT.
finish() {
  local rc=$?
  trap - EXIT
  rm -rf "$tmp"
  jq -n --arg action "$action" --arg outcome "$outcome" --argjson seconds "$((SECONDS-started))" \
    '{action:$action,outcome:$outcome,elapsed_seconds:$seconds}' > "${ARTIFACT_DIR:?}/provisioning-summary.json" || true
  exit "$rc"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
request() {
  local method=$1 route=$2 expected=$3 code attempt remaining
  for attempt in 1 2 3; do
    remaining=$((budget - (SECONDS - started)))
    (( remaining > 0 )) || fail 'Installer deadline exceeded'
    (( remaining <= 60 )) || remaining=60
    # No redirect following or curl retries. The POST has an empty body.
    if code=$(curl -q --silent --proto '=https' --tlsv1.2 --cacert "$credentials/ca.crt" \
      --header 'Accept: application/json' --request "$method" \
      --connect-timeout 15 --max-time "$remaining" --output "$tmp/response" \
      --write-out '%{http_code}' "$url/$route" 2>/dev/null); then
      [[ $code != "$expected" ]] || return 0
      case "$code" in
        401|403) fail 'API denied access. Confirm that this endpoint permits requests from CI without a bearer token.' ;;
        409) fail 'API reports an active rebuild. This job will not adopt it.' ;;
        5??) ;;
        *) fail 'Unexpected API HTTP status' ;;
      esac
    fi
    [[ $method == GET ]] || fail 'Rebuild result is uncertain. Check the installer before another run.'
    (( attempt < 3 && SECONDS - started + 2 < budget )) || fail 'API read failed. Check connectivity, server certificate and service status.'
    sleep 2
  done
}

read_status() {
  request GET status 200
  state=$(jq -er '.state | strings' "$tmp/response") || fail 'Missing API state'
  case "$state" in NONE|READY|REBUILDING|ERROR) ;; *) fail 'Unknown API state' ;; esac
  # Only these fixed state values are logged. Timestamps identify successive
  # installer runs in the phase file and are empty until preflight writes it.
  start=$(jq -er '.startedTimestamp | strings' "$tmp/response") || fail 'Missing installer timestamp'
  phase=$(jq -er '.phase | strings' "$tmp/response") || fail 'Missing installer phase'
  [[ -z $start || $start =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\+00:00$ ]] || fail 'Invalid installer timestamp'
}

read_status
if [[ $action == status ]]; then
  echo "HTTPS status check succeeded. Installer state: $state"
  outcome=status_read
  exit 0
fi
case "$state" in
  NONE) [[ -z $start && -z $phase ]] || fail 'Inconsistent initial installer status' ;;
  READY) [[ -n $start && $phase == complete ]] || fail 'Previous installation has no completed phase record' ;;
  *) fail 'Installer is busy or needs reconciliation' ;;
esac
previous_start=$start
request POST rebuild 202
jq -e '.state == "STARTED"' "$tmp/response" >/dev/null 2>&1 || fail 'Unrecognized rebuild acknowledgement. Check installer state.'
echo 'Rebuild accepted. Waiting for the new installation.'
run_start=''
while true; do
  read_status
  if [[ -n $run_start && $start != "$run_start" ]]; then
    fail 'Installer run changed while polling'
  fi
  case "$state" in
    REBUILDING)
      # Old phase data can briefly survive after POST, until the new workdir exists.
      if [[ -n $start && $start > $previous_start ]]; then run_start=$start; fi ;;
    READY)
      [[ -n $run_start ]] || fail 'Cannot confirm completion of this rebuild'
      if [[ $phase == complete ]]; then
        outcome=installer_complete
        echo 'Installer reported READY and complete for the observed rebuild.'
        exit 0
      fi
      # The log can indicate READY before the installer writes its last phase.
      # Give that write time to finish within the existing deadline.
      [[ $phase == finalize ]] || fail 'Unexpected phase for a ready installation' ;;
    *) fail 'Installer stopped without a successful rebuild' ;;
  esac
  (( SECONDS - started + poll < budget )) || fail 'Installer deadline exceeded. Reconcile the operation before retrying.'
  sleep "$poll"
done
