#!/bin/bash
#
# Prepare or validate a merge of an upstream branch into a downstream branch
# without publishing it. See README.md next to this script.
#
#   prepare-merge.sh prepare    merge pinned commits in a new local clone and
#                               run the downstream sync and validation stages
#   prepare-merge.sh validate   run the same stages on a committed repair in an
#                               existing local clone, without merging
#
# Inputs are read from the environment. Nothing here reads credentials, calls
# the GitHub API, deletes branches or pushes; network access only reads over
# HTTPS.

set -o nounset
set -o errexit
set -o pipefail

# Run a command that prints one path and keep the path in CAPTURED_PATH,
# including any newlines at the end of the name: command substitution drops
# trailing newlines, so the output is read up to a sentinel and only the one
# newline that ends the output is removed. The command's failure is returned.
capture_path() {
  local output
  output=$("$@" && printf x) || return
  output=${output%x}
  CAPTURED_PATH=${output%$'\n'}
}

reject_input() {
  echo "❌ $*" >&2
  exit 2
}

# outcome.env records paths one per line, so a path input that contains a
# newline, as given or once symlinks are resolved, is rejected before anything
# uses it; spaces are fine. The absolute, resolved path is left in
# CAPTURED_PATH, with any trailing newline of the name kept for the check.
reject_path_with_newline() {
  local name="$1" value="$2"
  [[ "${value}" != *$'\n'* ]] || reject_input "${name} must not contain a newline"
  capture_path readlink -m -- "${value}" || reject_input "${name} cannot be resolved: ${value}"
  [[ "${CAPTURED_PATH}" != *$'\n'* ]] || reject_input "${name} resolves to a path that contains a newline"
}

[[ -z "${ARTIFACT_DIR:-}" ]] || reject_path_with_newline ARTIFACT_DIR "${ARTIFACT_DIR}"

# A reused ARTIFACT_DIR must never show an earlier run's result, even when this
# run rejects its invocation or inputs or stops early.
# The old outcome is removed first, so an interrupted cleanup never leaves it
# next to a partly removed log directory.
if [[ -n "${ARTIFACT_DIR:-}" ]]; then
  if ! rm -f -- "${ARTIFACT_DIR}/downstream-sync/outcome.env" "${ARTIFACT_DIR}/downstream-sync/.outcome.env.tmp" \
    || ! rm -rf -- "${ARTIFACT_DIR}/downstream-sync/logs"; then
    echo "❌ Could not remove the previous results under ${ARTIFACT_DIR}/downstream-sync" >&2
    exit 3
  fi
fi
# Relative cd and pushd below must never be redirected by CDPATH.
unset CDPATH

if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4) )); then
  echo "❌ bash 4.4 or later is required" >&2
  exit 2
fi

if (( $# != 1 )) || [[ "$1" != prepare && "$1" != validate ]]; then
  echo "Usage: $0 prepare|validate   (inputs are read from the environment; see README.md)" >&2
  exit 2
fi
MODE="$1"

# Git clone and fetch retries share one deadline, and each git command has its
# own limit. The go commands and downstream scripts have no time limit.
SYNC_TIMEOUT_SECONDS=${SYNC_TIMEOUT_SECONDS:-3600}
GIT_COMMAND_TIMEOUT_SECONDS=${GIT_COMMAND_TIMEOUT_SECONDS:-1200}
GIT_KILL_AFTER_SECONDS=5
RETRY_MAX_ATTEMPTS=3
RETRY_INITIAL_DELAY_SECONDS=2
# The line openshift/hack/validate-test-lists.sh prints after it compared the
# test lists. It also exits 0 when it skips the comparison, so only this line
# confirms success.
TEST_LISTS_IN_SYNC='  ✅ Test lists are in sync'

DEFAULT_BRANCH=${DEFAULT_BRANCH:-}
UPSTREAM_BRANCH=${UPSTREAM_BRANCH:-${DEFAULT_BRANCH}}
DOWNSTREAM_REPO=${DOWNSTREAM_REPO:-}
UPSTREAM_REPO=${UPSTREAM_REPO:-}
MIN_COMMITS=${MIN_COMMITS:-}
DOWNSTREAM_SHA=${DOWNSTREAM_SHA:-}
UPSTREAM_SHA=${UPSTREAM_SHA:-}
DOWNSTREAM_SHA=${DOWNSTREAM_SHA,,}
UPSTREAM_SHA=${UPSTREAM_SHA,,}
PREPARE_ELIGIBILITY=${PREPARE_ELIGIBILITY:-enforce}
DOWNSTREAM_SYNC_REPO_DIR=${DOWNSTREAM_SYNC_REPO_DIR:-}

WORKDIR=""
WORK_REPO=""
CANDIDATE_REPO=""
CANDIDATE_SHA=""
OUTPUT_DIR=""
STAGE_LOG_DIR=""
CURRENT_STAGE="inputs"
OUTCOME_RECORDED=false
ELIGIBILITY="enforced"
# Stage results start clear for every run, whatever the environment holds.
CONFLICT=false
CONFLICT_STAGE=""
GO_MOD_FAILED=false
GO_MOD_SYNCED=false
TEST_ANNOTATIONS_FAILED=false
TEST_ANNOTATIONS_SYNCED=false
TEST_LIST_MISMATCH=false
TEST_VALIDATION_FAILED=false
MERGE_SHA=""
NEW_COMMITS=""


# Reject a pin or candidate after the run has started: record outcome=rejected
# for the current stage and exit 2, like other rejected inputs.
reject_run() {
  echo "❌ $1" >&2
  write_outcome rejected "$1" "${CURRENT_STAGE}"
  exit 2
}

monotonic_seconds() {
  local uptime
  IFS=' ' read -r uptime _ < /proc/uptime
  printf '%s\n' "${uptime%%.*}"
}

remaining_seconds() {
  local now
  now=$(monotonic_seconds)
  (( now < DEADLINE_SECONDS )) || return 1
  printf '%s\n' "$((DEADLINE_SECONDS - now))"
}

# Show git output, hiding any user information in HTTPS URLs.
show_git_output() {
  head -c 4096 "$1" | sed -E 's#https://[^/@[:space:]]+(:[^/@[:space:]]+)?@#https://[REDACTED]@#g' >&2
}

is_transient_git_error() {
  local output_file="$1"
  grep -Eqi \
    'Could not resolve host|Failed to connect|Connection timed out|Connection reset by peer|TLS connection was non-properly terminated|remote end hung up unexpectedly|early EOF|HTTP[/ ][^ ]* (408|429|500|502|503|504)|requested URL returned error: (408|429|500|502|503|504)|HTTP/2 stream .* was not closed cleanly|remote: (Internal Server Error|Service Unavailable)' \
    "${output_file}"
}

# Retry only known transient git transport failures. The optional cleanup path
# is used by clone so a partial destination never turns a retry into a false
# permanent failure.
retry_git() {
  local operation="$1" cleanup_path="$2"
  shift 2
  local attempt git_rc delay="${RETRY_INITIAL_DELAY_SECONDS}" output_file remaining command_timeout
  output_file=$(mktemp)
  for ((attempt = 1; attempt <= RETRY_MAX_ATTEMPTS; attempt++)); do
    [[ -z "${cleanup_path}" ]] || rm -rf -- "${cleanup_path}"
    : > "${output_file}"
    if ! remaining=$(remaining_seconds) || (( remaining <= GIT_KILL_AFTER_SECONDS )); then
      echo "Git operation '${operation}' cannot start before the ${SYNC_TIMEOUT_SECONDS}s deadline" >&2
      rm -f "${output_file}"
      return 124
    fi
    command_timeout=${GIT_COMMAND_TIMEOUT_SECONDS}
    (( command_timeout + GIT_KILL_AFTER_SECONDS <= remaining )) || command_timeout=$((remaining - GIT_KILL_AFTER_SECONDS))
    git_rc=0
    env "${NETWORK_GIT_ENV[@]}" timeout --kill-after="${GIT_KILL_AFTER_SECONDS}s" "${command_timeout}s" "$@" \
      > "${output_file}" 2>&1 || git_rc=$?
    show_git_output "${output_file}"
    if (( git_rc == 0 )); then
      rm -f "${output_file}"
      return 0
    fi
    if (( git_rc != 124 && git_rc != 137 )) && ! is_transient_git_error "${output_file}"; then
      echo "Git operation '${operation}' failed with exit ${git_rc}; not retrying" >&2
      rm -f "${output_file}"
      return "${git_rc}"
    fi
    if (( attempt == RETRY_MAX_ATTEMPTS )); then
      echo "Git operation '${operation}' failed after ${attempt} attempts (last exit ${git_rc})" >&2
      rm -f "${output_file}"
      return "${git_rc}"
    fi
    if ! remaining=$(remaining_seconds) || (( delay >= remaining )); then
      echo "Git operation '${operation}' cannot retry before the ${SYNC_TIMEOUT_SECONDS}s deadline" >&2
      rm -f "${output_file}"
      return 124
    fi
    echo "Git operation '${operation}' had a transient failure (attempt ${attempt}/${RETRY_MAX_ATTEMPTS}); retrying in ${delay}s" >&2
    sleep "${delay}"
    delay=$((delay * 2))
  done
}

is_full_commit_sha() {
  [[ "$1" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]
}

# Whether a pin is a commit in the history of a ref or commit: 0 when it is,
# 1 when the pin is absent, is not a commit or is not an ancestor. Any other
# status is a git failure. cat-file --batch-check reports an absent object as
# "<object> missing" and exits 0, and merge-base --is-ancestor exits 1 only for
# "not an ancestor". Replacement objects are ignored, so only the original
# history counts.
commit_in_history() {
  local type rc=0
  type=$(printf '%s\n' "$1" | git --no-replace-objects cat-file --batch-check='%(objecttype)') || rc=$?
  if (( rc != 0 )); then
    (( rc > 1 )) || rc=2
    return "${rc}"
  fi
  [[ "${type}" == commit ]] || return 1
  git --no-replace-objects merge-base --is-ancestor "$1" "$2"
}

# Resolve the commit a run is pinned to into PINNED_COMMIT, from the full
# remote-tracking ref of a fetched branch. Without a pin this is the fetched
# tip; a pin that is not a commit in that history is rejected.
resolve_pinned_commit() {
  local label="$1" branch_ref="$2" pinned="$3" tip rc=0
  PINNED_COMMIT=""
  # A fetched branch that cannot be resolved is an error, with or without a pin.
  tip=$(git rev-parse --verify --quiet "${branch_ref}^{commit}") || tip=""
  if ! is_full_commit_sha "${tip}"; then
    echo "❌ Could not resolve the ${label} commit from ${branch_ref}" >&2
    return 1
  fi
  if [[ -z "${pinned}" ]]; then
    PINNED_COMMIT="${tip}"
    return 0
  fi
  commit_in_history "${pinned}" "${branch_ref}" || rc=$?
  case "${rc}" in
    0) PINNED_COMMIT="${pinned}" ;;
    1) reject_run "${label} pin ${pinned} is not a commit in the fetched history of ${branch_ref}" ;;
    *)
      echo "❌ Could not check the ${label} pin against ${branch_ref} (exit ${rc})" >&2
      return "${rc}"
      ;;
  esac
}

