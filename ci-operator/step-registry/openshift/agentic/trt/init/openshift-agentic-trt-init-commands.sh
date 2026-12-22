#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

echo "=== TRT Init ==="

# --- Gangway overrides ---
if [[ -n "${MULTISTAGE_PARAM_OVERRIDE_JIRA_ISSUE_KEY:-}" ]]; then
    echo "Applying Gangway override: JIRA_ISSUE_KEY=${MULTISTAGE_PARAM_OVERRIDE_JIRA_ISSUE_KEY}"
    JIRA_ISSUE_KEY="${MULTISTAGE_PARAM_OVERRIDE_JIRA_ISSUE_KEY}"
fi
if [[ -n "${MULTISTAGE_PARAM_OVERRIDE_PLANNING_ISSUE_KEY:-}" ]]; then
    echo "Applying Gangway override: PLANNING_ISSUE_KEY=${MULTISTAGE_PARAM_OVERRIDE_PLANNING_ISSUE_KEY}"
    PLANNING_ISSUE_KEY="${MULTISTAGE_PARAM_OVERRIDE_PLANNING_ISSUE_KEY}"
fi

[[ -n "${JIRA_ISSUE_KEY:-}" ]] || { echo "ERROR: JIRA_ISSUE_KEY is required."; exit 1; }
[[ -n "${UPSTREAM_REPO:-}" ]] || { echo "ERROR: UPSTREAM_REPO is required."; exit 1; }
[[ -n "${FORK_REPO:-}" ]] || { echo "ERROR: FORK_REPO is required."; exit 1; }

echo "Issue: ${JIRA_ISSUE_KEY} | Upstream: ${UPSTREAM_REPO} | Fork: ${FORK_REPO}"

# --- Validate GitHub tokens from github-app-auth step ---
for f in gh-fork-token gh-upstream-token github-app-auth.sh github-app-token-outputs; do
    [[ -f "${SHARED_DIR}/${f}" ]] || { echo "ERROR: ${f} not found in SHARED_DIR. Run trt-github-app-auth step first."; exit 1; }
done
echo "GitHub tokens validated."

# --- Persist issue key ---
echo "${JIRA_ISSUE_KEY}" > "${SHARED_DIR}/jira-issue-key"

# --- Fetch Jira context ---
if [[ -z "${PLANNING_ISSUE_KEY:-}" ]]; then
    # Keep the ordinary solver's issue payload and logging unchanged.
    echo "Fetching issue details from Jira..."
    curl -sf --connect-timeout 10 --max-time 30 --retry 3 --retry-delay 5 \
        "https://redhat.atlassian.net/rest/api/2/issue/${JIRA_ISSUE_KEY}?fields=summary,description,status,labels,comment,attachment,issuetype,priority" \
        > "${SHARED_DIR}/jira-issue.json" || {
        echo "ERROR: Failed to fetch issue ${JIRA_ISSUE_KEY} from Jira."; exit 1;
    }
    echo "Summary: $(jq -r '.fields.summary // "No summary"' "${SHARED_DIR}/jira-issue.json")"
