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

# --- Fetch Jira issue ---
echo "Fetching issue details from Jira..."
jira_fields=summary,description,status,labels,comment,attachment,issuetype,priority
jira_options=()
if [[ -n "${PLANNING_ISSUE_KEY:-}" ]]; then
    if [[ ! "${JIRA_ISSUE_KEY}" =~ ^[A-Z][A-Z0-9]*-[1-9][0-9]*$ ||
          ! "${PLANNING_ISSUE_KEY}" =~ ^[A-Z][A-Z0-9]*-[1-9][0-9]*$ ||
          "${JIRA_ISSUE_KEY}" == "${PLANNING_ISSUE_KEY}" ]]; then
        echo "ERROR: Planning follow-up requires distinct Jira issue keys." >&2
        exit 1
    fi
    # Ignore curl startup configuration so the planning contexts are fetched anonymously.
    jira_options=(-q)
    jira_fields+=,security
fi
curl "${jira_options[@]}" -sf --connect-timeout 10 --max-time 30 --retry 3 --retry-delay 5 \
    "https://redhat.atlassian.net/rest/api/2/issue/${JIRA_ISSUE_KEY}?fields=${jira_fields}" \
    > "${SHARED_DIR}/jira-issue.json" || {
    echo "ERROR: Failed to fetch issue ${JIRA_ISSUE_KEY} from Jira."; exit 1;
}

if [[ -z "${PLANNING_ISSUE_KEY:-}" ]]; then
    echo "Summary: $(jq -r '.fields.summary // "No summary"' "${SHARED_DIR}/jira-issue.json")"
fi