# Validate fetches nothing, but a partial clone, marked by extensions.partialClone
# or a promisor remote, can fetch missing objects during ordinary lookups. Only
# full clones are accepted; reading the configuration is local.
reject_partial_clone() {
  local value rc=0
  value=$(git config --get extensions.partialclone) || rc=$?
  if (( rc > 1 )); then
    echo "❌ Could not read the git configuration of ${WORK_REPO} (exit ${rc})" >&2
    return "${rc}"
  fi
  if [[ -z "${value}" ]]; then
    rc=0
    value=$(git config --type=bool --get-regexp '^remote\..*\.promisor$') || rc=$?
    if (( rc > 1 )); then
      echo "❌ Could not read the git configuration of ${WORK_REPO} (exit ${rc})" >&2
      return "${rc}"
    fi
    [[ "${value}" == *" true"* ]] || return 0
  fi
  reject_run "${WORK_REPO} is a partial clone or has a promisor remote; validate needs a full clone, which cannot fetch missing objects"
}

# A repaired candidate must be committed and must contain both pinned parents,
# so validation results describe exactly the given commit. A git status that
# fails is an error, never a clean checkout.
verify_candidate_pins() {
  local candidate="$1" pin changes rc=0
  changes=$(git status --porcelain --untracked-files=no) || rc=$?
  if (( rc != 0 )); then
    echo "❌ git status failed in ${WORK_REPO} (exit ${rc})" >&2
    return "${rc}"
  fi
  [[ -z "${changes}" ]] || \
    reject_run "${WORK_REPO} has uncommitted changes to tracked files; commit the repair before validating"
  # git status does not show edits to files marked assume-unchanged or
  # skip-worktree, so such entries are rejected rather than trusted.
  rc=0
  changes=$(git ls-files -v) || rc=$?
  if (( rc != 0 )); then
    echo "❌ git ls-files failed in ${WORK_REPO} (exit ${rc})" >&2
    return "${rc}"
  fi
  if grep -qE '^([a-z]|S) ' <<< "${changes}"; then
    reject_run "${WORK_REPO} marks tracked files assume-unchanged or skip-worktree, which hides their changes; clear the flags with git update-index --no-assume-unchanged or --no-skip-worktree"
  fi
  require_pins_in_history "${candidate}" ""
}

# Both pins must be commits in the history of the given candidate in the
# repository git runs in. An absent or non-ancestor pin is rejected; a git
# failure is returned. The second argument names the repository in messages.
require_pins_in_history() {
  local candidate="$1" where="$2" pin rc
  for pin in "${DOWNSTREAM_SHA}" "${UPSTREAM_SHA}"; do
    rc=0
    commit_in_history "${pin}" "${candidate}" || rc=$?
    case "${rc}" in
      0) ;;
      1) reject_run "The candidate ${candidate} does not contain the pinned commit ${pin}${where}" ;;
      *)
        echo "❌ Could not check the candidate for the pinned commit ${pin}${where} (exit ${rc})" >&2
        return "${rc}"
        ;;
    esac
  done
}

# After prepare's merge, HEAD (the merge result, or the commit that records its
# conflicts) must contain both pins, as validate requires of a candidate. A
# missing pin means the merge did not produce the history the run relies on,
# so the run stops as an error before any sync stage, as it does when git
# cannot check.
require_pins_in_merge() {
  local pin rc
  CURRENT_STAGE="merge"
  for pin in "${DOWNSTREAM_SHA}" "${UPSTREAM_SHA}"; do
    rc=0
    commit_in_history "${pin}" HEAD || rc=$?
    case "${rc}" in
      0) ;;
      1)
        echo "❌ The merge left HEAD without the pinned commit ${pin}" >&2
        exit 3
        ;;
      *)
        echo "❌ Could not check the merge for the pinned commit ${pin} (exit ${rc})" >&2
        exit "${rc}"
        ;;
    esac
  done
}

