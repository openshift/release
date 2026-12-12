#!/bin/bash
# Best-effort diagnostics for the GCP TLS groups job.
# While the API answers, record kube-apiserver conditions, revisions, and
# error lines. After it stops answering, collect redacted master serial
# consoles with gcloud. Always exit 0. Do not print secrets, IPs, or hostnames.

set +o errexit
set +o pipefail
set -o nounset
umask 077

LIVE_DIR="/var/run/secrets/ci.openshift.io/multi-stage"
DIAG_INTERVAL="${DIAG_INTERVAL:-30}"
if [[ ! "${DIAG_INTERVAL}" =~ ^[0-9]+$ ]] || [[ "${DIAG_INTERVAL}" -lt 5 ]]; then
  DIAG_INTERVAL=30
fi

OUT=""
WORKDIR=""
STOP=0
API_FAILS=0
SEEN_API=0
SERIAL_DONE=0
LAST_SERIAL_TRY=0
LAST_WAIT_NOTE=0
LAST_DEGRADED=""
PROJECT_ID=""
INFRA_ID=""
SLEEPER=""

on_signal() {
  STOP=1
  if [[ -n "${SLEEPER}" ]]; then
    kill "${SLEEPER}" 2>/dev/null || true
  fi
}
trap on_signal TERM INT

role_of() {
  local name="$1"
  if [[ "${name}" =~ kube-apiserver-operator ]]; then
    printf 'kas-operator'
  elif [[ "${name}" =~ master-([0-9]+) ]]; then
    printf 'master-%s' "${BASH_REMATCH[1]}"
  elif [[ "${name}" =~ worker ]]; then
    printf 'worker'
  else
    printf 'other'
  fi
}

find_file() {
  local base="$1"
  local candidate
  for candidate in "${SHARED_DIR:-}/${base}" "${LIVE_DIR}/${base}"; do
    if [[ -s "${candidate}" ]]; then
      printf '%s' "${candidate}"
      return 0
    fi
  done
  return 1
}

load_ids() {
  local meta project infra
  PROJECT_ID=""
  INFRA_ID=""
  meta=$(find_file metadata.json || true)
  if [[ -z "${meta}" ]]; then
    return 0
  fi
  project=$(jq -r '.gcp.projectID // empty' "${meta}" 2>/dev/null || true)
  infra=$(jq -r '.infraID // empty' "${meta}" 2>/dev/null || true)
  if [[ "${project}" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]]; then
    PROJECT_ID="${project}"
  fi
  if [[ "${infra}" =~ ^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$ ]]; then
    INFRA_ID="${infra}"
  fi
}

