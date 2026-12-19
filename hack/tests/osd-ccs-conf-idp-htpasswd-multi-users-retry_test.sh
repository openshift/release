#!/bin/bash

# Behavioral tests for the retry added to the osd-ccs-conf-idp-htpasswd
# multi-users step.
#
# Every test runs the real step script against a stub `ocm` on PATH. Nothing
# here reaches a cluster, an API endpoint or a credential store: the stub serves
# a scripted response per attempt and records what it was asked to do, which is
# what makes the per user and per attempt assertions below possible.

set -o nounset
set -o errexit
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
COMMAND_SCRIPT="${SCRIPT_DIR}/../../ci-operator/step-registry/osd-ccs/conf/idp/htpasswd/multi-users/osd-ccs-conf-idp-htpasswd-multi-users-commands.sh"
REF_FILE="${SCRIPT_DIR}/../../ci-operator/step-registry/osd-ccs/conf/idp/htpasswd/multi-users/osd-ccs-conf-idp-htpasswd-multi-users-ref.yaml"
# The refusal this step reacts to, as a response body. Only the code and the
# reason are reproduced from the refusal that was observed; there is no
# operation id and nothing identifying a cluster or an environment.
BUSY_FIXTURE="${SCRIPT_DIR}/testdata/osd-ccs-conf-idp-htpasswd-multi-users/idp-busy-409.json"

# The step script parses and builds JSON with jq, and so does the stub. Mocking
# jq away would delete the classification behaviour these tests exist to cover,
# so a missing jq is a failure here rather than a reason to skip: the tests
# would otherwise report success without having run.
if ! command -v jq >/dev/null 2>&1; then
  echo "ERROR: $(basename "${BASH_SOURCE[0]}") needs jq, which this image does not provide." >&2
  exit 1
fi
if [[ ! -f "${BUSY_FIXTURE}" ]]; then
  echo "ERROR: missing fixture ${BUSY_FIXTURE}" >&2
  exit 1
fi
# The step's waits are intercepted by a stub below. Resolve the real `sleep`
# here, while the stub directory is not yet on PATH, so the stub can delegate
# to it by absolute path instead of finding itself.
REAL_SLEEP="$(command -v sleep || true)"
if [[ ! -x "${REAL_SLEEP}" ]]; then
  echo "ERROR: $(basename "${BASH_SOURCE[0]}") needs sleep, which this image does not provide." >&2
  exit 1
fi

TEST_ROOT=$(mktemp -d)
cleanup() {
  rm -rf "${TEST_ROOT}"
}
trap cleanup EXIT

FAILURES=0
CURRENT_TEST=""

fail() {
  echo "FAIL: ${CURRENT_TEST}: $*" >&2
  FAILURES=$((FAILURES + 1))
}

assert_equals() {
  local actual="${1}" expected="${2}" description="${3}"
  [[ "${actual}" == "${expected}" ]] || fail "${description}: expected '${expected}', got '${actual}'"
}

assert_file_contains() {
  local file="${1}" expected="${2}" description="${3}"
  if [[ ! -f "${file}" ]]; then
    fail "${description}: ${file} does not exist"
    return
  fi
  grep -Fq -- "${expected}" "${file}" || fail "${description}: expected '${expected}' in ${file}"
}

# A missing file would make grep report "no match" and pass vacuously, so the
# file has to exist for the absence of the text to mean anything.
assert_file_lacks() {
  local file="${1}" unexpected="${2}" description="${3}"
  if [[ ! -f "${file}" ]]; then
    fail "${description}: ${file} does not exist"
    return
  fi
  if grep -Fq -- "${unexpected}" "${file}"; then
    fail "${description}: did not expect '${unexpected}' in ${file}"
  fi
}

# As above, for an extended regular expression. Used where the thing that must
# be absent is a shape rather than a literal, so that the test never has to
# hold the value it is checking for.
assert_file_lacks_pattern() {
  local file="${1}" unexpected="${2}" description="${3}"
  if [[ ! -f "${file}" ]]; then
    fail "${description}: ${file} does not exist"
    return
  fi
  if grep -Eq -- "${unexpected}" "${file}"; then
    fail "${description}: did not expect /${unexpected}/ in ${file}"
  fi
}

# Every password the step generates is this shape, so a search for it finds any
# of them without this process ever being told one. The step builds them as
# HTPasswd_ followed by six characters drawn from A-Za-z0-9.
GENERATED_PASSWORD_PATTERN='HTPasswd_[A-Za-z0-9]{6}'