# --- Optionally fetch planning subtask ---
if [[ -n "${PLANNING_ISSUE_KEY:-}" ]]; then
    echo "Planning subtask: ${PLANNING_ISSUE_KEY}"

    echo "Fetching planning subtask details from Jira..."
    curl -q -sf --connect-timeout 10 --max-time 30 --retry 3 --retry-delay 5 \
        "https://redhat.atlassian.net/rest/api/2/issue/${PLANNING_ISSUE_KEY}?fields=${jira_fields},parent" \
        > "${SHARED_DIR}/planning-issue.json" || {
        echo "ERROR: Failed to fetch planning subtask ${PLANNING_ISSUE_KEY} from Jira."; exit 1;
    }

    if ! (umask 077; jq -en --arg parent "${JIRA_ISSUE_KEY}" --arg plan "${PLANNING_ISSUE_KEY}" \
        --slurpfile issue "${SHARED_DIR}/jira-issue.json" --slurpfile subtask "${SHARED_DIR}/planning-issue.json" '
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
    if ! metadata=$(jq -c --arg number "${number}" --arg repo "${UPSTREAM_REPO,,}" --arg bot "${PLANNING_BOT,,}" \
        --arg prefix "${PLANNING_KEY}: plan for: " --arg fork "${FORK_REPO,,}" '
        if (.number | tostring) != $number
            or (.html_url | ascii_downcase) != ("https://github.com/" + $repo + "/pull/" + $number)
            or (.base.repo.full_name | ascii_downcase) != $repo
            or (.state | type) != "string" or (.title | type) != "string" then
            error("Planning PR metadata is invalid")
        else
            select(.state == "open" and (.title | startswith($prefix)) and (.user.login | ascii_downcase) == $bot
                and .base.repo.private == false and .head.repo != null
                and (.head.repo.full_name | ascii_downcase) == $fork and .head.repo.private == false
                and .head.repo.fork == true and (.head.ref != .head.repo.default_branch))
            | if (.head.sha | test("^[a-f0-9]{40}$")) and (.base.sha | test("^[a-f0-9]{40}$"))
                and (.head.ref | type) == "string" and (.base.ref | type) == "string" then
                {number, ref: .head.ref, head: .head.sha, base_ref: .base.ref, base: .base.sha}
              else error("Planning PR ref metadata is invalid") end
        end' <<< "${pr}"); then
        planning_error 'Planning PR metadata could not be verified.'
    elif [[ -z "${metadata}" && "${allow_unmatched}" != true ]]; then
        planning_error 'PR does not match the open planning PR identity and configured fork.'
    elif [[ -n "${metadata}" ]]; then
        printf '%s\n' "${metadata}"
    fi
}

planning_select_pr() {
    local number="$1" pages candidates candidate match selected=""
    if [[ -z "${number}" ]]; then
        # Search exclusively by the planning key. Do not select from a partial search.
        if ! pages=$(gh api -X GET search/issues --paginate --slurp \
            -f "q=repo:${UPSTREAM_REPO} is:pr is:open in:title \"${PLANNING_KEY}\"" -F per_page=100 2>/dev/null) ||
            ! candidates=$(jq -ce --arg bot "${PLANNING_BOT,,}" --arg prefix "${PLANNING_KEY}: plan for: " '
                select(length > 0 and all(.[]; .incomplete_results == false and (.items | type == "array")))
                | ([.[].items[]] | unique_by(.number)) as $items
                | select(all(.[]; .total_count == ($items | length)))
                | [$items[] | select(.state == "open" and (.title | startswith($prefix))
                    and (.user.login | ascii_downcase) == $bot and .pull_request != null) | .number]' <<< "${pages}"); then
            planning_error 'Planning PR search failed or returned incomplete results.'
            return 1
        fi
        candidates=$(jq -r '.[]' <<< "${candidates}") || return 1
        while IFS= read -r candidate; do
            [[ -n "${candidate}" ]] || continue
            match=$(planning_read_pr "${candidate}" true) || return 1
            [[ -n "${match}" ]] || continue
            if [[ -n "${selected}" ]]; then
                planning_error 'Multiple planning PR candidates. Supply PR_NUMBER until selection policy is decided.'
                return 1
            fi
            selected="${match}"
        done <<< "${candidates}"
        if [[ -z "${selected}" ]]; then
            planning_error 'No planning-key PR matched the planner identity and configured fork.'
            return 1
        fi
        printf '%s\n' "${selected}"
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

planning_verify_document() (
    local object_store="$1" number="$2" expected="${3:-}"
    local metadata current head base ref base_ref path pinned target identity
    local upstream_url="https://github.com/${UPSTREAM_REPO}.git" fork_url="https://github.com/${FORK_REPO}.git"
    local -a changes=()
    metadata=$(planning_read_pr "${number}") || exit 1
    if [[ -n "${expected}" && "${metadata}" != "${expected}" ]]; then
        planning_error 'Planning PR changed after selection.'
        exit 1
    fi
    head=$(jq -er '.head' <<< "${metadata}") || exit 1
    base=$(jq -er '.base' <<< "${metadata}") || exit 1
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

    if ! git -C "${object_store}" init --bare --quiet ||
        ! git -C "${object_store}" fetch --quiet --no-tags --no-recurse-submodules \
            "${fork_url}" "refs/heads/${ref}:refs/heads/review" ||
        ! git -C "${object_store}" fetch --quiet --no-tags --no-recurse-submodules \
            "${upstream_url}" "refs/heads/${base_ref}:refs/heads/base" ||
        [[ $(git -C "${object_store}" rev-parse --verify 'review^{commit}') != "${head}" ||
           $(git -C "${object_store}" rev-parse --verify 'base^{commit}') != "${base}" ]]; then
        planning_error 'Fetched planning PR head or base does not match GitHub.'
        exit 1
    fi
    base=$(git -C "${object_store}" merge-base --all "${base}" "${head}") || exit 1
    if [[ ! "${base}" =~ ^[a-f0-9]{40}$ ]] ||
        ! git -C "${object_store}" diff --raw -z --no-renames --no-relative --ignore-submodules=none \
            "${base}" "${head}" -- > "${object_store}/diff"; then
        planning_error 'Could not derive the full planning PR diff.'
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
    if [[ "${current}" != "${metadata}" ]]; then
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