# Redact public artifacts. Empty ids must not be used as patterns: bash
# treats an empty ${var//pattern} pattern as a match between every character.
redact() {
  local s
  s=$(cat)
  if [[ -n "${PROJECT_ID}" ]]; then
    s=${s//"${PROJECT_ID}"/<project>}
  fi
  if [[ -n "${INFRA_ID}" ]]; then
    s=${s//"${INFRA_ID}"/<infra>}
  fi
  printf '%s\n' "${s}" | sed -E \
    -e 's/[A-Za-z0-9-]*master-([0-9]+)(\.[A-Za-z0-9.-]+)?/master-\1/g' \
    -e 's/[A-Za-z0-9-]*worker-[A-Za-z0-9-]+(\.[A-Za-z0-9.-]+)?/worker/g' \
    -e 's/([0-9]{1,3}\.){3}[0-9]{1,3}/<ip>/g' \
    -e 's/\b([0-9a-fA-F]{1,4}:){2,7}[0-9a-fA-F]{0,4}\b/<ip>/g' \
    -e 's/eyJ[A-Za-z0-9_-]{20,}/<token>/g' \
    -e 's/[Bb]earer[[:space:]]+[A-Za-z0-9._~+/=-]{8,}/Bearer <token>/g' \
    -e 's/(password|client_secret|clientSecret|access_token|refresh_token|sig)[=:][^[:space:],}]*/\1=<redacted>/Ig' \
    -e 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/<email>/g' \
    -e 's/[A-Za-z0-9][-A-Za-z0-9]*(\.[A-Za-z0-9][-A-Za-z0-9]*)+\.(com|net|org|io|internal|local|cloud|apps)/<host>/g' \
    | awk '
      BEGIN { IGNORECASE = 1 }
      /BEGIN / && /PRIVATE KEY/ { next }
      /client-key-data|client-certificate-data|id_token|refresh_token/ { next }
      length > 4000 { next }
      { print }
    '
}

note() {
  local line now
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  line=$(printf '%s' "$*" | redact)
  printf '%s %s\n' "${now}" "${line}" >> "${OUT}/events.log"
  printf '%s\n' "${line}"
}

json_array() {
  local raw="$1"
  if [[ -z "${raw}" ]]; then
    printf '[]'
    return 0
  fi
  if printf '%s' "${raw}" | jq -e 'type == "array"' >/dev/null 2>&1; then
    printf '%s' "${raw}" | jq -c .
    return 0
  fi
  printf '[]'
}

transform_item() {
  local item="$1"
  local field value role message
  for field in node pod object; do
    value=$(jq -r --arg field "${field}" 'if has($field) then .[$field] else empty end' <<<"${item}")
    if [[ -n "${value}" ]]; then
      role=$(role_of "${value}")
      item=$(jq -c --arg field "${field}" --arg role "${role}" '.[$field] = $role' <<<"${item}")
    fi
  done
  message=$(jq -r 'if has("message") then .message else empty end' <<<"${item}")
  if [[ -n "${message}" ]]; then
    message=$(printf '%s' "${message}" | redact)
    item=$(jq -c --arg message "${message}" '.message = $message' <<<"${item}")
  fi
  printf '%s' "${item}"
}

map_objects() {
  local json item out
  json=$(json_array "$1")
  out='[]'
  if [[ "${json}" == "[]" ]]; then
    printf '[]'
    return 0
  fi
  while IFS= read -r item; do
    item=$(transform_item "${item}")
    out=$(jq -c --argjson item "${item}" '. + [$item]' <<<"${out}")
  done < <(jq -c '.[]' <<<"${json}")
  printf '%s' "${out}"
}

record_api_error() {
  local errfile="$1"
  local redacted
  redacted=$(redact <"${errfile}" | awk 'NR<=4 { print }')
  if [[ -n "${redacted}" ]]; then
    {
      printf '%s ' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      printf '%s\n' "${redacted}"
    } >> "${OUT}/oc-errors.log"
  fi
  jq -nc --arg time "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg error "${redacted}" \
    '{time:$time, api:"unreachable", error:$error}' >> "${OUT}/samples.jsonl"
}

capture_log() {
  local dest="$1"
  shift
  local raw="${WORKDIR}/log.raw"
  local errfile="${WORKDIR}/log.err"
  local matched="${WORKDIR}/log.matched"
  if ! oc --request-timeout=30s logs "$@" >"${raw}" 2>"${errfile}"; then
    if [[ -s "${errfile}" ]]; then
      {
        printf '%s ' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        redact <"${errfile}" | awk 'NR<=4 { print }'
      } >> "${OUT}/oc-errors.log"
    fi
    return 0
  fi
  if [[ ! -s "${raw}" ]]; then
    return 0
  fi
  grep -Ei 'error|fail|degrad|handshake|panic|refused|timeout|EOF|x509|certificate|NodeInstaller|static pod|crash|revision|not ready|MLKEM|SecP384|tls:' \
    "${raw}" | redact | awk 'NR<=80 { print }' >"${matched}" || true
  if [[ -s "${matched}" ]]; then
    {
      printf '\n--- %s ---\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      cat "${matched}"
    } >> "${dest}"
  fi
}

write_degraded() {
  local conditions="$1"
  local summary
  summary=$(jq -r '[.[] | select(.type=="Available" or .type=="Progressing" or .type=="Degraded") | "\(.type)=\(.status) \(.reason) \(.message)"] | join(" | ")' <<<"${conditions}")
  summary=${summary:0:800}
  printf '%s\n' "${summary}" > "${OUT}/degraded-latest.txt"
  if [[ "${summary}" != "${LAST_DEGRADED}" ]]; then
    LAST_DEGRADED="${summary}"
    printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${summary}" >> "${OUT}/degraded-history.txt"
    note "kube-apiserver ${summary}"
  fi
}

one_sample() {
  local kubeconfig proxy errfile co_file kas_file pod_file co_file_all
  local conditions revisions pods degraded events now mismatch
  load_ids
  kubeconfig=$(find_file kubeconfig || true)
  if [[ -z "${kubeconfig}" ]]; then
    now=$(date +%s)
    if (( now - LAST_WAIT_NOTE >= 300 )); then
      LAST_WAIT_NOTE=${now}
      note "waiting for kubeconfig"
    fi
    return 0
  fi
  export KUBECONFIG="${kubeconfig}"
  proxy=$(find_file proxy-conf.sh || true)
  if [[ -n "${proxy}" ]]; then
    # shellcheck disable=SC1090
    source "${proxy}" || true
    set +o errexit
    set +o pipefail
  fi

  errfile="${WORKDIR}/co.err"
  co_file="${WORKDIR}/co.json"
  if ! oc --request-timeout=20s get clusteroperator kube-apiserver -o json >"${co_file}" 2>"${errfile}"; then
    if [[ "${SEEN_API}" != "1" ]]; then
      now=$(date +%s)
      if (( now - LAST_WAIT_NOTE >= 300 )); then
        LAST_WAIT_NOTE=${now}
        note "api not reachable yet"
      fi
      return 0
    fi
    API_FAILS=$((API_FAILS + 1))
    record_api_error "${errfile}"
    note "api request failed (${API_FAILS})"
    if (( API_FAILS >= 2 )); then
      note "api unreachable; collecting master serial consoles"
      collect_serial || true
    fi
    return 0
  fi
  API_FAILS=0
  SEEN_API=1

  conditions=$(jq -c '[.status.conditions[]? | {type:(.type//""), status:(.status//""), reason:(.reason//""), message:(.message//"")}]' "${co_file}")
  conditions=$(map_objects "${conditions}")

  revisions='[]'
  kas_file="${WORKDIR}/kas.json"
  if oc --request-timeout=20s get kubeapiserver cluster -o json >"${kas_file}" 2>"${WORKDIR}/kas.err"; then
    revisions=$(jq -c '[.status.nodeStatuses[]? | {node:(.nodeName//""), currentRevision:(.currentRevision//""), targetRevision:(.targetRevision//"")}]' "${kas_file}")
    revisions=$(map_objects "${revisions}")
  fi

  pods='[]'
  pod_file="${WORKDIR}/pods.json"
  if oc --request-timeout=20s get pods -n openshift-kube-apiserver -l app=kube-apiserver -o json >"${pod_file}" 2>"${WORKDIR}/pods.err"; then
    pods=$(jq -c '[.items[]? | {
      pod:(.metadata.name//""),
      phase:(.status.phase//""),
      ready:((.status.containerStatuses[]? | select(.name=="kube-apiserver") | .ready) // false),
      restarts:((.status.containerStatuses[]? | select(.name=="kube-apiserver") | .restartCount) // 0),
      reason:((.status.containerStatuses[]? | select(.name=="kube-apiserver") | (.state.waiting.reason // .state.terminated.reason // "")) // ""),
      message:((.status.containerStatuses[]? | select(.name=="kube-apiserver") | (.state.waiting.message // .state.terminated.message // "")) // "")
    }]' "${pod_file}")
    pods=$(map_objects "${pods}")
  fi

  degraded='[]'
  co_file_all="${WORKDIR}/cos.json"
  if oc --request-timeout=20s get clusteroperators -o json >"${co_file_all}" 2>"${WORKDIR}/cos.err"; then
    degraded=$(jq -c '[.items[]? | select(.metadata.name != "kube-apiserver") | select(any(.status.conditions[]?; .type=="Degraded" and .status=="True")) | .metadata.name]' "${co_file_all}")
  fi

  events='[]'
  if oc --request-timeout=20s get events -n openshift-kube-apiserver --field-selector type=Warning -o json >"${WORKDIR}/events.json" 2>"${WORKDIR}/events.err"; then
    events=$(jq -c '[.items[]? | {reason:(.reason//""), message:(.message//""), object:(.involvedObject.name//"")}] | .[-20:]' "${WORKDIR}/events.json")
    events=$(map_objects "${events}")
  fi

  jq -nc \
    --arg time "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --argjson conditions "${conditions}" \
    --argjson revisions "${revisions}" \
    --argjson pods "${pods}" \
    --argjson degraded "${degraded}" \
    --argjson events "${events}" \
    '{time:$time, api:"ok", kubeApiserverConditions:$conditions, nodeRevisions:$revisions, staticPods:$pods, otherDegraded:$degraded, warningEvents:$events}' \
    >> "${OUT}/samples.jsonl"
  jq . <<<"$(tail -n 1 "${OUT}/samples.jsonl")" > "${OUT}/latest.json"
  sync "${OUT}/samples.jsonl" || true

  write_degraded "${conditions}"
  mismatch=$(jq '[.[] | select(.currentRevision != .targetRevision)] | length' <<<"${revisions}")
  note "sample revisions_behind=${mismatch} other_degraded=$(jq -r 'join(",")' <<<"${degraded}")"

  local since="${DIAG_INTERVAL}"
  since=$((since + 15))
  capture_log "${OUT}/kas-operator.log" -n openshift-kube-apiserver-operator deploy/kube-apiserver-operator --tail=300 --since="${since}s"
  capture_log "${OUT}/kas-pods.log" -n openshift-kube-apiserver -l app=kube-apiserver --tail=120 --prefix --since="${since}s"
}

run_timeout() {
  local seconds="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "${seconds}" "$@"
    return $?
  fi
  "$@"
}

collect_serial() {
  local force="${1:-}"
  local now listfile errfile name zone role raw line rest universe
  now=$(date +%s)
  if [[ "${force}" != "force" ]]; then
    if [[ "${SERIAL_DONE}" == "1" ]]; then
      return 0
    fi
    if (( now - LAST_SERIAL_TRY < 300 )); then
      return 0
    fi
  fi
  LAST_SERIAL_TRY=${now}
  load_ids
  if [[ -z "${PROJECT_ID}" || -z "${INFRA_ID}" ]]; then
    note "skipping serial consoles; installer metadata is not ready"
    return 0
  fi
  if [[ -z "${CLUSTER_PROFILE_DIR:-}" || ! -s "${CLUSTER_PROFILE_DIR}/gce.json" ]]; then
    note "skipping serial consoles; GCP credentials are not mounted"
    return 0
  fi
  if ! command -v gcloud >/dev/null 2>&1; then
    note "skipping serial consoles; gcloud is not installed"
    return 0
  fi

  export HOME="${WORKDIR}/home"
  export CLOUDSDK_CONFIG="${HOME}/.config/gcloud"
  export CLOUDSDK_CORE_DISABLE_PROMPTS=1
  mkdir -p "${HOME}" "${CLOUDSDK_CONFIG}"
  export GOOGLE_CLOUD_KEYFILE_JSON="${CLUSTER_PROFILE_DIR}/gce.json"
  universe=$(jq -r '.universe_domain // empty' "${GOOGLE_CLOUD_KEYFILE_JSON}" 2>/dev/null || true)
  if [[ -n "${universe}" ]]; then
    export GOOGLE_CLOUD_UNIVERSE_DOMAIN="${universe}"
    gcloud config set universe_domain "${universe}" >/dev/null 2>&1 || true
  fi
  errfile="${WORKDIR}/gcloud.err"
  if ! run_timeout 120 gcloud auth activate-service-account --quiet --key-file="${GOOGLE_CLOUD_KEYFILE_JSON}" >/dev/null 2>"${errfile}"; then
    note "gcloud authentication failed"
    redact <"${errfile}" | awk 'NR<=8 { print }' > "${OUT}/serial-auth.txt"
    return 0
  fi
  if ! gcloud config set project "${PROJECT_ID}" >/dev/null 2>>"${errfile}"; then
    note "gcloud project selection failed"
    return 0
  fi

  listfile="${WORKDIR}/instances.txt"
  if ! run_timeout 180 gcloud --quiet compute instances list \
    --project="${PROJECT_ID}" \
    --filter="name~^${INFRA_ID}-master-" \
    --format="value(name,zone)" >"${listfile}" 2>"${errfile}"; then
    note "master instance list failed"
    redact <"${errfile}" | awk 'NR<=8 { print }' > "${OUT}/serial-list.txt"
    return 0
  fi
  if [[ ! -s "${listfile}" ]]; then
    note "no master instances listed yet"
    return 0
  fi

  while IFS= read -r line; do
    line=${line//$'\r'/}
    [[ -z "${line}" ]] && continue
    name=${line%%[[:space:]]*}
    rest=${line#*[[:space:]]}
    [[ "${rest}" == "${line}" ]] && continue
    zone=${rest##*/}
    zone=${zone%%[[:space:]]*}
    role=$(role_of "${name}")
    [[ "${role}" == master-* ]] || continue
    [[ -z "${zone}" ]] && continue
    raw="${WORKDIR}/serial.raw"
    if ! run_timeout 180 gcloud --quiet compute instances get-serial-port-output \
      --project="${PROJECT_ID}" --zone="${zone}" --port=1 "${name}" >"${raw}" 2>"${errfile}"; then
      {
        printf '%s\n' "serial collection failed for ${role}"
        redact <"${errfile}" | awk 'NR<=8 { print }'
      } > "${OUT}/serial-${role}.log"
      continue
    fi
    {
      printf '%s\n' "# recent console lines (${role})"
      tail -n 40 "${raw}" | redact
      printf '\n%s\n' "# matching console lines"
      grep -Ei 'error|fail|panic|handshake|tls:|kube-apiserver|kubelet|degrad|refused|timeout|x509|certificate|crash|oom|killed process|MLKEM|SecP384' \
        "${raw}" | redact | awk 'NR<=400 { print }' || true
    } > "${OUT}/serial-${role}.log"
    SERIAL_DONE=1
  done <"${listfile}"
  if [[ "${SERIAL_DONE}" == "1" ]]; then
    note "wrote redacted master serial consoles"
  fi
}

interruptible_sleep() {
  SLEEPER=""
  sleep "${DIAG_INTERVAL}" &
  SLEEPER=$!
  wait "${SLEEPER}" || true
  kill "${SLEEPER}" 2>/dev/null || true
  SLEEPER=""
}

self_test() {
  local got
  PROJECT_ID=""
  INFRA_ID=""
  got=$(printf '%s' 'remote error: tls: handshake failure' | redact)
  [[ "${got}" == "remote error: tls: handshake failure" ]] || {
    printf 'redaction changed a clean error: %s\n' "${got}"
    return 1
  }
  PROJECT_ID="example-project-1"
  INFRA_ID="ci-op-test-12345"
  got=$(printf '%s' "node ${INFRA_ID}-master-0 ip 192.0.2.10 host api.example.com ${PROJECT_ID} password=secret Bearer abcdefghijklmnop user@example.com" | redact)
  [[ "${got}" != *"${INFRA_ID}"* ]] || return 1
  [[ "${got}" != *"${PROJECT_ID}"* ]] || return 1
  [[ "${got}" != *"192.0.2.10"* ]] || return 1
  [[ "${got}" != *"api.example.com"* ]] || return 1
  [[ "${got}" != *"password=secret"* ]] || return 1
  [[ "${got}" != *"abcdefghijklmnop"* ]] || return 1
  [[ "${got}" != *"user@example.com"* ]] || return 1
  [[ "${got}" == *"master-0"* ]] || return 1
  [[ "${got}" == *"<ip>"* ]] || return 1
  [[ "${got}" == *"<host>"* ]] || return 1
  [[ "$(role_of "${INFRA_ID}-master-2")" == "master-2" ]] || return 1
  [[ "$(role_of "kube-apiserver-operator-abc")" == "kas-operator" ]] || return 1
  got=$(transform_item '{"pod":"kube-apiserver-ci-op-test-12345-master-0","message":"Get https://192.0.2.10:6443/healthz: EOF"}')
  [[ "${got}" == *'"pod":"master-0"'* ]] || {
    printf 'pod name leaked: %s\n' "${got}"
    return 1
  }
  [[ "${got}" != *"192.0.2.10"* && "${got}" == *"EOF"* ]] || {
    printf 'message redaction failed: %s\n' "${got}"
    return 1
  }
  printf 'self-test ok\n'
}

main() {
  : "${ARTIFACT_DIR:?ARTIFACT_DIR is required}"
  OUT="${ARTIFACT_DIR}/tls-groups-gcp-diag"
  mkdir -p "${OUT}"
  # Pin the temp dir. ci-operator sometimes points TMPDIR at the artifact
  # directory, and gcloud writes the service-account cache into HOME.
  WORKDIR=$(mktemp -d /tmp/tls-groups-gcp-diag.XXXXXX) || {
    note "could not create a temp directory"
    exit 0
  }
  trap 'rm -rf "${WORKDIR}"' EXIT
  trap 'on_signal' TERM INT
  note "observer started"
  while [[ "${STOP}" -eq 0 ]]; do
    one_sample || note "sample failed"
    if [[ "${STOP}" -eq 0 ]]; then
      interruptible_sleep
    fi
  done
  note "observer stopping; collecting master serial consoles"
  collect_serial force || true
  note "observer finished"
  exit 0
}

if [[ "${DIAG_SELF_TEST:-}" == "1" ]]; then
  self_test
  exit $?
fi
if [[ "${DIAG_REDACT_STDIN:-}" == "1" ]]; then
  redact
  exit 0
fi
main