# The stub `ocm`. `ocm post` consumes the request body on stdin, records a
# digest of it, and serves the next scripted response for that user.
#
# The error bodies reproduce what the shipped CLI actually emits: for any status
# >= 400 `ocm post` writes the response body to stderr and nothing to stdout,
# re-encoded as JSON indented by two spaces, and exits 1. A send failure instead
# never reaches that path and prints a plain `Error: ...` line. The step script
# has to classify all of these from stderr alone, so the stub reproduces the
# shape rather than a convenient single line.
write_ocm_stub() {
  cat >"${MOCK_BIN}/ocm" <<'STUB'
#!/bin/bash
set -o nounset
set -o pipefail

state="${MOCK_STATE}"

case "${1:-}" in
  version)
    echo "1.0.18"
    exit 0
    ;;
  login)
    echo "login $*" >>"${state}/calls"
    exit 0
    ;;
  get)
    echo "get ${2:-}" >>"${state}/calls"
    if [[ "${2:-}" == */identity_providers ]]; then
      echo '{"kind":"IdentityProviderList","items":[{"id":"idp-stub","type":"HTPasswdIdentityProvider"}]}'
    else
      echo '{"kind":"IdentityProvider","id":"idp-stub","type":"HTPasswdIdentityProvider"}'
    fi
    exit 0
    ;;
  post)
    body="$(cat)"
    username="$(printf '%s' "${body}" | jq -r '.username // "unknown"')"
    echo "post ${username}" >>"${state}/posts"
    # A digest of the body, not the body: it carries a plaintext password, and
    # the test harness must no more put one on disk than the step does. A
    # digest is still enough to prove that two attempts sent the same bytes,
    # and enough to tie a body to a password the test already knows.
    printf '%s\n' "${body}" | sha256sum | cut -d' ' -f1 >>"${state}/body-digests"

    attempt=1
    if [[ -f "${state}/attempts-${username}" ]]; then
      attempt=$(( $(cat "${state}/attempts-${username}") + 1 ))
    fi
    echo "${attempt}" >"${state}/attempts-${username}"

    response="ok"
    if [[ -f "${state}/plan-${username}" ]]; then
      scripted="$(sed -n "${attempt}p" "${state}/plan-${username}")"
      if [[ -n "${scripted}" ]]; then
        response="${scripted}"
      fi
    fi

    # Each failure arm sets the exact bytes the real CLI would put on stderr.
    # They are also written to last-stderr so a test can assert that the step
    # re-emitted them unchanged, rather than merely mentioning them.
    err_body=""
    exit_code=1
    case "${response}" in
      ok)
        echo '{"kind":"HTPasswdUser","id":"user-stub"}'
        : >"${state}/last-stderr"
        exit 0
        ;;
      # A request that succeeds can still have written to stderr. Whatever it
      # wrote has to survive the step capturing that stream.
      ok-with-warning)
        echo '{"kind":"HTPasswdUser","id":"user-stub"}'
        printf '%s\n' "W: a warning from ocm that must reach the job log" >"${state}/last-stderr"
        printf '%s\n' "W: a warning from ocm that must reach the job log" >&2
        exit 0
        ;;
      # Waits before succeeding. Nothing in the step pauses around a request
      # that is going to succeed, so this is the only way to hold one open
      # while a signal is delivered. The wait goes through the `sleep` stub,
      # which is what the test actually synchronises on.
      ok-in-flight)
        sleep "${MOCK_IN_FLIGHT_SECONDS:-6}"
        echo '{"kind":"HTPasswdUser","id":"user-stub"}'
        : >"${state}/last-stderr"
        exit 0
        ;;
      # The observed refusal, and three bodies that differ from it in exactly
      # one way. Deriving them from the one fixture keeps the difference under
      # test to the field each case is named for.
      busy)
        err_body="$(cat "${BUSY_FIXTURE}")"
        ;;
      conflict-other-reason)
        err_body="$(jq '.reason = "HTPasswd user already exists"' "${BUSY_FIXTURE}")"
        ;;
      # The observed reason ends without a full stop. A body that differs only
      # by that one character is a different refusal and must not be repeated.
      conflict-reason-trailing-period)
        err_body="$(jq '.reason += "."' "${BUSY_FIXTURE}")"
        ;;
      conflict-other-code)
        err_body="$(jq '.code = "CLUSTERS-MGMT-93" | .id = "93"' "${BUSY_FIXTURE}")"
        ;;
      noise-then-busy)
        # The refusal is there, but it is not the whole of stderr. Classifying
        # only the last JSON value in the capture would call this retryable,
        # so the unaccounted-for object deliberately comes first.
        err_body="$(printf '%s\n' '{"kind":"Error","code":"CLUSTERS-MGMT-1","reason":"unrelated"}'; cat "${BUSY_FIXTURE}")"
        ;;
      transport)
        err_body="Error: Can't send request: Post \"https://api.stub.invalid/api/clusters_mgmt/v1\": dial tcp: lookup api.stub.invalid: no such host"
        ;;
      # `ocm post` always exits 1, but the step promises to pass the CLI's
      # status through rather than to synthesise one. A distinctive code is
      # the only way to tell those two implementations apart.
      transport-exit-7)
        err_body="Error: Can't send request: Post \"https://api.stub.invalid\": connection refused"
        exit_code=7
        ;;
      html)
        err_body='<html><head><title>503 Service Unavailable</title></head></html>'
        ;;
      array)
        err_body='[{"kind":"Error","code":"CLUSTERS-MGMT-409","reason":"Another IDP update in progress. Please try again later."}]'
        ;;
      empty)
        : >"${state}/last-stderr"
        exit 1
        ;;
      scalar)
        err_body='409'
        ;;
      *)
        echo "stub: unknown scripted response '${response}'" >&2
        exit 99
        ;;
    esac

    printf '%s\n' "${err_body}" >"${state}/last-stderr"
    printf '%s\n' "${err_body}" >&2
    exit "${exit_code}"
    ;;
