#!/bin/bash
#
# Azure API diagnostic observer for the Secrets Store CSI Driver Operator
# TLS groups rehearsal.
#
# ci-operator starts observers before the "pre" phase and terminates them
# (SIGTERM, then SIGKILL after grace_period) before the "post" phase, so this
# observer runs while the cluster is installed, while tls-groups-configure
# rolls out the TLS profile, and while the cluster API is unreachable.
#
# Every Azure call is a read-only Azure Resource Manager request made with the
# cluster profile identity that gather-azure-cli already uses, scoped to the
# job's own resource group. No call needs the cluster's Kubernetes API.
# It samples:
#   - load balancer health-probe (DipAvailability) and data-path
#     (VipAvailability) metrics for the API (6443) and machine config (22623)
#     ports, per control-plane backend,
#   - control-plane VM power and provisioning state,
#   - serial console line categories from boot diagnostics, counted in memory,
# plus anonymous (no credentials) TCP/TLS/HTTP reachability of the API
# endpoint.
#
# Public output (ARTIFACT_DIR and stdout) contains only allowlisted
# categories, counts, port numbers, ordinal labels (for example "master-0")
# and timestamps. Raw Azure responses, names, IDs, IP addresses, hostnames and
# serial console text stay in a private temporary directory that is deleted
# on exit. A final redaction guard withholds public detail if any known
# sensitive value or generic identifier pattern would be published.

# ci-operator runs commands as `bash -c "set -eu; <commands>"`. Sampling must
# survive individual failures, so errexit is turned off explicitly and every
# failure is handled and counted where it happens.
set -uo pipefail
set +o errexit
set +x
umask 077

SCHEMA="azure-api-diag/v2"
API_PORTS='[6443,22623]'
# Caps that bound every record: points per series (25h at PT1M), series per
# metric query, and labelled backends that are not in the NIC map.
MAX_POINTS=1500
MAX_SERIES=16
MAX_UNMAPPED=8
SHARED_MOUNT="${AZURE_API_DIAG_SHARED_MOUNT:-/var/run/secrets/ci.openshift.io/multi-stage}"

log() {
  # Only pass constant text, numbers and allowlisted categories.
  printf '%s azure-api-diag: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"
}

now_iso() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

iso_at() {
  date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ
}

minute_floor() {
  # Start of the current UTC minute; metric windows end here so that the
  # in-progress minute is never reported as if it were complete.
  echo $(( $(date -u +%s) / 60 * 60 ))
}

bounded_int() {
  # bounded_int VALUE DEFAULT MIN MAX
  local value="$1" default="$2" min="$3" max="$4"
  if ! [[ "${value}" =~ ^[0-9]+$ ]]; then
    value="${default}"
  fi
  if (( value < min )); then
    value="${min}"
  elif (( value > max )); then
    value="${max}"
  fi
  printf '%s' "${value}"
}

SAMPLE_INTERVAL="$(bounded_int "${AZURE_API_DIAG_SAMPLE_INTERVAL:-60}" 60 1 600)"
MAX_SAMPLES="$(bounded_int "${AZURE_API_DIAG_MAX_SAMPLES:-420}" 420 1 2000)"
# Stop sampling early enough for the final collection to finish before the
# observer timeout (7h).
MAX_DURATION="$(bounded_int "${AZURE_API_DIAG_MAX_DURATION:-24000}" 24000 60 86400)"
TARGET_WAIT="$(bounded_int "${AZURE_API_DIAG_TARGET_WAIT:-10800}" 10800 0 86400)"
BOOTLOG_EVERY="$(bounded_int "${AZURE_API_DIAG_BOOTLOG_EVERY:-5}" 5 1 1000)"
CALL_TIMEOUT="$(bounded_int "${AZURE_API_DIAG_CALL_TIMEOUT:-60}" 60 5 300)"
# Final collection budget, counted from SIGTERM. The in-flight call (up to
# 2 x CALL_TIMEOUT) plus this budget plus one overrunning call must stay
# below the observer grace_period (20m).
# Minutes before observer start included in the final backfill (in seconds).
BACKFILL_LOOKBACK="$(bounded_int "${AZURE_API_DIAG_BACKFILL_LOOKBACK:-600}" 600 0 90000)"
FINAL_BUDGET="$(bounded_int "${AZURE_API_DIAG_FINAL_BUDGET:-840}" 840 30 3600)"
PQC_GROUP="${TLS_GROUPS:-SecP384r1MLKEM1024}"
PQC_GROUP="${PQC_GROUP%%,*}"
if ! [[ "${PQC_GROUP}" =~ ^[A-Za-z0-9_-]{1,64}$ ]]; then
  PQC_GROUP="SecP384r1MLKEM1024"
fi
CLASSICAL_GROUPS="X25519:P-256:P-384"

PUBLIC_DIR="${ARTIFACT_DIR:-/tmp/artifacts}/azure-api-diag"
WORK_DIR=""
RECORDS=""
ERRORS=""
SENSITIVE=""
TERMINATING=0
TERM_EPOCH=0
FINAL_PHASE=0
FINAL_DEADLINE=0
SLEEP_PID=""
SAMPLE_VMS="{}"
SAMPLE_API="{}"
START_EPOCH="$(date -u +%s)"
START_ISO="$(now_iso)"
TERMINATION_REASON="running"
TARGET_RESOLVED=false
IDENTITY_OK=false
AZ_READY=false
DISCOVERED=false
SEQ=0

CLIENT_ID=""
CLIENT_SECRET=""
TENANT_ID=""
SUBSCRIPTION_ID=""
INFRA_ID=""
RESOURCE_GROUP=""
API_ENDPOINT=""
API_HOST=""

on_signal() {
  TERMINATING=1
  if (( TERM_EPOCH == 0 )); then
    TERM_EPOCH="$(date -u +%s)"
  fi
  if [[ -n "${SLEEP_PID}" ]]; then
    kill "${SLEEP_PID}" 2>/dev/null || true
  fi
}

cleanup() {
  if [[ -n "${WORK_DIR}" && -d "${WORK_DIR}" ]]; then
    if [[ "${AZ_READY}" == "true" ]]; then
      timeout -k 5 30 az logout >/dev/null 2>&1 || true
    fi
    rm -rf "${WORK_DIR}"
  fi
}

interruptible_sleep() {
  (( TERMINATING )) && return 0
  sleep "$1" &
  SLEEP_PID=$!
  wait "${SLEEP_PID}" 2>/dev/null || true
  SLEEP_PID=""
}

should_stop() {
  # During sampling, stop at the next call boundary after SIGTERM. During the
  # final collection, stop when its budget is spent.
  if (( FINAL_PHASE )); then
    (( $(date -u +%s) >= FINAL_DEADLINE ))
  else
    (( TERMINATING ))
  fi
}

elapsed() {
  echo $(( $(date -u +%s) - START_EPOCH ))
}

