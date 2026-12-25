#!/bin/bash
set -o nounset
set -o pipefail
# Deliberately no errexit. Every exit path has to publish the bounded outcome
# document first, so a failure is reported with a reason instead of leaving the
# step to die on an unchecked command.

# The pool is fixed here on purpose. The gate exists to observe the control
# plane, and accepting a caller-supplied pool name would turn a narrow,
# read-only check into an arbitrary cluster query.
readonly POOL="master"

OUTPUT_DIR="${ARTIFACT_DIR:-/tmp}/control-plane-mcp-gate"
OUTCOME="${OUTPUT_DIR}/gate-outcome.json"

START="${SECONDS}"

# Never interpolate cluster data into a log line. Everything this prints is
# either a literal or a value already reduced to the fixed vocabulary below.
log() {
  echo "[control-plane-mcp-gate] $*"
}

if ! mkdir -p "${OUTPUT_DIR}" 2>/dev/null; then
  log "unable to create the output directory; the outcome document cannot be published."
fi

# ---- outcome state -----------------------------------------------------------
#
# The published document is assembled only from these variables. Each one is
# either an integer or a token from a fixed vocabulary, so no rendered config
# name, node name, condition message or API error text can reach ARTIFACT_DIR
# or the build log.

POLLS=0
OBS_LOOKUP="not_attempted"      # ok|forbidden|unauthenticated|not_found|timeout|unavailable|malformed_response|error|not_attempted
OBS_GENERATION_OBSERVED="unknown"  # true|false|unknown
OBS_DESIRED_PRESENT="false"
OBS_DESIRED_APPLIED="false"
OBS_DESIRED_CHANGES=0
CNT_MACHINE=""
CNT_UPDATED=""
CNT_READY=""
CNT_UNAVAILABLE=""
CNT_DEGRADED=""
COND_UPDATED="absent"           # True|False|Unknown|invalid|truncated|absent
COND_UPDATING="absent"
COND_DEGRADED="absent"
COND_NODE_DEGRADED="absent"
COND_RENDER_DEGRADED="absent"

# Held in memory only, never published: comparing the rendered configuration
# name is how a rollout that restarts mid-wait is detected, but the name itself
# is not part of the allow-listed snapshot.
LAST_DESIRED=""

num_or_null() {
  if [[ "$1" =~ ^[0-9]{1,9}$ ]]; then
    printf '%s' "$1"
  else
    printf 'null'
  fi
}

publish() {
  local result="$1" reason="$2" elapsed
  elapsed=$(( SECONDS - START ))
  if ! cat > "${OUTCOME}" <<EOF
{
  "schema": 1,
  "gate": "osd-ccs-control-plane-mcp-readiness",
  "pool": "${POOL}",
  "result": "${result}",
  "reason": "${reason}",
  "polls": ${POLLS},
  "elapsed_seconds": ${elapsed},
  "limits": {
    "timeout_seconds": ${TIMEOUT_SECONDS},
    "poll_seconds": ${POLL_SECONDS},
    "call_timeout_seconds": ${CALL_TIMEOUT_SECONDS},
    "stable_polls": ${STABLE_POLLS},
    "degraded_polls": ${DEGRADED_POLLS},
    "terminal_error_polls": ${TERMINAL_ERROR_POLLS}
  },
  "observation": {
    "lookup": "${OBS_LOOKUP}",
    "generation_observed": "${OBS_GENERATION_OBSERVED}",
    "desired_config_present": ${OBS_DESIRED_PRESENT},
    "desired_config_applied": ${OBS_DESIRED_APPLIED},
    "desired_config_changes": ${OBS_DESIRED_CHANGES},
    "counts": {
      "machine": $(num_or_null "${CNT_MACHINE}"),
      "updated": $(num_or_null "${CNT_UPDATED}"),
      "ready": $(num_or_null "${CNT_READY}"),
      "unavailable": $(num_or_null "${CNT_UNAVAILABLE}"),
      "degraded": $(num_or_null "${CNT_DEGRADED}")
    },
    "conditions": {
      "Updated": "${COND_UPDATED}",
      "Updating": "${COND_UPDATING}",
      "Degraded": "${COND_DEGRADED}",
      "NodeDegraded": "${COND_NODE_DEGRADED}",
      "RenderDegraded": "${COND_RENDER_DEGRADED}"
    }
  }
}
EOF
  then
    log "unable to write the outcome document."
  fi
}