esac

echo "stub: unexpected invocation: $*" >&2
exit 98
STUB
  chmod 0755 "${MOCK_BIN}/ocm"
}

# The `sleep` the step and the `ocm` stub call. It exists so that a test can
# own the moment a wait is entered instead of racing it.
#
# Off by default it is the real `sleep`, because the backoff cases assert on
# the time the step actually spends waiting. When the case has asked for the
# handshake it instead announces that the wait has begun and then stays in it
# until the case releases it. That closes the window a marker alone leaves
# open: a marker says the step reached the wait, but the wait still ends on a
# clock, so a parent held off the CPU for longer than the delay would signal
# a step that had already moved on. Here the step cannot leave the wait until
# the test says so, whenever the test gets round to saying it.
#
# The release poll is bounded so that a case which fails before releasing
# cannot leave this process running for the rest of the suite.
write_sleep_stub() {
  cat >"${MOCK_BIN}/sleep" <<STUB
#!/bin/bash
set -o nounset

state="\${MOCK_STATE}"
printf '%s\n' "\${1:-}" >>"\${state}/sleeps"

if [[ ! -e "\${state}/handshake-sleep" ]]; then
  exec "${REAL_SLEEP}" "\$@"
fi

: >"\${state}/sleeping"
waited=0
while [[ ! -e "\${state}/release-sleep" ]]; do
  if [[ "\${waited}" -ge "\${MOCK_SLEEP_TIMEOUT_SECONDS:-120}" ]]; then
    break
  fi
  "${REAL_SLEEP}" 1
  waited=\$((waited + 1))
done
exit 0
STUB
  chmod 0755 "${MOCK_BIN}/sleep"
}

# Prepare an isolated environment for one test and run the step script in it.
# Returns the script's exit status in STATUS; its stdout and stderr are kept
# separately so the tests can tell what the step reported from what the CLI did.
setup_case() {
  CURRENT_TEST="${1}"
  CASE_DIR="${TEST_ROOT}/${CURRENT_TEST}"
  MOCK_BIN="${CASE_DIR}/bin"
  MOCK_STATE="${CASE_DIR}/state"
  SHARED_DIR="${CASE_DIR}/shared"
  CLUSTER_PROFILE_DIR="${CASE_DIR}/profile"
  STEP_TMPDIR="${CASE_DIR}/tmp"
  STDOUT_FILE="${CASE_DIR}/stdout"
  STDERR_FILE="${CASE_DIR}/stderr"

  mkdir -p "${MOCK_BIN}" "${MOCK_STATE}" "${SHARED_DIR}" "${CLUSTER_PROFILE_DIR}" "${STEP_TMPDIR}"
  echo "stub-cluster-id" >"${SHARED_DIR}/cluster-id"
  echo "stub-offline-token" >"${CLUSTER_PROFILE_DIR}/ocm-token"
  : >"${MOCK_STATE}/posts"
  : >"${MOCK_STATE}/body-digests"
  : >"${MOCK_STATE}/calls"
  : >"${MOCK_STATE}/sleeps"
  write_ocm_stub
  write_sleep_stub

  # Reset the knobs every case sets, so one case cannot configure the next. A
  # variable assignment that prefixes a shell function call outlives the call,
  # so the cases below assign them plainly instead.
  USER_COUNT=3
  HTPASSWD_USER_MAX_ATTEMPTS=3
  HTPASSWD_USER_RETRY_INITIAL_DELAY_SECONDS=0
  HTPASSWD_USER_RETRY_MAX_DELAY_SECONDS=0
}

# Script the stub's answers for one user: one response name per line, the first
# line answering the first attempt. Attempts past the last line succeed.
plan_for_user() {
  local username="${1}"
  shift
  printf '%s\n' "$@" >"${MOCK_STATE}/plan-${username}"
}

# `env -i` so the step sees nothing of this shell: no host ocm configuration,
# no inherited credentials, and no knob left over from the surrounding run.
build_step_invocation() {
  STEP_INVOCATION=(
    env -i
    "PATH=${MOCK_BIN}:${PATH}"
    "HOME=${CASE_DIR}"
    "SHARED_DIR=${SHARED_DIR}"
    "CLUSTER_PROFILE_DIR=${CLUSTER_PROFILE_DIR}"
    "TMPDIR=${STEP_TMPDIR}"
    "MOCK_STATE=${MOCK_STATE}"
    "BUSY_FIXTURE=${BUSY_FIXTURE}"
    "OCM_LOGIN_ENV=staging"
    "USER_COUNT=${USER_COUNT}"
    "HTPASSWD_USER_RETRY_INITIAL_DELAY_SECONDS=${HTPASSWD_USER_RETRY_INITIAL_DELAY_SECONDS}"
    "HTPASSWD_USER_RETRY_MAX_DELAY_SECONDS=${HTPASSWD_USER_RETRY_MAX_DELAY_SECONDS}"
  )
  # Passed only when a case asks for a specific limit, so that the cases which
  # leave it empty exercise the default the step ships with.
  if [[ -n "${HTPASSWD_USER_MAX_ATTEMPTS}" ]]; then
    STEP_INVOCATION+=("HTPASSWD_USER_MAX_ATTEMPTS=${HTPASSWD_USER_MAX_ATTEMPTS}")
  fi
  STEP_INVOCATION+=(bash "${COMMAND_SCRIPT}")
}