# Show a path in logs and reports. Names with control characters, backslashes
# or double quotes are shell-escaped; others are shown as they are.
display_path() {
  if [[ "$1" == *[[:cntrl:]\\\"]* ]]; then
    printf '%q\n' "$1"
  else
    printf '%s\n' "$1"
  fi
}

# Write the literal paths that differ from the given parent to a file, sorted and
# NUL-delimited, and record the source of each rename or copy in the named array
# so that a renamed file is compared with its source, as the whole-tree diff does.
changed_paths_from() {
  local parent="$1" out="$2" status old path rc=0
  local -n rename_sources="$3"
  git diff -z --name-status "${parent}" HEAD > "${out}.status" || rc=$?
  if (( rc != 0 )); then
    echo "❌ Conflict-marker scan against ${parent} failed with exit ${rc}" >&2
    return "${rc}"
  fi
  while IFS= read -r -d '' status; do
    if [[ "${status}" == [RC]* ]]; then
      IFS= read -r -d '' old
      IFS= read -r -d '' path
      # shellcheck disable=SC2034 # rename_sources is a nameref to the caller's array.
      rename_sources["${path}"]="${old}"
    else
      IFS= read -r -d '' path
    fi
    printf '%s\0' "${path}"
  done < "${out}.status" > "${out}.unsorted"
  LC_ALL=C sort -z "${out}.unsorted" > "${out}"
}

# The candidate line numbers, one per line, that git diff --check reports as
# conflict markers added in one literal path relative to the given parent. A
# third argument names the path's rename or copy source. git diff --check exits
# 0 when clean and 2 when it reports markers or whitespace errors; any other
# status means the scan failed, which must never read as "no markers". That
# status is returned, or 3 in place of 1.
marker_lines_added_relative_to() {
  local report rest rc=0 prefix=$'\n'"$2:"
  local -a pathspec=("$2")
  [[ -z "${3:-}" ]] || pathspec+=("$3")
  report=$(git --literal-pathspecs -c core.quotePath=false diff --check "$1" HEAD -- "${pathspec[@]}") || rc=$?
  if (( rc != 0 && rc != 2 )); then
    echo "❌ Conflict-marker scan against $1 failed with exit ${rc}" >&2
    (( rc != 1 )) || rc=3
    return "${rc}"
  fi
  # git reports "<path>:<line>: leftover conflict marker" with the path as it
  # is, so the path is matched literally at the start of a report line.
  rest=$'\n'"${report}"
  while [[ "${rest}" == *"${prefix}"* ]]; do
    rest=${rest#*"${prefix}"}
    if [[ "${rest}" =~ ^([0-9]+):\ leftover\ conflict\ marker ]]; then
      printf '%s\n' "${BASH_REMATCH[1]}"
    fi
  done
}

# The conflict-marker width of a path, used only to find the markers shown in
# prepare's conflict snippets. git check-attr -z prints the path, the attribute
# name and its value, each ending in NUL. A path can contain newlines, so the
# fields are split only on NUL, and git's exit status follows as one more
# field. Like git 2.31, read the leading number of the value and use 7 unless
# it is positive, as when the attribute is unspecified, set or unset; other git
# versions can parse some values differently. A failed lookup returns git's
# status; an unexpected record returns 1.
conflict_marker_size() {
  local size=0 status=1
  local -a fields=()
  mapfile -d '' -t fields < <(
    rc=0
    git check-attr -z conflict-marker-size -- "$1" || rc=$?
    printf '%s\0' "${rc}"
  )
  (( ${#fields[@]} == 0 )) || status=${fields[-1]}
  if [[ "${status}" != 0 ]]; then
    [[ "${status}" =~ ^[1-9][0-9]*$ ]] || status=1
    return "${status}"
  fi
  if (( ${#fields[@]} != 4 )) || [[ "${fields[0]}" != "$1" || "${fields[1]}" != conflict-marker-size ]]; then
    return 1
  fi
  if [[ "${fields[2]}" =~ ^\+?([0-9]+) ]]; then
    size=$((10#${BASH_REMATCH[1]}))
  fi
  (( size > 0 )) || size=7
  printf '%s\n' "${size}"
}

# Without merge state to inspect, a candidate is unresolved when it keeps a
# conflict-start or conflict-end marker line that is new relative to both
# pinned parents. A lone separator is deliberately not treated as a marker.
check_unresolved_conflict_markers() {
  local path line downstream_lines upstream_lines rc=0
  local -a paths=() unresolved=() down_lines=() up_lines=()
  local -A downstream_sources=() upstream_sources=() new_downstream=() new_both=()
  CURRENT_STAGE="conflict-markers"
  # Paths that differ from both pinned parents, read NUL-delimited and used
  # literally, so no file name is recovered from a git diagnostic.
  changed_paths_from "${DOWNSTREAM_SHA}" "${WORKDIR}/changed-from-${DOWNSTREAM_SHA}" downstream_sources || return
  changed_paths_from "${UPSTREAM_SHA}" "${WORKDIR}/changed-from-${UPSTREAM_SHA}" upstream_sources || return
  LC_ALL=C comm -z -12 "${WORKDIR}/changed-from-${DOWNSTREAM_SHA}" "${WORKDIR}/changed-from-${UPSTREAM_SHA}" \
    > "${WORKDIR}/changed-from-both"
  mapfile -d '' -t paths < "${WORKDIR}/changed-from-both"
  for path in "${paths[@]}"; do
    rc=0
    downstream_lines=$(marker_lines_added_relative_to "${DOWNSTREAM_SHA}" "${path}" \
      "${downstream_sources["${path}"]:-}") || rc=$?
    (( rc == 0 )) || return "${rc}"
    [[ -n "${downstream_lines}" ]] || continue
    upstream_lines=$(marker_lines_added_relative_to "${UPSTREAM_SHA}" "${path}" \
      "${upstream_sources["${path}"]:-}") || rc=$?
    (( rc == 0 )) || return "${rc}"
    [[ -n "${upstream_lines}" ]] || continue
    # Only marker lines that are new relative to both pins count.
    mapfile -t down_lines <<< "${downstream_lines}"
    mapfile -t up_lines <<< "${upstream_lines}"
    new_downstream=()
    new_both=()
    for line in "${down_lines[@]}"; do new_downstream["${line}"]=1; done
    for line in "${up_lines[@]}"; do
      [[ -z "${new_downstream["${line}"]:-}" ]] || new_both["${line}"]=1
    done
    (( ${#new_both[@]} > 0 )) || continue
    # git decides which lines are markers, including how wide they are for the
    # path's conflict-marker-size attribute, which git versions parse
    # differently. The candidate's line only tells a start or end marker,
    # which begins with '<' or '>', from a separator.
    git cat-file blob "HEAD:${path}" > "${WORKDIR}/candidate-blob" || rc=$?
    if (( rc != 0 )); then
      echo "❌ Conflict-marker scan could not read $(display_path "${path}") at HEAD (exit ${rc})" >&2
      return "${rc}"
    fi
    # The previous path's results go first, so nothing stale can be read.
    rm -f -- "${WORKDIR}/marker-lines" || rc=$?
    if (( rc != 0 )); then
      echo "❌ Conflict-marker scan could not clear its previous results (exit ${rc})" >&2
      return "${rc}"
    fi
    # awk exits 0 with or without matches, so any other status, or a missing
    # output file, is a failed scan.
    LC_ALL=C awk '/^[<>]/ { print NR }' "${WORKDIR}/candidate-blob" > "${WORKDIR}/marker-lines" || rc=$?
    if (( rc != 0 )) || [[ ! -f "${WORKDIR}/marker-lines" ]]; then
      echo "❌ Conflict-marker scan of the candidate failed with exit ${rc}" >&2
      (( rc != 0 )) || rc=3
      return "${rc}"
    fi
    while IFS= read -r line; do
      if [[ -n "${new_both["${line}"]:-}" ]]; then
        unresolved+=("${path}")
        break
      fi
    done < "${WORKDIR}/marker-lines"
  done
  (( ${#unresolved[@]} > 0 )) || return 0
  CONFLICTED_FILES=$(for path in "${unresolved[@]}"; do display_path "${path}"; done)
  echo "⚠️  Unresolved conflict markers remain in:"
  printf '%s\n' "${CONFLICTED_FILES}" | tee "${STAGE_LOG_DIR}/conflict-markers.log"
  CONFLICT=true
  CONFLICT_STAGE="conflict-markers"
}

# Up to 40 lines around the text conflict markers in an unmerged file. A
# modify/delete or other conflict without text markers has no snippet, which is
# not an error; a regular file that cannot be read is. Only regular files are
# read: a symlink or other non-regular entry has no snippet.
conflict_snippet() {
  local output size rc=0
  [[ -f "$1" && ! -L "$1" ]] || return 0
  size=$(conflict_marker_size "$1") || return
  # Lines that start with at least that many '<' or '>' characters, and
  # separators, with two lines before and five after, and "--" between groups
  # that are not adjacent, as grep -B2 -A5 prints them; at most 40 lines. A
  # separator, as git writes and reports it, is exactly that many '='
  # characters followed by whitespace or the end of the line, so a longer run,
  # such as a heading underline, does not use up the snippet. Counting the run,
  # rather than a width-sized regex interval, works for any marker width.
  output=$(LC_ALL=C awk -v width="${size}" '
    NR == FNR {
      if ((match($0, /^(<+|>+)/) && RLENGTH >= width) ||
          (match($0, /^=+/) && RLENGTH == width && (length($0) == width || substr($0, width + 1, 1) ~ /[[:space:]]/)))
        for (i = FNR - 2; i <= FNR + 5; i++) wanted[i] = 1
      next
    }
    wanted[FNR] {
      if (shown && FNR != last + 1) { print "--"; if (++shown == 40) exit }
      print; last = FNR
      if (++shown == 40) exit
    }' "./$1" "./$1") || rc=$?
  (( rc == 0 )) || return "${rc}"
  [[ -z "${output}" ]] || printf '%s\n' "${output}"
}

# Prepare: record the unmerged paths of a failed merge, their conflict snippets
# and the upstream commits that touched them in logs/conflicts.log. Paths are
# read NUL-delimited and used literally; they are escaped only where they are
# shown. A merge that fails without unmerged paths is an error.
collect_unmerged_paths_for_repair() {
  local list="${WORKDIR}/unmerged-paths" report="${STAGE_LOG_DIR}/conflicts.log" path snippet file_log rc=0
  local -a paths=()
  git diff --name-only -z --diff-filter=U > "${list}" || rc=$?
  if (( rc != 0 )); then
    echo "❌ Could not list the unmerged paths (exit ${rc})" >&2
    return "${rc}"
  fi
  mapfile -d '' -t paths < "${list}"
  if (( ${#paths[@]} == 0 )); then
    echo "❌ git merge failed (exit ${MERGE_RC}) without leaving unmerged paths" >&2
    return "${MERGE_RC}"
  fi
  CONFLICTED_FILES=$(for path in "${paths[@]}"; do display_path "${path}"; done)
  echo "Conflicted files:"
  printf '%s\n' "${CONFLICTED_FILES}"
  {
    printf 'Conflicted files:\n%s\n' "${CONFLICTED_FILES}"
    for path in "${paths[@]}"; do
      # Capture the conflict before git add stages it away.
      snippet=$(conflict_snippet "${path}")
      file_log=$(git --literal-pathspecs log --oneline "${DOWNSTREAM_SHA}..${UPSTREAM_SHA}" -- "${path}")
      printf '\n== %s ==\n' "$(display_path "${path}")"
      if [[ -n "${snippet}" ]]; then
        printf '%s\n' "${snippet}"
      else
        echo "(no text conflict markers, for example a modify/delete conflict)"
      fi
      [[ -z "${file_log}" ]] || printf 'Upstream commits that touched it:\n%s\n' "${file_log}"
    done
  } > "${report}"
  echo "Conflict details: ${report}"
}

# Whether any of the given sync outputs differ from HEAD, including a file the
# candidate lacked. Only these paths are examined or staged, so unrelated files
# such as vendor/ are never committed. A git status that fails ends the run.
outputs_changed() {
  local changes rc=0
  changes=$(git status --porcelain --untracked-files=all -- "$@") || rc=$?
  if (( rc != 0 )); then
    echo "❌ git status failed while checking $* (exit ${rc})" >&2
    exit "${rc}"
  fi
  [[ -n "${changes}" ]]
}

# The given sync outputs that exist but are untracked and ignored by git, one
# per line. Such a file cannot be part of the result without changing the
# ignore rule, so it is reported instead of being left out. A git command that
# fails ends the run.
ignored_outputs() {
  local ignored rc=0
  ignored=$(git ls-files --others --ignored --exclude-standard -- "$@") || rc=$?
  if (( rc != 0 )); then
    echo "❌ git ls-files failed while checking $* (exit ${rc})" >&2
    exit "${rc}"
  fi
  printf '%s' "${ignored}"
}

# Stage the given sync outputs: new and changed files, and tracked files that
# were removed.
stage_outputs() {
  local path
  local -a present=()
  for path in "$@"; do
    if [[ -e "${path}" || -L "${path}" ]] || git ls-files --error-unmatch -- "${path}" > /dev/null 2>&1; then
      present+=("${path}")
    fi
  done
  (( ${#present[@]} == 0 )) || git add -A -- "${present[@]}"
}

# A stage command that exits with a status above 128 was usually stopped by a
# signal, for example killed, so its check did not complete. That is an error
# rather than a failed check to repair. The status alone does not show what
# stopped the command, so the message reports only the status.
stop_incomplete_stage() {
  echo "❌ The $1 stage command exited with status $2, which usually means it was interrupted; the stage did not complete" >&2
  exit "$2"
}

# Run one stage and keep its output in logs/<stage>.log.
run_stage() {
  local stage="$1"
  shift
  CURRENT_STAGE="${stage}"
  "$@" 2>&1 | tee -a "${STAGE_LOG_DIR}/${stage}.log"
  local -a statuses=("${PIPESTATUS[@]}")
  # An incomplete stage log must not leave a result that reads as recorded, so
  # a failed write ends the run as an error during this stage.
  if (( statuses[1] != 0 )); then
    echo "❌ Could not write the ${stage} stage log or its output (tee exit ${statuses[1]})" >&2
    exit "${statuses[1]}"
  fi
  # A command that cannot be found or run is an error, not a failed check.
  if (( statuses[0] == 126 || statuses[0] == 127 )); then
    echo "❌ The ${stage} stage could not run its command (exit ${statuses[0]})" >&2
    exit "${statuses[0]}"
  fi
  (( statuses[0] <= 128 )) || stop_incomplete_stage "${stage}" "${statuses[0]}"
  return "${statuses[0]}"
}

failed_stage_list() {
  local -a stages=()
  [[ "${CONFLICT:-false}" != "true" ]] || stages+=("${CONFLICT_STAGE:-merge}")
  [[ "${GO_MOD_FAILED:-false}" != "true" ]] || stages+=("go-mod-tidy")
  [[ "${TEST_ANNOTATIONS_FAILED:-false}" != "true" ]] || stages+=("test-annotations")
  if [[ "${TEST_LIST_MISMATCH:-false}" == "true" || "${TEST_VALIDATION_FAILED:-false}" == "true" ]]; then
    stages+=("test-list-validation")
  fi
  local IFS=,
  printf '%s\n' "${stages[*]}"
}

outcome_line() {
  local value="$2"
  printf '%s=%s\n' "$1" "${value//$'\n'/ }"
}

# Record the outcome as one key=value per line.
write_outcome() {
  local outcome="$1" reason="$2" failed_stages="$3" record tmp="${OUTPUT_DIR}/.outcome.env.tmp"
  local prepared_ref="" prepared_sha="" prepared_tree="" merge_tree=""
  if [[ "${outcome}" == "prepared" || "${outcome}" == "blocked" ]]; then
    prepared_ref=$(git -C "${WORK_REPO}" symbolic-ref -q HEAD || echo HEAD)
    prepared_sha=$(git -C "${WORK_REPO}" rev-parse HEAD)
    prepared_tree=$(git -C "${WORK_REPO}" rev-parse "HEAD^{tree}")
    [[ -z "${MERGE_SHA:-}" ]] || merge_tree=$(git -C "${WORK_REPO}" rev-parse "${MERGE_SHA}^{tree}")
  fi
  record=$(
    echo "# downstream merge ${MODE} outcome. Nothing was pushed or published."
    outcome_line mode "${MODE}"
    outcome_line outcome "${outcome}"
    outcome_line reason "${reason}"
    outcome_line failed_stages "${failed_stages}"
    outcome_line downstream_repo "${DOWNSTREAM_REPO}"
    outcome_line downstream_branch "${DEFAULT_BRANCH}"
    outcome_line downstream_sha "${DOWNSTREAM_SHA}"
    outcome_line upstream_repo "${UPSTREAM_REPO}"
    outcome_line upstream_branch "${UPSTREAM_BRANCH}"
    outcome_line upstream_sha "${UPSTREAM_SHA}"
    outcome_line new_commits "${NEW_COMMITS:-}"
    outcome_line min_commits "${MIN_COMMITS}"
    outcome_line eligibility "${ELIGIBILITY}"
    outcome_line work_repo "${WORK_REPO}"
    outcome_line candidate_repo "${CANDIDATE_REPO}"
    outcome_line candidate_sha "${CANDIDATE_SHA}"
    outcome_line prepared_ref "${prepared_ref}"
    outcome_line prepared_sha "${prepared_sha}"
    outcome_line prepared_tree "${prepared_tree}"
    outcome_line merge_sha "${MERGE_SHA:-}"
    outcome_line merge_tree "${merge_tree}"
    outcome_line go_mod_synced "${GO_MOD_SYNCED:-false}"
    outcome_line test_annotations_synced "${TEST_ANNOTATIONS_SYNCED:-false}"
    outcome_line logs_dir "${STAGE_LOG_DIR}"
  )
  # Replace outcome.env only with a complete record, so it never shows a
  # partial result.
  if ! { printf '%s\n' "${record}" > "${tmp}" && mv -f -- "${tmp}" "${OUTPUT_DIR}/outcome.env"; }; then
    rm -f -- "${tmp}"
    echo "❌ Could not write ${OUTPUT_DIR}/outcome.env" >&2
    return 1
  fi
  OUTCOME_RECORDED=true
}

print_repair_instructions() {
  # The checkout the README says to repair: the prepared clone, or the clean
  # clone a validate run reports, which keeps its sync commits.
  local repo="${WORK_REPO}"
  echo "   Logs: ${STAGE_LOG_DIR}"
  echo "   Repair locally and validate the same pins (nothing is pushed):"
  printf '     cd %q\n' "${repo}"
  echo "     # fix the failing stage(s), commit the repair, then run the command below;"
  echo "     # ARTIFACT_DIR= keeps this run's outcome and logs and writes new ones elsewhere:"
  printf '     ARTIFACT_DIR= DOWNSTREAM_SYNC_REPO_DIR=%q DOWNSTREAM_SHA=%s UPSTREAM_SHA=%s \\\n' \
    "${repo}" "${DOWNSTREAM_SHA}" "${UPSTREAM_SHA}"
  printf '       DEFAULT_BRANCH=%q UPSTREAM_BRANCH=%q DOWNSTREAM_REPO=%q UPSTREAM_REPO=%q \\\n' \
    "${DEFAULT_BRANCH}" "${UPSTREAM_BRANCH}" "${DOWNSTREAM_REPO}" "${UPSTREAM_REPO}"
  printf '       PREPARE_ELIGIBILITY=enforce bash %q validate\n' "${SCRIPT_PATH}"
}

# Validate clones the repair checkout with --shared for speed. Before a result
# is reported, the borrowed objects are copied into the clean clone and the
# borrowing stops, so the result does not depend on the repair checkout.
dissociate_work_repo() {
  local alternates="${WORK_REPO}/.git/objects/info/alternates"
  [[ -e "${alternates}" ]] || return 0
  git -C "${WORK_REPO}" repack -a -d -q
  rm -f -- "${alternates}"
  git -C "${WORK_REPO}" cat-file -e 'HEAD^{tree}'
}

# Prepared and skipped runs succeed; a blocked run fails without any remote
# side effect.
finish_run() {
  local outcome="$1" reason="$2" failed=""
  CURRENT_STAGE="record"
  [[ "${outcome}" != "blocked" ]] || failed=$(failed_stage_list)
  if [[ "${MODE}" == "validate" && ( "${outcome}" == "prepared" || "${outcome}" == "blocked" ) ]]; then
    dissociate_work_repo
  fi
  write_outcome "${outcome}" "${reason}" "${failed}"
  # The outcome is recorded, so the exit status must follow it: from here on
  # console output is best-effort, and a closed or failing output stream
  # cannot change the status. A failure to record the outcome stays fatal.
  trap '' PIPE
  report_outcome "${outcome}" "${reason}" "${failed}" || true
  [[ "${outcome}" != "blocked" ]] || exit 1
  exit 0
}

# Console summary of a recorded outcome; see finish_run.
report_outcome() {
  local outcome="$1" reason="$2" failed="$3"
  case "${outcome}" in
    prepared)
      echo "✅ Prepared without publishing: $(git symbolic-ref -q HEAD || echo HEAD) at $(git rev-parse HEAD) in ${WORK_REPO}"
      ;;
    skipped)
      echo "⏭️  Skipped without publishing: ${reason}"
      ;;
    blocked)
      echo "🚫 Blocked at stage(s) ${failed}; nothing was pushed or published."
      print_repair_instructions
      ;;
  esac
  echo "📄 Outcome: ${OUTPUT_DIR}/outcome.env"
}

# shellcheck disable=SC2329 # Invoked by the EXIT trap.
record_exit() {
  local rc="$1"
  [[ "${OUTCOME_RECORDED}" != "true" && "${rc}" != "0" ]] || return 0
  # Only messages follow, so a closed or failing output stream cannot change
  # the exit status below.
  trap '' PIPE
  if [[ -n "${OUTPUT_DIR}" ]] && write_outcome error "exited with status ${rc} during ${CURRENT_STAGE}" "${CURRENT_STAGE}"; then
    { echo "❌ ${MODE} failed during stage ${CURRENT_STAGE} (status ${rc}); nothing was pushed or published." >&2
      echo "   Outcome: ${OUTPUT_DIR}/outcome.env; logs: ${STAGE_LOG_DIR} and the output above." >&2; } || true
  else
    echo "❌ ${MODE} failed during stage ${CURRENT_STAGE} (status ${rc}) without recording an outcome; nothing was pushed or published." >&2 || true
  fi
  # Exit status 1 means blocked and 2 means rejected inputs, so an error that
  # stopped with either of them exits with 3.
  (( rc > 2 )) || exit 3
}

git_version=$(git version | sed -n 's/^git version \([0-9]*\)\.\([0-9]*\).*/\1 \2/p')
read -r git_major git_minor <<< "${git_version}"
if [[ -z "${git_minor:-}" ]] || (( git_major < 2 || (git_major == 2 && git_minor < 31) )); then
  reject_input "git 2.31 or later is required"
fi
# Only prepare's network clone and fetch retries use the timeouts.
if [[ "${MODE}" == "prepare" ]]; then
  for timeout_input in SYNC_TIMEOUT_SECONDS GIT_COMMAND_TIMEOUT_SECONDS; do
    [[ "${!timeout_input}" =~ ^[1-9][0-9]{0,8}$ ]] || reject_input "${timeout_input} must be a positive number of seconds"
  done
fi
# Paths below TMPDIR are recorded one per line in outcome.env, so a newline in
# it would record a different path. Later stages run from the clone, so it is
# also made absolute.
if [[ -n "${TMPDIR:-}" ]]; then
  reject_path_with_newline TMPDIR "${TMPDIR}"
  export TMPDIR="${CAPTURED_PATH}"
fi
for repo_input in DOWNSTREAM_REPO UPSTREAM_REPO; do
  if [[ -n "${!repo_input}" && ! "${!repo_input}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    reject_input "${repo_input} must be a GitHub owner/name, not '${!repo_input}'"
  fi
done
for branch_input in DEFAULT_BRANCH UPSTREAM_BRANCH; do
  if [[ -n "${!branch_input}" ]] && { [[ "${!branch_input}" == -* ]] \
    || ! git check-ref-format "refs/heads/${!branch_input}"; }; then
    reject_input "${branch_input} is not a valid branch name: '${!branch_input}'"
  fi
done
for pin in "${DOWNSTREAM_SHA}" "${UPSTREAM_SHA}"; do
  if [[ -n "${pin}" ]] && ! is_full_commit_sha "${pin}"; then
    reject_input "Commit pins must be full commit SHAs, not '${pin}'"
  fi
done
case "${PREPARE_ELIGIBILITY}:${MODE}" in
  enforce:*) ;;
  bypass:prepare) ELIGIBILITY="bypassed" ;;
  *) reject_input "PREPARE_ELIGIBILITY must be enforce, or bypass in prepare mode, not '${PREPARE_ELIGIBILITY}'" ;;
esac
if [[ "${MODE}" == "prepare" ]]; then
  if [[ -z "${DOWNSTREAM_REPO}" || -z "${UPSTREAM_REPO}" || -z "${DEFAULT_BRANCH}" ]]; then
    reject_input "prepare needs DOWNSTREAM_REPO, UPSTREAM_REPO and DEFAULT_BRANCH"
  fi
  [[ "${MIN_COMMITS}" =~ ^[0-9]{1,9}$ ]] || reject_input "prepare needs MIN_COMMITS as a number, not '${MIN_COMMITS}'"
  # Each git command keeps GIT_KILL_AFTER_SECONDS in reserve, so a smaller
  # budget could never start the clone.
  (( SYNC_TIMEOUT_SECONDS > GIT_KILL_AFTER_SECONDS )) || \
    reject_input "prepare needs SYNC_TIMEOUT_SECONDS above ${GIT_KILL_AFTER_SECONDS}, not ${SYNC_TIMEOUT_SECONDS}"
  # Git would send a user name or password in a proxy URL to the proxy, so such
  # settings are refused; a proxy without credentials keeps working. The value
  # is never printed.
  for proxy_input in http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY; do
    if [[ "${!proxy_input:-}" =~ ^([A-Za-z][A-Za-z0-9+.-]*://)?[^/@]*@ ]]; then
      reject_input "${proxy_input} contains a user name or password; use a proxy setting without credentials"
    fi
  done
else
  if [[ -z "${DOWNSTREAM_SYNC_REPO_DIR}" || -z "${DOWNSTREAM_SHA}" || -z "${UPSTREAM_SHA}" ]]; then
    reject_input "validate needs DOWNSTREAM_SYNC_REPO_DIR, DOWNSTREAM_SHA and UPSTREAM_SHA"
  fi
  # outcome.env records the repair checkout one per line; spaces are fine.
  [[ "${DOWNSTREAM_SYNC_REPO_DIR}" != *$'\n'* ]] || reject_input "DOWNSTREAM_SYNC_REPO_DIR must not contain a newline"
  [[ -d "${DOWNSTREAM_SYNC_REPO_DIR}" ]] || reject_input "DOWNSTREAM_SYNC_REPO_DIR is not a directory: ${DOWNSTREAM_SYNC_REPO_DIR}"
  ELIGIBILITY="not-evaluated"
fi

# From here on, a run that stops records an error outcome once its output
# directory exists, and never exits with the blocked or rejected status.
CURRENT_STAGE="setup"
trap 'record_exit $?' EXIT
DEADLINE_SECONDS=""
[[ "${MODE}" != "prepare" ]] || DEADLINE_SECONDS=$(( $(monotonic_seconds) + SYNC_TIMEOUT_SECONDS ))
SCRIPT_PATH=$(readlink -f "${BASH_SOURCE[0]}")
# Later stages run from the clone, so temporary and recorded paths are absolute.
WORKDIR=$(readlink -f "$(mktemp -d)")
mkdir -p "${ARTIFACT_DIR:-${WORKDIR}}/downstream-sync/logs"
# The output directory is recorded in outcome.env, so its resolved path is
# checked, with any trailing newline kept, before anything is recorded there.
capture_path readlink -f -- "${ARTIFACT_DIR:-${WORKDIR}}/downstream-sync"
if [[ "${CAPTURED_PATH}" == *$'\n'* ]]; then
  echo "❌ The output directory resolves to a path that contains a newline" >&2
  exit 3
fi
OUTPUT_DIR="${CAPTURED_PATH}"
STAGE_LOG_DIR="${OUTPUT_DIR}/logs"
# Until the run records its own result it reads as running, so an interrupted
# run never looks finished.
write_outcome running "in progress, or interrupted before recording a result" ""
OUTCOME_RECORDED=false
mkdir -p "${WORKDIR}/no-home"
# Clone and fetch get only the settings they need: no home directory or NETRC
# file (so no netrc), no global, system or inherited runtime git
# configuration, no client certificates or template hooks from the
# environment, no hooks, and only HTTPS and local transports.
NETWORK_GIT_ENV=(-u XDG_CONFIG_HOME -u NETRC -u GIT_CONFIG_PARAMETERS -u GIT_TEMPLATE_DIR -u GIT_SSL_NO_VERIFY
  -u GIT_SSL_CERT -u GIT_SSL_KEY -u GIT_SSL_CERT_PASSWORD_PROTECTED -u GIT_PROXY_SSL_CERT
  -u GIT_PROXY_SSL_KEY -u GIT_PROXY_SSL_CERT_PASSWORD_PROTECTED
  HOME="${WORKDIR}/no-home" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=false GIT_CONFIG_COUNT=5
  GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0=
  GIT_CONFIG_KEY_1=protocol.allow GIT_CONFIG_VALUE_1=never
  GIT_CONFIG_KEY_2=protocol.https.allow GIT_CONFIG_VALUE_2=always
  GIT_CONFIG_KEY_3=protocol.file.allow GIT_CONFIG_VALUE_3=always
  GIT_CONFIG_KEY_4=core.hooksPath GIT_CONFIG_VALUE_4=/dev/null)
# Repository selection comes only from the directories this run works in, never
# from an inherited repository, work tree, index or configuration file location.
# Without GIT_CONFIG, git config reads the configuration of the repository it
# runs in, so the partial clone check sees the repair checkout's own settings.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES \
  GIT_COMMON_DIR GIT_NAMESPACE GIT_IMPLICIT_WORK_TREE GIT_GRAFT_FILE GIT_NO_REPLACE_OBJECTS \
  GIT_REPLACE_REF_BASE GIT_PREFIX GIT_SHALLOW_FILE GIT_CONFIG
# For the local git commands: fail instead of prompting, and never let git
# obtain a credential from a helper, an askpass program or an inherited HTTP
# header. Only HTTPS and local transports are allowed, so a URL rewrite cannot
# switch to SSH keys, and the local commits are unsigned and run no hooks.
# GIT_ALLOW_PROTOCOL would override the transport settings, so it is cleared.
# These settings are appended to any configuration the caller already passes,
# and repeated at the end of inherited GIT_CONFIG_PARAMETERS, which git reads
# after GIT_CONFIG_COUNT.
unset GIT_ALLOW_PROTOCOL
git_config_index=0
[[ ! "${GIT_CONFIG_COUNT:-}" =~ ^[0-9]+$ ]] || git_config_index=$((10#${GIT_CONFIG_COUNT}))
for git_setting in credential.helper= http.extraHeader= protocol.allow=never protocol.https.allow=always \
  protocol.file.allow=always commit.gpgSign=false core.hooksPath=/dev/null; do
  export "GIT_CONFIG_KEY_${git_config_index}=${git_setting%%=*}" "GIT_CONFIG_VALUE_${git_config_index}=${git_setting#*=}"
  # shellcheck disable=SC2089 # The quotes are for git, which parses GIT_CONFIG_PARAMETERS itself.
  [[ -z "${GIT_CONFIG_PARAMETERS:-}" ]] || GIT_CONFIG_PARAMETERS+=" '${git_setting}'"
  git_config_index=$((git_config_index + 1))
done
export GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=false GIT_CONFIG_COUNT=${git_config_index}
# shellcheck disable=SC2090 # See above: git, not the shell, reads these quotes.
[[ -z "${GIT_CONFIG_PARAMETERS:-}" ]] || export GIT_CONFIG_PARAMETERS
echo "🧪 ${MODE}: no credentials are read and nothing is pushed or published."

if [[ "${MODE}" == "validate" ]]; then
  echo "🔎 Validating the repaired candidate in ${DOWNSTREAM_SYNC_REPO_DIR}…"
  CURRENT_STAGE="verify-candidate"
  # Read the checkout's root without changing directory and with any trailing
  # newline of its name kept, so validate can never enter a sibling directory
  # whose name lacks that newline. outcome.env cannot record such a root.
  capture_path git -C "${DOWNSTREAM_SYNC_REPO_DIR}" rev-parse --show-toplevel
  if [[ "${CAPTURED_PATH}" == *$'\n'* ]]; then
    reject_run "The root of the repair checkout contains a newline, which outcome.env cannot record"
  fi
  WORK_REPO="${CAPTURED_PATH}"
  cd "${WORK_REPO}"
  reject_partial_clone
  CANDIDATE_SHA=$(git rev-parse --verify 'HEAD^{commit}')
  verify_candidate_pins "${CANDIDATE_SHA}"
  CANDIDATE_REPO="${WORK_REPO}"
  # Validate exactly the committed candidate in a clean clone, so untracked files
  # in the repair checkout cannot change the result, the stages regenerate any
  # vendor output there, and the repair checkout itself is left as it is.
  WORK_REPO="${WORKDIR}/candidate"
  git clone --quiet --shared --no-checkout "${CANDIDATE_REPO}" "${WORK_REPO}"
  cd "${WORK_REPO}"
  git -c advice.detachedHead=false checkout --quiet --detach "${CANDIDATE_SHA}"
  # The clone has none of the repair checkout's own configuration. Pass on only
  # the commit identity in effect there, so validation can create its sync commits.
  for identity_key in user.name user.email; do
    identity_value=$(git -C "${CANDIDATE_REPO}" config --get "${identity_key}") || identity_value=""
    [[ -z "${identity_value}" ]] || git config "${identity_key}" "${identity_value}"
  done
  # The stages check this clone, so both pins must be ancestors of the
  # candidate here too, not only in the repair checkout.
  require_pins_in_history "${CANDIDATE_SHA}" " in the clean validation clone"
  echo "📦 Validating ${CANDIDATE_SHA} in a clean clone at ${WORK_REPO}"
else
  echo "📥 Cloning ${DOWNSTREAM_REPO} and fetching ${UPSTREAM_REPO}…"
  CURRENT_STAGE="clone"
  cd "${WORKDIR}"
  retry_git "clone downstream repository" repo \
    git clone --single-branch --no-tags --branch "${DEFAULT_BRANCH}" "https://github.com/${DOWNSTREAM_REPO}" repo
  cd repo
  WORK_REPO="${WORKDIR}/repo"
  git remote add upstream "https://github.com/${UPSTREAM_REPO}"
  # A prepared clone can never push, including during a manual repair.
  git remote set-url --push origin /dev/null
  git remote set-url --push upstream /dev/null
  CURRENT_STAGE="fetch"
  retry_git "fetch upstream branch" "" git fetch --no-tags upstream \
    "+refs/heads/${UPSTREAM_BRANCH}:refs/remotes/upstream/${UPSTREAM_BRANCH}"
  retry_git "fetch downstream branch" "" git fetch --no-tags origin \
    "+refs/heads/${DEFAULT_BRANCH}:refs/remotes/origin/${DEFAULT_BRANCH}"
  CURRENT_STAGE="resolve-pins"
  resolve_pinned_commit downstream "refs/remotes/origin/${DEFAULT_BRANCH}" "${DOWNSTREAM_SHA}"
  DOWNSTREAM_SHA=${PINNED_COMMIT}
  resolve_pinned_commit upstream "refs/remotes/upstream/${UPSTREAM_BRANCH}" "${UPSTREAM_SHA}"
  UPSTREAM_SHA=${PINNED_COMMIT}
  # Point the remote-tracking refs at the pins. The merge names
  # upstream/<branch> as the publisher does, so that name must resolve to the
  # upstream pin and not to a branch of the same name.
  git update-ref "refs/remotes/origin/${DEFAULT_BRANCH}" "${DOWNSTREAM_SHA}"
  git update-ref "refs/remotes/upstream/${UPSTREAM_BRANCH}" "${UPSTREAM_SHA}"
  if [[ "$(git rev-parse --verify --quiet "upstream/${UPSTREAM_BRANCH}^{commit}")" != "${UPSTREAM_SHA}" ]]; then
    reject_run "upstream/${UPSTREAM_BRANCH} does not resolve to the upstream pin in the clone; DEFAULT_BRANCH must not be named like it"
  fi
fi
echo "📌 Pinned ${DOWNSTREAM_REPO:-downstream}@${DOWNSTREAM_SHA} and ${UPSTREAM_REPO:-upstream}@${UPSTREAM_SHA}"

echo "📊 Counting new commits upstream…"
CURRENT_STAGE="eligibility"
NEW_COMMITS=$(git rev-list "${DOWNSTREAM_SHA}..${UPSTREAM_SHA}" --count)
echo "Found ${NEW_COMMITS} new commits upstream."
if [[ "${MODE}" == "prepare" ]]; then
  if (( NEW_COMMITS == 0 )); then
    finish_run skipped "${DOWNSTREAM_SHA} already contains ${UPSTREAM_SHA}"
  elif (( NEW_COMMITS < 10#${MIN_COMMITS} )); then
    if [[ "${ELIGIBILITY}" == "bypassed" ]]; then
      echo "⚠️  Fewer than MIN_COMMITS=${MIN_COMMITS}, but eligibility is explicitly bypassed; validation still runs."
    else
      finish_run skipped "${NEW_COMMITS} new upstream commits is below MIN_COMMITS=${MIN_COMMITS}"
    fi
  fi
fi

MERGE_RC=0
if [[ "${MODE}" == "validate" ]]; then
  check_unresolved_conflict_markers
else
  BRANCH="d/s-merge-$(date +%m-%d-%Y)"
  echo "🌿 Creating merge branch ${BRANCH} and merging…"
  CURRENT_STAGE="merge"
  git checkout -b "${BRANCH}" "${DOWNSTREAM_SHA}"
  # --ff is git's default policy, set explicitly so merge.ff in the caller's
  # configuration cannot change how the pins are merged. Merge options that
  # configuration sets for the repair branch (branch.<name>.mergeOptions) are
  # cleared for this merge for the same reason.
  run_stage merge git -c "branch.${BRANCH}.mergeOptions=" merge --ff "upstream/${UPSTREAM_BRANCH}" || MERGE_RC=$?
fi
if (( MERGE_RC != 0 )); then
  echo "⚠️  Merge conflict detected"
  collect_unmerged_paths_for_repair
  git add -A
  CONFLICT_MSG="Merge upstream/${UPSTREAM_BRANCH} into ${DEFAULT_BRANCH} with conflicts ($(date +%m-%d-%Y))

Conflicted files:
${CONFLICTED_FILES}"
  git commit -m "${CONFLICT_MSG}"
  CONFLICT=true
fi
[[ "${MODE}" != "prepare" ]] || MERGE_SHA=$(git rev-parse HEAD)
[[ "${MODE}" != "prepare" ]] || require_pins_in_merge

# Skip go mod tidy and test sync if there are conflicts - they should be run after manual resolution
if [[ "${CONFLICT:-false}" == "true" ]]; then
  echo "⚠️  Skipping go mod tidy and test sync due to merge conflicts"
  echo "   These should be run manually after resolving conflicts"
else
  echo "🔧 Syncing openshift/go.mod with upstream dependencies…"
  CURRENT_STAGE="go-mod-tidy"
  pushd openshift > /dev/null
  if run_stage go-mod-tidy go mod tidy; then
    popd > /dev/null
    # Check for changes to commit, including a file the candidate lacked
    ignored=$(ignored_outputs openshift/go.mod openshift/go.sum)
    if [[ -n "${ignored}" ]]; then
      echo "   ⚠️  go mod tidy wrote ${ignored//$'\n'/ and }, which git ignores, so the result could not include it; track it or change the ignore rule"
      GO_MOD_FAILED=true
    elif outputs_changed openshift/go.mod openshift/go.sum; then
      echo "   📝 Changes detected in openshift/go.mod, committing…"
      stage_outputs openshift/go.mod openshift/go.sum
      git commit -m "sync openshift/go.mod with upstream dependencies

- go mod tidy

Automated sync after downstream merge to keep openshift/go.mod
in sync with transitive dependencies from go-controller and test/e2e."
      echo "   ✅ openshift/go.mod synced successfully"
      GO_MOD_SYNCED=true
    else
      echo "   ℹ️  No changes needed in openshift/go.mod"
    fi
  else
    popd > /dev/null
    echo "   ⚠️  go mod tidy failed in openshift/"
    GO_MOD_FAILED=true
  fi
fi

if [[ "${GO_MOD_FAILED:-false}" != "true" ]] && [[ "${CONFLICT:-false}" != "true" ]]; then
  echo "🧪 Syncing test annotations with upstream changes…"
  CURRENT_STAGE="test-annotations"
  pushd openshift > /dev/null
  if run_stage test-annotations go mod vendor; then
    popd > /dev/null
    if run_stage test-annotations ./openshift/hack/update-tests-annotation.sh; then
      ignored=$(ignored_outputs openshift/test/generated/zz_generated.annotations.go)
      if [[ -n "${ignored}" ]]; then
        echo "   ⚠️  The test annotations sync wrote ${ignored}, which git ignores, so the result could not include it; track it or change the ignore rule"
        TEST_ANNOTATIONS_FAILED=true
      elif outputs_changed openshift/test/generated/zz_generated.annotations.go; then
        echo "   📝 Changes detected in test annotations, committing…"
        stage_outputs openshift/test/generated/zz_generated.annotations.go
        git commit -m "sync test annotations with upstream changes

- go mod vendor
- ./openshift/hack/update-tests-annotation.sh

Automated sync after downstream merge to keep test annotations
in sync with upstream test modifications and rules.go changes."
        echo "   ✅ Test annotations synced successfully"
        TEST_ANNOTATIONS_SYNCED=true
      else
        echo "   ℹ️  No changes needed in test annotations"
      fi

      # Validate test lists after successful annotation sync
      echo "🔍 Validating test lists…"
      CURRENT_STAGE="test-list-validation"
      set +e
      VALIDATION_OUTPUT=$(./openshift/hack/validate-test-lists.sh 2>&1)
      VALIDATION_EXIT=$?
      set -e
      printf '%s\n' "${VALIDATION_OUTPUT}" > "${STAGE_LOG_DIR}/test-list-validation.log"
      if (( VALIDATION_EXIT == 126 || VALIDATION_EXIT == 127 )); then
        printf '%s\n' "${VALIDATION_OUTPUT}" >&2
        echo "❌ The test-list-validation stage could not run its command (exit ${VALIDATION_EXIT})" >&2
        exit "${VALIDATION_EXIT}"
      elif (( VALIDATION_EXIT > 128 )); then
        printf '%s\n' "${VALIDATION_OUTPUT}" >&2
        stop_incomplete_stage test-list-validation "${VALIDATION_EXIT}"
      elif (( VALIDATION_EXIT == 1 )); then
        echo "   ⚠️  Test list validation failed; see ${STAGE_LOG_DIR}/test-list-validation.log"
        TEST_LIST_MISMATCH=true
      elif (( VALIDATION_EXIT != 0 )); then
        printf '%s\n' "${VALIDATION_OUTPUT}" >&2
        echo "   ⚠️  Test validation script failed unexpectedly (exit ${VALIDATION_EXIT})"
        TEST_VALIDATION_FAILED=true
      elif ! LC_ALL=C grep -Fxq -- "${TEST_LISTS_IN_SYNC}" <<< "${VALIDATION_OUTPUT}"; then
        echo "   ⚠️  Test list validation exited 0 without confirming that the lists are in sync; see ${STAGE_LOG_DIR}/test-list-validation.log"
        TEST_VALIDATION_FAILED=true
      fi
    else
      echo "   ⚠️  Test annotation sync failed"
      TEST_ANNOTATIONS_FAILED=true
    fi
  else
    popd > /dev/null
    echo "   ⚠️  Test annotation sync failed"
    TEST_ANNOTATIONS_FAILED=true
  fi
fi

if [[ -n "$(failed_stage_list)" ]]; then
  finish_run blocked "validation failed"
fi
finish_run prepared "merge and validation passed"