else
    if [[ ! "${JIRA_ISSUE_KEY}" =~ ^[A-Z][A-Z0-9]*-[1-9][0-9]*$ ||
          ! "${PLANNING_ISSUE_KEY}" =~ ^[A-Z][A-Z0-9]*-[1-9][0-9]*$ ||
          "${JIRA_ISSUE_KEY}" == "${PLANNING_ISSUE_KEY}" ]]; then
        echo "ERROR: Planning follow-up requires distinct Jira issue keys." >&2
        exit 1
    fi

    echo "Fetching public implementation and planning context for ${JIRA_ISSUE_KEY} and ${PLANNING_ISSUE_KEY}..."
    jira_tmp=$(mktemp -d)
    trap 'rm -rf -- "${jira_tmp}"' EXIT
    # Ignore curl startup configuration so both requests are anonymous.
    curl -q -sf --connect-timeout 10 --max-time 30 --retry 3 --retry-delay 5 \
        "https://redhat.atlassian.net/rest/api/2/issue/${JIRA_ISSUE_KEY}?fields=summary,description,security" \
        > "${jira_tmp}/implementation.json" || {
        echo "ERROR: Failed to fetch issue ${JIRA_ISSUE_KEY} from Jira."; exit 1;
    }
    curl -q -sf --connect-timeout 10 --max-time 30 --retry 3 --retry-delay 5 \
        "https://redhat.atlassian.net/rest/api/2/issue/${PLANNING_ISSUE_KEY}?fields=summary,description,security,issuetype,parent" \
        > "${jira_tmp}/planning.json" || {
        echo "ERROR: Failed to fetch planning subtask ${PLANNING_ISSUE_KEY} from Jira."; exit 1;
    }

    if ! (umask 077; jq -en --arg parent "${JIRA_ISSUE_KEY}" --arg plan "${PLANNING_ISSUE_KEY}" \
        --slurpfile issue "${jira_tmp}/implementation.json" --slurpfile subtask "${jira_tmp}/planning.json" '
        def public_context: {key, summary: .fields.summary, description: .fields.description};
        def public_issue: .fields.security == null and (.fields.summary | type == "string")
            and (.fields.description | type == "string" or type == "null");
        select(($issue | length) == 1 and ($subtask | length) == 1)
        | $issue[0] as $i | $subtask[0] as $p
        | select(($i | public_issue) and ($p | public_issue) and $i.key == $parent and $p.key == $plan
            and $p.fields.issuetype.subtask == true and $p.fields.parent.key == $parent)
        | {implementation: ($i | public_context), planning: ($p | public_context)}' \
        > "${SHARED_DIR}/planning-review-context.json"); then
        echo "ERROR: Could not verify both public Jira issues and the planning subtask's parent." >&2
        exit 1
    fi

    # Step-registry refs share scripts through SHARED_DIR.
    cat > "${SHARED_DIR}/planning-review.sh" <<'PLANNING_REVIEW'
planning_error() {
    printf 'ERROR: %s\n' "$1" >&2
    return 1
}

planning_review_init() {
    local context="${SHARED_DIR}/planning-review-context.json"
    local repo_pattern='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'
    local key_pattern='^[A-Z][A-Z0-9]*-[1-9][0-9]*$'
    PLANNING_KEY=$(cat "${SHARED_DIR}/planning-issue-key") || return 1
    PLANNING_BOT=$(cat "${SHARED_DIR}/gh-app-bot-login") || return 1
    if [[ ! "${UPSTREAM_REPO}" =~ ${repo_pattern} || ! "${FORK_REPO}" =~ ${repo_pattern} ||
          "${UPSTREAM_REPO,,}" == "${FORK_REPO,,}" || ! "${PLANNING_KEY}" =~ ${key_pattern} ||
          ! "${PLANNING_BOT}" =~ ^[A-Za-z0-9-]+\[bot\]$ ]] ||
        ! jq -e --arg parent "${JIRA_ISSUE_KEY}" --arg plan "${PLANNING_KEY}" \
            '.implementation.key == $parent and .planning.key == $plan and $parent != $plan' \
            "${context}" >/dev/null; then
        planning_error 'Planning review context or configured repository identity is invalid.'
    fi
}

planning_read_pr() {
    local number="$1" allow_unmatched="${2:-false}" pr metadata
    if [[ ! "${number}" =~ ^[1-9][0-9]*$ ]] ||
        ! pr=$(gh api "repos/${UPSTREAM_REPO}/pulls/${number}" 2>/dev/null); then
        planning_error 'Could not read the selected planning PR.'
        return 1
    fi
    if ! metadata=$(jq -sc --arg number "${number}" --arg repo "${UPSTREAM_REPO,,}" --arg bot "${PLANNING_BOT,,}" \
        --arg prefix "${PLANNING_KEY}: plan for: " --arg fork "${FORK_REPO,,}" '
        def require(test): if test then . else error("Planning PR metadata is invalid") end;
        require(length == 1) | .[0]
        | require((.number | tostring) == $number
            and (.html_url | ascii_downcase) == ("https://github.com/" + $repo + "/pull/" + $number)
            and (.base.repo.full_name | ascii_downcase) == $repo
            and (.state == "open" or .state == "closed") and (.title | type) == "string")
        | select(.state == "open" and (.title | startswith($prefix)))
        | require((.user.login | type) == "string")
        | select((.user.login | ascii_downcase) == $bot)
        | require((.base.repo.private | type) == "boolean")
        | select(.base.repo.private == false)
        | require(.head | type == "object" and has("repo"))
        | select(.head.repo != null)
        | require((.head.repo.full_name | type) == "string")
        | select((.head.repo.full_name | ascii_downcase) == $fork)
        | require((.head.repo.private | type) == "boolean" and (.head.repo.fork | type) == "boolean"
            and (.head.ref | type) == "string" and (.head.repo.default_branch | type) == "string")
        | select(.head.repo.private == false and .head.repo.fork == true and .head.ref != .head.repo.default_branch)
        | require((.head.sha | test("^[a-f0-9]{40}$")) and (.base.sha | test("^[a-f0-9]{40}$"))
            and (.base.ref | type) == "string")
        | {number, ref: .head.ref, head: .head.sha, base_ref: .base.ref, base: .base.sha}' <<< "${pr}"); then
        planning_error 'Planning PR metadata could not be verified.'
    elif [[ -z "${metadata}" && "${allow_unmatched}" != true ]]; then
        planning_error 'PR does not match the open planning PR identity and configured fork.'
    elif [[ -n "${metadata}" ]]; then
        printf '%s\n' "${metadata}"
    fi
}

planning_select_pr() {
    local number="$1" pages candidates candidate match
    if [[ -z "${number}" ]]; then
        # Search exclusively by the planning key. Do not select from a partial search.
        if ! pages=$(gh api -X GET search/issues --paginate --slurp \
            -f "q=repo:${UPSTREAM_REPO} is:pr is:open in:title \"${PLANNING_KEY}\"" -F per_page=100 2>/dev/null) ||
            ! candidates=$(jq -ser '
                select(length == 1) | .[0]
                | select(type == "array" and length > 0
                    and all(.[]; .incomplete_results == false and (.items | type == "array")))
                | [.[].items[].number] as $numbers
                | select(all($numbers[]; type == "number" and . > 0 and . == floor))
                | select(all(.[]; .total_count == ($numbers | length)))
                | select(($numbers | unique | length) == ($numbers | length))
                | $numbers | join("\n")' <<< "${pages}"); then
            planning_error 'Planning PR search failed or returned incomplete results.'
            return 1
        fi
        while IFS= read -r candidate; do
            [[ -n "${candidate}" ]] || continue
            match=$(planning_read_pr "${candidate}" true) || return 1
            [[ -n "${match}" ]] || continue
            printf '%s\n' "${match}"
            return 0
        done <<< "${candidates}"
        planning_error 'No planning-key PR matched the planner identity and configured fork.'
    else
        planning_read_pr "${number}"
    fi
}

# Use a fresh bare checkout so PR content cannot supply configuration or hooks.
planning_pin_document() {
    local object_store rc=0
    object_store=$(mktemp -d) || return 1
    planning_verify_document "${object_store}" "$@" || rc=$?
    rm -rf -- "${object_store}"
    return "${rc}"
}

planning_fetched_commit() {
    local sha
    sha=$(git -C "$1" rev-parse --verify "$2^{commit}" 2>/dev/null) || return 1
    [[ "${sha}" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] || return 1
    printf '%s\n' "${sha}"
}

planning_metadata_matches() {
    # The API base tip can move without changing PR identity or its exact head.
    jq -e --argjson expected "$2" 'del(.base) == ($expected | del(.base))' <<< "$1" >/dev/null 2>&1
}

planning_verify_document() (
    local object_store="$1" number="$2" expected="${3:-}"
    local metadata current head api_base ref base_ref merge_base path pinned target identity
    local fetched_head=unavailable fetched_target=unavailable failure=''
    local upstream_url="https://github.com/${UPSTREAM_REPO}.git" fork_url="https://github.com/${FORK_REPO}.git"
    local -a changes=()
    metadata=$(planning_read_pr "${number}") || exit 1
    if [[ -n "${expected}" ]] && ! planning_metadata_matches "${metadata}" "${expected}"; then
        planning_error 'Planning PR changed after selection.'
        exit 1
    fi
    head=$(jq -er '.head' <<< "${metadata}") || exit 1
    api_base=$(jq -er '.base' <<< "${metadata}") || exit 1
    ref=$(jq -er '.ref | strings' <<< "${metadata}") || exit 1
    base_ref=$(jq -er '.base_ref | strings' <<< "${metadata}") || exit 1
    if ! git check-ref-format "refs/heads/${ref}" || ! git check-ref-format "refs/heads/${base_ref}"; then
        planning_error 'Planning PR contains an invalid branch name.'
        exit 1
    fi
    if [[ $(git -C "${object_store}" ls-remote --get-url "${fork_url}") != "${fork_url}" ||
          $(git -C "${object_store}" ls-remote --get-url "${upstream_url}") != "${upstream_url}" ]]; then
        planning_error 'Planning PR fetch URL was rewritten.'
        exit 1
    fi

    if ! git -C "${object_store}" init --bare --quiet >/dev/null 2>&1; then
        failure='Could not initialize the bare repository for planning PR verification.'
    elif ! git -C "${object_store}" fetch --quiet --no-tags --no-recurse-submodules \
        "${fork_url}" "refs/heads/${ref}:refs/heads/review" >/dev/null 2>&1; then
        failure='Could not fetch the planning PR head.'
    else
        if ! git -C "${object_store}" fetch --quiet --no-tags --no-recurse-submodules \
            "${upstream_url}" "refs/heads/${base_ref}:refs/heads/base" >/dev/null 2>&1; then
            failure='Could not fetch the planning PR base.'
        fi
        fetched_head=$(planning_fetched_commit "${object_store}" review) || fetched_head=unavailable
        if [[ -z "${failure}" ]]; then
            fetched_target=$(planning_fetched_commit "${object_store}" base) || fetched_target=unavailable
            if [[ "${fetched_head}" == unavailable || "${fetched_target}" == unavailable ]]; then
                failure='Could not resolve the fetched planning PR head or base ref.'
            elif [[ "${fetched_head}" != "${head}" ]]; then
                failure='Fetched planning PR head does not match GitHub.'
            elif ! merge_base=$(git -C "${object_store}" merge-base --all "${fetched_target}" "${head}" 2>/dev/null) ||
                [[ ! "${merge_base}" =~ ^[a-f0-9]{40}$ ]]; then
                failure='Could not determine a unique merge base for the planning PR.'
            fi
        fi
    fi
    if [[ -n "${failure}" ]]; then
        planning_error "${failure} GitHub API head=${head} base tip=${api_base}. Fetched head=${fetched_head} target tip=${fetched_target}."
        exit 1
    fi
    if ! git -C "${object_store}" diff --raw -z --no-renames --no-relative --ignore-submodules=none \
            "${merge_base}" "${head}" -- > "${object_store}/diff"; then
        planning_error "Could not derive the full planning PR diff from merge base ${merge_base}."
        exit 1
    fi
    mapfile -d '' -t changes < "${object_store}/diff"
    path=${changes[1]:-}
    if [[ ${#changes[@]} -ne 2 || ! "${changes[0]:-}" =~ ^:000000\ 100644\ [[:xdigit:]]+\ [[:xdigit:]]+\ A$ ||
          "${path}" != *.md || "${path}" == /* || "${path}" == *[[:cntrl:]]* ]]; then
        planning_error 'Full PR diff must add exactly one regular Markdown document.'
        exit 1
    fi
    current=$(planning_read_pr "${number}") || exit 1
    if ! planning_metadata_matches "${current}" "${metadata}"; then
        planning_error 'Planning PR changed while verifying the document.'
        exit 1
    fi
    target=$(jq -c --arg path "${path}" --arg repo "${UPSTREAM_REPO,,}" --arg fork "${FORK_REPO,,}" \
        '{repo: $repo, fork: $fork, number, ref, base_ref, path: $path, head, base}' <<< "${metadata}") || exit 1
    pinned="${SHARED_DIR}/planning-review-target.json"
    if [[ -e "${pinned}" ]]; then
        identity=$(jq -ce 'del(.head, .base)' "${pinned}") || exit 1
        if [[ "${identity}" != "$(jq -ce 'del(.head, .base)' <<< "${target}")" ]]; then
            planning_error 'Planning PR identity or pinned document path changed.'
            exit 1
        fi
    fi
    (umask 077; printf '%s\n' "${target}" > "${pinned}") || exit 1
    printf '%s\n' "${head}"
)
PLANNING_REVIEW
    echo "${PLANNING_ISSUE_KEY}" > "${SHARED_DIR}/planning-issue-key"
fi

echo "=== TRT Init Complete ==="