run_step() {
  build_step_invocation
  STATUS=0
  "${STEP_INVOCATION[@]}" >"${STDOUT_FILE}" 2>"${STDERR_FILE}" || STATUS=$?
}

# Started as a simple command so that STEP_PID is the step's own shell and a
# signal reaches it rather than an intermediate subshell.
run_step_in_background() {
  build_step_invocation
  "${STEP_INVOCATION[@]}" >"${STDOUT_FILE}" 2>"${STDERR_FILE}" &
  STEP_PID=$!
}

# How long a case waits for the step to park in its wait, and how long it then
# waits for the step to exit. Both are generous: they exist to stop a wedged
# step from hanging the suite, not to time anything the suite asserts on.
HANDSHAKE_TIMEOUT_SECONDS=60
STEP_EXIT_TIMEOUT_SECONDS=60

# Ask the `sleep` stub to hold the next wait open rather than let the clock
# end it. Call before starting the step.
arm_sleep_handshake() {
  : >"${MOCK_STATE}/handshake-sleep"
}

# Let the held wait finish. Call only once the signal under test has been
# delivered, so the step cannot leave the wait before it arrives.
release_sleep_handshake() {
  : >"${MOCK_STATE}/release-sleep"
}

# Block until the step has parked in the wait, bounded. Returns non-zero if it
# never got there, so a step that never reached the wait is reported rather
# than silently signalled somewhere else.
wait_for_sleeping_step() {
  local waited=0
  while [[ ! -e "${MOCK_STATE}/sleeping" ]]; do
    if [[ "${waited}" -ge "${HANDSHAKE_TIMEOUT_SECONDS}" ]]; then
      return 1
    fi
    sleep 1
    waited=$((waited + 1))
  done
  return 0
}

# Reap the backgrounded step, recording its status in STATUS. Returns non-zero
# when it had to be killed because it outlasted the bound, so a step that
# ignored the signal is reported as a failure of the step rather than as a
# suite that never finishes.
wait_for_step_exit() {
  local waited=0
  while kill -0 "${STEP_PID}" 2>/dev/null && [[ "${waited}" -lt "${STEP_EXIT_TIMEOUT_SECONDS}" ]]; do
    sleep 1
    waited=$((waited + 1))
  done
  if kill -0 "${STEP_PID}" 2>/dev/null; then
    kill -KILL "${STEP_PID}" 2>/dev/null || true
    wait "${STEP_PID}" 2>/dev/null || true
    return 1
  fi
  STATUS=0
  wait "${STEP_PID}" 2>/dev/null || STATUS=$?
  return 0
}

# Stop a step that never reached its handshake, so one wedged case does not
# leave a process behind for the rest of the suite. The held wait is released
# first: killing the step on its own would orphan the stub still sitting in
# it.
abandon_step() {
  release_sleep_handshake
  kill -KILL "${STEP_PID}" 2>/dev/null || true
  wait "${STEP_PID}" 2>/dev/null || true
}

posts_for_user() {
  grep -cFx "post ${1}" "${MOCK_STATE}/posts" || true
}

total_posts() {
  wc -l <"${MOCK_STATE}/posts" | tr -d ' '
}

# The step's contract is that a terminal failure leaves the log saying what it
# always said, so stderr has to be the CLI's output exactly: not a summary of
# it, and not the diagnostics of several attempts concatenated.
assert_stderr_is_the_api_response() {
  local description="${1}"
  assert_equals "$(cat "${STDERR_FILE}")" "$(cat "${MOCK_STATE}/last-stderr")" "${description}"
}

# Searching for the shape of a generated password rather than for the ones a
# particular case produced: it covers every password the run generated, including
# any the stub was never sent, and it needs no password recorded anywhere.
assert_no_credentials_in_the_log() {
  assert_file_lacks_pattern "${STDOUT_FILE}" "${GENERATED_PASSWORD_PATTERN}" "a generated password reached stdout"
  assert_file_lacks_pattern "${STDERR_FILE}" "${GENERATED_PASSWORD_PATTERN}" "a generated password reached stderr"
  assert_file_lacks "${STDOUT_FILE}" '"password"' "a request body reached stdout"
  assert_file_lacks "${STDERR_FILE}" '"password"' "a request body reached stderr"
}

