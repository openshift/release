#!/bin/bash
# Create a new run of an on-demand branching-orchestrator Prow job.
#
# Operator procedure (the whole branching flow, end to end):
#
#   1. Trigger a phase from this repo:
#        make branching PHASE=<pre|cut|post> VERSION=X.Y [CONFIRM=true] ...
#      Without CONFIRM=true the created job is a DRY RUN: the orchestrator
#      prints its plan without writing or publishing anything. Retrigger
#      with CONFIRM=true once the plan looks right.
#   2. Watch the Prow job:
#        https://prow.ci.openshift.org/?job=periodic-ocp-branching-<phase>
#   3. Manual gates: the orchestrator stops at steps that need a human
#      (e.g. the readiness review in the cut phase). Complete the gate
#      yourself, then retrigger the same phase and acknowledge it so the
#      engine picks up where it left off:
#        MARK_DONE=cut:readiness          # manual gates, this phase only
#      MARK_DONE accepts ONLY the manual steps of the phase being
#      triggered. Publish-step state (e.g. pre:configs-pr) is reconciled
#      from GitHub and must never be acknowledged manually.
#   4. External actions are CHECKLIST-ONLY: this launcher has no way to
#      authorize external actions inside the branching jobs. Trigger them
#      separately with the existing tooling (e.g. the merge-blockers Prow
#      job via `make job JOB=periodic-openshift-release-merge-blockers`),
#      verify the result, and acknowledge completion with:
#        MARK_EXTERNAL_DONE=step=url,...  # external actions verified elsewhere
#      External acknowledgments are validated against the union of ALL
#      phases' external steps, not just the triggered phase, so a cut-phase
#      acknowledgment (e.g. cut:merge-blockers from a previous pod) can be
#      replayed when triggering post. MARK_DONE entries are NOT union-
#      replayable: they are strictly phase-bound.
#
# Do NOT run the legacy periodic-openshift-release-fast-forward job
# manually: its ignore list is narrower than the repo-brancher-
# controller's and it would fast-forward excluded repos. The
# repo-brancher-controller handles forwarding continuously.
#
# Interface:
#
#   make branching PHASE=<pre|cut|post> VERSION=X.Y [CONFIRM=true] \
#     [MARK_DONE=step1,step2] [MARK_EXTERNAL_DONE=step=url,...] \
#     [INCLUDE_SCOS=true] [CLUSTER=core-ci] \
#     [STATE=triggered] [RENDER_ONLY=true]
#
# All variables may also be given to the script directly via the
# environment. RENDER_ONLY=true (or the --render-only argument) prints the
# final ProwJob YAML without applying it, for tests and rehearsals without
# cluster access.
#
# The periodic-ocp-branching-{pre,cut,post} jobs carry a never-matching cron
# and are never scheduled; they are only ever started by rendering the job
# with mkpj and applying the resulting ProwJob, like hack/job.sh does. This
# launcher patches the rendered job's args with the flags above before
# applying it.
#
# The release repo checkout of the job's single extra_ref is the working
# directory of the job container (the same convention as
# periodic-openshift-release-fast-forward and periodic-prow-auto-config-brancher,
# which reference ./ci-operator/config), which is why the job stanzas pass
# --release-repo=.
set -euo pipefail

PHASE=${PHASE:-}
VERSION=${VERSION:-}
CONFIRM=${CONFIRM:-false}
MARK_DONE=${MARK_DONE:-}
MARK_EXTERNAL_DONE=${MARK_EXTERNAL_DONE:-}
INCLUDE_SCOS=${INCLUDE_SCOS:-false}
STATE=${STATE:-triggered}
CLUSTER=${CLUSTER:-core-ci}
RENDER_ONLY=${RENDER_ONLY:-false}

# Known step IDs per phase, from the engine plan. Used to validate the
# acknowledgments before anything is rendered or applied.
#
# MARK_DONE accepts only the manual (non-publish) steps of the triggered
# phase; publish steps are reconciled from GitHub and are never manually
# acknowledged. Currently only the cut phase has a manual step.
known_manual_steps() {
  case "$1" in
    cut)  echo "cut:readiness" ;;
    *)    echo "" ;;
  esac
}
# External steps are acknowledged with a URL to the verified result. They
# are validated against the UNION of all phases' external steps, because a
# later phase (e.g. post) may need to replay an acknowledgment recorded for
# an earlier phase's external step (e.g. cut:merge-blockers).
known_external_steps() {
  echo "cut:merge-blockers post:merge-blockers-trigger"
}

step_is_known() {  # step_is_known <step> <space-separated allowlist>
  local step="$1" allowlist="$2" known
  for known in $allowlist; do
    [[ "$step" == "$known" ]] && return 0
  done
  return 1
}

case "$PHASE" in
  pre|cut|post) ;;
  *)
    echo "PHASE must be one of pre, cut or post (got '${PHASE}')" >&2
    exit 1
    ;;
esac
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+$ ]]; then
  echo "VERSION must be of the form X.Y, e.g. 5.2 (got '${VERSION}')" >&2
  exit 1
