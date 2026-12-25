#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# Set when the step is asked to terminate, so that a backoff wait which was cut
# short is not mistaken for one that completed. The trap returns into the retry
# loop rather than exiting, so without this the remaining attempts would be sent
# one after another with no wait between them.
terminating=false
trap 'terminating=true; CHILDREN=$(jobs -p); if test -n "${CHILDREN}"; then kill ${CHILDREN} && wait; fi' TERM

# A run of this step was refused mid way through the user list with HTTP 409 and
# a response body carrying exactly the code and reason below. The reason asks
# for the request to be made again later, so the refused request is sent again
# after a bounded backoff. The response is reproduced, for these two fields
# only, in hack/tests/testdata/osd-ccs-conf-idp-htpasswd-multi-users.
#
# Both fields must match exactly for a request to be sent again. Any other 409,
# a body that is not a single JSON object, an empty body and a transport failure
# are all terminal: nothing is known about whether they are safe to repeat, and
# repeating them would turn a clear failure into a slow one.
RETRYABLE_ERROR_CODE="CLUSTERS-MGMT-409"
RETRYABLE_ERROR_REASON="Another IDP update in progress. Please try again later"

# Overridable for testing. They are not declared in the step reference because
# they are not part of the step's contract with the jobs that use it; the
# equivalent settings in github-downstream-sync-commands.sh are also internal.
#
# The attempt limit bounds the wait for one user: 5 + 10 + 20 + 30 seconds at
# these values. It does not bound the step, which keeps going while users are
# still being created, so under contention affecting many users the added wall
# clock can approach USER_COUNT times that. A user that never succeeds costs
# only one such sequence, because the step stops at the first one it cannot
# create.
MAX_ATTEMPTS="${HTPASSWD_USER_MAX_ATTEMPTS:-5}"
INITIAL_DELAY_SECONDS="${HTPASSWD_USER_RETRY_INITIAL_DELAY_SECONDS:-5}"
MAX_DELAY_SECONDS="${HTPASSWD_USER_RETRY_MAX_DELAY_SECONDS:-30}"

# Holds the `ocm post` diagnostics of the attempt being classified. Nothing
# from the request body is kept here: the body carries a plaintext password,
# and unlinking a file does not erase what was written to the filesystem, so
# the body never leaves this process. `mktemp -d` creates the directory with
# mode 0700, so the diagnostics stay unreadable to anything else that shares
# the pod, and the trap removes it however the step ends.
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT

read_profile_file() {
  local file="${1}"
  if [[ -f "${CLUSTER_PROFILE_DIR}/${file}" ]]; then
    cat "${CLUSTER_PROFILE_DIR}/${file}"
  fi
}

# Decide whether the captured `ocm post` diagnostics are the busy refusal above.
#
# `ocm post` writes the API response body to stderr for any status >= 400 and
# re-encodes it as JSON indented by two spaces, so the captured file holds a
# multi line object for a structured API error. A transport failure never
# reaches that path and produces a plain `Error: ...` line instead, a gateway
# can answer with an HTML page, and an empty response body prints nothing at
# all. None of those are this refusal and all of them stay terminal.
#
# The whole decision is one jq expression so that there is a single place to
# read it. `-s` makes it a decision about the entire captured file rather than
# about one JSON value in it, so a capture that contains this object plus
# anything else does not match. Input jq cannot parse exits 5; an empty file
# slurps to an empty array, and `-e` turns the resulting false into a non zero
# exit. Either way the caller sees a refusal it must not repeat.
is_retryable_refusal() {
  local diagnostics_file="${1}"

  jq -e -s --arg code "${RETRYABLE_ERROR_CODE}" --arg reason "${RETRYABLE_ERROR_REASON}" \
    'length == 1 and (.[0] | type == "object" and .code == $code and .reason == $reason)' \
    "${diagnostics_file}" >/dev/null 2>&1
}