# --------------------------------------------------------------------------
# The busy refusal is retried, and only the refused request is replayed.
# --------------------------------------------------------------------------
test_recovers_after_busy_refusals() {
  setup_case "recovers-after-busy-refusals"
  plan_for_user "testuser-2" busy busy ok
  USER_COUNT=3
  HTPASSWD_USER_MAX_ATTEMPTS=5
  run_step

  assert_equals "${STATUS}" "0" "step succeeds once the refusal clears"
  assert_equals "$(posts_for_user testuser-1)" "1" "a user that succeeded is sent once"
  assert_equals "$(posts_for_user testuser-2)" "3" "the refused user is replayed until it succeeds"
  assert_equals "$(posts_for_user testuser-3)" "1" "the following user is unaffected"
  assert_equals "$(total_posts)" "5" "no request other than the refused one is replayed"
  assert_file_contains "${SHARED_DIR}/runtime_env" "testuser-3:" "all users are recorded for later steps"
  # Pinned in full: a weaker match would still pass if the step named the wrong
  # user, waited the wrong time, or miscounted the attempt.
  assert_file_contains "${STDOUT_FILE}" \
    "Adding user testuser-2 was refused because another IDP update is in progress; retrying in 0s (attempt 2 of 5)" \
    "the retry names the user and the attempt it is about to make"
  assert_file_contains "${STDOUT_FILE}" \
    "Adding user testuser-2 was refused because another IDP update is in progress; retrying in 0s (attempt 3 of 5)" \
    "the second retry is counted as the third attempt"
  assert_file_lacks "${STDOUT_FILE}" "attempt 4 of 5" "the step stops retrying once the user succeeds"
  # Capturing stderr for classification must not have cost the job log the
  # response the step has always printed for a created user.
  assert_equals "$(grep -cF '"kind":"HTPasswdUser"' "${STDOUT_FILE}")" "3" \
    "each created user is still reported on stdout"

  # The replay must target only the refused request, so the posts recorded by
  # the stub have to be exactly these, in this order.
  assert_equals "$(tr '\n' ' ' <"${MOCK_STATE}/posts")" \
    "post testuser-1 post testuser-2 post testuser-2 post testuser-2 post testuser-3 " \
    "the stub saw only the refused request replayed, in order"
}

# --------------------------------------------------------------------------
# The replay is bounded: the attempt limit ends it and the original failure
# surfaces unchanged.
# --------------------------------------------------------------------------
test_stops_at_the_attempt_limit() {
  setup_case "stops-at-the-attempt-limit"
  plan_for_user "testuser-1" busy busy busy busy busy busy busy
  USER_COUNT=3
  HTPASSWD_USER_MAX_ATTEMPTS=4
  run_step

  assert_equals "${STATUS}" "1" "the step keeps the original exit status"
  assert_equals "$(posts_for_user testuser-1)" "4" "the user is attempted exactly the configured number of times"
  assert_equals "$(total_posts)" "4" "the step stops instead of moving on to the next user"
  assert_stderr_is_the_api_response "the API response is re-emitted unchanged"
  assert_file_contains "${STDOUT_FILE}" "giving up after the attempt limit" "exhaustion is explained"
  if [[ -e "${SHARED_DIR}/runtime_env" ]]; then
    fail "the shared user list must not be written when the step fails"
  fi
}

# --------------------------------------------------------------------------
# The step passes the CLI's exit status through instead of synthesising one.
# --------------------------------------------------------------------------
test_preserves_the_cli_exit_status() {
  setup_case "preserves-the-cli-exit-status"
  plan_for_user "testuser-1" transport-exit-7
  USER_COUNT=1
  run_step

  assert_equals "${STATUS}" "7" "the step exits with the status ocm returned, not a hardcoded 1"
  assert_equals "$(posts_for_user testuser-1)" "1" "a transport failure is not replayed"
  assert_stderr_is_the_api_response "the transport diagnostics are re-emitted unchanged"
}

# --------------------------------------------------------------------------
# The backoff grows and is capped. Run with real one second waits, because a
# zero delay cannot show either property.
# --------------------------------------------------------------------------
test_backoff_doubles_up_to_the_ceiling() {
  setup_case "backoff-doubles-up-to-the-ceiling"
  plan_for_user "testuser-1" busy busy busy ok
  USER_COUNT=1
  HTPASSWD_USER_MAX_ATTEMPTS=4
  HTPASSWD_USER_RETRY_INITIAL_DELAY_SECONDS=1
  HTPASSWD_USER_RETRY_MAX_DELAY_SECONDS=2
  local started elapsed
  started="${SECONDS}"
  run_step
  elapsed="$((SECONDS - started))"

  assert_equals "${STATUS}" "0" "the user is created once the refusal clears"
  assert_file_contains "${STDOUT_FILE}" "retrying in 1s (attempt 2 of 4)" "the first wait is the initial delay"
  assert_file_contains "${STDOUT_FILE}" "retrying in 2s (attempt 3 of 4)" "the delay doubles"
  assert_file_contains "${STDOUT_FILE}" "retrying in 2s (attempt 4 of 4)" "the delay stops at the ceiling"
  assert_file_lacks "${STDOUT_FILE}" "retrying in 4s" "the delay never exceeds the ceiling"
  assert_equals "$(posts_for_user testuser-1)" "4" "every attempt is made"
  # 1s + 2s + 2s of real waiting; proves the delays are not simply skipped.
  if [[ "${elapsed}" -lt 5 ]]; then
    fail "the step must actually wait: expected at least 5s, took ${elapsed}s"
  fi

  # A ceiling below the opening delay applies to the opening delay too, which
  # is what makes the documented "never exceeds this one" true.
  setup_case "backoff-ceiling-applies-to-the-first-wait"
  plan_for_user "testuser-1" busy ok
  USER_COUNT=1
  HTPASSWD_USER_MAX_ATTEMPTS=5
  HTPASSWD_USER_RETRY_INITIAL_DELAY_SECONDS=5
  HTPASSWD_USER_RETRY_MAX_DELAY_SECONDS=0
  run_step

  assert_equals "${STATUS}" "0" "the step succeeds"
  assert_file_contains "${STDOUT_FILE}" "retrying in 0s" "the first wait is clamped to the ceiling"
  assert_file_lacks "${STDOUT_FILE}" "retrying in 5s" "the opening delay does not escape the ceiling"
}

