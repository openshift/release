#!/bin/bash
# The service configures one target per base URL. Its POST replaces that cluster.
set +x
set -euo pipefail
umask 077
export LC_ALL=C

fail() { echo "$1" >&2; exit 1; }
action=${CLUSTER_API_ACTION:-disabled}
case "$action" in
  status|reuse|rebuild) ;;
  disabled) fail 'API step disabled. Select status, reuse or rebuild for the provisioning rehearsal.' ;;
  *) fail 'Unknown API action' ;;
esac
[[ ${CLUSTER_TYPE:-} == libvirt-s390x-vpn-virt ]] || fail 'Unexpected cluster profile'
ip_file=${CLUSTER_PROFILE_DIR:?Missing cluster profile directory}/internal_ip
[[ -s $ip_file ]] || fail 'Missing cluster profile field: internal_ip'
internal_ip=$(cat "$ip_file")
[[ $internal_ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || fail 'Expected an IPv4 address in internal_ip'
IFS=. read -ra octets <<< "$internal_ip"
for octet in "${octets[@]}"; do
  [[ $octet != 0?* ]] || fail 'Unexpected leading zero in internal_ip'
  (( 10#$octet <= 255 )) || fail 'Invalid IPv4 address in internal_ip'
done
url="https://$internal_ip:8000"

budget=${CLUSTER_API_TIMEOUT_SECONDS:-9000}
poll=${CLUSTER_API_POLL_SECONDS:-120}
[[ $budget =~ ^[1-9][0-9]{0,3}$ && $budget -le 9000 ]] || fail 'Invalid API deadline'
[[ $poll =~ ^[1-9][0-9]{0,2}$ && $poll -le 300 ]] || fail 'Invalid polling interval'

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
  local method=$1 route=$2 expected=$3 accept=${4:-application/json} code attempt remaining rc reason
  for attempt in 1 2 3; do
    remaining=$((budget - (SECONDS - started)))
    (( remaining > 0 )) || fail 'Installer deadline exceeded'
    (( remaining <= 60 )) || remaining=60
    # No redirect following or curl retries. The POST has an empty body.
    echo "Sending $method /$route (attempt $attempt)"
    if code=$(curl -q --silent --proto '=https' --tlsv1.2 --insecure \
      --header "Accept: $accept" --request "$method" \
      --connect-timeout 15 --max-time "$remaining" --output "$tmp/response" \
      --write-out '%{http_code}' "$url/$route" 2>/dev/null); then
      if [[ $code == "$expected" ]]; then
        echo "$method /$route returned HTTP $code"
        return 0
      fi
      echo "$method /$route attempt $attempt: HTTP $code (expected $expected)" >&2
      case "$code" in
        401|403) fail 'API denied access. Confirm that this endpoint permits requests from CI without a bearer token.' ;;
        409) fail 'API reports an active rebuild. This job will not adopt it.' ;;
        5??) ;;
        *) fail 'Unexpected API HTTP status' ;;
      esac
    else
      rc=$?
      # Raw curl errors may include the private endpoint. Log the category instead.
      case "$rc" in
        5) reason='proxy DNS lookup failed' ;;
        6) reason='host DNS lookup failed' ;;
        7) reason='connection could not be established' ;;
        28) reason='request timed out' ;;
        35) reason='TLS handshake failed' ;;
        60) reason='certificate verification failed' ;;
        52) reason='empty reply' ;;
        56) reason='failed to receive data' ;;
        *) reason='transfer failed' ;;
      esac
      echo "$method /$route attempt $attempt: curl exit $rc ($reason)" >&2
    fi
    [[ $method == GET ]] || fail 'Rebuild result is uncertain. Check the installer before another run.'
    (( attempt < 3 && SECONDS - started + 2 < budget )) || fail "API read failed after $attempt attempt(s)"
    sleep 2
  done
}

read_status() {
  local public_phase
  request GET status 200
  state=$(jq -er '.state | strings' "$tmp/response") || fail 'Missing API state'
  case "$state" in NONE|READY|REBUILDING|DEFER|ABORTED|ERROR) ;; *) fail 'Unknown API state' ;; esac
  # Only these fixed state values are logged. Timestamps identify successive
  # installer runs in the phase file and are empty until preflight writes it.
  start=$(jq -er '.startedTimestamp | strings' "$tmp/response") || fail 'Missing installer timestamp'
  phase=$(jq -er '.phase | strings' "$tmp/response") || fail 'Missing installer phase'
  [[ -z $start || $start =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\+00:00$ ]] || fail 'Invalid installer timestamp'
  # Only publish known phase names from the private API.
  case "$phase" in
    preflight|toolchain|image|teardown|nodes|bootstrap|finalize|complete) public_phase=$phase ;;
    '') public_phase='unset' ;;
    *) public_phase=unknown ;;
  esac
  echo "Installer status: state=$state phase=$public_phase startedTimestamp=${start:-unset}"
}

save_kubeconfig() {
  # Fetch privately and confirm the installer still reports the same completed run.
  local completed_start=$start
  request GET kubeconfig 200 text/plain
  [[ -s $tmp/response ]] || fail 'Installer returned an empty kubeconfig'
  mv "$tmp/response" "$tmp/kubeconfig"
  read_status
  [[ $state == READY && $phase == complete && $start == "$completed_start" ]] || fail 'Installer run changed during kubeconfig handoff'
  install -m 600 "$tmp/kubeconfig" "${SHARED_DIR:?}/kubeconfig"
  echo 'Kubeconfig received and saved for the cluster connection check.'
}

read_status
if [[ $action == status ]]; then
  outcome=status_read
  exit 0
fi
if [[ $action == reuse ]]; then
  [[ $state == READY && $phase == complete && -n $start ]] || fail 'Existing installation is not complete'
  save_kubeconfig
  outcome=existing_cluster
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
  if [[ $state != DEFER && -n $run_start && $start != "$run_start" ]]; then
    fail 'Installer run changed while polling'
  fi
  case "$state" in
    DEFER) ;; # The installer is preparing its work directory.
    REBUILDING)
      # Old phase data can briefly survive after POST, until the new workdir exists.
      if [[ -n $start && $start > $previous_start ]]; then run_start=$start; fi ;;
    READY)
      [[ -n $start && $start > $previous_start ]] || fail 'Cannot confirm completion of this rebuild'
      if [[ $phase == complete ]]; then
        echo 'Installer reported READY and complete for the observed rebuild.'
        break
      fi
      # The log can indicate READY before the installer writes its last phase.
      # Give that write time to finish within the existing deadline.
      [[ $phase == finalize ]] || fail 'Unexpected phase for a ready installation' ;;
    *) fail 'Installer stopped without a successful rebuild' ;;
  esac
  (( SECONDS - started + poll < budget )) || fail 'Installer deadline exceeded. Reconcile the operation before retrying.'
  sleep "$poll"
done

save_kubeconfig
outcome=installer_complete