fi

# Reject these characters before splitting the lists: read would otherwise
# silently ignore anything following a newline. Keep normal URL delimiters
# such as '&' and '=' so query strings can be passed literally.
validate_mark_characters() {
  local name="$1" value="$2" forbidden=$'`$"\'\\;<>|'
  if [[ "$value" == *["$forbidden"]* || "$value" == *[[:space:][:cntrl:]]* ]]; then
    printf '%s contains a disallowed character (got %q)\n' "$name" "$value" >&2
    exit 1
  fi
}
validate_mark_characters MARK_DONE "$MARK_DONE"
validate_mark_characters MARK_EXTERNAL_DONE "$MARK_EXTERNAL_DONE"

INTERNAL_STEPS="$( known_manual_steps "$PHASE" )"
EXTERNAL_STEPS="$( known_external_steps "$PHASE" )"

MARK_DONE_ARGS=()
if [[ -n "$MARK_DONE" ]]; then
  IFS=',' read -ra MARK_DONE_ITEMS <<< "$MARK_DONE"
  for step in "${MARK_DONE_ITEMS[@]}"; do
    if ! step_is_known "$step" "$INTERNAL_STEPS"; then
      echo "MARK_DONE contains unknown step '${step}' for the ${PHASE} phase (manual marks are phase-bound; known: ${INTERNAL_STEPS:-none})" >&2
      exit 1
    fi
    MARK_DONE_ARGS+=( "--mark-done=${step}" )
  done
fi
MARK_EXTERNAL_DONE_ARGS=()
if [[ -n "$MARK_EXTERNAL_DONE" ]]; then
  IFS=',' read -ra MARK_EXTERNAL_DONE_ITEMS <<< "$MARK_EXTERNAL_DONE"
  for item in "${MARK_EXTERNAL_DONE_ITEMS[@]}"; do
    step="${item%%=*}"
    url="${item#*=}"
    if [[ "$step" == "$item" || -z "$url" ]]; then
      echo "MARK_EXTERNAL_DONE entries must be of the form step=url (got '${item}')" >&2
      exit 1
    fi
    if ! step_is_known "$step" "$EXTERNAL_STEPS"; then
      echo "MARK_EXTERNAL_DONE contains unknown step '${step}' (external acks are replayable across phases; known: ${EXTERNAL_STEPS:-none})" >&2
      exit 1
    fi
    if [[ ! "$url" =~ ^https?:// ]]; then
      echo "MARK_EXTERNAL_DONE URL for '${step}' must be an http(s) URL (got '${url}')" >&2
      exit 1
    fi
    MARK_EXTERNAL_DONE_ARGS+=( "--mark-external-done=${step}=${url}" )
  done
fi

for name in CONFIRM INCLUDE_SCOS RENDER_ONLY; do
  value=${!name}
  case "${value,,}" in
    true|false) printf -v "$name" '%s' "${value,,}" ;;
    *)
      printf '%s must be empty, true or false (got %q)\n' "$name" "$value" >&2
      exit 1
      ;;
  esac
done
if [[ ! "$CLUSTER" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*$ ]]; then
  printf 'CLUSTER must be a cluster name (got %q)\n' "$CLUSTER" >&2
  exit 1
fi
case "$STATE" in
  triggered|scheduling|pending|success|failure|aborted|error) ;;
  *)
    printf 'STATE must be a ProwJob state (got %q)\n' "$STATE" >&2
    exit 1
    ;;
esac

for arg in "$@"; do
  case "$arg" in
    --render-only) RENDER_ONLY=true ;;
    *)
      echo "Unknown argument '${arg}' (only --render-only is supported)" >&2
      exit 1
      ;;
  esac
done

BASE="$( dirname "${BASH_SOURCE[0]}" )"
source "$BASE/images.sh"

CONTAINER_ENGINE=${CONTAINER_ENGINE:-docker}
CONTAINER_ENGINE_OPTS=${CONTAINER_ENGINE_OPTS:- --platform linux/amd64}
if [ -z ${VOLUME_MOUNT_FLAGS+x} ]; then VOLUME_MOUNT_FLAGS=':z'; else echo "VOLUME_MOUNT_FLAGS is set to '$VOLUME_MOUNT_FLAGS'" >&2; fi

if ! command -v yq >/dev/null 2>&1; then
  echo "yq is required to patch and validate the ProwJob" >&2
  exit 1
fi
if [[ "$RENDER_ONLY" != "true" ]] && ! command -v oc >/dev/null 2>&1; then
  echo "oc is required to apply the ProwJob (use RENDER_ONLY=true to render without applying)" >&2
  exit 1
fi

# Extra args to append as a JSON array. The validation above excludes
# double quotes, backslashes and control characters from argument values,
# so none needs JSON escaping.
EXTRA_ARGS=( "--version=${VERSION}" )
if [[ "$CONFIRM" == "true" ]]; then
  EXTRA_ARGS+=( "--confirm" )
else
  echo "NOTE: creating a DRY-RUN job: the orchestrator will not write or publish anything." >&2
  echo "      Pass CONFIRM=true to add --confirm and execute for real." >&2
