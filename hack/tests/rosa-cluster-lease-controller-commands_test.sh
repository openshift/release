#!/bin/bash

# Regression coverage for the rosa-cluster-lease controller replacement clock.
#
# The controller captures NOW_EPOCH once, before reconciliation starts, and its
# health-checking phase stamps rosa-cluster-lease/error-at with the clock at the
# moment the cluster turns unhealthy. On a long run that stamp is newer than
# NOW_EPOCH, so ageing it against the reconciliation start time reported a
# negative error age (observed: "in error for -93m, threshold is 60m") and made
# the threshold comparison meaningless.

set -o nounset
set -o errexit
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
COMMAND_SCRIPT="${SCRIPT_DIR}/../../ci-operator/step-registry/rosa/cluster-lease/controller/rosa-cluster-lease-controller-commands.sh"

# The replacement threshold the controller derives from ERROR_REPLACE_HOURS=1.
ERROR_THRESHOLD=3600

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_within() {
  local description="$1" actual="$2" expected="$3" tolerance="$4" delta
  delta=$(( actual - expected ))
  if (( delta < 0 )); then
    delta=$(( -delta ))
  fi
  if (( delta > tolerance )); then
    fail "${description}: expected ${expected} +/- ${tolerance} seconds, got ${actual}"
  fi
}

stamp_at() {
  # RFC3339 stamp for "now minus $1 seconds", the format the health check and
  # the controller write into the rosa-cluster-lease/error-at annotation.
  date -u -d "-${1} seconds" +%Y-%m-%dT%H:%M:%SZ
}

load_controller() {
  if [[ ! -f "${COMMAND_SCRIPT}" ]]; then
    fail "controller command script not found at ${COMMAND_SCRIPT}"
  fi
  # The controller returns early when sourced so its helpers can be exercised
  # without running a reconcile. PROVISION_STATE is set unconditionally just
  # below that guard, so it doubles as the probe for an escaped reconcile body.
  unset -v PROVISION_STATE
  # shellcheck source=/dev/null
  source "${COMMAND_SCRIPT}"
}

test_source_guard_skips_the_reconcile_body() {
  if [[ -n "${PROVISION_STATE:-}" ]]; then
    fail "sourcing the controller executed its reconcile body"
  fi
  if ! declare -F error_age_seconds > /dev/null; then
    fail "error_age_seconds is not defined above the source guard"
  fi
}

test_old_error_is_past_the_replacement_threshold() {
  local age
  age=$(error_age_seconds "$(stamp_at 5400)")
  assert_within "90 minute old error-at" "${age}" 5400 60
  if (( age < ERROR_THRESHOLD )); then
    fail "90 minute old error-at should exceed the ${ERROR_THRESHOLD}s threshold, got ${age}"
  fi
}

test_recent_error_is_inside_the_replacement_threshold() {
  local age
  age=$(error_age_seconds "$(stamp_at 60)")
  assert_within "1 minute old error-at" "${age}" 60 60
  if (( age >= ERROR_THRESHOLD )); then
    fail "1 minute old error-at should be under the ${ERROR_THRESHOLD}s threshold, got ${age}"
  fi
}

test_error_stamped_during_the_run_is_not_negative() {
  # The regression: health checking stamps error-at long after the reconcile
  # started. Ageing it against the stale start time yielded roughly -5580s, so
  # a stale NOW_EPOCH in scope must not influence the result.
  local age
  NOW_EPOCH=$(( $(date +%s) - 5580 ))
  export NOW_EPOCH
  age=$(error_age_seconds "$(stamp_at 0)")
  unset -v NOW_EPOCH
  if (( age < 0 )); then
    fail "error-at stamped after the reconcile start must not produce a negative age, got ${age}"
  fi
  assert_within "error-at stamped during the run" "${age}" 0 60
}

test_unparseable_error_stamp_ages_out() {
  # The established fall-through to epoch 0 ages the cluster out immediately
  # instead of silently skipping replacement.
  local age
  age=$(error_age_seconds "not-a-timestamp")
  if (( age < ERROR_THRESHOLD )); then
    fail "unparseable error-at should age out past the threshold, got ${age}"
  fi
}

test_replacement_phase_uses_the_helper() {
  if ! grep -Eq '^[[:space:]]*ERROR_AGE=\$\(error_age_seconds ' "${COMMAND_SCRIPT}"; then
    fail "the replacement phase no longer computes ERROR_AGE with error_age_seconds"
  fi
  if grep -Eq '^[[:space:]]*ERROR_AGE=.*NOW_EPOCH' "${COMMAND_SCRIPT}"; then
    fail "the replacement phase computes ERROR_AGE from the stale NOW_EPOCH again"
  fi
}

load_controller

test_source_guard_skips_the_reconcile_body
test_old_error_is_past_the_replacement_threshold
test_recent_error_is_inside_the_replacement_threshold
test_error_stamped_during_the_run_is_not_negative
test_unparseable_error_stamp_ages_out
test_replacement_phase_uses_the_helper

echo "PASS: rosa-cluster-lease controller replacement clock"