# --------------------------------------------------------------------------
# A terminating step stops replaying. The TERM trap returns into the retry
# loop rather than exiting, so once the wait it interrupted is over the step
# must not simply carry on: that would fire every remaining attempt at an API
# that has just asked for less traffic.
#
# Bash defers a trap until the foreground command finishes, so the signal does
# not cut the `sleep` short; the step is expected to stop after that one wait
# rather than after the remaining eight attempts.
# --------------------------------------------------------------------------
test_termination_stops_the_replay() {
  setup_case "termination-stops-the-replay"
  plan_for_user "testuser-1" busy busy busy busy busy busy busy busy busy
  USER_COUNT=1
  HTPASSWD_USER_MAX_ATTEMPTS=9
  # The handshake, not this value, is what ends the wait, so the case does not
  # depend on it being long enough to signal within.
  HTPASSWD_USER_RETRY_INITIAL_DELAY_SECONDS=3
  HTPASSWD_USER_RETRY_MAX_DELAY_SECONDS=3

  arm_sleep_handshake
  run_step_in_background
  if ! wait_for_sleeping_step; then
    abandon_step
    fail "the step never reached its first backoff"
    return
  fi
  # Signal first, release second: the step cannot leave the backoff until the
  # line below, so TERM is inside it however long either side was held off.
  kill -TERM "${STEP_PID}" 2>/dev/null || true
  release_sleep_handshake

  if ! wait_for_step_exit; then
    fail "the step kept going after it was asked to terminate"
    return
  fi

  assert_file_contains "${STDOUT_FILE}" "retrying in 3s (attempt 2 of 9)" "the step entered the backoff it was signalled in"
  assert_equals "$(posts_for_user testuser-1)" "1" "no further attempt is made once the backoff is interrupted"
  assert_file_contains "${STDOUT_FILE}" "giving up because the step is terminating" "the step says why it stopped"
}

# --------------------------------------------------------------------------
# Termination also stops the step between users. The retry loop refuses to
# replay a refused request once TERM has arrived, but a request that succeeds
# returns normally, and the loop over the user list would otherwise send the
# next user's request straight after it: the same new traffic that stopping
# the replay was there to avoid.
#
# The signal is delivered while the first user's request is in flight, which
# is the case the retry loop cannot see, and the step is expected to stop once
# that request returns rather than to continue with the users after it.
# --------------------------------------------------------------------------
test_termination_stops_before_the_next_user() {
  setup_case "termination-stops-before-the-next-user"
  plan_for_user "testuser-1" ok-in-flight
  USER_COUNT=3

  arm_sleep_handshake
  run_step_in_background
  if ! wait_for_sleeping_step; then
    abandon_step
    fail "the first request was never in flight"
    return
  fi
  # The only wait in this case is the one the request is holding open, so the
  # step is inside that request when the signal lands and stays there until
  # the release below.
  kill -TERM "${STEP_PID}" 2>/dev/null || true
  release_sleep_handshake

  if ! wait_for_step_exit; then
    fail "the step kept going after it was asked to terminate"
    return
  fi

  assert_equals "${STATUS}" "1" "the step fails rather than reporting a user list it did not finish"
  assert_equals "$(posts_for_user testuser-1)" "1" "the request that was already in flight still completes"
  assert_equals "$(total_posts)" "1" "no request is sent for the users that were still to come"
  assert_file_contains "${STDOUT_FILE}" "Stopping before user testuser-2 because the step is terminating" \
    "the step names the user it stopped before and says why"
  if [[ -e "${SHARED_DIR}/runtime_env" ]]; then
    fail "the shared user list must not be written when the step stops early"
  fi
}

# --------------------------------------------------------------------------
# Each user gets its own allowance of attempts, and an earlier user spending
# them does not reduce what a later one gets.
# --------------------------------------------------------------------------
test_each_user_gets_its_own_attempts() {
  setup_case "each-user-gets-its-own-attempts"
  plan_for_user "testuser-1" busy busy ok
  plan_for_user "testuser-2" busy busy ok
  USER_COUNT=2
  HTPASSWD_USER_MAX_ATTEMPTS=3
  run_step

  assert_equals "${STATUS}" "0" "both users are created"
  assert_equals "$(posts_for_user testuser-1)" "3" "the first user uses its own three attempts"
  assert_equals "$(posts_for_user testuser-2)" "3" "the second user still gets three of its own"
  assert_equals "$(total_posts)" "6" "no request beyond those is sent"
}