# ---- opt-in gate -------------------------------------------------------------
#
# Evaluated before anything else. While disabled the step issues no API call at
# all, so every job that does not ask for the gate keeps the behaviour it has
# today.

# These are referenced by publish() even on the disabled path, so they are
# resolved to their declared defaults before the switch is read.
TIMEOUT_SECONDS=0
POLL_SECONDS=0
CALL_TIMEOUT_SECONDS=0
STABLE_POLLS=0
DEGRADED_POLLS=0
TERMINAL_ERROR_POLLS=0

bounded_int() {
  # bounded_int VALUE DEFAULT MIN MAX -- out-of-range and non-numeric input
  # falls back to the default rather than failing the step.
  local value="$1" fallback="$2" minimum="$3" maximum="$4"
  if [[ ! "${value}" =~ ^[0-9]{1,9}$ ]]; then
    printf '%s' "${fallback}"
    return
  fi
  if (( value < minimum || value > maximum )); then
    printf '%s' "${fallback}"
    return
  fi
  printf '%s' "${value}"
}

TIMEOUT_SECONDS="$(bounded_int "${OSD_CCS_CONTROL_PLANE_MCP_TIMEOUT_SECONDS:-}" 900 10 1800)"
POLL_SECONDS="$(bounded_int "${OSD_CCS_CONTROL_PLANE_MCP_POLL_SECONDS:-}" 15 1 120)"
CALL_TIMEOUT_SECONDS="$(bounded_int "${OSD_CCS_CONTROL_PLANE_MCP_CALL_TIMEOUT_SECONDS:-}" 30 5 120)"
STABLE_POLLS="$(bounded_int "${OSD_CCS_CONTROL_PLANE_MCP_STABLE_POLLS:-}" 3 1 10)"
DEGRADED_POLLS="$(bounded_int "${OSD_CCS_CONTROL_PLANE_MCP_DEGRADED_POLLS:-}" 3 1 20)"
TERMINAL_ERROR_POLLS="$(bounded_int "${OSD_CCS_CONTROL_PLANE_MCP_TERMINAL_ERROR_POLLS:-}" 2 1 10)"

if [[ "${OSD_CCS_CONTROL_PLANE_MCP_GATE:-false}" != "true" ]]; then
  OBS_LOOKUP="not_attempted"
  publish "disabled" "opt_in_required"
  log "disabled by default; no cluster read performed and no behaviour changed."
  exit 0
fi

if ! command -v oc >/dev/null 2>&1; then
  publish "error" "tooling_unavailable"
  log "oc is not available in this image; the gate cannot observe the pool."
  exit 1
fi

if [[ -n "${SHARED_DIR:-}" && -f "${SHARED_DIR}/proxy-conf.sh" ]]; then
  # shellcheck disable=SC1091
  source "${SHARED_DIR}/proxy-conf.sh"
fi

# The API server's error text is staged in the scratch directory before it is
# reduced to a classification, so the scratch directory must not live anywhere
# that is published or handed to another step. Comparing strings is not enough:
# a symlinked or relative TMPDIR can resolve into one of them, so canonicalise
# first and decide before anything is created.
canonicalise() {
  realpath -m -- "$1" 2>/dev/null || readlink -m -- "$1" 2>/dev/null || true
}