add_sensitive() {
  local value
  for value in "$@"; do
    # Ignore very short values so that common substrings cannot cause false
    # positives; every identifier collected here is longer than this.
    if [[ ${#value} -ge 6 ]]; then
      printf '%s\n' "${value}" >> "${SENSITIVE}"
    fi
  done
}

categorize_error() {
  # categorize_error RC STDERR_FILE -> allowlisted category
  local rc="$1" file="$2"
  if [[ "${rc}" == "124" || "${rc}" == "137" ]]; then
    echo timeout
  elif grep -qiE 'AuthorizationFailed|does not have authorization|Forbidden|\b403\b' "${file}" 2>/dev/null; then
    echo permission_denied
  elif grep -qiE 'AADSTS|invalid_client|ExpiredAuthenticationToken|InvalidAuthenticationToken|az login' "${file}" 2>/dev/null; then
    echo auth_failed
  elif grep -qiE 'ResourceGroupNotFound|ResourceNotFound|NotFound|could not be found|\b404\b' "${file}" 2>/dev/null; then
    echo not_found
  elif grep -qiE 'TooManyRequests|Throttl|\b429\b' "${file}" 2>/dev/null; then
    echo throttled
  elif grep -qiE 'Max retries exceeded|Connection (aborted|refused|reset)|Name or service not known|Temporary failure in name resolution|timed out' "${file}" 2>/dev/null; then
    echo network_error
  elif [[ "${rc}" == "127" ]]; then
    echo tool_missing
  else
    echo other
  fi
}

record_error() {
  # record_error OPERATION CATEGORY (both allowlisted constants)
  printf '%s\t%s\n' "$1" "$2" >> "${ERRORS}"
}

az_json() {
  # az_json OPERATION OUTFILE AZ_ARGS... ; raw output stays in WORK_DIR
  local op="$1" out="$2" rc
  shift 2
  timeout -k 10 "${CALL_TIMEOUT}" az "$@" --only-show-errors -o json >"${out}" 2>"${WORK_DIR}/az.err"
  rc=$?
  if (( rc != 0 )); then
    record_error "${op}" "$(categorize_error "${rc}" "${WORK_DIR}/az.err")"
  elif ! jq -e . "${out}" >/dev/null 2>&1; then
    record_error "${op}" invalid_response
    rc=65
  fi
  : > "${WORK_DIR}/az.err"
  return "${rc}"
}

emit_file() {
  # emit_file FILE KIND ; appends the JSON object in FILE as one line to the
  # private candidate list, which is published only after the redaction guard
  # passes. Records are always built in files and never passed as command
  # arguments, so their size is bounded by the caps above, not by ARG_MAX.
  if jq -c 'select(type == "object")' "$1" > "${WORK_DIR}/record.line" 2>/dev/null \
      && [[ "$(wc -l < "${WORK_DIR}/record.line")" == "1" ]]; then
    cat "${WORK_DIR}/record.line" >> "${RECORDS}"
  else
    record_error emit "${2}_invalid"
  fi
  : > "$1"
  : > "${WORK_DIR}/record.line"
}

load_identity() {
  local sp="${CLUSTER_PROFILE_DIR:-}/osServicePrincipal.json"
  if [[ ! -r "${sp}" ]]; then
    record_error identity unavailable
    return 1
  fi
  CLIENT_ID="$(jq -r '.clientId // empty' "${sp}" 2>/dev/null)"
  CLIENT_SECRET="$(jq -r '.clientSecret // empty' "${sp}" 2>/dev/null)"
  TENANT_ID="$(jq -r '.tenantId // empty' "${sp}" 2>/dev/null)"
  SUBSCRIPTION_ID="$(jq -r '.subscriptionId // empty' "${sp}" 2>/dev/null)"
  add_sensitive "${CLIENT_ID}" "${CLIENT_SECRET}" "${TENANT_ID}" "${SUBSCRIPTION_ID}"
  if [[ -z "${CLIENT_ID}" || -z "${CLIENT_SECRET}" || -z "${TENANT_ID}" || -z "${SUBSCRIPTION_ID}" ]]; then
    record_error identity incomplete
    return 1
  fi
  return 0
}

find_file() {
  # find_file NAME -> first readable copy in the step snapshot or live mount
  local name="$1" candidate
  for candidate in "${SHARED_DIR:-/nonexistent}/${name}" "${SHARED_MOUNT}/${name}"; do
    if [[ -s "${candidate}" ]]; then
      printf '%s' "${candidate}"
      return 0
    fi
  done
  return 1
}

resolve_target() {
  local metadata
  metadata="$(find_file metadata.json)" || return 1
  INFRA_ID="$(jq -r '.infraID // empty' "${metadata}" 2>/dev/null)"
  RESOURCE_GROUP="$(jq -r '.azure.resourceGroupName // empty' "${metadata}" 2>/dev/null)"
  if [[ -z "${RESOURCE_GROUP}" && -n "${INFRA_ID}" ]]; then
    RESOURCE_GROUP="${INFRA_ID}-rg"
  fi
  add_sensitive "${INFRA_ID}" "${RESOURCE_GROUP}" "$(jq -r '.clusterName // empty' "${metadata}" 2>/dev/null)" "$(jq -r '.clusterID // empty' "${metadata}" 2>/dev/null)"
  if ! [[ "${RESOURCE_GROUP}" =~ ^[A-Za-z0-9._()-]{1,90}$ ]]; then
    record_error resolve_target invalid_metadata
    RESOURCE_GROUP=""
    return 1
  fi
  return 0
}

resolve_api_endpoint() {
  local kubeconfig candidate server
  [[ -n "${API_ENDPOINT}" ]] && return 0
  for candidate in "${KUBECONFIG:-}" "$(find_file kubeconfig)" "$(find_file kubeconfig-minimal)"; do
    [[ -n "${candidate}" && -s "${candidate}" ]] || continue
    kubeconfig="${candidate}"
    break
  done
  [[ -n "${kubeconfig:-}" ]] || return 1
  server="$(sed -n 's#^[[:space:]]*server:[[:space:]]*https://\([^/[:space:]]*\).*#\1#p' "${kubeconfig}" | head -n 1)"
  if ! [[ "${server}" =~ ^[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?$ ]]; then
    return 1
  fi
  API_HOST="${server%%:*}"
  if [[ "${server}" == *:* ]]; then
    API_ENDPOINT="${server}"
  else
    API_ENDPOINT="${server}:443"
  fi
  add_sensitive "${API_HOST}" "${API_ENDPOINT}"
  return 0
}

wait_for_target() {
  local deadline=$(( START_EPOCH + TARGET_WAIT ))
  log "waiting for the job's cluster metadata"
  while (( ! TERMINATING )); do
    if resolve_target; then
      TARGET_RESOLVED=true
      log "cluster metadata found"
      return 0
    fi
    if (( $(date -u +%s) >= deadline )); then
      record_error resolve_target timeout
      return 1
    fi
    interruptible_sleep "${SAMPLE_INTERVAL}"
  done
  return 1
}

az_login() {
  local rc
  # The secret is only passed to the az process inside this pod, as the
  # existing gather-azure-cli step does; output is discarded because it
  # lists subscription and tenant identifiers.
  timeout -k 10 "${CALL_TIMEOUT}" az login --service-principal -u "${CLIENT_ID}" -p "${CLIENT_SECRET}" --tenant "${TENANT_ID}" --only-show-errors >/dev/null 2>"${WORK_DIR}/az.err"
  rc=$?
  if (( rc != 0 )); then
    record_error az_login "$(categorize_error "${rc}" "${WORK_DIR}/az.err")"
    : > "${WORK_DIR}/az.err"
    return 1
  fi
  : > "${WORK_DIR}/az.err"
  AZ_READY=true
  return 0
}

vm_label_filter='
  def vmlabel:
    if test("-master-[0-9]+$") then "master-" + capture("-master-(?<n>[0-9]+)$").n
    elif test("-bootstrap$") then "bootstrap"
    elif test("-worker-") then "worker"
    else "other" end;
'

# Shared jq definitions: strict UTC minute parsing (anything else is dropped
# and counted) and percentages clamped to 0-100.
jq_metric_defs='
  def utc_minute:
    if type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}(:[0-9]{2}([.][0-9]+)?)?(Z|[+]00:00)$")
    then .[0:16] + ":00Z" else null end;
  def pct: if type == "number" and . >= 0 and . <= 100 then round else null end;
'

discover() {
  local lbs="${WORK_DIR}/lbs.json" nics="${WORK_DIR}/nics.json" vms="${WORK_DIR}/vms.json"
  az_json discover_lb "${lbs}" network lb list --resource-group "${RESOURCE_GROUP}" --subscription "${SUBSCRIPTION_ID}" || return 1
  az_json discover_nic "${nics}" network nic list --resource-group "${RESOURCE_GROUP}" --subscription "${SUBSCRIPTION_ID}" || return 1
  az_json discover_vm "${vms}" vm list --resource-group "${RESOURCE_GROUP}" --subscription "${SUBSCRIPTION_ID}" || return 1

  # Private inventory: load balancers that carry API or machine config rules.
  jq --argjson ports "${API_PORTS}" '
    [ .[]
      | {
          id: (.id // ""),
          name: (.name // ""),
          public: ([(.frontendIPConfigurations // .frontendIpConfigurations // [])[]
                    | select((.publicIPAddress // .publicIpAddress) != null)] | length > 0),
          probes: [(.probes // [])[] | {name: (.name // ""), protocol: (.protocol // ""), port: (.port // null),
                    request_path: (.requestPath // ""), interval: (.intervalInSeconds // null),
                    count: (.numberOfProbes // null), threshold: (.probeThreshold // null)}],
          rules: [(.loadBalancingRules // [])[] | {frontend_port: (.frontendPort // null), backend_port: (.backendPort // null),
                   probe: ((.probe.id // "") | split("/") | last)}]
        }
      | select([.rules[] | .frontend_port as $p | $ports | index($p)] | map(select(. != null)) | length > 0)
    ]
    | sort_by(.public, .name)
    | (map(select(.public)) | to_entries | map(.value + {role: "public", idx: .key})) +
      (map(select(.public | not)) | to_entries | map(.value + {role: "internal", idx: .key}))
    | .[0:4]
  ' "${lbs}" > "${WORK_DIR}/inventory.json" 2>/dev/null || { record_error discover_lb invalid_response; return 1; }

  # Private backend IP -> public ordinal label. Masters keep their ordinal;
  # every other VM gets its own numbered label (worker-N, other-N, ordered by
  # VM name) so that per-backend series never collapse into one key.
  jq --slurpfile vms "${vms}" "${vm_label_filter}"'
    ([($vms[0] // [])[]? | objects | .name | strings] | unique) as $names
    | ([$names[] | select(test("-worker-"))] | sort | .[0:20]) as $workers
    | ([$names[] | select((test("-master-[0-9]+$") or test("-bootstrap$") or test("-worker-")) | not)] | sort | .[0:20]) as $others
    | def ordinal_label($vm):
        if $vm == "" then null
        elif ($vm | test("-master-[0-9]+$")) or ($vm | test("-bootstrap$")) then ($vm | vmlabel)
        elif ($workers | index($vm)) != null then "worker-\(($workers | index($vm)) + 1)"
        elif ($others | index($vm)) != null then "other-\(($others | index($vm)) + 1)"
        else null end;
      [ .[] | objects | ((.virtualMachine.id // "") | tostring | split("/") | last) as $vm
        | (.ipConfigurations // [])[]? | objects | (.privateIPAddress // .privateIpAddress) | strings
        | {key: ., value: ordinal_label($vm)} | select(.value != null) ]
      | from_entries
  ' "${nics}" > "${WORK_DIR}/ipmap.json" 2>/dev/null || { record_error discover_nic invalid_response; return 1; }
  jq -r '[.[] | .name // empty | select(test("-master-[0-9]+$"))] | sort | .[0:5] | .[]' "${vms}" > "${WORK_DIR}/masters.txt" 2>/dev/null || { record_error discover_vm invalid_response; return 1; }
  # Serial console reads are limited to VMs with managed boot diagnostics, so
  # that az never has to search the subscription's storage accounts.
  jq -r '[.[] | select((.name // "") | test("-master-[0-9]+$"))
          | select((.diagnosticsProfile.bootDiagnostics.enabled // false) == true
                   and ((.diagnosticsProfile.bootDiagnostics.storageUri // "") == "")) | .name] | sort | .[0:5] | .[]' \
    "${vms}" > "${WORK_DIR}/serial-masters.txt" 2>/dev/null || : > "${WORK_DIR}/serial-masters.txt"
  if (( $(wc -l < "${WORK_DIR}/serial-masters.txt") < $(wc -l < "${WORK_DIR}/masters.txt") )); then
    record_error serial_console skipped_not_managed_boot_diagnostics
  fi

  # Everything discovered is private; register it with the redaction guard.
  local value
  while IFS= read -r value; do
    add_sensitive "${value}"
  done < <(jq -r '.[] | .id, .name' "${WORK_DIR}/inventory.json"; jq -r 'keys[]' "${WORK_DIR}/ipmap.json"; jq -r '.[]? | objects | .name | strings' "${vms}" 2>/dev/null; jq -r '.. | strings | select(test("^/subscriptions/"))' "${lbs}" "${nics}" "${vms}" 2>/dev/null)

  # Public inventory: roles, ordinal indexes, probe and rule shapes only.
  jq -c --arg t "$(now_iso)" '
    def protocol: if . == "Http" or . == "Https" or . == "Tcp" then . else "other" end;
    def path: if . == "" or . == "/readyz" or . == "/healthz" or . == "/livez" then . else "other" end;
    def num: if type == "number" then . else null end;
    { kind: "inventory", t: $t,
      lbs: [ .[] | . as $lb
        | { role, idx,
            probes: [ .probes | to_entries[] | {idx: .key, protocol: (.value.protocol | protocol), port: (.value.port | num),
                      request_path: (.value.request_path | path), interval: (.value.interval | num),
                      count: (.value.count | num), threshold: (.value.threshold | num)} ],
            rules: [ .rules[] | .probe as $p
                     | {frontend_port: (.frontend_port | num), backend_port: (.backend_port | num),
                        probe_idx: ([$lb.probes[].name] | index($p))} ] } ] }
  ' "${WORK_DIR}/inventory.json" > "${WORK_DIR}/record.json" 2>/dev/null
  emit_file "${WORK_DIR}/record.json" inventory
  DISCOVERED=true
  log "discovered $(jq 'length' "${WORK_DIR}/inventory.json") API load balancers and $(wc -l < "${WORK_DIR}/masters.txt") control-plane VMs"
  return 0
}

register_unmapped() {
  # register_unmapped RAW_METRIC_FILE ; backend addresses that are not in the
  # NIC map (for example a deleted bootstrap VM) get stable unmapped-N labels
  # in order of first appearance, so they never merge with other backends.
  local ip next n scan="${WORK_DIR}/unmapped.txt"
  if ! jq -r --slurpfile m "${WORK_DIR}/ipmap.json" '($m[0]) as $m
      | [.value[]? | objects | .timeseries[]? | objects | (.metadatavalues // [])[]? | objects
         | select((((.name // {}) | if type == "object" then .value else . end) // "" | tostring | ascii_downcase) == "backendipaddress")
         | .value | strings | select($m[.] == null)] | unique | .[]' "$1" > "${scan}" 2>/dev/null; then
    record_error metric_DipAvailability unmapped_scan_failed
    : > "${scan}"
  fi
  while IFS= read -r ip; do
    grep -Fxq -- "${ip}" "${SENSITIVE}" 2>/dev/null || add_sensitive "${ip}"
    [[ "${ip}" =~ ^[0-9A-Fa-f:.]{2,45}$ ]] || continue
    n="$(jq '[.[] | select(startswith("unmapped-"))] | length' "${WORK_DIR}/ipmap.json" 2>/dev/null)" || return 0
    if (( n >= MAX_UNMAPPED )); then
      record_error metric_DipAvailability unmapped_backend_overflow
      continue
    fi
    if next="$(jq --arg ip "${ip}" --arg label "unmapped-$(( n + 1 ))" '. + {($ip): $label}' "${WORK_DIR}/ipmap.json" 2>/dev/null)"; then
      printf '%s\n' "${next}" > "${WORK_DIR}/ipmap.json"
    fi
  done < "${scan}"
  : > "${scan}"
}

metric_series_filter='
  [ .value[]? | objects | .timeseries[]? | objects
    | (reduce ((.metadatavalues // []) | if type == "array" then .[] else empty end) as $m ({};
         if ($m | type) == "object"
         then .[((($m.name // "") | if type == "object" then .value else . end) // "" | tostring | ascii_downcase)] = ($m.value // "")
         else . end)) as $d
    | ((if $metric == "DipAvailability" then $d.backendport else $d.frontendport end) // "" | tostring | tonumber? // null) as $port
    | select($port != null and ($ports | index($port)) != null)
    | (if $metric == "DipAvailability" then ($ipmap[($d.backendipaddress // "" | tostring)] // "unmapped-other") else "frontend" end) as $backend
    | ((.data // []) | if type == "array" then . else [] end) as $data
    | { port: $port, backend: $backend,
        invalid: ([$data[] | select((type != "object") or ((.timeStamp | utc_minute) == null))] | length),
        points: [ $data[] | objects | {minute: (.timeStamp | utc_minute), avg: (.average | pct)}
                  | select(.minute != null and .minute >= $start and .minute < $end) ] } ]
  | { invalid_timestamps: (map(.invalid) | add // 0),
      truncated: ((group_by([.port, .backend]) | length) > $maxseries),
      series: (group_by([.port, .backend])
               | map({port: .[0].port, backend: .[0].backend,
                      points: ([.[].points[]] | group_by(.minute)
                               | map((map(select(.avg != null)) | last) // last) | sort_by(.minute) | .[((length - $maxpoints) | if . < 0 then 0 else . end):])})
               | sort_by(.port, .backend) | .[0:$maxseries]) }
'

lb_metric() {
  # lb_metric LB_JSON METRIC START END OUTFILE
  # OUTFILE gets {invalid_timestamps, series: [{port, backend, points: [{minute, avg}]}]}
  # with one series per backend, duplicate minutes merged and points bounded.
  local lb="$1" metric="$2" start="$3" end="$4" out="$5" raw="${WORK_DIR}/metric.json" id filter invalid
  id="$(jq -r '.id' <<<"${lb}")"
  if [[ "${metric}" == "DipAvailability" ]]; then
    filter="BackendIPAddress eq '*' and BackendPort eq '*'"
  else
    filter="FrontendPort eq '*'"
  fi
  az_json "metric_${metric}" "${raw}" monitor metrics list --resource "${id}" --metrics "${metric}" \
    --aggregation Average --interval PT1M --start-time "${start}" --end-time "${end}" \
    --filter "${filter}" --subscription "${SUBSCRIPTION_ID}" || return 1
  if [[ "${metric}" == "DipAvailability" ]]; then
    register_unmapped "${raw}"
  fi
  if ! jq -c --arg metric "${metric}" --argjson ports "${API_PORTS}" --argjson maxpoints "${MAX_POINTS}" \
      --argjson maxseries "${MAX_SERIES}" --arg start "${start}" --arg end "${end}" --slurpfile ipmap "${WORK_DIR}/ipmap.json" \
      "${jq_metric_defs} (\$ipmap[0]) as \$ipmap | ${metric_series_filter}" "${raw}" > "${out}" 2>/dev/null; then
    record_error "metric_${metric}" invalid_response
    : > "${raw}"
    return 1
  fi
  : > "${raw}"
  invalid="$(jq '.invalid_timestamps' "${out}" 2>/dev/null)"
  if [[ "${invalid}" =~ ^[0-9]+$ ]] && (( invalid > 0 )); then
    record_error "metric_${metric}" invalid_timestamp
  fi
  if [[ "$(jq '.truncated' "${out}" 2>/dev/null)" == "true" ]]; then
    record_error "metric_${metric}" series_truncated
  fi
  return 0
}

sample_lbs() {
  # Latest complete minute with data for every backend, each with its own
  # timestamp, plus that backend's points for the last three complete minutes
  # (so consecutive samples overlap) -> WORK_DIR/sample-lb.json.
  local end_epoch start end lb metric points="${WORK_DIR}/points.json" entries="${WORK_DIR}/sample-lb.jsonl"
  : > "${entries}"
  end_epoch="$(minute_floor)"
  start="$(iso_at $(( end_epoch - 360 )))"
  end="$(iso_at "${end_epoch}")"
  while IFS= read -r lb; do
    for metric in DipAvailability VipAvailability; do
      should_stop && break 2
      lb_metric "${lb}" "${metric}" "${start}" "${end}" "${points}" || continue
      jq -c --argjson lb "${lb}" --arg metric "${metric}" --arg recent "$(iso_at $(( end_epoch - 180 )))" '
          .series[] | {role: $lb.role, idx: $lb.idx, metric: $metric, port, backend}
                      + ((.points | map(select(.avg != null)) | last) // {minute: null, avg: null})
                      + {points: [.points[] | select(.minute >= $recent)]}
        ' "${points}" >> "${entries}" 2>/dev/null || record_error "metric_${metric}" invalid_response
    done
  done < <(jq -c '.[] | {role, idx, id}' "${WORK_DIR}/inventory.json")
  jq -s -c '.' "${entries}" > "${WORK_DIR}/sample-lb.json" 2>/dev/null || echo '[]' > "${WORK_DIR}/sample-lb.json"
}

sample_vms() {
  # Control-plane VM power and provisioning state -> SAMPLE_VMS.
  local name label out="${WORK_DIR}/iv.json" next
  SAMPLE_VMS="{}"
  while IFS= read -r name; do
    [[ -n "${name}" ]] || continue
    should_stop && return 0
    label="$(jq -rn --arg n "${name}" "${vm_label_filter}"' $n | vmlabel')"
    if az_json vm_instance_view "${out}" vm get-instance-view --resource-group "${RESOURCE_GROUP}" --name "${name}" \
        --subscription "${SUBSCRIPTION_ID}" --query "instanceView.statuses[].code"; then
      next="$(jq -c --arg l "${label}" --argjson acc "${SAMPLE_VMS}" '
        def state($prefix; $allowed):
          ([.[]? | strings | select(startswith($prefix)) | ltrimstr($prefix) | ascii_downcase] | first // "unknown")
          | . as $v | if ($allowed | index($v)) != null then $v else "other" end;
        $acc + {($l): {power: state("PowerState/"; ["running","stopped","deallocated","starting","stopping","deallocating","unknown"]),
                       provisioning: state("ProvisioningState/"; ["succeeded","failed","creating","updating","deleting","canceled","unknown"])}}
      ' "${out}" 2>/dev/null)" || { record_error vm_instance_view invalid_response; next=""; }
    else
      next=""
    fi
    if [[ -z "${next}" ]]; then
      next="$(jq -c --arg l "${label}" --argjson acc "${SAMPLE_VMS}" -n '$acc + {($l): {power: "unavailable", provisioning: "unavailable"}}')"
    fi
    SAMPLE_VMS="${next}"
    : > "${out}"
  done < "${WORK_DIR}/masters.txt"
}

probe_readyz() {
  local code rc
  if ! command -v curl >/dev/null 2>&1; then
    echo client_missing
    return
  fi
  code="$(curl -sk -o /dev/null --connect-timeout 5 --max-time 10 -w '%{http_code}' "https://${API_ENDPOINT}/readyz" 2>/dev/null)"
  rc=$?
  case "${rc}" in
    0) if [[ "${code}" =~ ^[0-9]{3}$ ]]; then echo "http_${code}"; else echo http_unknown; fi ;;
    6) echo dns_failure ;;
    7) echo connect_failed ;;
    28) echo timeout ;;
    35) echo tls_handshake_failed ;;
    52) echo empty_reply ;;
    56) echo recv_failed ;;
    *) echo curl_error_other ;;
  esac
}

probe_tls() {
  # probe_tls GROUPS -> category for a TLS 1.3 handshake offering only GROUPS
  local groups="$1" rc out="${WORK_DIR}/tls.out" err="${WORK_DIR}/tls.err" category
  if ! command -v openssl >/dev/null 2>&1; then
    echo client_missing
    return
  fi
  timeout -k 5 15 openssl s_client -connect "${API_ENDPOINT}" -servername "${API_HOST}" -tls1_3 -groups "${groups}" \
    </dev/null >"${out}" 2>"${err}"
  rc=$?
  if (( rc == 124 )); then
    category=timeout
  elif grep -qiE 'Error with command|Error setting|unknown group|Failed to set groups|SSL_CONF_cmd|invalid group' "${err}"; then
    category=client_unsupported
  elif (( rc == 0 )) && grep -qE 'New, TLSv1\.3|Protocol *: *TLSv1\.3' "${out}"; then
    category=handshake_ok
  elif grep -qiE 'connect:errno|Connection refused|connect error|Connection timed out|No route to host|gethostbyname|Name or service not known|BIO_connect' "${err}"; then
    category=tcp_failed
  elif grep -qiE 'handshake failure|alert|no shared|wrong version|unsupported|no suitable' "${err}"; then
    category=handshake_rejected
  else
    category=other
  fi
  : > "${out}"
  : > "${err}"
  echo "${category}"
}

sample_api() {
  # Anonymous API endpoint reachability -> SAMPLE_API. Runs in the main shell
  # so that the resolved endpoint is cached across samples.
  local readyz classical pqc
  if ! resolve_api_endpoint; then
    SAMPLE_API='{"readyz":"no_endpoint","tls_classical":"no_endpoint","tls_pqc":"no_endpoint"}'
    return 0
  fi
  readyz="$(probe_readyz)"
  classical="$(probe_tls "${CLASSICAL_GROUPS}")"
  pqc="$(probe_tls "${PQC_GROUP}")"
  SAMPLE_API="$(jq -cn --arg r "${readyz}" --arg c "${classical}" --arg p "${pqc}" '{readyz: $r, tls_classical: $c, tls_pqc: $p}')"
}

classify_serial() {
  # Reads raw serial console text on stdin and prints only category counts.
  # Text that az returns as a JSON string keeps its line breaks as literal
  # "\n" sequences, so those are split as well.
  awk '
    function classify(s) {
      lines++
      if (s ~ /Linux version [0-9]/) c["boot_banner"]++
      if (s ~ /Kernel panic/) c["kernel_panic"]++
      if (s ~ /[Oo]ut of memory|oom-kill|invoked oom-killer/) c["oom"]++
      if (s ~ /Call Trace:/) c["call_trace"]++
      if (s ~ /blocked for more than [0-9]+ seconds/) c["hung_task"]++
      if (s ~ /Failed to start|failed with result/) c["systemd_unit_failed"]++
      if (s ~ /reboot: Restarting system|Reached target.*Reboot|systemd-shutdown/) c["reboot"]++
      if (s ~ /EXT4-fs error|XFS .*(error|corrupt|Corruption)/) c["fs_error"]++
      if (s ~ /[Ll]ink is [Dd]own/) c["link_down"]++
      if (s ~ /Started .*[Kk]ubelet/) c["kubelet_started"]++
      if (s ~ /Stopped .*[Kk]ubelet/) c["kubelet_stopped"]++
      if (s ~ /Started .*(CRI-O|[Cc]ontainer [Rr]untime [Ii]nterface)/) c["crio_started"]++
    }
    BEGIN { split("boot_banner kernel_panic oom call_trace hung_task systemd_unit_failed reboot fs_error link_down kubelet_started kubelet_stopped crio_started", k, " "); for (i in k) c[k[i]] = 0 }
    { n = split($0, parts, /(\\r)?\\n/); for (i = 1; i <= n; i++) classify(parts[i]) }
    END { printf "{\"lines\":%d", lines; for (m in c) printf ",\"%s\":%d", m, c[m]; printf "}\n" }
  '
}

sample_serial() {
  local name label counts rc result="{}"
  while IFS= read -r name; do
    [[ -n "${name}" ]] || continue
    if should_stop; then
      record_error serial_console stopped
      break
    fi
    label="$(jq -rn --arg n "${name}" "${vm_label_filter}"' $n | vmlabel')"
    # Raw console text is streamed straight into the classifier and is never
    # written to disk. tsv output prints the text itself rather than a JSON
    # string.
    if counts="$(timeout -k 10 $(( CALL_TIMEOUT * 2 )) az vm boot-diagnostics get-boot-log --resource-group "${RESOURCE_GROUP}" \
        --name "${name}" --subscription "${SUBSCRIPTION_ID}" --only-show-errors -o tsv 2>"${WORK_DIR}/az.err" | classify_serial)"; then
      rc=0
    else
      rc=$?
    fi
    if (( rc != 0 )) || ! jq -e 'type == "object"' <<<"${counts}" >/dev/null 2>&1; then
      record_error serial_console "$(categorize_error "${rc}" "${WORK_DIR}/az.err")"
      counts='{"unavailable":true}'
    fi
    : > "${WORK_DIR}/az.err"
    result="$(jq -c --arg l "${label}" --argjson acc "${result}" --argjson c "${counts}" -n '$acc + {($l): $c}')"
  done < "${WORK_DIR}/serial-masters.txt"
  [[ "${result}" == "{}" ]] && return 0
  jq -cn --arg t "$(now_iso)" --argjson s "${result}" '{kind: "serial_console", t: $t, vms: $s}' \
    > "${WORK_DIR}/record.json" 2>/dev/null
  emit_file "${WORK_DIR}/record.json" serial_console
}

take_sample() {
  local t
  SEQ=$(( SEQ + 1 ))
  echo '[]' > "${WORK_DIR}/sample-lb.json"
  SAMPLE_VMS="{}"
  t="$(now_iso)"
  # Retry a failed login on the first sample and then every fifth sample.
  if [[ "${IDENTITY_OK}" == "true" && "${AZ_READY}" != "true" ]] && (( SEQ == 1 || SEQ % 5 == 0 )); then
    az_login || true
  fi
  if [[ "${AZ_READY}" == "true" && "${DISCOVERED}" != "true" ]]; then
    discover || true
  fi
  if [[ "${DISCOVERED}" == "true" ]]; then
    sample_lbs
    sample_vms
    if (( (SEQ - 1) % BOOTLOG_EVERY == 0 )); then
      sample_serial
    fi
  fi
  sample_api
  jq -cn --argjson seq "${SEQ}" --arg t "${t}" --slurpfile lb "${WORK_DIR}/sample-lb.json" --argjson vms "${SAMPLE_VMS}" \
    --argjson api "${SAMPLE_API}" '{kind: "sample", seq: $seq, t: $t, lb: ($lb[0] // []), vms: $vms, api: $api}' \
    > "${WORK_DIR}/record.json" 2>/dev/null
  emit_file "${WORK_DIR}/record.json" sample
  log "sample ${SEQ}: api readyz=$(jq -r '.readyz' <<<"${SAMPLE_API}") tls_classical=$(jq -r '.tls_classical' <<<"${SAMPLE_API}") $(jq -r '
      (group_by([.role, .idx, .metric, .port])) as $g
      | ([$g[] | select(.[0].metric == "DipAvailability")
          | map(select((.backend | startswith("unmapped-") or . == "bootstrap") | not) | .avg)
          | select(length > 0 and all(. != null and . == 0))] | length) as $down
      | "lb_series=\($g | length) all_backends_down_series=\($down)"' "${WORK_DIR}/sample-lb.json" 2>/dev/null)"
}

final_collection() {
  local base start_epoch end_epoch start end lb metric points="${WORK_DIR}/points.json" name label
  local lb_out="${WORK_DIR}/backfill-lb.jsonl" cpu_out="${WORK_DIR}/backfill-cpu.jsonl" cpu_raw="${WORK_DIR}/cpu.json"
  [[ "${DISCOVERED}" == "true" ]] || return 0
  base="$(date -u +%s)"
  if (( TERM_EPOCH > 0 )); then
    base="${TERM_EPOCH}"
  fi
  FINAL_DEADLINE=$(( base + FINAL_BUDGET ))
  FINAL_PHASE=1
  : > "${lb_out}"
  : > "${cpu_out}"
  # Whole-minute window ending at the last complete minute, bounded to
  # MAX_POINTS minutes.
  end_epoch="$(minute_floor)"
  start_epoch=$(( (START_EPOCH - BACKFILL_LOOKBACK) / 60 * 60 ))
  if (( end_epoch - start_epoch > MAX_POINTS * 60 )); then
    start_epoch=$(( end_epoch - MAX_POINTS * 60 ))
  fi
  start="$(iso_at "${start_epoch}")"
  end="$(iso_at "${end_epoch}")"
  log "final backfill of load balancer metrics for the whole observation window"
  while IFS= read -r lb; do
    for metric in DipAvailability VipAvailability; do
      if should_stop; then
        record_error final_backfill budget_exhausted
        continue
      fi
      lb_metric "${lb}" "${metric}" "${start}" "${end}" "${points}" || continue
      jq -c --argjson lb "${lb}" --arg metric "${metric}" \
        '.series[] | {role: $lb.role, idx: $lb.idx, metric: $metric, port, backend, points}' "${points}" \
        >> "${lb_out}" 2>/dev/null || record_error final_backfill invalid_response
    done
  done < <(jq -c '.[] | {role, idx, id}' "${WORK_DIR}/inventory.json")
  while IFS= read -r name; do
    [[ -n "${name}" ]] || continue
    if should_stop; then
      record_error final_backfill budget_exhausted
      break
    fi
    label="$(jq -rn --arg n "${name}" "${vm_label_filter}"' $n | vmlabel')"
    if az_json metric_vm_cpu "${cpu_raw}" monitor metrics list --resource "${name}" --resource-group "${RESOURCE_GROUP}" \
        --resource-type Microsoft.Compute/virtualMachines --metrics "Percentage CPU" --aggregation Average --interval PT1M \
        --start-time "${start}" --end-time "${end}" --subscription "${SUBSCRIPTION_ID}"; then
      jq -c --arg l "${label}" --argjson maxpoints "${MAX_POINTS}" --arg start "${start}" --arg end "${end}" "${jq_metric_defs}"'
          {vm: $l, points: ([.value[]? | objects | .timeseries[]? | objects | (.data // [])[]? | objects
                             | {minute: (.timeStamp | utc_minute), avg: (.average | pct)}
                             | select(.minute != null and .minute >= $start and .minute < $end)]
                            | group_by(.minute) | map(last) | sort_by(.minute) | .[((length - $maxpoints) | if . < 0 then 0 else . end):])}
        ' "${cpu_raw}" >> "${cpu_out}" 2>/dev/null || record_error metric_vm_cpu invalid_response
    fi
    : > "${cpu_raw}"
  done < "${WORK_DIR}/masters.txt"
  jq -cn --arg t "$(now_iso)" --arg ws "${start}" --arg we "${end}" --slurpfile lb "${lb_out}" --slurpfile cpu "${cpu_out}" \
    '{kind: "backfill", t: $t, window_start: $ws, window_end: $we, lb: $lb, vm_cpu: $cpu}' \
    > "${WORK_DIR}/record.json" 2>/dev/null
  emit_file "${WORK_DIR}/record.json" backfill
  sample_serial
}

read_t0() {
  local marker value
  marker="$(find_file azure-api-diag-t0)" || return 0
  value="$(head -c 64 "${marker}" | tr -d '[:space:]')"
  if [[ "${value}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
    printf '%s' "${value}"
  fi
}

summary_filter='
  def counts(f): (map(f) | group_by(.) | map({key: (.[0] | tostring), value: length}) | from_entries);
  def transitions(f): (reduce .[] as $s ([]; if (length == 0 or .[-1].value != ($s | f)) then . + [{t: $s.t, value: ($s | f)}] else . end)) | .[0:50];
  def sources: (map(.src) | unique) as $s | if $s == ["backfill"] then "backfill" elif $s == ["samples"] then "samples" else "merged" end;
  def backend_stats:
    sort_by(.minute) as $p
    | { backend: $p[0].backend, source: ($p | sources), minutes: ($p | length),
        minutes_up: ([$p[] | select(.avg != null and .avg >= 99)] | length),
        minutes_down: ([$p[] | select(.avg == 0)] | length),
        minutes_partial: ([$p[] | select(.avg != null and .avg > 0 and .avg < 99)] | length),
        minutes_no_data: ([$p[] | select(.avg == null)] | length),
        first_minute: $p[0].minute, last_minute: $p[-1].minute,
        first_down: ([$p[] | select(.avg == 0) | .minute] | first),
        last_up: ([$p[] | select(.avg != null and .avg >= 99) | .minute] | last),
        last_value: $p[-1].avg };
  def series_stats:
    . as $pts
    | ([$pts[] | select(.avg != null) | .backend] | unique) as $active
    # A backend is expected only between its first and last minute with data,
    # so one that joins or leaves part-way (the bootstrap VM) does not make
    # every other minute incomplete.
    # Only addresses outside the NIC map (unmapped-N, typically the deleted
    # bootstrap VM) and the bootstrap VM can leave: they are expected up to
    # their last value unless it is within three minutes of the series end.
    # Every other backend stays expected through the series end, so a master
    # that goes silent makes those minutes incomplete, never up or down.
    | ($pts | map(.minute) | max) as $series_last
    | ($pts | map(select(.avg != null)) | group_by(.backend)
       | map(.[0].backend as $b
             | {key: $b,
                value: {first: (map(.minute) | min),
                        last: (map(.minute) | max
                               | if (($b | startswith("unmapped-") or . == "bootstrap") | not)
                                    or (($series_last | fromdateiso8601) - fromdateiso8601) <= 180
                                 then $series_last else . end)}})
       | from_entries) as $span
    | ($pts | group_by(.minute) | map({minute: .[0].minute, vals: (map({key: .backend, value: .avg}) | from_entries)})) as $by
    | ([$by[] | . as $row
        | {minute, v: [$active[] as $b | select($span[$b].first <= $row.minute and $row.minute <= $span[$b].last) | $row.vals[$b]]}
        | select(.v | length > 0)]) as $rows
    | ([$rows[] | select(.v | all(. != null))]) as $complete
    | ([$complete[] | select(.v | all(. == 0)) | .minute] | first) as $first_all_down
    | { role: $pts[0].role, idx: $pts[0].idx, metric: $pts[0].metric, port: $pts[0].port,
        source: ($pts | sources), minutes: ($by | length),
        active_backends: ($active | length), inactive_backends: (([$pts[].backend] | unique | length) - ($active | length)),
        minutes_all_up: ([$complete[] | select(.v | all(. >= 99))] | length),
        minutes_all_down: ([$complete[] | select(.v | all(. == 0))] | length),
        minutes_mixed: ([$complete[] | select((.v | all(. >= 99) | not) and (.v | all(. == 0) | not))] | length),
        minutes_any_down: ([$rows[] | select(.v | any(. != null and . == 0))] | length),
        minutes_incomplete: ([$rows[] | select(.v | any(. == null))] | length),
        first_all_down: $first_all_down,
        # Last all-up minute before the first all-down minute (or overall).
        last_all_up: ([$complete[] | select((.v | all(. >= 99)) and ($first_all_down == null or .minute < $first_all_down)) | .minute] | last),
        first_any_down: ([$rows[] | select(.v | any(. != null and . == 0)) | .minute] | first),
        backends: ([$pts | group_by(.backend)[] | backend_stats] | .[0:16]) };
  ($records | map(select(.kind == "sample"))) as $samples
  | ($records | map(select(.kind == "backfill")) | last) as $backfill
  | ($records | map(select(.kind == "inventory")) | last) as $inventory
  | ($records | map(select(.kind == "serial_console")) | sort_by(.t)) as $serial
  # Each sample contributes every backend latest complete minute; later samples
  # see more complete data and win. Backfill values win where they are present,
  # so a failed or partial backfill keeps the sampled data for its series.
  | ([$samples[] | (.lb // [])[]? | objects | . as $e
      | (((.points // []) | .[]?), {minute: $e.minute, avg: $e.avg}) | objects
      | select((.minute | type) == "string")
      | {role: $e.role, idx: $e.idx, metric: $e.metric, port: $e.port, backend: $e.backend, minute, avg, src: "samples"}]) as $sampled
  | ([($backfill.lb // [])[]? | objects | . as $s | (.points // [])[]? | objects | select((.minute | type) == "string")
      | {role: $s.role, idx: $s.idx, metric: $s.metric, port: $s.port, backend: $s.backend, minute, avg, src: "backfill"}]) as $filled
  | ([$sampled[], $filled[]] | group_by([.role, .idx, .metric, .port, .backend, .minute])
     | map((map(select(.src == "backfill" and .avg != null)) | last)
           // (map(select(.src == "samples" and .avg != null)) | last)
           // last)) as $points
  | ($points | group_by([.role, .idx, .metric, .port]) | map(series_stats)) as $health
  | { schema: $meta.schema,
      started: $meta.started, ended: $meta.ended, termination_reason: $meta.reason,
      config: $meta.config,
      t0: $meta.t0,
      target_resolved: $meta.target_resolved, identity_loaded: $meta.identity, azure_login: $meta.az_ready, discovered: $meta.discovered,
      tools: $meta.tools,
      samples_taken: ($samples | length),
      first_sample: ($samples | first | .t // null), last_sample: ($samples | last | .t // null),
      samples_before_t0: (if $meta.t0 == null then null else ($samples | map(select(.t < $meta.t0)) | length) end),
      samples_at_or_after_t0: (if $meta.t0 == null then null else ($samples | map(select(.t >= $meta.t0)) | length) end),
      lb_inventory: ($inventory.lbs // null),
      backfill: (if $backfill == null then null
                 else {window_start: $backfill.window_start, window_end: $backfill.window_end,
                       series: ($backfill.lb | length), vm_cpu_series: ($backfill.vm_cpu | length)} end),
      lb_health_source: (if ($health | length) == 0 then "none" else ($health | map({src: .source}) | sources) end),
      lb_health: $health,
      vm_cpu: [($backfill.vm_cpu // [])[]? | objects
               | {vm, minutes: (.points | length), max: ([.points[].avg | numbers] | max),
                  minutes_at_or_above_90: ([.points[] | select(.avg != null and .avg >= 90)] | length)}],
      api_probe: { readyz: ($samples | counts(.api.readyz)), tls_classical: ($samples | counts(.api.tls_classical)),
                   tls_pqc: ($samples | counts(.api.tls_pqc)),
                   readyz_transitions: ($samples | transitions(.api.readyz)),
                   tls_classical_transitions: ($samples | transitions(.api.tls_classical)) },
      vm_state_transitions: ($samples | map(select((.vms | length) > 0)) | transitions(.vms)),
      serial_console_first: ($serial | first // null),
      serial_console_last: ($serial | last // null),
      # Category increments between consecutive serial console snapshots: the
      # [from, to] window bounds when each counted event happened.
      # Each VM is compared with its previous available snapshot, so a
      # failed read does not drop events. After a console log reset the new
      # counts are reported as increments since the reset.
      serial_console_timeline: ([$serial | [.[] | .t as $t | (.vms | to_entries[]) | select((.value | type) == "object" and (.value.unavailable | not))
                                            | {t: $t, vm: .key, c: .value}]
          | group_by(.vm)[] | . as $snaps
          | range(1; $snaps | length) as $i | $snaps[$i - 1] as $a | $snaps[$i] as $b
          | (($b.c.lines // 0) < ($a.c.lines // 0)) as $reset
          | (if $reset then {from: $a.t, to: $b.t, vm: $b.vm, category: "console_log_reset", delta: null} else empty end),
            ($b.c | to_entries[] | select(.key != "lines" and (.value | type) == "number")
             | {from: $a.t, to: $b.t, vm: $b.vm, category: .key,
                delta: (if $reset then .value else .value - (($a.c[.key] // 0) | numbers) end)}
             | select(.delta > 0))] | sort_by(.to) | .[((length - 200) | if . < 0 then 0 else . end):]),
      errors: ($errors | group_by(.op) | map({key: .[0].op, value: (group_by(.category) | map({key: .[0].category, value: length}) | from_entries)}) | from_entries) }
'

# Matched case-insensitively. Published values never contain dots, IPv6-style
# colon groups, GUIDs or URLs, so any of these means something leaked.
# Keep in sync with the pre-rollout step (hack/test_azure_api_diag.py checks).
GENERIC_PATTERNS='([0-9]{1,3}\.){3}[0-9]{1,3}|([0-9a-f]{1,4}:){4,7}[0-9a-f]{1,4}|[0-9a-f]{0,4}::[0-9a-f]{0,4}|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}|/subscriptions/|resourcegroups|sig(=|%3d)|eyj[a-z0-9_-]{10,}|private key|https?://|[a-z0-9-]\.[a-z]{2,}'

leak_guard() {
  # leak_guard FILE... -> 0 only when no sensitive value or generic identifier
  # is present. grep errors (exit status 2) fail closed.
  local rc
  if [[ -s "${SENSITIVE}" ]]; then
    grep -F -q -f "${SENSITIVE}" -- "$@" 2>/dev/null
    rc=$?
    (( rc == 1 )) || return 1
  fi
  grep -i -E -q -- "${GENERIC_PATTERNS}" "$@" 2>/dev/null
  rc=$?
  (( rc == 1 )) || return 1
  return 0
}

publish() {
  local summary="${WORK_DIR}/summary.json" records_json="${WORK_DIR}/records.json" errors_json="${WORK_DIR}/errors.json" t0 tools
  t0="$(read_t0)"
  tools="$(jq -cn --arg az "$(command -v az >/dev/null 2>&1 && echo true || echo false)" \
    --arg curl "$(command -v curl >/dev/null 2>&1 && echo true || echo false)" \
    --arg openssl "$(command -v openssl >/dev/null 2>&1 && echo true || echo false)" \
    '{az: ($az == "true"), curl: ($curl == "true"), openssl: ($openssl == "true")}')"
  # One record per line; a malformed line is skipped rather than discarding
  # every record.
  jq -R -s 'split("\n") | map(select(length > 0) | (try fromjson catch null) | objects)' "${RECORDS}" \
    > "${records_json}" 2>/dev/null || echo '[]' > "${records_json}"
  jq -R -s 'split("\n") | map(select(length > 0) | split("\t") | {op: .[0], category: .[1]})' "${ERRORS}" > "${errors_json}" 2>/dev/null || echo '[]' > "${errors_json}"
  jq -n --slurpfile records "${records_json}" --slurpfile errors "${errors_json}" \
    --argjson meta "$(jq -cn --arg schema "${SCHEMA}" --arg started "${START_ISO}" --arg ended "$(now_iso)" \
      --arg reason "${TERMINATION_REASON}" --arg t0 "${t0}" --argjson tr "${TARGET_RESOLVED}" --argjson id "${IDENTITY_OK}" --argjson az "${AZ_READY}" \
      --argjson disc "${DISCOVERED}" --argjson tools "${tools}" \
      --argjson interval "${SAMPLE_INTERVAL}" --argjson max "${MAX_SAMPLES}" --argjson dur "${MAX_DURATION}" \
      '{schema: $schema, started: $started, ended: $ended, reason: $reason, t0: (if $t0 == "" then null else $t0 end),
        target_resolved: $tr, identity: $id, az_ready: $az, discovered: $disc, tools: $tools,
        config: {sample_interval_seconds: $interval, max_samples: $max, max_duration_seconds: $dur}}')" \
    "(\$records[0]) as \$records | (\$errors[0]) as \$errors | ${summary_filter}" > "${summary}" 2>/dev/null \
    || jq -cn --arg schema "${SCHEMA}" '{schema: $schema, summary_error: true}' > "${summary}"

  mkdir -p "${PUBLIC_DIR}"
  if leak_guard "${summary}" "${RECORDS}"; then
    cp "${RECORDS}" "${PUBLIC_DIR}/.samples.jsonl.tmp" && mv -f "${PUBLIC_DIR}/.samples.jsonl.tmp" "${PUBLIC_DIR}/samples.jsonl"
    cp "${summary}" "${PUBLIC_DIR}/.summary.json.tmp" && mv -f "${PUBLIC_DIR}/.summary.json.tmp" "${PUBLIC_DIR}/summary.json"
  else
    rm -f "${PUBLIC_DIR}/samples.jsonl"
    jq -cn --arg schema "${SCHEMA}" --arg reason "${TERMINATION_REASON}" --argjson n "$(wc -l < "${RECORDS}")" \
      '{schema: $schema, redaction_guard: "tripped", records_withheld: $n, termination_reason: $reason}' > "${PUBLIC_DIR}/summary.json"
    log "redaction guard tripped; public detail withheld"
  fi
}

setup() {
  WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/azure-api-diag.XXXXXX")" || exit 0
  chmod 700 "${WORK_DIR}"
  export AZURE_CONFIG_DIR="${WORK_DIR}/az-config"
  mkdir -p "${AZURE_CONFIG_DIR}"
  RECORDS="${WORK_DIR}/records.jsonl"
  ERRORS="${WORK_DIR}/errors.tsv"
  SENSITIVE="${WORK_DIR}/sensitive.txt"
  : > "${RECORDS}"
  : > "${ERRORS}"
  : > "${SENSITIVE}"
  mkdir -p "${PUBLIC_DIR}"
}

main() {
  trap on_signal TERM INT
  trap cleanup EXIT
  setup
  log "starting: interval=${SAMPLE_INTERVAL}s max_samples=${MAX_SAMPLES} max_duration=${MAX_DURATION}s"

  # Without the identity the observer still records anonymous API endpoint
  # reachability; the missing identity is reported in the error counts.
  if load_identity; then
    IDENTITY_OK=true
  fi
  if ! wait_for_target; then
    if (( TERMINATING )); then TERMINATION_REASON="sigterm"; else TERMINATION_REASON="target_unresolved"; fi
    publish
    log "finished: ${TERMINATION_REASON}"
    return 0
  fi

  while (( ! TERMINATING )); do
    if (( SEQ >= MAX_SAMPLES )); then
      TERMINATION_REASON="max_samples"
      break
    fi
    if (( $(elapsed) >= MAX_DURATION )); then
      TERMINATION_REASON="max_duration"
      break
    fi
    take_sample
    publish
    interruptible_sleep "${SAMPLE_INTERVAL}"
  done
  if (( TERMINATING )); then
    TERMINATION_REASON="sigterm"
  fi
  final_collection
  publish
  log "finished: ${TERMINATION_REASON} after ${SEQ} samples"
  return 0
}

# BASH_SOURCE is unset when ci-operator runs the commands with `bash -c`.
if [[ "${BASH_SOURCE[0]:-$0}" == "${0}" ]]; then
  main "$@"
fi