# --------------------------------------------------------------------------
# With no limit configured the step uses the default it ships with, which is
# what every job actually runs.
# --------------------------------------------------------------------------
test_default_attempt_limit_applies() {
  setup_case "default-attempt-limit-applies"
  plan_for_user "testuser-1" busy busy busy busy busy busy busy busy
  USER_COUNT=1
  # Left empty so the step falls back to its own value.
  HTPASSWD_USER_MAX_ATTEMPTS=""
  run_step

  assert_equals "${STATUS}" "1" "a refusal that never clears still fails the step"
  assert_equals "$(posts_for_user testuser-1)" "5" "the shipped default allows five attempts"
  assert_file_contains "${STDOUT_FILE}" "retrying in 0s (attempt 5 of 5)" "the default limit is reported as five"
}

# --------------------------------------------------------------------------
# Everything that is not this exact refusal is terminal on the first failure.
# --------------------------------------------------------------------------
test_no_retry_for_terminal_failures() {
  local name response
  # The failure lands on testuser-2, so each case also shows that a user that
  # already succeeded is not retried or resent when a later one fails.
  while IFS='|' read -r name response; do
    [[ -n "${name}" ]] || continue
    setup_case "no-retry-${name}"
    plan_for_user "testuser-2" "${response}" "${response}" "${response}" ok
    USER_COUNT=3
    HTPASSWD_USER_MAX_ATTEMPTS=5
    run_step

    assert_equals "${STATUS}" "1" "${response} fails the step"
    assert_equals "$(posts_for_user testuser-1)" "1" "${response} leaves the earlier user alone"
    assert_equals "$(posts_for_user testuser-2)" "1" "${response} is not replayed"
    assert_equals "$(total_posts)" "2" "${response} stops the step instead of continuing"
    assert_file_lacks "${STDOUT_FILE}" "retrying in" "${response} must not be announced as retryable"
    assert_stderr_is_the_api_response "${response} diagnostics are re-emitted unchanged"
    # name | scripted stub response
  done <<'CASES'
unrelated-409-reason|conflict-other-reason
reason-differing-only-by-a-full-stop|conflict-reason-trailing-period
unrelated-409-code|conflict-other-code
busy-refusal-preceded-by-noise|noise-then-busy
transport-failure|transport
non-json-body|html
empty-body|empty
non-object-body|scalar
json-array-body|array
CASES
}

# --------------------------------------------------------------------------
# Neither the generated passwords nor the request bodies may reach the log,
# on the success path or on the failure path.
# --------------------------------------------------------------------------
test_logs_never_expose_credentials() {
  setup_case "credentials-stay-out-of-the-log-on-success"
  plan_for_user "testuser-2" busy ok
  USER_COUNT=3
  HTPASSWD_USER_MAX_ATTEMPTS=5
  run_step
  assert_equals "${STATUS}" "0" "the success path still succeeds"
  assert_no_credentials_in_the_log

  setup_case "credentials-stay-out-of-the-log-on-failure"
  plan_for_user "testuser-1" busy busy busy busy busy
  USER_COUNT=3
  HTPASSWD_USER_MAX_ATTEMPTS=3
  run_step
  assert_equals "${STATUS}" "1" "the failure path still fails"
  assert_no_credentials_in_the_log
}

# --------------------------------------------------------------------------
# The request body carries a plaintext password, so it must never be written
# to disk at all. Removing it afterwards is not enough: unlinking a file
# leaves what was written to be read back off the filesystem.
#
# The step is caught in the middle of the work, parked in the backoff between
# a refused attempt and its replay, which is the point at which a body held
# for the replay would have to exist somewhere. TMPDIR is searched there, and
# again after the step has exited.
# --------------------------------------------------------------------------
test_request_body_never_reaches_disk() {
  setup_case "request-body-never-reaches-disk"
  plan_for_user "testuser-1" busy ok
  USER_COUNT=3
  HTPASSWD_USER_MAX_ATTEMPTS=5
  HTPASSWD_USER_RETRY_INITIAL_DELAY_SECONDS=3
  HTPASSWD_USER_RETRY_MAX_DELAY_SECONDS=3

  arm_sleep_handshake
  run_step_in_background
  if ! wait_for_sleeping_step; then
    abandon_step
    fail "the step never reached its first backoff"
    return
  fi
  local in_flight
  in_flight="$(grep -rlE -- "${GENERATED_PASSWORD_PATTERN}" "${STEP_TMPDIR}" 2>/dev/null || true)"
  release_sleep_handshake

  if ! wait_for_step_exit; then
    fail "the step did not finish"
    return
  fi

  assert_equals "${STATUS}" "0" "the step succeeds"
  assert_equals "${in_flight}" "" "a password was on disk under TMPDIR while the replay was pending"
  local leftovers
  leftovers="$(grep -rlE -- "${GENERATED_PASSWORD_PATTERN}" "${STEP_TMPDIR}" 2>/dev/null || true)"
  assert_equals "${leftovers}" "" "a password was left behind under TMPDIR"
  assert_equals "$(find "${STEP_TMPDIR}" -mindepth 1 | wc -l | tr -d ' ')" "0" \
    "the step's work directory is removed when it exits"
}