SCRATCH_BASE="$(canonicalise "${TMPDIR:-/tmp}")"
ARTIFACT_CANON="$(canonicalise "${ARTIFACT_DIR:-}")"
SHARED_CANON="$(canonicalise "${SHARED_DIR:-}")"
if [[ -z "${SCRATCH_BASE}" ]]; then
  SCRATCH_BASE="/tmp"
fi
for published in "${ARTIFACT_CANON}" "${SHARED_CANON}"; do
  if [[ -n "${published}" && "${SCRATCH_BASE}/" == "${published}"/* ]]; then
    SCRATCH_BASE="/tmp"
  fi
done

SCRATCH="$(mktemp -d "${SCRATCH_BASE}/control-plane-mcp-gate.XXXXXX" 2>/dev/null)" || SCRATCH=""
if [[ -z "${SCRATCH}" || ! -d "${SCRATCH}" ]]; then
  publish "error" "scratch_unavailable"
  log "unable to create a private scratch directory."
  exit 1
fi
chmod 0700 "${SCRATCH}"

SLEEP_PID=""
# shellcheck disable=SC2317  # invoked via trap
cleanup() {
  if [[ -n "${SLEEP_PID}" ]]; then
    kill "${SLEEP_PID}" 2>/dev/null || true
  fi
  rm -rf "${SCRATCH}" 2>/dev/null || true
}
trap cleanup EXIT

# Publish a provisional outcome immediately, so the document still exists and
# still says something true if the step is killed before it finishes.
publish "error" "interrupted"
trap 'publish "error" "interrupted"; cleanup; exit 1' HUP INT TERM

# ---- observation -------------------------------------------------------------
#
# One read-only GET per poll, projected server-side into a fixed set of fields.
# `with`/`if` guards keep a partially populated status from turning into a
# template error, and every field is re-validated below before it is used.
readonly TEMPLATE='{{with .metadata}}{{.generation}}{{end}}|{{with .status}}{{.observedGeneration}}{{end}}|{{with .spec}}{{with .configuration}}{{.name}}{{end}}{{end}}|{{with .status}}{{with .configuration}}{{.name}}{{end}}{{end}}|{{with .status}}{{.machineCount}}{{end}}|{{with .status}}{{.updatedMachineCount}}{{end}}|{{with .status}}{{.readyMachineCount}}{{end}}|{{with .status}}{{.unavailableMachineCount}}{{end}}|{{with .status}}{{.degradedMachineCount}}{{end}}|{{with .status}}{{if .conditions}}{{range .conditions}}{{.type}}={{.status}};{{end}}{{end}}{{end}}'

readonly MAX_CONDITIONS=32

classify_error() {
  # Derived from, never containing, the API error text.
  local detail
  detail="$(tr '[:upper:]' '[:lower:]' < "${SCRATCH}/err" 2>/dev/null | tr -d '\000')"
  case "${detail}" in
    *forbidden*|*"cannot get resource"*|*"cannot list resource"*|*"is not allowed"*) printf 'forbidden' ;;
    *unauthorized*|*unauthenticated*|*"invalid bearer token"*|*"must be logged in"*) printf 'unauthenticated' ;;
    # An incomplete discovery response produces "the server doesn't have a
    # resource type ...", which is a transient apiserver condition rather than
    # an absent pool, so it is retried instead of failing the gate outright.
    *"doesn't have a resource type"*|*"server doesn't have a resource"*) printf 'unavailable' ;;
    *"not found"*|*"could not find"*) printf 'not_found' ;;
    *"timed out"*|*timeout*|*"context deadline exceeded"*) printf 'timeout' ;;
    *"connection refused"*|*"no route to host"*|*"unable to connect"*|*"service unavailable"*|*"no such host"*|*eof*) printf 'unavailable' ;;
    *) printf 'error' ;;
  esac
}

condition_value() {
  # Reads the projected "Type=Status;" list and returns the first entry of the
  # requested type. A type that is absent, or that carries a value outside the
  # API's enum, is reported as such rather than being treated as satisfied; a
  # list long enough to hit the scan bound reports "truncated", so a capped
  # scan is never published as an absent condition.
  local want="$1" rest="$2" item type status seen=0
  while [[ -n "${rest}" ]] && (( seen < MAX_CONDITIONS )); do
    seen=$(( seen + 1 ))
    item="${rest%%;*}"
    if [[ "${rest}" == *";"* ]]; then
      rest="${rest#*;}"
    else
      rest=""
    fi
    [[ -z "${item}" || "${item}" != *"="* ]] && continue
    type="${item%%=*}"
    status="${item#*=}"
    if [[ "${type}" == "${want}" ]]; then
      case "${status}" in
        True|False|Unknown) printf '%s' "${status}" ;;
        *) printf 'invalid' ;;
      esac
      return
    fi
  done
  if [[ -n "${rest}" ]]; then
    printf 'truncated'
    return
  fi
  printf 'absent'
}

normalise_count() {
  if [[ "$1" =~ ^[0-9]{1,9}$ ]]; then
    printf '%s' "$1"
  else
    printf ''
  fi
}

reset_observation() {
  # The published snapshot describes the most recent poll and nothing else.
  # Carrying fields over from an earlier poll would pair a failed lookup with
  # counts and conditions that were not observed at that moment.
  OBS_LOOKUP="not_attempted"
  OBS_GENERATION_OBSERVED="unknown"
  OBS_DESIRED_PRESENT="false"
  OBS_DESIRED_APPLIED="false"
  CNT_MACHINE=""
  CNT_UPDATED=""
  CNT_READY=""
  CNT_UNAVAILABLE=""
  CNT_DEGRADED=""
  COND_UPDATED="absent"
  COND_UPDATING="absent"
  COND_DEGRADED="absent"
  COND_NODE_DEGRADED="absent"
  COND_RENDER_DEGRADED="absent"
}

observe() {
  # Returns 0 when a well-formed observation was recorded, 1 when the pool
  # could not be read or understood. OBS_LOOKUP always carries the reason.
  local raw code bars
  local f_gen f_obs f_desired f_applied f_machine f_updated f_ready f_unavailable f_degraded f_conditions
  reset_observation
  : > "${SCRATCH}/err"
  raw="$(oc get machineconfigpool "${POOL}" \
    --request-timeout="${CALL_TIMEOUT_SECONDS}s" \
    -o go-template="${TEMPLATE}" 2>"${SCRATCH}/err")"
  code=$?
  if (( code != 0 )); then
    OBS_LOOKUP="$(classify_error)"
    return 1
  fi

  bars="${raw//[!|]/}"
  if (( ${#bars} != 9 )); then
    OBS_LOOKUP="malformed_response"
    return 1
  fi
  IFS='|' read -r f_gen f_obs f_desired f_applied f_machine f_updated f_ready f_unavailable f_degraded f_conditions <<<"${raw}"

  OBS_LOOKUP="ok"

  # A status that has not caught up with the spec is stale: the conditions and
  # counts in it describe an earlier generation and say nothing about the
  # rollout that is in flight now.
  local generation observed
  generation="$(normalise_count "${f_gen}")"
  observed="$(normalise_count "${f_obs}")"
  if [[ -z "${generation}" || -z "${observed}" ]]; then
    OBS_GENERATION_OBSERVED="unknown"
  elif (( observed == generation )); then
    OBS_GENERATION_OBSERVED="true"
  else
    OBS_GENERATION_OBSERVED="false"
  fi

  # "<no value>" is what the template renders for a key the object does not
  # have; it is not a configuration name.
  if [[ -n "${f_desired}" && "${f_desired}" != "<no value>" ]]; then
    OBS_DESIRED_PRESENT="true"
  else
    OBS_DESIRED_PRESENT="false"
  fi
  if [[ "${OBS_DESIRED_PRESENT}" == "true" && "${f_applied}" == "${f_desired}" ]]; then
    OBS_DESIRED_APPLIED="true"
  else
    OBS_DESIRED_APPLIED="false"
  fi
  if [[ "${OBS_DESIRED_PRESENT}" == "true" && -n "${LAST_DESIRED}" && "${f_desired}" != "${LAST_DESIRED}" ]]; then
    OBS_DESIRED_CHANGES=$(( OBS_DESIRED_CHANGES + 1 ))
    # A fresh rollout started while we were waiting: nothing observed before it
    # counts towards stability.
    STREAK=0
  fi
  if [[ "${OBS_DESIRED_PRESENT}" == "true" ]]; then
    LAST_DESIRED="${f_desired}"
  fi

  CNT_MACHINE="$(normalise_count "${f_machine}")"
  CNT_UPDATED="$(normalise_count "${f_updated}")"
  CNT_READY="$(normalise_count "${f_ready}")"
  CNT_UNAVAILABLE="$(normalise_count "${f_unavailable}")"
  CNT_DEGRADED="$(normalise_count "${f_degraded}")"

  COND_UPDATED="$(condition_value Updated "${f_conditions}")"
  COND_UPDATING="$(condition_value Updating "${f_conditions}")"
  COND_DEGRADED="$(condition_value Degraded "${f_conditions}")"
  COND_NODE_DEGRADED="$(condition_value NodeDegraded "${f_conditions}")"
  COND_RENDER_DEGRADED="$(condition_value RenderDegraded "${f_conditions}")"
  return 0
}

converged() {
  # Every clause has to hold. A missing condition, an unparseable count or a
  # status that has not observed the current generation is not convergence.
  [[ "${OBS_LOOKUP}" == "ok" ]] || return 1
  [[ "${OBS_GENERATION_OBSERVED}" == "true" ]] || return 1
  [[ "${OBS_DESIRED_PRESENT}" == "true" ]] || return 1
  [[ "${OBS_DESIRED_APPLIED}" == "true" ]] || return 1
  [[ "${COND_UPDATED}" == "True" ]] || return 1
  [[ "${COND_UPDATING}" == "False" ]] || return 1
  [[ "${COND_DEGRADED}" == "False" ]] || return 1
  [[ "${COND_NODE_DEGRADED}" == "False" ]] || return 1
  [[ "${COND_RENDER_DEGRADED}" == "False" ]] || return 1
  [[ -n "${CNT_MACHINE}" && -n "${CNT_UPDATED}" && -n "${CNT_READY}" ]] || return 1
  [[ -n "${CNT_UNAVAILABLE}" && -n "${CNT_DEGRADED}" ]] || return 1
  (( CNT_MACHINE > 0 )) || return 1
  (( CNT_UPDATED == CNT_MACHINE )) || return 1
  (( CNT_READY == CNT_MACHINE )) || return 1
  (( CNT_UNAVAILABLE == 0 )) || return 1
  (( CNT_DEGRADED == 0 )) || return 1
  return 0
}

degraded() {
  [[ "${OBS_LOOKUP}" == "ok" ]] || return 1
  [[ "${COND_DEGRADED}" == "True" ]] && return 0
  [[ "${COND_NODE_DEGRADED}" == "True" ]] && return 0
  [[ "${COND_RENDER_DEGRADED}" == "True" ]] && return 0
  [[ -n "${CNT_DEGRADED}" ]] && (( CNT_DEGRADED > 0 )) && return 0
  return 1
}

log_poll() {
  log "poll=${POLLS} lookup=${OBS_LOOKUP} generation_observed=${OBS_GENERATION_OBSERVED}" \
      "desired_config_applied=${OBS_DESIRED_APPLIED}" \
      "machine=${CNT_MACHINE:-absent} updated=${CNT_UPDATED:-absent} ready=${CNT_READY:-absent}" \
      "unavailable=${CNT_UNAVAILABLE:-absent} degraded_machines=${CNT_DEGRADED:-absent}" \
      "Updated=${COND_UPDATED} Updating=${COND_UPDATING} Degraded=${COND_DEGRADED}" \
      "NodeDegraded=${COND_NODE_DEGRADED} RenderDegraded=${COND_RENDER_DEGRADED}"
}

fail() {
  local reason="$1"
  publish "not_converged" "${reason}"
  log "control plane pool did not converge: ${reason}; see control-plane-mcp-gate/gate-outcome.json"
  exit 1
}

# ---- bounded wait ------------------------------------------------------------

log "waiting up to ${TIMEOUT_SECONDS}s for the control plane pool to converge" \
    "(poll ${POLL_SECONDS}s, ${STABLE_POLLS} stable polls required)."

STREAK=0
DEGRADED_STREAK=0
ERROR_STREAK=0
LAST_ERROR_CLASS=""

while :; do
  POLLS=$(( POLLS + 1 ))
  if observe; then
    ERROR_STREAK=0
    LAST_ERROR_CLASS=""
    log_poll
    if degraded; then
      DEGRADED_STREAK=$(( DEGRADED_STREAK + 1 ))
      STREAK=0
      if (( DEGRADED_STREAK >= DEGRADED_POLLS )); then
        fail "degraded"
      fi
    else
      DEGRADED_STREAK=0
      if converged; then
        STREAK=$(( STREAK + 1 ))
        if (( STREAK >= STABLE_POLLS )); then
          publish "converged" "converged"
          log "control plane pool converged after ${POLLS} polls."
          exit 0
        fi
      else
        STREAK=0
      fi
    fi
  else
    # An API or RBAC failure is never passed over in silence. A class that
    # cannot resolve itself fails the gate as soon as it is confirmed; anything
    # that might be transient is retried, and still fails the gate if it is
    # still there when the budget runs out.
    STREAK=0
    # A poll that could not be read is not a degraded observation either, so
    # the degraded streak has to break here too for it to mean "consecutive".
    DEGRADED_STREAK=0
    # The streak is per class: two different failures in a row are two
    # single occurrences, not a confirmation of either.
    if [[ "${OBS_LOOKUP}" == "${LAST_ERROR_CLASS}" ]]; then
      ERROR_STREAK=$(( ERROR_STREAK + 1 ))
    else
      ERROR_STREAK=1
      LAST_ERROR_CLASS="${OBS_LOOKUP}"
    fi
    log "poll=${POLLS} lookup=${OBS_LOOKUP} (consecutive=${ERROR_STREAK})"
    case "${OBS_LOOKUP}" in
      forbidden|unauthenticated)
        if (( ERROR_STREAK >= TERMINAL_ERROR_POLLS )); then
          publish "error" "rbac_denied"
          log "reading the control plane pool was denied; the gate cannot" \
              "observe the rollout and will not assume it finished."
          exit 1
        fi
        ;;
      not_found)
        if (( ERROR_STREAK >= TERMINAL_ERROR_POLLS )); then
          publish "error" "pool_not_found"
          log "the control plane pool was not found."
          exit 1
        fi
        ;;
      malformed_response)
        if (( ERROR_STREAK >= TERMINAL_ERROR_POLLS )); then
          publish "error" "invalid_state"
          log "the control plane pool status could not be understood."
          exit 1
        fi
        ;;
    esac
  fi

  if (( SECONDS - START >= TIMEOUT_SECONDS )); then
    if [[ "${OBS_LOOKUP}" != "ok" ]]; then
      publish "error" "lookup_error"
      log "the control plane pool could not be read within the budget."
      exit 1
    fi
    fail "timeout_waiting_for_convergence"
  fi
  # Bash defers a trap while a foreground child runs, so the wait between polls
  # happens in the background: a TERM from ci-operator is then handled while the
  # step is sleeping rather than up to a full poll interval later.
  sleep "${POLL_SECONDS}" &
  SLEEP_PID=$!
  wait "${SLEEP_PID}" 2>/dev/null || true
  SLEEP_PID=""
done