fi
EXTRA_ARGS+=( "${MARK_DONE_ARGS[@]+"${MARK_DONE_ARGS[@]}"}" )
EXTRA_ARGS+=( "${MARK_EXTERNAL_DONE_ARGS[@]+"${MARK_EXTERNAL_DONE_ARGS[@]}"}" )
if [[ "$INCLUDE_SCOS" == "true" ]]; then
  EXTRA_ARGS+=( "--include-scos" )
fi
EXTRA_ARGS_JSON="["
for i in "${!EXTRA_ARGS[@]}"; do
  [[ "$i" -gt 0 ]] && EXTRA_ARGS_JSON+=","
  EXTRA_ARGS_JSON+="\"${EXTRA_ARGS[$i]}\""
done
EXTRA_ARGS_JSON+="]"
export EXTRA_ARGS_JSON

# Patch the rendered job's args and destination. The yq filter is static:
# every injected value is taken from the environment (strenv), never
# interpolated into the filter text itself.
FILTER='.spec.pod_spec.containers[0].args += (strenv(EXTRA_ARGS_JSON) | fromjson)
  | .spec.cluster = strenv(CLUSTER)
  | .status.state = strenv(STATE)'
export CLUSTER STATE

PJ="$($CONTAINER_ENGINE run $CONTAINER_ENGINE_OPTS \
    --rm \
    --volume "$PWD:/tmp/release${VOLUME_MOUNT_FLAGS}" \
    --workdir /tmp/release \
    "$MKPJ_IMG" \
    --config-path core-services/prow/02_config/_config.yaml \
    --supplemental-prow-config-dir core-services/prow/02_config \
    --job-config-path ci-operator/jobs/ \
    --job "periodic-ocp-branching-${PHASE}" |
    yq e "$FILTER" -)"

# Validate the rendered ProwJob before doing anything with it: exactly one
# document, the expected job and container names, the patched args present,
# and no authorize-external passthrough. mkpj names the ProwJob object after
# a UUID, so the job identity is spec.job.
pj_yq() {  # pj_yq <yq expression>
  printf '%s' "$PJ" | yq e "$1" -
}

DOC_COUNT="$( pj_yq '[.] | length' | wc -l )"
if [[ "$DOC_COUNT" != "1" ]]; then
  echo "Rendered ProwJob must be exactly one YAML document (got ${DOC_COUNT})" >&2
  exit 1
fi
PJ_KIND="$( pj_yq '.kind' )"
PJ_NAME="$( pj_yq '.metadata.name' )"
PJ_JOB="$( pj_yq '.spec.job' )"
if [[ "$PJ_KIND" != "ProwJob" ]]; then
  echo "Rendered object is not a ProwJob (kind '${PJ_KIND}')" >&2
  exit 1
fi
if [[ "$PJ_JOB" != "periodic-ocp-branching-${PHASE}" ]]; then
  echo "Rendered ProwJob is for job '${PJ_JOB}', expected 'periodic-ocp-branching-${PHASE}'" >&2
  exit 1
fi
if [[ -z "$PJ_NAME" ]]; then
  echo "Rendered ProwJob has no metadata.name" >&2
  exit 1
fi
PJ_CONTAINERS="$( pj_yq '.spec.pod_spec.containers | length' )"
if [[ "$PJ_CONTAINERS" != "1" ]]; then
  echo "Rendered ProwJob must have exactly one container (got ${PJ_CONTAINERS})" >&2
  exit 1
fi
PJ_CONTAINER_NAME="$( pj_yq '.spec.pod_spec.containers[0].name' )"
if [[ "$PJ_CONTAINER_NAME" != "branching-orchestrator" ]]; then
  echo "Rendered ProwJob container is '${PJ_CONTAINER_NAME}', expected 'branching-orchestrator'" >&2
  exit 1
fi
if [[ "$( pj_yq '[.spec.pod_spec.containers[0].args[] | select(match("^--authorize-external"))] | length != 0' )" == "true" ]]; then
  echo "Rendered ProwJob must not carry --authorize-external (external triggers are checklist-only)" >&2
  exit 1
fi
for arg in "${EXTRA_ARGS[@]}"; do
  export EXPECTED_ARG="$arg"
  if [[ "$( pj_yq '.spec.pod_spec.containers[0].args | contains([strenv(EXPECTED_ARG)])' )" != "true" ]]; then
    echo "Rendered ProwJob is missing the patched arg '${arg}'" >&2
    exit 1
  fi
done

if [[ "$RENDER_ONLY" == "true" ]]; then
  printf '%s\n' "$PJ"
  echo
  echo "RENDER_ONLY: ProwJob ${PJ_NAME} rendered, nothing applied." >&2
  exit 0
fi

printf '%s' "$PJ" | oc --context core-ci --namespace ci --as system:admin apply -f -

echo
echo "ProwJob ${PJ_NAME} for job ${PJ_JOB} created."
echo "Watch it at: https://prow.ci.openshift.org/?job=${PJ_JOB}"