# --------------------------------------------------------------------------
# A replay has to resend the request the API refused, byte for byte, or it
# would create a user with a password no later step knows.
# --------------------------------------------------------------------------
test_replay_resends_the_same_body() {
  setup_case "replay-resends-the-same-body"
  plan_for_user "testuser-1" busy busy ok
  USER_COUNT=1
  HTPASSWD_USER_MAX_ATTEMPTS=5
  run_step

  assert_equals "${STATUS}" "0" "the step succeeds"
  assert_equals "$(posts_for_user testuser-1)" "3" "the user is sent three times"
  assert_equals "$(sort -u "${MOCK_STATE}/body-digests" | wc -l | tr -d ' ')" "1" \
    "every attempt sends an identical body"

  # And the password the API finally accepted is the one handed to later steps.
  # Checked by rebuilding the body the step would have sent for the password it
  # recorded and comparing digests, so the comparison never needs the body the
  # stub received.
  local recorded expected
  # Guarded: without runtime_env this is a failed assertion, not an errexit
  # abort that would skip every test after this one.
  recorded="$(sed -n 's/^export USERS=testuser-1:\([^,]*\),$/\1/p' "${SHARED_DIR}/runtime_env" 2>/dev/null || true)"
  expected="$(HTPASSWD_USERNAME="testuser-1" HTPASSWD_PASSWORD="${recorded}" \
    jq -nc '{username: $ENV.HTPASSWD_USERNAME, password: $ENV.HTPASSWD_PASSWORD}' |
    sha256sum | cut -d' ' -f1)"
  assert_equals "$(head -n 1 "${MOCK_STATE}/body-digests")" "${expected}" \
    "the recorded password is the one the API accepted"
}

# --------------------------------------------------------------------------
# A request can succeed and still have written to stderr. Capturing that
# stream so it can be classified must not be the reason the message is lost.
# --------------------------------------------------------------------------
test_success_keeps_what_ocm_wrote_to_stderr() {
  setup_case "success-keeps-what-ocm-wrote-to-stderr"
  plan_for_user "testuser-2" ok-with-warning
  USER_COUNT=3
  run_step

  assert_equals "${STATUS}" "0" "a warning does not fail the step"
  assert_equals "$(total_posts)" "3" "a warning is not a refusal and is not retried"
  assert_file_contains "${STDERR_FILE}" "W: a warning from ocm that must reach the job log" \
    "a warning written by a successful request still reaches the job log"

  # The same must hold for the attempt that succeeds after a refusal.
  setup_case "success-after-a-refusal-keeps-stderr"
  plan_for_user "testuser-2" busy ok-with-warning
  USER_COUNT=3
  run_step

  assert_equals "${STATUS}" "0" "the step succeeds"
  assert_equals "$(posts_for_user testuser-2)" "2" "the refused request is sent again"
  assert_file_contains "${STDERR_FILE}" "W: a warning from ocm that must reach the job log" \
    "the warning from the successful attempt reaches the job log"
}

# --------------------------------------------------------------------------
# The values the step falls back to are what production runs on, and only the
# attempt limit has a test that can observe its default cheaply. Pin the other
# two as literals so a silent edit is still caught.
# --------------------------------------------------------------------------
test_step_declares_its_retry_defaults() {
  CURRENT_TEST="step-declares-its-retry-defaults"
  assert_file_contains "${COMMAND_SCRIPT}" 'HTPASSWD_USER_RETRY_INITIAL_DELAY_SECONDS:-5' \
    "the first wait defaults to five seconds"
  assert_file_contains "${COMMAND_SCRIPT}" 'HTPASSWD_USER_RETRY_MAX_DELAY_SECONDS:-30' \
    "the wait is capped at thirty seconds"
  # The reference must not grow these as declared inputs: they are internal.
  assert_file_lacks "${REF_FILE}" "HTPASSWD_USER" "the retry settings stay out of the step's public inputs"
}

test_recovers_after_busy_refusals
test_stops_at_the_attempt_limit
test_preserves_the_cli_exit_status
test_backoff_doubles_up_to_the_ceiling
test_termination_stops_the_replay
test_termination_stops_before_the_next_user
test_each_user_gets_its_own_attempts
test_default_attempt_limit_applies
test_no_retry_for_terminal_failures
test_success_keeps_what_ocm_wrote_to_stderr
test_logs_never_expose_credentials
test_request_body_never_reaches_disk
test_replay_resends_the_same_body
test_step_declares_its_retry_defaults

if [[ "${FAILURES}" -ne 0 ]]; then
  echo "${FAILURES} assertion(s) failed" >&2
  exit 1
fi

echo "PASS: $(basename "${BASH_SOURCE[0]}")"