# Create one htpasswd user, sending the request again only for the refusal
# described above.
#
# The request body is passed in as a string and handed to each attempt on its
# standard input through a pipe, so that a second attempt sends exactly the
# bytes the first one did, the password never reaches an argument list, and
# the body is never written to the filesystem. Only stderr is captured, and
# only so that it can be classified; it is written back out for the attempt
# that decided the outcome, whether that attempt succeeded or failed, so a
# warning does not disappear just because the stream was captured. The bodies
# of refusals that were sent again are dropped; the line logged before each
# wait is what records those. Stdout is not redirected at all. Nothing from
# the request body is logged.
post_htpasswd_user() {
  local username="${1}" payload="${2}" endpoint="${3}"
  local attempt=1 delay status sleep_status diagnostics_file

  diagnostics_file="${WORK_DIR}/ocm-post-stderr"

  # A ceiling below the opening delay would otherwise be ignored on the first
  # wait, which is the one case where the delay could exceed the ceiling.
  delay="${INITIAL_DELAY_SECONDS}"
  if [[ "${delay}" -gt "${MAX_DELAY_SECONDS}" ]]; then
    delay="${MAX_DELAY_SECONDS}"
  fi

  while true; do
    status=0
    # Emptied first, so that an attempt which fails before `ocm post` writes
    # anything cannot leave the previous attempt's bytes in place for the
    # classifier to read as if they were this attempt's.
    : >"${diagnostics_file}"
    # Process substitution rather than a pipeline: the body reaches the
    # request on a pipe without a file behind it, and the status the caller
    # sees stays the CLI's own, which a pipeline would let `printf` displace
    # if the CLI closed the pipe early.
    ocm post "${endpoint}" < <(printf '%s\n' "${payload}") 2>"${diagnostics_file}" || status=$?
    if [[ "${status}" -eq 0 ]]; then
      # A successful request can still have written a warning. Capturing
      # stderr must not be the reason it disappears from the job log.
      cat "${diagnostics_file}" >&2
      return 0
    fi

    if ! is_retryable_refusal "${diagnostics_file}"; then
      break
    fi
    if [[ "${attempt}" -ge "${MAX_ATTEMPTS}" ]]; then
      echo "Adding user ${username} was refused ${attempt} times because another IDP update is in progress; giving up after the attempt limit"
      break
    fi

    # A wait the TERM trap cut short, or a termination that arrived while the
    # request was in flight, is not a completed backoff. Carrying on would send
    # the remaining attempts with no wait between them, so the step stops
    # instead and reports the refusal it already has.
    sleep_status=0
    if [[ "${terminating}" != true ]]; then
      echo "Adding user ${username} was refused because another IDP update is in progress; retrying in ${delay}s (attempt $((attempt + 1)) of ${MAX_ATTEMPTS})"
      sleep "${delay}" || sleep_status=$?
    fi
    if [[ "${sleep_status}" -ne 0 || "${terminating}" == true ]]; then
      echo "Adding user ${username} was refused because another IDP update is in progress; giving up because the step is terminating"
      break
    fi
    attempt="$((attempt + 1))"
    delay="$((delay * 2))"
    if [[ "${delay}" -gt "${MAX_DELAY_SECONDS}" ]]; then
      delay="${MAX_DELAY_SECONDS}"
    fi
  done

  cat "${diagnostics_file}" >&2
  return "${status}"
}

# Log in
OCM_VERSION=$(ocm version)
SSO_CLIENT_ID=$(read_profile_file "sso-client-id")
SSO_CLIENT_SECRET=$(read_profile_file "sso-client-secret")
OCM_TOKEN=$(read_profile_file "ocm-token")
if [[ -n "${SSO_CLIENT_ID}" && -n "${SSO_CLIENT_SECRET}" ]]; then
  echo "Logging into ${OCM_LOGIN_ENV} with SSO credentials"
  ocm login --url "${OCM_LOGIN_ENV}" --client-id "${SSO_CLIENT_ID}" --client-secret "${SSO_CLIENT_SECRET}"
elif [[ -n "${OCM_TOKEN}" ]]; then
  echo "Logging into ${OCM_LOGIN_ENV} with offline token using ocm cli ${OCM_VERSION}"
  ocm login --url "${OCM_LOGIN_ENV}" --token "${OCM_TOKEN}"
else
  echo "Cannot login! You need to securely supply SSO credentials or an ocm-token!"
  exit 1
fi

# Get the HTPasswd IDP ID
CLUSTER_ID=$(cat "${SHARED_DIR}/cluster-id")
IDP_ID=$(ocm get "/api/clusters_mgmt/v1/clusters/${CLUSTER_ID}/identity_providers" --parameter search="type is 'HTPasswdIdentityProvider'" | jq -r '.items[].id' | head -n 1)
IDP_INFO=$(ocm get "/api/clusters_mgmt/v1/clusters/${CLUSTER_ID}/identity_providers/${IDP_ID}")
HTPASSWD_USERS_ENDPOINT="/api/clusters_mgmt/v1/clusters/${CLUSTER_ID}/identity_providers/${IDP_ID}/htpasswd_users"
# Generate mulitple users
echo "Generate the mulitple users under ${IDP_INFO} the htpasswd idp ..."
users=""
for i in $(seq 1 ${USER_COUNT});
do
  username="testuser-${i}"
  # A request that succeeds returns normally even when TERM arrived while it
  # was in flight, so the retry loop never sees that termination: it only
  # guards the request it is replaying. Starting the next user here would be
  # the same new traffic the replay guard exists to avoid, so the step stops
  # instead. It exits non-zero and leaves the shared user list unwritten,
  # because the list it could write would be short of the users it promised.
  if [[ "${terminating}" == true ]]; then
    echo "Stopping before user ${username} because the step is terminating"
    exit 1
  fi
  password="HTPasswd_$(head /dev/urandom | tr -dc A-Za-z0-9 | head -c 6)"
  users+="${username}:${password},"
  # Built with jq rather than string interpolation so the values are escaped as
  # JSON, and handed over in the environment rather than in argv, because
  # /proc/<pid>/cmdline is world readable while /proc/<pid>/environ is not. The
  # result is kept in a variable rather than a file: a file would put the
  # password on the pod's filesystem, where removing it afterwards does not
  # erase what was written.
  payload="$(HTPASSWD_USERNAME="${username}" HTPASSWD_PASSWORD="${password}" \
    jq -nc '{username: $ENV.HTPASSWD_USERNAME, password: $ENV.HTPASSWD_PASSWORD}')"

  echo "Adding user ${username}"
  post_status=0
  post_htpasswd_user "${username}" "${payload}" "${HTPASSWD_USERS_ENDPOINT}" || post_status=$?
  if [[ "${post_status}" -ne 0 ]]; then
    exit "${post_status}"
  fi
done

# Store users in a shared file
echo "export USERS=${users}" > "${SHARED_DIR}/runtime_env"
