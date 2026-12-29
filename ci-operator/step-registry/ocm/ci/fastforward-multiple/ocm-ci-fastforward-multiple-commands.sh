#!/bin/bash

set -uo pipefail
shopt -s extglob

exit_code=0

# Track failures for summary report
FAILED_FASTFORWARDS=()
FAILED_TEKTON=()
SKIPPED_NO_ACCESS=()
CLEANED_BRANCHES=()
TOTAL_FASTFORWARDS=0
SUCCESSFUL_FASTFORWARDS=0
TOTAL_TEKTON=0
SUCCESSFUL_TEKTON=0
TOTAL_REPOS=0
PROCESSED_REPOS=0

# Parsed once from EXTERNAL_REPO_ALLOWLIST into a set for membership checks.
declare -A EXTERNAL_REPO_ALLOWLIST_MAP=()

load_external_repo_allowlist() {
  EXTERNAL_REPO_ALLOWLIST_MAP=()
  local input="${EXTERNAL_REPO_ALLOWLIST:-}"
  local line token
  local -a tokens=()

  while IFS= read -r line; do
    local -a line_tokens=()
    read -ra line_tokens <<< "${line}"
    tokens+=("${line_tokens[@]+"${line_tokens[@]}"}")
  done <<< "${input}"

  for token in "${tokens[@]+"${tokens[@]}"}"; do
    # Exact lowercase owner/repo only: no URLs, wildcards, commas, extra path
    # segments or uppercase. Starts and ends with an alphanumeric on each
    # segment.
    if [[ ! "${token}" =~ ^[a-z0-9][a-z0-9_.-]*/[a-z0-9][a-z0-9_.-]*$ ]]; then
      echo "ERROR: Invalid EXTERNAL_REPO_ALLOWLIST entry '${token}': expected exact lowercase owner/repo (e.g. 'openshift/assisted-service')" >&2
      return 1
    fi
    EXTERNAL_REPO_ALLOWLIST_MAP["${token}"]=1
  done

  return 0
}

is_repo_owner_allowed() {
  local owner_repo=$1
  if [[ "${owner_repo%%/*}" == "stolostron" ]]; then
    return 0
  fi
  if [[ -v EXTERNAL_REPO_ALLOWLIST_MAP["${owner_repo}"] ]]; then
    return 0
  fi
  return 1
}

# Prints sorted, deduplicated canonical URLs selected for ${product}
# (registry bundle/name match, owner eligibility). Returns nonzero on parse
# failure; noncanonical URLs are skipped with a warning.
get_component_repos() {
  local product=$1
  local yq_output
  if ! yq_output=$(yq '.components[] |
    select(.bundle == "'"${product}-operator-bundle"'" or
    .name == "'"${product}-operator-bundle"'") |
    .repository' "${REPO_MAP_PATH}"); then
    echo "ERROR: Failed to parse component registry ${REPO_MAP_PATH}" >&2
    return 1
  fi

  local repo owner_repo
  local -a selected=()
  while IFS= read -r repo; do
    [[ -z "${repo}" ]] && continue
    if [[ ! "${repo}" =~ ^https://github\.com/[a-z0-9][a-z0-9_.-]*/[a-z0-9][a-z0-9_.-]*$ ]]; then
      echo "WARNING: Skipping non-canonical repository URL in ${REPO_MAP_PATH}: ${repo}" >&2
      continue
    fi
    owner_repo="${repo#https://github.com/}"
    if ! is_repo_owner_allowed "${owner_repo}"; then
      echo "INFO: Skipping ${owner_repo} (external repository not in EXTERNAL_REPO_ALLOWLIST)" >&2
      continue
    fi
    selected+=("${repo}")
  done <<< "${yq_output}"

  if ((${#selected[@]})); then
    printf '%s\n' "${selected[@]}" | sort -u
  fi
  return 0
}

# Install gh CLI if not available
install_gh_cli() {
  if command -v gh >/dev/null 2>&1; then
    echo "INFO: gh CLI already available"
    return 0
  fi

  echo "INFO: Installing gh CLI"
  local gh_version="2.62.0"
  local gh_tarball="gh_${gh_version}_linux_amd64.tar.gz"
  local gh_url="https://github.com/cli/cli/releases/download/v${gh_version}/${gh_tarball}"

  if ! curl -sL "${gh_url}" -o "/tmp/${gh_tarball}"; then
    echo "WARNING: Could not download gh CLI"
    return 1
  fi

  if ! tar -xzf "/tmp/${gh_tarball}" -C /tmp; then
    echo "WARNING: Could not extract gh CLI"
    return 1
  fi

  if ! mv "/tmp/gh_${gh_version}_linux_amd64/bin/gh" /tmp/gh; then
    echo "WARNING: Could not move gh binary"
    return 1
  fi

  chmod +x /tmp/gh
  export PATH="/tmp:${PATH}"

  if command -v gh >/dev/null 2>&1; then
    echo "INFO: gh CLI installed successfully"
    gh --version
    return 0
  else
    echo "WARNING: gh CLI installation failed"
    return 1
  fi
}

# Get default branch for a repo
get_default_branch() {
  local owner=$1
  local repo=$2
  local token

  if [[ ! -f "${GITHUB_TOKEN_FILE}" ]]; then
    echo "ERROR: GITHUB_TOKEN_FILE not found" >&2
    return 1
  fi

  token=$(cat "${GITHUB_TOKEN_FILE}")
  if [[ -z "${token}" ]]; then
    echo "ERROR: GITHUB_TOKEN_FILE is empty" >&2
    return 1
  fi

  local response http_code
  response=$(curl -s -w "\n%{http_code}" -H "Authorization: token ${token}" \
    "https://api.github.com/repos/${owner}/${repo}")
  http_code=$(echo "$response" | tail -1)
  response=$(echo "$response" | sed '$d')

  if [[ "$http_code" != "200" ]]; then
    echo "ERROR: GitHub API returned HTTP $http_code for ${owner}/${repo}" >&2
    return 1
  fi

  # Check if repo is archived
  local archived
  archived=$(echo "$response" | jq -r '.archived')
  if [[ "$archived" == "true" ]]; then
    echo "ARCHIVED" >&2
    return 2
  fi

  local default_branch
  default_branch=$(echo "$response" | jq -r '.default_branch')

  if [[ -z "$default_branch" || "$default_branch" == "null" ]]; then
    echo "ERROR: Could not parse default_branch from API response for ${owner}/${repo}" >&2
    return 1
  fi

  echo "$default_branch"
}

# Extract version from branch name
# Examples: release-5.0 → 5.0, backplane-2.17 → 2.17
extract_version_from_branch() {
  local branch=$1

  if [[ "$branch" =~ ^(release|backplane)-([0-9]+\.[0-9]+)$ ]]; then
    echo "${BASH_REMATCH[2]}"
    return 0
  fi

  # Not a versioned branch
  return 1
}

# Compare two X.Y version strings numerically by major then minor.
# Echoes -1, 0, or 1 (a <, ==, > b).
compare_versions() {
  local a_major="${1%%.*}"
  local a_minor="${1##*.}"
  local b_major="${2%%.*}"
  local b_minor="${2##*.}"

  if [[ $a_major -lt $b_major ]]; then
    echo "-1"
  elif [[ $a_major -gt $b_major ]]; then
    echo "1"
  elif [[ $a_minor -lt $b_minor ]]; then
    echo "-1"
  elif [[ $a_minor -gt $b_minor ]]; then
    echo "1"
  else
    echo "0"
  fi
}

# Compare a Tekton file's embedded version against a target X.Y version.
# Prefers the semantic version embedded in the file content (e.g. a
# "release-5.0" / "backplane-5.0" branch reference), since compact filename
# versions (e.g. "50", "217") don't sort correctly once a minor version
# reaches double digits (mirrors get_highest_tekton_version's approach).
# Falls back to comparing the compact filename version numerically if no
# semantic version can be extracted from the file content.
# Echoes -1, 0, or 1 (file version <, ==, > target).
tekton_file_version_compare() {
  local file=$1
  local branch_prefix=$2
  local file_ver_compact=$3  # e.g. "50" or "5-0"
  local target_version=$4    # e.g. "5.0"

  local semantic_version
  # `|| true` guards against `grep` finding no match (exit 1) so the
  # fallback below always runs, regardless of any future `set -e` change.
  semantic_version=$(grep -oE "${branch_prefix}-[0-9]+\.[0-9]+" "$file" 2>/dev/null | head -1 | cut -d'-' -f2 || true)

  if [[ -n "$semantic_version" ]]; then
    compare_versions "$semantic_version" "$target_version"
    return
  fi

  # Fallback: parse the compact filename version into major.minor and
  # compare with compare_versions, instead of comparing the compact
  # representations as plain integers. A plain-integer comparison
  # misorders versions once a minor version reaches double digits, e.g.
  # compact "217" (2.17) vs "50" (5.0) would read as 217 > 50 and treat
  # 2.17 as newer than 5.0.
  local file_major file_minor
  if [[ "$file_ver_compact" == *-* ]]; then
    # globalhub-style compact version, already major-minor delimited (e.g. "5-0")
    file_major="${file_ver_compact%%-*}"
    file_minor="${file_ver_compact##*-}"
  else
    # acm/mce-style compact version: 3+ digits is MAJOR + 2-digit MINOR
    # (e.g. "217" -> 2.17), otherwise MAJOR + 1-digit MINOR (e.g. "50" -> 5.0)
    # (mirrors the same convention used in create_tekton_files).
    local compact_num=$((10#${file_ver_compact}))
    if [[ ${#file_ver_compact} -ge 3 ]]; then
      file_major=$((compact_num / 100))
      file_minor=$((compact_num % 100))
    else
      file_major=$((compact_num / 10))
      file_minor=$((compact_num % 10))
    fi
  fi

  compare_versions "${file_major}.${file_minor}" "${target_version}"
}

# Remove Tekton files at or below max_version ("inclusive", the historical
# <= LAST_RELEASE_VERSION behavior) or strictly older than max_version
# ("exclusive"). Exclusive mode is used when the version being kept/created
# (minimum destination version or transform destination version) is at or
# older than LAST_RELEASE_VERSION, so files at that version are preserved
# while genuinely older ones are still removed. Files newer than
# max_version are never touched.
# Must be called with cwd inside the target git working tree, on the branch
# already checked out. Stages removals with `git rm`. All log output goes to
# stderr; only the result is written to stdout as "<removed> <failed>", so
# callers can safely capture it via command substitution and must treat a
# non-zero <failed> count as an error rather than silently proceeding.
cleanup_stale_tekton_files() {
  local product_prefix=$1
  local branch_prefix=$2
  local max_version=$3  # e.g. "5.0"
  local compare_mode=${4:-inclusive}  # "inclusive" (<=) or "exclusive" (<)

  local removed=0
  local failed=0

  for old_file in .tekton/*-"${product_prefix}"-*-*.yaml; do
    [[ -f "$old_file" ]] || continue

    local old_filename
    old_filename=$(basename "$old_file")

    local old_ver_compact=""
    if [[ "${product_prefix}" == "globalhub" ]]; then
      if [[ "$old_filename" =~ ${product_prefix}-([0-9]+-[0-9]+)- ]]; then
        old_ver_compact="${BASH_REMATCH[1]}"
      fi
    else
      if [[ "$old_filename" =~ ${product_prefix}-([0-9]+)- ]]; then
        old_ver_compact="${BASH_REMATCH[1]}"
      fi
    fi

    [[ -n "$old_ver_compact" ]] || continue

    local cmp
    cmp=$(tekton_file_version_compare "$old_file" "${branch_prefix}" "${old_ver_compact}" "${max_version}")

    local should_remove=false
    if [[ "$cmp" == "-1" ]]; then
      should_remove=true
    elif [[ "$cmp" == "0" && "${compare_mode}" == "inclusive" ]]; then
      should_remove=true
    fi

    if [[ "${should_remove}" == "true" ]]; then
      local compare_operator="<"
      if [[ "${compare_mode}" == "inclusive" ]]; then
        compare_operator="<="
      fi
      echo "INFO: Removing stale Tekton file: ${old_filename} (${compare_operator} ${max_version})" >&2
      if git rm -q "$old_file" >/dev/null 2>&1; then
        removed=$((removed + 1))
      else
        echo "ERROR: Could not remove ${old_file}" >&2
        failed=$((failed + 1))
      fi
    fi
  done

  echo "$removed $failed"
}

# Transform Tekton files from source version to destination version
# After fast-forward, renames and updates Tekton files for new branch
transform_tekton_files() {
  local owner=$1
  local repo=$2
  local product=$3
  local branch_prefix=$4
  local dest_branch=$5
  local source_version=$6  # e.g., "5.0"
  local dest_version=$7    # e.g., "5.1"
  local log_file=$8
  local last_release_version=$9  # e.g., "2.17" - fallback if files missing

  local product_prefix="acm"
  if [[ "${product}" == "mce" ]]; then
    product_prefix="mce"
  elif [[ "${product}" == "globalhub" ]]; then
    product_prefix="globalhub"
  fi

  # Convert versions to filename format
  # 5.0 → 50 for acm/mce, 5.0 → 5-0 for globalhub
  local source_file_version="${source_version//./}"
  local dest_file_version="${dest_version//./}"

  if [[ "${product}" == "globalhub" ]]; then
    source_file_version="${source_version//./-}"
    dest_file_version="${dest_version//./-}"
  fi

  local ocm_dir
  ocm_dir=$(mktemp -d -t ocm-transform-XXXXX)

  if [[ ! -f "${GITHUB_TOKEN_FILE}" ]]; then
    echo "ERROR: GITHUB_TOKEN_FILE not found: ${GITHUB_TOKEN_FILE}" >&2
    return 1
  fi

  local token
  token=$(cat "${GITHUB_TOKEN_FILE}")
  local repo_url="https://${GITHUB_USER}:${token}@github.com/${owner}/${repo}.git"

  # Test log file creation
  if ! touch "${log_file}" 2>/dev/null; then
    echo "ERROR: Cannot create log file: ${log_file}" >&2
    return 1
  fi

  exec 3>&1 4>&2
  exec 1>>"${log_file}" 2>&1 || {
    echo "ERROR: Failed to redirect to log file: ${log_file}" >&4
    exec 1>&3 2>&4
    exec 3>&- 4>&-
    return 1
  }

  echo "INFO: Transforming Tekton files: ${source_version} → ${dest_version} on ${dest_branch}"

  (
    cd "$ocm_dir" || exit 1
    export HOME="$ocm_dir"

    echo "INFO: Cloning ${dest_branch}"
    if ! git clone -b "${dest_branch}" "$repo_url" 2>&1; then
      echo "ERROR: Could not clone ${dest_branch}"
      exit 1
    fi

    cd "$repo" || exit 1

    if [[ ! -d .tekton ]]; then
      echo "INFO: No .tekton directory on ${dest_branch}"

      # Fallback to last_release_version if available
      if [[ -n "${last_release_version:-}" ]]; then
        local fallback_branch="${branch_prefix}-${last_release_version}"
        echo "INFO: Trying fallback to ${fallback_branch}"

        if git fetch origin "${fallback_branch}" 2>&1; then
          echo "INFO: Checking out .tekton from ${fallback_branch}"
          git checkout "origin/${fallback_branch}" -- .tekton/ 2>&1 || true

          if [[ -d .tekton ]]; then
            echo "INFO: Found .tekton from ${fallback_branch}"
          else
            echo "INFO: No .tekton on ${fallback_branch} either, skipping"
            exit 0
          fi
        else
          echo "INFO: Could not fetch ${fallback_branch}, skipping"
          exit 0
        fi
      else
        echo "INFO: LAST_RELEASE_VERSION not set, skipping"
        exit 0
      fi
    fi

    # Find files to transform
    local source_pattern="${product_prefix}-${source_file_version}-"
    local dest_pattern="${product_prefix}-${dest_file_version}-"

    local files_found=false
    local files_transformed=0

    # Match conventional <prefix>-<ver>-… and repo-prefixed <repo>-…-<prefix>-<ver>-…
    # template names. A file may match both globs; the ! -f guard skips it on
    # the second pass.
    for source_file in .tekton/${source_pattern}*.yaml .tekton/*-"${source_pattern}"*.yaml; do
      if [[ ! -f "$source_file" ]]; then
        continue
      fi

      files_found=true
      local filename
      filename=$(basename "$source_file")
      local new_filename="${filename/${source_pattern}/${dest_pattern}}"
      local dest_file=".tekton/${new_filename}"

      echo "INFO: Transforming: $filename → $new_filename"

      # Rename file
      git mv "$source_file" "$dest_file"

      # Update content: version strings and branch references
      sed -i "s/${source_pattern}/${dest_pattern}/g" "$dest_file"
      sed -i "s/${branch_prefix}-${source_version}/${branch_prefix}-${dest_version}/g" "$dest_file"

      files_transformed=$((files_transformed + 1))
    done

    # Remove any remaining Tekton files at or below LAST_RELEASE_VERSION.
    # The exact source_version files (if any) were already renamed above via
    # `git mv`; this sweeps up stragglers from earlier release cycles that
    # rode along via fast-forward (e.g. an acm-50- template that was never
    # cleaned up on this branch). On non-main default branches dest_version
    # can be at or older than LAST_RELEASE_VERSION, so use dest_version as an
    # exclusive boundary there; otherwise files newer than
    # LAST_RELEASE_VERSION must be preserved.
    local removed_stale=0
    local failed_cleanup=0
    if [[ -n "${last_release_version:-}" ]]; then
      local cleanup_version="${last_release_version}"
      local cleanup_mode="inclusive"
      if [[ "$(compare_versions "${dest_version}" "${last_release_version}")" != "1" ]]; then
        cleanup_version="${dest_version}"
        cleanup_mode="exclusive"
      fi
      local cleanup_operator="<="
      if [[ "${cleanup_mode}" == "exclusive" ]]; then
        cleanup_operator="<"
      fi

      local cleanup_result
      cleanup_result=$(cleanup_stale_tekton_files "${product_prefix}" "${branch_prefix}" "${cleanup_version}" "${cleanup_mode}")
      removed_stale="${cleanup_result%% *}"
      failed_cleanup="${cleanup_result##* }"

      if [[ "${failed_cleanup}" -gt 0 ]]; then
        echo "ERROR: Failed to remove ${failed_cleanup} stale Tekton file(s) ${cleanup_operator} ${cleanup_version}, aborting"
        exit 1
      fi

      if [[ "$files_found" == "false" ]] && [[ "${removed_stale}" -eq 0 ]]; then
        echo "INFO: No ${source_pattern}*.yaml files found to transform, nothing stale to clean up"
        exit 0
      fi

      echo "INFO: Transformed ${files_transformed} files"
      if [[ "${removed_stale}" -gt 0 ]]; then
        echo "INFO: Removed ${removed_stale} stale Tekton file(s) ${cleanup_operator} ${cleanup_version}"
      fi
    fi

    # Commit transformation
    git config user.email "${GITHUB_USER}@users.noreply.github.com"
    git config user.name "${GITHUB_USER}"

    local commit_message="Transform Tekton files from ${source_version} to ${dest_version}"
    if [[ "${removed_stale}" -gt 0 ]]; then
      commit_message="${commit_message}

Remove ${removed_stale} stale Tekton file(s) ${cleanup_operator} ${cleanup_version}"
    fi

    git commit -m "${commit_message}

Co-Authored-By: Claude Sonnet 4.5 <noreply@anthropic.com>"

    # Push
    if git push origin "${dest_branch}" 2>&1; then
      echo "SUCCESS: Pushed Tekton transformation"
      exit 0
    else
      echo "ERROR: Failed to push transformation"
      exit 1
    fi
  )

  local result=$?

  exec 1>&3 2>&4
  exec 3>&- 4>&-

  rm -rf "$ocm_dir"
  return $result
}

# Check if we have push permission to repo
can_push_to_repo() {
  local owner=$1
  local repo=$2
  local token

  if [[ ! -f "${GITHUB_TOKEN_FILE}" ]]; then
    return 1
  fi

  token=$(cat "${GITHUB_TOKEN_FILE}")
  if [[ -z "${token}" ]]; then
    return 1
  fi

  # Check repo permissions via GitHub API
  local permissions
  permissions=$(curl -s \
    -H "Authorization: token ${token}" \
    "https://api.github.com/repos/${owner}/${repo}" \
    | jq -r '.permissions.push // "false"')

  if [[ "$permissions" == "true" ]]; then
    return 0  # Has push access
  else
    return 1  # No push access
  fi
}

# Atomically create a destination branch from a source branch without ever
# updating an existing destination. GitHub's create-reference endpoint rejects
# an existing ref, including one created after the source SHA was fetched.
# Returns: 0 = created, 1 = destination already exists, 2 = API/config error.
create_branch_if_missing() {
  local owner=$1
  local repo=$2
  local source_branch=$3
  local dest_branch=$4
  local token

  if [[ ! -f "${GITHUB_TOKEN_FILE}" ]]; then
    echo "ERROR: GITHUB_TOKEN_FILE not found; cannot create ${owner}/${repo}/${dest_branch}" >&2
    return 2
  fi

  token=$(cat "${GITHUB_TOKEN_FILE}")
  if [[ -z "${token}" ]]; then
    echo "ERROR: GITHUB_TOKEN_FILE is empty; cannot create ${owner}/${repo}/${dest_branch}" >&2
    return 2
  fi

  local source_response source_http_code source_sha
  if ! source_response=$(curl -sS -w '\n%{http_code}' \
    -H "Authorization: token ${token}" \
    "https://api.github.com/repos/${owner}/${repo}/git/ref/heads/${source_branch}"); then
    echo "ERROR: Could not read source ref ${source_branch} for ${owner}/${repo}" >&2
    return 2
  fi
  source_http_code="${source_response##*$'\n'}"
  source_response="${source_response%$'\n'*}"

  if [[ "${source_http_code}" != "200" ]]; then
    echo "ERROR: GitHub API returned HTTP ${source_http_code} reading ${owner}/${repo}/${source_branch}" >&2
    return 2
  fi

  source_sha=$(jq -r '.object.sha // empty' <<<"${source_response}")
  if [[ -z "${source_sha}" ]]; then
    echo "ERROR: Could not read commit SHA for ${owner}/${repo}/${source_branch}" >&2
    return 2
  fi

  local request_body create_response create_http_code create_message
  request_body=$(jq -cn --arg ref "refs/heads/${dest_branch}" --arg sha "${source_sha}" '{ref: $ref, sha: $sha}')
  if ! create_response=$(curl -sS -w '\n%{http_code}' \
    -X POST \
    -H "Authorization: token ${token}" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    -d "${request_body}" \
    "https://api.github.com/repos/${owner}/${repo}/git/refs"); then
    echo "ERROR: Could not create ${owner}/${repo}/${dest_branch}" >&2
    return 2
  fi
  create_http_code="${create_response##*$'\n'}"
  create_response="${create_response%$'\n'*}"

  if [[ "${create_http_code}" == "201" ]]; then
    return 0  # Created atomically
  elif [[ "${create_http_code}" == "422" ]]; then
    create_message=$(jq -r '.message // empty' <<<"${create_response}")
    if [[ "${create_message}" == *"Reference already exists"* ]]; then
      return 1  # Another actor already created it; never update it
    fi
  fi

  echo "ERROR: GitHub API returned HTTP ${create_http_code} creating ${owner}/${repo}/${dest_branch}: ${create_response}" >&2
  return 2
}

# Check if branch is protected
is_branch_protected() {
  local owner=$1
  local repo=$2
  local branch=$3
  local token

  if [[ ! -f "${GITHUB_TOKEN_FILE}" ]]; then
    return 1
  fi

  token=$(cat "${GITHUB_TOKEN_FILE}")
  if [[ -z "${token}" ]]; then
    return 1
  fi

  # Check branch protection via GitHub API
  local http_code
  http_code=$(curl -s -o /dev/null -w "%{http_code}" \
    -H "Authorization: token ${token}" \
    "https://api.github.com/repos/${owner}/${repo}/branches/${branch}/protection")

  if [[ "$http_code" == "200" ]]; then
    return 0  # Protected
  else
    return 1  # Not protected or doesn't exist
  fi
}

# Find highest semantic version in Tekton files
# Returns version number (e.g., "217", "50", "5-0") or "main" if only -main- files exist
get_highest_tekton_version() {
  local repo_dir=$1
  local product_prefix=$2  # "acm", "mce", or "globalhub"
  local branch_prefix=$3   # "release" or "backplane"

  if [[ ! -d "${repo_dir}/.tekton" ]]; then
    echo "0"
    return
  fi

  local highest_compact=""
  local highest_major=0
  local highest_minor=0
  local has_main_files=false

  # First pass: look for versioned files (acm-X, mce-X, globalhub-X-Y)
  for file in "${repo_dir}"/.tekton/*-${product_prefix}-*-*.yaml; do
    [[ -f "$file" ]] || continue

    # Extract compact version:
    # - "50" from "acm-50-" or "mce-50-"
    # - "5-0" from "globalhub-5-0-"
    local ver_compact=""
    if [[ "${product_prefix}" == "globalhub" ]]; then
      # Match globalhub-5-0- pattern (hyphenated version)
      if [[ $(basename "$file") =~ ${product_prefix}-([0-9]+-[0-9]+)- ]]; then
        ver_compact="${BASH_REMATCH[1]}"
      fi
    else
      # Match acm-50- or mce-50- pattern (compact version)
      if [[ $(basename "$file") =~ ${product_prefix}-([0-9]+)- ]]; then
        ver_compact="${BASH_REMATCH[1]}"
      fi
    fi

    if [[ -n "$ver_compact" ]]; then

      # Extract semantic version from file content (e.g., "2.17" from "release-2.17")
      local semantic_version=""
      semantic_version=$(grep -oE "${branch_prefix}-[0-9]+\.[0-9]+" "$file" 2>/dev/null | head -1 | cut -d'-' -f2)

      if [[ -n "$semantic_version" ]]; then
        local major="${semantic_version%%.*}"
        local minor="${semantic_version##*.}"

        # Compare semantic versions (major.minor)
        # e.g., 5.1 > 2.17 even though 51 < 217 numerically
        if [[ $major -gt $highest_major ]] || \
           [[ $major -eq $highest_major && $minor -gt $highest_minor ]]; then
          highest_major=$major
          highest_minor=$minor
          highest_compact=$ver_compact
        fi
      else
        # Fallback to comparison if can't extract semantic version
        if [[ "${product_prefix}" == "globalhub" ]]; then
          # For globalhub, convert hyphenated version to comparable number
          # 5-0 -> 50, 5-1 -> 51 for comparison
          local ver_num="${ver_compact//-/}"
          local highest_num="${highest_compact//-/}"
          highest_num="${highest_num:-0}"  # Default to 0 if empty
          if [[ $ver_num -gt $highest_num ]]; then
            highest_compact=$ver_compact
          fi
        else
          # Numeric comparison for acm/mce compact versions
          local curr_highest="${highest_compact:-0}"
          if [[ $ver_compact -gt $curr_highest ]]; then
            highest_compact=$ver_compact
          fi
        fi
      fi
    fi
  done

  # If versioned files found, return highest
  if [[ -n "$highest_compact" ]]; then
    echo "$highest_compact"
    return
  fi

  # No versioned files, check for -main- pattern
  for file in "${repo_dir}"/.tekton/*-main-*.yaml; do
    [[ -f "$file" ]] || continue
    has_main_files=true
    break
  done

  if [[ "$has_main_files" == "true" ]]; then
    echo "main"
  else
    echo "0"
  fi
}

# Create Tekton files for missing versions
create_tekton_files() {
  local owner=$1
  local repo=$2
  local product=$3  # "acm", "mce", or "globalhub"
  local branch_prefix=$4  # "release" or "backplane"
  local default_branch=$5
  local dest_versions=$6  # Space-separated list like "5.0 5.1"
  local log_file=$7

  local product_prefix="acm"
  if [[ "${product}" == "mce" ]]; then
    product_prefix="mce"
  elif [[ "${product}" == "globalhub" ]]; then
    product_prefix="globalhub"
  fi

  local ocm_dir
  ocm_dir=$(mktemp -d -t ocm-tekton-XXXXX)

  if [[ ! -f "${GITHUB_TOKEN_FILE}" ]]; then
    echo "ERROR: GITHUB_TOKEN_FILE not found: ${GITHUB_TOKEN_FILE}" >&2
    return 1
  fi

  local token
  token=$(cat "${GITHUB_TOKEN_FILE}")

  if [[ -z "${token}" ]]; then
    echo "ERROR: GITHUB_TOKEN_FILE is empty: ${GITHUB_TOKEN_FILE}" >&2
    return 1
  fi

  local repo_url="https://${GITHUB_USER}:${token}@github.com/${owner}/${repo}.git"

  # Test log file creation before redirecting
  if ! touch "${log_file}" 2>/dev/null; then
    echo "ERROR: Cannot create log file: ${log_file}" >&2
    return 1
  fi

  # Verify log file was created
  if [[ ! -f "${log_file}" ]]; then
    echo "ERROR: Log file does not exist after touch: ${log_file}" >&2
    return 1
  fi

  # Open log file early to capture all output
  exec 3>&1 4>&2
  exec 1>>"${log_file}" 2>&1 || {
    echo "ERROR: Failed to redirect to log file: ${log_file}" >&4
    exec 1>&3 2>&4
    exec 3>&- 4>&-
    return 1
  }

  echo "INFO Starting Tekton file creation for ${owner}/${repo}"
  echo "INFO default_branch=${default_branch}, dest_versions=${dest_versions}"
  echo "INFO log_file=${log_file}"

  (
    cd "$ocm_dir" || exit 1
    export HOME="$ocm_dir"

    log() {
      local ts
      ts=$(date --iso-8601=seconds)
      echo "$ts" "$@"
    }

    log "INFO Inside subshell"
    log "INFO Cloning ${default_branch} branch"
    if ! git clone -b "${default_branch}" "$repo_url" 2>&1; then
      log "ERROR Could not clone ${default_branch} branch"
      exit 1
    fi

    cd "$repo" || exit 1

    # NOTE: We intentionally do not short-circuit here even when every
    # requested version already exists on ${default_branch}. An earlier
    # version of this function returned immediately in that case (after
    # only tidying up an obsolete PR branch), which skipped the stale
    # Tekton file cleanup below entirely - so files <= LAST_RELEASE_VERSION
    # could persist indefinitely as long as no new destination version
    # needed to be created. The per-version loop further down already
    # no-ops correctly (via `continue`) for any version that already
    # exists, and the "no new files" handling after cleanup already closes
    # obsolete PRs/branches based on an actual diff against
    # ${default_branch}, so falling through here is both simpler and
    # strictly more correct than special-casing "all versions exist".

    # Create branch for PR
    local pr_branch="add-tekton-files-${dest_versions// /-}"

    # Check if PR branch already exists on remote BEFORE doing any file operations
    local branch_existed_on_remote=false
    log "INFO Checking if PR branch ${pr_branch} exists on remote"
    if git ls-remote --heads origin "${pr_branch}" | grep -q "${pr_branch}"; then
      branch_existed_on_remote=true
      log "INFO PR branch ${pr_branch} already exists on remote"
      log "INFO Resetting ${pr_branch} to ${default_branch} to avoid stale files"

      if ! git fetch origin "${pr_branch}" 2>&1; then
        log "ERROR Could not fetch ${pr_branch}"
        exit 1
      fi
      if ! git checkout "${pr_branch}" 2>&1; then
        log "ERROR Could not checkout ${pr_branch}"
        exit 1
      fi

      # Hard reset to default branch (removes stale files)
      log "INFO Hard reset ${pr_branch} to origin/${default_branch}"
      if ! git reset --hard "origin/${default_branch}" 2>&1; then
        log "ERROR Could not reset to origin/${default_branch}"
        exit 1
      fi

    else
      log "INFO Creating new PR branch ${pr_branch}"
      if ! git checkout -b "${pr_branch}" 2>&1; then
        log "ERROR Could not create branch ${pr_branch}"
        exit 1
      fi
    fi

    # Now that we're on the correct branch (either existing PR or new branch),
    # find highest existing version (returns "0" if no .tekton directory)
    local highest_version
    highest_version=$(get_highest_tekton_version "." "${product_prefix}" "${branch_prefix}")

    if [[ "$highest_version" == "0" ]] && [[ -n "${LAST_RELEASE_VERSION:-}" ]]; then
      # No Tekton files on current branch, try fallback to LAST_RELEASE_VERSION
      log "INFO No Tekton files on ${default_branch}, trying fallback to LAST_RELEASE_VERSION=${LAST_RELEASE_VERSION}"

      local last_release_branch="${branch_prefix}-${LAST_RELEASE_VERSION}"
      log "INFO Fetching template from ${last_release_branch}"

      if git fetch origin "${last_release_branch}" 2>&1; then
        log "INFO Checking out Tekton files from ${last_release_branch}"
        # Try to checkout .tekton directory from last release branch
        git checkout "origin/${last_release_branch}" -- .tekton/ 2>&1 || true

        # Recheck for templates
        highest_version=$(get_highest_tekton_version "." "${product_prefix}" "${branch_prefix}")

        if [[ "$highest_version" != "0" ]]; then
          log "INFO Found Tekton files from ${last_release_branch} (version ${highest_version})"
        else
          log "WARNING No Tekton files found on ${last_release_branch} either"
        fi
      else
        log "WARNING Could not fetch ${last_release_branch}"
      fi
    fi

    if [[ "$highest_version" == "0" ]]; then
      log "INFO No existing ${product_prefix}-* or -main- Tekton files found, skipping"
      exit 0
    fi

    log "INFO Highest existing version: ${highest_version}"

    # Determine if using -main- template or versioned template
    local using_main_template=false
    local template_file
    local source_version=""

    if [[ "$highest_version" == "main" ]]; then
      using_main_template=true
      template_file=$(compgen -G ".tekton/*-main-*.yaml" | head -1)
      log "INFO Using -main- files as template"
    else
      template_file=$(compgen -G ".tekton/*-${product_prefix}-${highest_version}-*.yaml" | head -1)
      log "INFO Using ${product_prefix}-${highest_version} files as template"

      # Extract source version from template file (e.g., "release-2.17" from file content)
      if [[ -f "$template_file" ]]; then
        # Extract version from patterns like "release-2.17" or "backplane-2.17"
        # Use || true to handle grep returning 1 when no match found (pipefail would kill script)
        source_version=$(grep -oE "${branch_prefix}-[0-9]+\.[0-9]+" "$template_file" | head -1 | cut -d'-' -f2 || true)
      fi

      if [[ -z "$source_version" ]]; then
        log "WARNING Could not extract source version from template, using calculated version"
        log "INFO [DEBUG] highest_version=${highest_version}"
        # Fallback: assume format like 217 = 2.17, 50 = 5.0
        if [[ $highest_version -ge 100 ]]; then
          log "INFO [DEBUG] Calculating from 3-digit version"
          local source_major
          local source_minor
          source_major=$((highest_version / 100))
          source_minor=$((highest_version % 100))
          log "INFO [DEBUG] source_major=${source_major}, source_minor=${source_minor}"
        else
          log "INFO [DEBUG] Calculating from 2-digit version"
          local source_major
          local source_minor
          source_major=$((highest_version / 10))
          source_minor=$((highest_version % 10))
          log "INFO [DEBUG] source_major=${source_major}, source_minor=${source_minor}"
        fi
        source_version="${source_major}.${source_minor}"
        log "INFO [DEBUG] Calculated source_version=${source_version}"
      fi

      log "INFO Source version: ${branch_prefix}-${source_version}"
    fi

    local files_created=false

    # For each destination version
    for dest_version in ${dest_versions}; do
      # Convert version: ACM/MCE: 5.0 -> 50, Global Hub: 5.0 -> 5-0
      local dest_ver_compact
      if [[ "${product}" == "globalhub" ]]; then
        dest_ver_compact="${dest_version//./-}"  # 5.0 -> 5-0
      else
        dest_ver_compact="${dest_version//./}"   # 5.0 -> 50
      fi

      # Check if files already exist
      if compgen -G ".tekton/*-${product_prefix}-${dest_ver_compact}-*.yaml" >/dev/null; then
        log "INFO ${product_prefix}-${dest_ver_compact} files already exist, skipping"
        continue
      fi

      local dest_branch="${branch_prefix}-${dest_version}"

      if [[ "$using_main_template" == "true" ]]; then
        log "INFO Creating ${product_prefix}-${dest_ver_compact} files from -main- template"

        # Copy and transform -main- template files
        for template_file in .tekton/*-main-*.yaml; do
          [[ -f "$template_file" ]] || continue

          # Replace -main- with -acm-50- (or -mce-50-)
          local new_file="${template_file//-main-/-${product_prefix}-${dest_ver_compact}-}"

          # Transform file content:
          # 1. Replace -main with -acm-50 (or -mce-50)
          # 2. Add release branch to target_branch expression
          #    target_branch == "main" -> target_branch == "main" || target_branch == "release-5.0"
          sed -e "s/-main/-${product_prefix}-${dest_ver_compact}/g" \
              -e "s/target_branch == \"main\"/target_branch == \"main\" || target_branch == \"${dest_branch}\"/g" \
              "$template_file" > "$new_file"

          git add "$new_file"
          files_created=true
          log "INFO Created $(basename "$new_file")"
        done
      else
        log "INFO Creating ${product_prefix}-${dest_ver_compact} files from ${product_prefix}-${highest_version}"

        # Copy and transform versioned template files
        for template_file in .tekton/*-${product_prefix}-${highest_version}-*.yaml; do
          [[ -f "$template_file" ]] || continue

          local new_file="${template_file//${product_prefix}-${highest_version}/${product_prefix}-${dest_ver_compact}}"

          # Replace version strings in file content
          sed -e "s/${product_prefix}-${highest_version}/${product_prefix}-${dest_ver_compact}/g" \
              -e "s/${branch_prefix}-${source_version}/${dest_branch}/g" \
              "$template_file" > "$new_file"

          git add "$new_file"
          files_created=true
          log "INFO Created $(basename "$new_file")"
        done
      fi
    done

    # Remove Tekton files at or below LAST_RELEASE_VERSION. The
    # LAST_RELEASE_VERSION templates were used to create the versions above;
    # anything older than the versions we are keeping/creating is stale, but
    # files newer than LAST_RELEASE_VERSION must be preserved.
    # On non-main default branches the destination/default version can be at
    # or older than LAST_RELEASE_VERSION; use the minimum destination version
    # as an exclusive boundary there instead of an inclusive
    # <= LAST_RELEASE_VERSION sweep that would delete the current files.
    local removed_stale=0
    local failed_cleanup=0
    local cleanup_threshold=""
    local dest_version
    for dest_version in ${dest_versions}; do
      if [[ -z "${cleanup_threshold}" ]]; then
        cleanup_threshold="${dest_version}"
      elif [[ "$(compare_versions "${dest_version}" "${cleanup_threshold}")" == "-1" ]]; then
        cleanup_threshold="${dest_version}"
      fi
    done

    local cleanup_version="${LAST_RELEASE_VERSION:-}"
    local cleanup_mode="inclusive"
    local cleanup_operator="<="
    if [[ -n "${cleanup_version}" ]] && [[ -n "${cleanup_threshold}" ]] \
      && [[ "$(compare_versions "${cleanup_threshold}" "${cleanup_version}")" != "1" ]]; then
      cleanup_version="${cleanup_threshold}"
      cleanup_mode="exclusive"
      cleanup_operator="<"
    fi

    if [[ -n "${cleanup_version}" ]]; then
      log "INFO Cleaning up Tekton files ${cleanup_operator} ${cleanup_version} (minimum destination version=${cleanup_threshold:-none})"
      local cleanup_result
      cleanup_result=$(cleanup_stale_tekton_files "${product_prefix}" "${branch_prefix}" "${cleanup_version}" "${cleanup_mode}")
      removed_stale="${cleanup_result%% *}"
      failed_cleanup="${cleanup_result##* }"
      log "INFO Removed ${removed_stale} stale Tekton file(s)"

      if [[ "${failed_cleanup}" -gt 0 ]]; then
        log "ERROR Failed to remove ${failed_cleanup} stale Tekton file(s) ${cleanup_operator} ${cleanup_version}, aborting"
        exit 1
      fi
    fi

    # Check if PR exists for branch (even if no new files)
    local pr_title
    pr_title="Add Tekton files for ${product_prefix} versions: ${dest_versions}"
    local pr_body
    pr_body="This PR adds Tekton pipeline files for the following versions:
$(for v in ${dest_versions}; do echo "- ${product_prefix}-${v//./}"; done)

Generated from existing ${product_prefix}-${highest_version} templates."
    if [[ "${removed_stale}" -gt 0 ]]; then
      pr_body="${pr_body}

Also removes ${removed_stale} stale Tekton file(s) ${cleanup_operator} ${cleanup_version}, which are no longer needed now that the versions above exist."
    fi

    local pr_exists=false
    local pr_num=""
    if command -v gh >/dev/null 2>&1; then
      export GH_TOKEN="${token}"

      log "INFO Checking if PR already exists for ${pr_branch}"
      pr_num=$(gh pr list --head "${pr_branch}" --json number --jq '.[0].number' 2>/dev/null || echo "")
      if [[ -n "${pr_num}" ]]; then
        pr_exists=true
        log "INFO PR already exists for ${pr_branch} (#${pr_num})"
      fi
    fi

    if [[ "$files_created" == "false" ]] && [[ "${removed_stale}" -eq 0 ]]; then
      log "INFO No new files to create and nothing stale to clean up"

      if [[ "$branch_existed_on_remote" == "true" ]] && command -v gh >/dev/null 2>&1; then
        # Check if branch differs from default branch. This covers both:
        # - a pre-existing PR branch that turned out to need no changes
        #   (e.g. all requested versions already existed on default_branch
        #   and there was nothing stale to remove), which should be closed
        #   and deleted rather than left open indefinitely
        # - a pre-existing PR branch with real, uncommitted-here changes
        #   from a previous run, which should get its PR (re)created
        log "INFO Checking if ${pr_branch} differs from ${default_branch}"
        if ! git fetch origin "${default_branch}" 2>&1; then
          log "WARNING Could not fetch ${default_branch}"
          exit 0
        fi

        if git diff --quiet "origin/${default_branch}" HEAD; then
          log "INFO Branch ${pr_branch} is identical to ${default_branch}, no PR needed"

          if [[ -n "${pr_num}" ]]; then
            log "INFO Closing obsolete PR #${pr_num}"
            if gh pr close "${pr_num}" --repo "${owner}/${repo}" \
              --comment "Closing - all Tekton files already merged to ${default_branch}" 2>&1; then
              log "INFO Closed PR #${pr_num}"
            else
              log "WARNING Failed to close PR #${pr_num}"
            fi
          fi

          log "INFO Deleting orphaned branch ${pr_branch}"
          if git push origin --delete "${pr_branch}" 2>&1; then
            log "INFO Successfully deleted ${pr_branch}"
          else
            log "WARNING Could not delete ${pr_branch}"
          fi
          exit 0
        fi

        if [[ "$pr_exists" == "false" ]]; then
          log "INFO Creating PR for existing branch with changes"

          if ! gh pr create \
            --title "${pr_title}" \
            --body "${pr_body}" \
            --base "${default_branch}" \
            --head "${pr_branch}" 2>&1; then
            log "WARNING PR creation failed"
          fi
        fi
      fi

      exit 0
    fi

    # Commit changes
    log "INFO Configuring git user"
    git config user.name "OpenShift CI Robot"
    git config user.email "noreply@openshift.io"

    local commit_message="Add Tekton files for versions: ${dest_versions}"
    if [[ "${removed_stale}" -gt 0 ]]; then
      commit_message="${commit_message}

Remove ${removed_stale} stale Tekton file(s) ${cleanup_operator} ${cleanup_version}"
    fi

    log "INFO Committing: ${commit_message}"
    git commit -s -m "${commit_message}" 2>&1

    # Push branch (use -u for new branch, --force-with-lease if we reset existing branch)
    log "INFO Pushing ${pr_branch} to origin"
    if [[ "$branch_existed_on_remote" == "true" ]]; then
      # Branch existed and we reset it, need force push
      if ! git push --force-with-lease origin "${pr_branch}" 2>&1; then
        log "ERROR Could not push ${pr_branch}"
        exit 1
      fi
    else
      # New branch, set upstream
      if ! git push -u origin "${pr_branch}" 2>&1; then
        log "ERROR Could not push ${pr_branch}"
        exit 1
      fi
    fi

    # Create PR if needed
    if command -v gh >/dev/null 2>&1; then
      if [[ "$pr_exists" == "false" ]]; then
        log "INFO Creating new PR"
        log "INFO PR title: ${pr_title}"
        log "INFO PR base: ${default_branch}"
        log "INFO PR head: ${pr_branch}"

        if ! gh pr create \
          --title "${pr_title}" \
          --body "${pr_body}" \
          --base "${default_branch}" \
          --head "${pr_branch}" 2>&1; then
          log "WARNING: PR creation failed, branch pushed but PR not created"
          exit 1
        fi
      else
        log "INFO Updated files pushed to existing PR"
      fi
    else
      log "WARNING: gh CLI not available, branch pushed but PR not created"
      log "INFO Create PR manually: https://github.com/${owner}/${repo}/compare/${default_branch}...${pr_branch}"
      exit 1
    fi

    log "INFO Tekton file creation complete"
  )

  local result=$?

  # Restore stdout/stderr
  exec 1>&3 2>&4
  exec 3>&- 4>&-

  # Cleanup temp dir
  rm -rf "$ocm_dir" 2>/dev/null || true

  return $result
}

# Fastforward function - performs git fast-forward for a single repo
fastforward_repo() {
  local owner=$1
  local repo=$2
  local source_branch=$3
  local dest_branch=$4
  local log_file=$5

  local ocm_dir
  ocm_dir=$(mktemp -d -t ocm-XXXXX)
  local token
  token=$(cat "${GITHUB_TOKEN_FILE}")
  local repo_url="https://${GITHUB_USER}:${token}@github.com/${owner}/${repo}.git"

  # Check if destination branch is protected (for logging only)
  if is_branch_protected "${owner}" "${repo}" "${dest_branch}"; then
    echo "INFO: ${owner}/${repo} ${dest_branch} is protected (will try direct push with bot bypass)"
  fi

  (
    cd "$ocm_dir" || exit 1
    export HOME="$ocm_dir"

    log() {
      local ts
      ts=$(date --iso-8601=seconds)
      echo "$ts" "$@"
    }

    log "INFO Cloning DESTINATION_BRANCH"
    if ! git clone -b "$dest_branch" "$repo_url" 2>&1; then
      log "INFO DESTINATION_BRANCH does not exist. Will create it"
      log "INFO Cloning SOURCE_BRANCH"
      if ! git clone -b "$source_branch" "$repo_url" 2>&1; then
        log "ERROR Could not clone SOURCE_BRANCH"
        log "      repo_url = https://github.com/${owner}/${repo}.git"
        exit 1
      fi

      log "INFO Changing into repo directory"
      cd "$repo" || exit 1

      log "INFO Checking out new DESTINATION_BRANCH"
      if ! git checkout -b "$dest_branch" 2>&1; then
        log "ERROR Could not checkout DESTINATION_BRANCH"
        exit 1
      fi

      # Push new branch to origin
      log "INFO Pushing DESTINATION_BRANCH to origin"
      if ! git push -u origin "$dest_branch" 2>&1; then
        log "ERROR Could not push to origin DESTINATION_BRANCH"
        exit 1
      fi

      log "INFO Fast forward complete"
      exit 0
    fi

    log "INFO Changing into repo directory"
    cd "$repo" || exit 1

    log "INFO Pulling from SOURCE_BRANCH into DESTINATION_BRANCH"
    if ! git pull --ff-only origin "$source_branch" 2>&1; then
      log "ERROR Could not pull from SOURCE_BRANCH"
      exit 1
    fi

    # Push to origin
    log "INFO Pushing to origin/DESTINATION_BRANCH"
    if ! git push 2>&1; then
      log "ERROR Could not push to DESTINATION_BRANCH"
      exit 1
    fi

    log "INFO Fast forward complete"
  ) >"${log_file}" 2>&1

  local result=$?

  # Cleanup temp dir
  rm -rf "$ocm_dir" 2>/dev/null || true

  return $result
}

# Install gh CLI for PR creation (only needed for Tekton file PRs and stale
# branch cleanup; skip when Tekton management is disabled)
if [[ "${SKIP_TEKTON:-false}" != "true" ]]; then
  install_gh_cli
else
  echo "INFO: SKIP_TEKTON=true — skipping gh CLI install (not needed without Tekton management)"
fi

echo "Fast-forward workflow inputs:
* REPO_MAP_PATH: ${REPO_MAP_PATH}
* DESTINATION_VERSIONS: ${DESTINATION_VERSIONS}
* LAST_RELEASE_VERSION: ${LAST_RELEASE_VERSION:-<not set>}
* SKIP_VERSIONS_PATH: ${SKIP_VERSIONS_PATH:-<not set>}
* EXTERNAL_REPO_ALLOWLIST: ${EXTERNAL_REPO_ALLOWLIST:-<empty>}
* SKIP_TEKTON: ${SKIP_TEKTON:-false}
* ARTIFACT_DIR: ${ARTIFACT_DIR:-<not set>}
"

if [[ -z "${ARTIFACT_DIR:-}" ]]; then
  echo "ERROR: ARTIFACT_DIR is not set"
  exit 1
fi

if [[ ! -d "${ARTIFACT_DIR}" ]]; then
  echo "ERROR: ARTIFACT_DIR '${ARTIFACT_DIR}' is not a directory"
  exit 1
fi

if [[ ! -w "${ARTIFACT_DIR}" ]]; then
  echo "ERROR: ARTIFACT_DIR '${ARTIFACT_DIR}' is not writable"
  exit 1
fi

# Test write to verify
if ! echo "test" > "${ARTIFACT_DIR}/.write-test" 2>/dev/null; then
  echo "ERROR: Cannot write to ARTIFACT_DIR '${ARTIFACT_DIR}'"
  exit 1
fi
rm -f "${ARTIFACT_DIR}/.write-test"

if [[ ! -f "${REPO_MAP_PATH}" ]]; then
  echo "ERROR: REPO_MAP_PATH '${REPO_MAP_PATH}' not found"
  exit 1
fi

if [[ -z "${DESTINATION_VERSIONS}" ]]; then
  echo "ERROR: DESTINATION_VERSIONS may not be empty"
  exit 1
fi

for version in ${DESTINATION_VERSIONS}; do
  if [[ ! "${version}" =~ ^[0-9]+\.[0-9]+$ ]]; then
    echo "ERROR: Version '$version' is not in X.Y format"
    exit 1
  fi
done

# Fail on any malformed entry before repository operations begin.
if ! load_external_repo_allowlist; then
  echo "ERROR: EXTERNAL_REPO_ALLOWLIST is invalid; fix the job configuration (see the step reference for the expected format)" >&2
  exit 1
fi

# Repos to completely skip (no fast-forward at all). Entries are exact,
# owner-qualified identifiers; same-named repositories in other
# organizations are not affected.
SKIPPED_REPOS=(
  "stolostron/acm-operator-bundle"
  "stolostron/mce-operator-bundle"
  "stolostron/cluster-proxy-addon"
  "stolostron/grafana-dashboard-loader"
  "stolostron/memcached"
)

# Per-repo version exclusions loaded from SKIP_VERSIONS_PATH (YAML file)
SKIPPED_REPO_VERSIONS=()

if [[ -n "${SKIP_VERSIONS_PATH:-}" ]]; then
  if [[ ! -f "${SKIP_VERSIONS_PATH}" ]]; then
    echo "ERROR: SKIP_VERSIONS_PATH set but file not found: ${SKIP_VERSIONS_PATH}"
    exit 1
  fi

  echo "INFO: Loading per-repo version exclusions from ${SKIP_VERSIONS_PATH}"
  yq_output=""
  if ! yq_output=$(yq '.skip_versions[] | .repo as $r | .versions[] | $r + ":" + .' "${SKIP_VERSIONS_PATH}"); then
    echo "ERROR: Failed to parse ${SKIP_VERSIONS_PATH}"
    exit 1
  fi

  while IFS= read -r entry; do
    [[ -n "$entry" ]] && SKIPPED_REPO_VERSIONS+=("$entry")
  done <<< "$yq_output"

  echo "INFO: Loaded ${#SKIPPED_REPO_VERSIONS[@]} repo:version exclusion(s)"
  for entry in "${SKIPPED_REPO_VERSIONS[@]+"${SKIPPED_REPO_VERSIONS[@]}"}"; do
    echo "  - ${entry}"
  done
fi

# 0 if $owner_repo is excluded for $version by SKIP_VERSIONS_PATH. Bare names
# match stolostron only; "owner/repo" entries match exactly.
is_repo_version_skipped() {
  local owner_repo=$1
  local version=$2
  if [[ ${#SKIPPED_REPO_VERSIONS[@]} -eq 0 ]]; then
    return 1
  fi
  local owner="${owner_repo%%/*}"
  local repo="${owner_repo#*/}"
  for entry in "${SKIPPED_REPO_VERSIONS[@]}"; do
    if [[ "${entry##*:}" == "${version}" ]]; then
      local repo_part="${entry%:*}"
      if [[ "${repo_part}" == */* ]]; then
        [[ "${repo_part}" == "${owner_repo}" ]] && return 0
      elif [[ "${owner}" == "stolostron" && "${repo_part}" == "${repo}" ]]; then
        return 0
      fi
    fi
  done
  return 1
}

# Returns 0 if version_a >= version_b (major.minor comparison)
is_version_gte() {
  local a_major="${1%%.*}"
  local a_minor="${1##*.}"
  local b_major="${2%%.*}"
  local b_minor="${2##*.}"
  if [[ $a_major -gt $b_major ]]; then
    return 0
  elif [[ $a_major -eq $b_major && $a_minor -ge $b_minor ]]; then
    return 0
  fi
  return 1
}

# Returns 0 (skip) if REPO_MAP_PATH marks the component at $repo_url as
# deprecated. Per the REPO_MAP_PATH schema, a deprecated component should be
# skipped regardless of whether removed_in_version is set — deprecated means
# it's not expected to be carried forward, so it's left for manual handling
# rather than being auto-fast-forwarded or having new Tekton files generated.
# Matches on the product bundle and documented .repository field (full URL),
# not .name, since a component's .name does not always match the last path
# segment of its .repository URL (e.g. "multicluster-operators-application"
# vs. repository ".../multicloud-operators-application").
is_repo_deprecated() {
  local repo_url=$1
  local product=$2

  local deprecated
  deprecated=$(yq '.components[] |
    select(.repository == "'"${repo_url}"'") |
    select(.bundle == "'"${product}-operator-bundle"'" or .name == "'"${product}-operator-bundle"'") |
    .deprecated' "${REPO_MAP_PATH}" 2>/dev/null | head -1)

  [[ "${deprecated}" == "true" ]]
}

# Prints a human-readable reason for skipping a deprecated component: the
# specific removed_in_version if the manifest records one, otherwise a
# generic message pointing at the manifest so it can be filled in.
deprecated_repo_skip_reason() {
  local repo_url=$1
  local product=$2

  local removed_in
  removed_in=$(yq '.components[] |
    select(.repository == "'"${repo_url}"'") |
    select(.bundle == "'"${product}-operator-bundle"'" or .name == "'"${product}-operator-bundle"'") |
    .removed_in_version' "${REPO_MAP_PATH}" 2>/dev/null | head -1)

  if [[ -n "${removed_in}" && "${removed_in}" != "null" ]]; then
    echo "removed in version ${removed_in}"
  else
    echo "deprecated component — specify removed_in_version in manifest or update manually"
  fi
}

# Returns 0 (skip) if REPO_MAP_PATH marks the component at $repo_url deprecated
# with a removed_in_version <= $version, meaning the repo no longer exists as
# of that release line and must not have Tekton files generated for it. E.g.
# maestro's default branch is backplane-5.1 but it is removed_in_version:
# "5.1" — the component no longer exists as of that version, so that branch
# should never have Tekton files generated on it (doing so falls back to
# stale LAST_RELEASE_VERSION templates and then fails cleanup since those
# fallback files can't be removed).
is_repo_removed_as_of_version() {
  local repo_url=$1
  local product=$2
  local version=$3

  local removed_in
  removed_in=$(yq '.components[] |
    select(.repository == "'"${repo_url}"'") |
    select(.bundle == "'"${product}-operator-bundle"'" or .name == "'"${product}-operator-bundle"'") |
    select(.deprecated == true) |
    .removed_in_version' "${REPO_MAP_PATH}" 2>/dev/null | head -1)

  if [[ -z "${removed_in}" || "${removed_in}" == "null" ]]; then
    return 1
  fi

  is_version_gte "${version}" "${removed_in}"
}

# Repos with a non-main default branch (e.g., release-5.0) are not "excluded"
# from processing — they simply don't fast-forward from main like normal repos
# do. They are auto-detected based on their default branch and processed
# separately below to fast-forward from their own default branch to the other
# release branches instead.

for product in mce acm globalhub; do
  # Print section header
  echo ""
  if [[ "${product}" == "mce" ]]; then
    echo "=== Processing MCE repos (main → backplane-*) ==="
  elif [[ "${product}" == "globalhub" ]]; then
    echo "=== Processing Global Hub repos (main → release-*) ==="
  else
    echo "=== Processing ACM repos (main → release-*) ==="
  fi
  echo ""

  if ! component_repos=$(get_component_repos "${product}"); then
    echo "ERROR: Failed to select component repositories for product '${product}' from ${REPO_MAP_PATH}" >&2
    exit 1
  fi
  for repo in ${component_repos}; do
    owner_repo=${repo#https://github.com/}
    owner=${owner_repo%/*}
    repo=${owner_repo#*/}

    # Blank line before each component's analysis so per-repo output blocks
    # are visually separated in the build log.
    echo ""

    # Check if repo should be completely skipped
    skip=false
    for skipped in "${SKIPPED_REPOS[@]}"; do
      if [[ "${owner_repo}" == "${skipped}" ]]; then
        skip=true
        break
      fi
    done

    if [[ "${skip}" == "true" ]]; then
      case "${owner_repo}" in
        stolostron/acm-operator-bundle|stolostron/mce-operator-bundle)
          echo "INFO: Skipping ${owner_repo} (bundle repo - no fast-forward needed)"
          ;;
        stolostron/cluster-proxy-addon)
          echo "INFO: Skipping ${owner_repo} (deprecated MCE 2.11)"
          ;;
        stolostron/grafana-dashboard-loader)
          echo "INFO: Skipping ${owner_repo} (deprecated, moved to multicluster-observability-operator)"
          ;;
        stolostron/memcached)
          echo "INFO: Skipping ${owner_repo} (deprecated, not in current manifest)"
          ;;
        *)
          echo "INFO: Skipping ${owner_repo}"
          ;;
      esac
      continue
    fi

    echo "INFO: Handling ${owner_repo}"
    TOTAL_REPOS=$((TOTAL_REPOS + 1))

    # Check if we have push access to repo
    if ! can_push_to_repo "${owner}" "${repo}"; then
      SKIPPED_NO_ACCESS+=("${owner_repo}")
      echo "INFO: Skipping ${owner_repo} (no write access - likely fork/external repo)"
      continue
    fi

    PROCESSED_REPOS=$((PROCESSED_REPOS + 1))

    # Get default branch to determine routing
    default_branch=$(get_default_branch "${owner}" "${repo}" 2>&1)
    status=$?
    if [[ $status -eq 2 ]]; then
      echo "INFO: Skipping ${owner_repo} (archived repo)"
      continue
    elif [[ $status -ne 0 ]]; then
      echo "WARNING: Could not determine default branch for ${owner_repo}, skipping"
      continue
    fi

    echo "INFO: Default branch for ${owner_repo} is ${default_branch}"

    branch_prefix="release"
    if [[ ${product} == "mce" ]]; then
      branch_prefix="backplane"
    elif [[ ${product} == "globalhub" ]]; then
      branch_prefix="release"
    fi

    # Route based on default branch
    # Normal repos: default = main/master → fast-forward main to release-X.Y
    # Non-main default branch repos: default = release-X.Y → fast-forward default to other release-X.Y
    if [[ "${default_branch}" == "main" ]] || [[ "${default_branch}" == "master" ]]; then
      # NORMAL REPO HANDLING: default branch is main/master
      echo "INFO: Using normal fast-forward (${default_branch} → release branches)"

      # Build filtered version list for this repo (excluding per-repo version
      # skips, and all destination versions if the repo is deprecated — a
      # deprecated component is not fast-forwarded to future release lines)
      REPO_DEST_VERSIONS=""
      if is_repo_deprecated "https://github.com/${owner_repo}" "${product}"; then
        echo "INFO: Skipping fast-forward for ${owner_repo} (deprecated — not fast-forwarded)"
      else
        for version in ${DESTINATION_VERSIONS}; do
          if is_repo_version_skipped "${owner_repo}" "${version}"; then
            echo "INFO: Skipping ${owner_repo} ${default_branch} → ${branch_prefix}-${version} (per-repo version exclusion)"
            continue
          fi
          REPO_DEST_VERSIONS="${REPO_DEST_VERSIONS} ${version}"
        done
      fi
      REPO_DEST_VERSIONS="${REPO_DEST_VERSIONS# }"

      for version in ${REPO_DEST_VERSIONS}; do
        branch="${branch_prefix}-${version}"
        echo "INFO: Fast-forwarding ${owner_repo} ${default_branch} → ${branch}"
        log_file="${ARTIFACT_DIR}/fastforward-${owner_repo//\//-}-${branch}.log"

        TOTAL_FASTFORWARDS=$((TOTAL_FASTFORWARDS + 1))

        # Call fastforward_repo and capture status
        # Explicitly handle to prevent any exit propagation
        if fastforward_repo "${owner}" "${repo}" "${default_branch}" "${branch}" "${log_file}"; then
          status=0
        else
          status=$?
        fi

        if [[ $status -ne 0 ]]; then
          exit_code=$((exit_code | status))
          FAILED_FASTFORWARDS+=("${owner_repo} ${default_branch} → ${branch}")
          echo "ERROR: Failed to fast-forward ${owner_repo} ${default_branch} → ${branch}"
          if [[ -f "${log_file}" ]]; then
            echo "  Last 10 lines of log:"
            tail -10 "${log_file}" | sed 's/^/    /'
          else
            echo "  ERROR: Log file not found: ${log_file}"
          fi
        else
          SUCCESSFUL_FASTFORWARDS=$((SUCCESSFUL_FASTFORWARDS + 1))
          echo "SUCCESS: Fast-forwarded ${owner_repo} ${default_branch} → ${branch}"
        fi
      done

      if [[ "${SKIP_TEKTON:-false}" == "true" ]]; then
        echo "INFO: Skipping Tekton file creation for ${owner_repo} (SKIP_TEKTON=true)"
      else
        if [[ -z "${REPO_DEST_VERSIONS}" ]]; then
          echo "INFO: All versions skipped for ${owner_repo}, skipping Tekton file creation"
          continue
        fi

        # After fast-forward, create Tekton files for non-skipped versions
        echo "INFO: Creating Tekton files for ${owner_repo}"
        tekton_log_file="${ARTIFACT_DIR}/tekton-${owner_repo//\//-}.log"

        TOTAL_TEKTON=$((TOTAL_TEKTON + 1))

        if create_tekton_files "${owner}" "${repo}" "${product}" "${branch_prefix}" "${default_branch}" "${REPO_DEST_VERSIONS}" "${tekton_log_file}"; then
          status=0
        else
          status=$?
        fi

        if [[ $status -ne 0 ]]; then
          exit_code=$((exit_code | status))
          FAILED_TEKTON+=("${owner_repo} (${default_branch} branch)")
          echo "ERROR: Failed to create Tekton files for ${owner_repo}"
          if [[ -f "${tekton_log_file}" ]]; then
            echo "  Last 10 lines of log:"
            tail -10 "${tekton_log_file}" | sed 's/^/    /'
          else
            echo "  ERROR: Log file not found: ${tekton_log_file}"
          fi
        else
          SUCCESSFUL_TEKTON=$((SUCCESSFUL_TEKTON + 1))
          echo "SUCCESS: Created Tekton files for ${owner_repo}"
        fi
      fi

    else
      # NON-MAIN DEFAULT BRANCH HANDLING: default branch is NOT main/master (e.g., release-5.0)
      echo "INFO: Using non-main default branch logic (${default_branch} → other release branches)"

      # Use natural branch prefix for product (release for ACM, backplane for MCE)
      # Exception: cluster-permission in ACM uses backplane (deprecated, moved to MCE)
      repo_branch_prefix="${branch_prefix}"
      if [[ "${owner_repo}" == "stolostron/cluster-permission" && "${product}" == "acm" ]]; then
        echo "INFO: cluster-permission deprecated in ACM, using backplane-* branches"
        repo_branch_prefix="backplane"
      fi

      # Extract version from default branch name
      default_version=$(extract_version_from_branch "${default_branch}")
      if [[ -z "$default_version" ]]; then
        echo "WARNING: Could not extract version from ${default_branch}, skipping ${owner_repo}"
        continue
      fi

      echo "INFO: Default branch version: ${default_version}"

      # Skip entirely if this component is already removed as of its own
      # default branch version — the branch should never have been created
      # and must not have Tekton files generated on it.
      if is_repo_removed_as_of_version "https://github.com/${owner_repo}" "${product}" "${default_version}"; then
        echo "INFO: Skipping ${owner_repo} ($(deprecated_repo_skip_reason "https://github.com/${owner_repo}" "${product}"))"
        continue
      fi

      if [[ "${SKIP_TEKTON:-false}" == "true" ]]; then
        echo "INFO: Skipping Tekton file creation for ${owner_repo} on ${default_branch} (SKIP_TEKTON=true)"
      else
        # Create Tekton files ONLY on default branch for default version ONLY
        echo "INFO: Creating Tekton files for ${owner_repo} on ${default_branch} (version ${default_version})"
        tekton_log_file="${ARTIFACT_DIR}/tekton-${owner_repo//\//-}-${default_branch}.log"

        TOTAL_TEKTON=$((TOTAL_TEKTON + 1))

        if create_tekton_files "${owner}" "${repo}" "${product}" "${repo_branch_prefix}" "${default_branch}" "${default_version}" "${tekton_log_file}"; then
          status=0
        else
          status=$?
        fi

        if [[ $status -ne 0 ]]; then
          exit_code=$((exit_code | status))
          FAILED_TEKTON+=("${owner_repo} (${default_branch}, version ${default_version})")
          echo "ERROR: Failed to create Tekton files for ${owner_repo}"
          if [[ -f "${tekton_log_file}" ]]; then
            echo "  Last 10 lines of log:"
            tail -10 "${tekton_log_file}" | sed 's/^/    /'
          else
            echo "  ERROR: Log file not found: ${tekton_log_file}"
          fi
        else
          SUCCESSFUL_TEKTON=$((SUCCESSFUL_TEKTON + 1))
          echo "SUCCESS: Created Tekton files for ${owner_repo} on ${default_branch}"
        fi

        # Special case: kube-rbac-proxy needs BOTH ACM and MCE Tekton files on same branch
        if [[ "${owner_repo}" == "stolostron/kube-rbac-proxy" ]]; then
          # Determine alternate product and prefix
          alternate_product="mce"
          alternate_prefix="backplane"
          if [[ "${product}" == "mce" ]]; then
            alternate_product="acm"
            alternate_prefix="release"
          fi

          echo "INFO: kube-rbac-proxy - also creating ${alternate_product} Tekton files on ${default_branch}"
          tekton_log_file_alt="${ARTIFACT_DIR}/tekton-${owner_repo//\//-}-${default_branch}-alt.log"

          TOTAL_TEKTON=$((TOTAL_TEKTON + 1))

          if create_tekton_files "${owner}" "${repo}" "${alternate_product}" "${alternate_prefix}" "${default_branch}" "${default_version}" "${tekton_log_file_alt}"; then
            status=0
          else
            status=$?
          fi

          if [[ $status -ne 0 ]]; then
            exit_code=$((exit_code | status))
            FAILED_TEKTON+=("${owner_repo} (${default_branch}, ${alternate_product}, version ${default_version})")
            echo "ERROR: Failed to create ${alternate_product} Tekton files for ${owner_repo}"
            if [[ -f "${tekton_log_file_alt}" ]]; then
              echo "  Last 10 lines of log:"
              tail -10 "${tekton_log_file_alt}" | sed 's/^/    /'
            else
              echo "  ERROR: Log file not found: ${tekton_log_file_alt}"
            fi
          else
            SUCCESSFUL_TEKTON=$((SUCCESSFUL_TEKTON + 1))
            echo "SUCCESS: Created ${alternate_product} Tekton files for ${owner_repo} on ${default_branch}"
          fi
        fi
      fi

      # Fast-forward to destination branches and transform Tekton files.
      # Deprecated components still get Tekton files on their own default
      # branch (above), but are not fast-forwarded to future release lines.
      if is_repo_deprecated "https://github.com/${owner_repo}" "${product}"; then
        echo "INFO: Skipping fast-forward for ${owner_repo} (deprecated — not fast-forwarded)"
        continue
      fi

      for version in ${DESTINATION_VERSIONS}; do
        # Check per-repo version exclusion
        if is_repo_version_skipped "${owner_repo}" "${version}"; then
          echo "INFO: Skipping ${owner_repo} → ${repo_branch_prefix}-${version} (per-repo version exclusion)"
          continue
        fi

        dest_branch="${repo_branch_prefix}-${version}"

        # Skip if dest_branch same as default_branch
        if [[ "${dest_branch}" == "${default_branch}" ]]; then
          echo "INFO: Skipping ${dest_branch} (same as default branch)"
          continue
        fi

        # Skip destination versions older than default — can't fast-forward backwards
        if ! is_version_gte "${version}" "${default_version}"; then
          echo "INFO: Skipping ${owner_repo} → ${dest_branch} (${version} is older than default ${default_version})"
          continue
        fi

        if [[ "${SKIP_TEKTON:-false}" == "true" ]]; then
          # ART mode: atomically create a missing destination branch from the
          # current default branch. Existing branches are never fast-forwarded,
          # even if another actor creates one concurrently.
          echo "INFO: Creating branch ${dest_branch} for ${owner_repo} from ${default_branch} if missing"
          TOTAL_FASTFORWARDS=$((TOTAL_FASTFORWARDS + 1))

          if create_branch_if_missing "${owner}" "${repo}" "${default_branch}" "${dest_branch}"; then
            status=0
          else
            status=$?
          fi

          if [[ ${status} -eq 0 ]]; then
            SUCCESSFUL_FASTFORWARDS=$((SUCCESSFUL_FASTFORWARDS + 1))
            echo "SUCCESS: Created branch ${dest_branch} for ${owner_repo}"
          elif [[ ${status} -eq 1 ]]; then
            SUCCESSFUL_FASTFORWARDS=$((SUCCESSFUL_FASTFORWARDS + 1))
            echo "INFO: Branch ${dest_branch} already exists for ${owner_repo}, skipping (SKIP_TEKTON=true, no fast-forward for non-main repos)"
          else
            FAILED_FASTFORWARDS+=("${owner_repo} ${default_branch} → ${dest_branch} (branch creation)")
            echo "ERROR: Failed to create branch ${dest_branch} for ${owner_repo}"
            exit_code=$((exit_code | 1))
          fi
          continue
        fi

        # Legacy mode: fast-forward from default branch (creates branch if doesn't exist)
        echo "INFO: Fast-forwarding ${default_branch} → ${dest_branch} for ${owner_repo}"
        branch_log="${ARTIFACT_DIR}/fastforward-${owner_repo//\//-}-${dest_branch}.log"

        TOTAL_FASTFORWARDS=$((TOTAL_FASTFORWARDS + 1))

        if fastforward_repo "${owner}" "${repo}" "${default_branch}" "${dest_branch}" "${branch_log}"; then
          status=0
        else
          status=$?
        fi

        if [[ $status -ne 0 ]]; then
          FAILED_FASTFORWARDS+=("${owner_repo} ${default_branch} → ${dest_branch}")
          echo "ERROR: Failed to fast-forward ${owner_repo} ${default_branch} → ${dest_branch}"
          if [[ -f "${branch_log}" ]]; then
            echo "  Last 10 lines of log:"
            tail -10 "${branch_log}" | sed 's/^/    /'
          fi
          continue
        fi

        SUCCESSFUL_FASTFORWARDS=$((SUCCESSFUL_FASTFORWARDS + 1))
        echo "SUCCESS: Fast-forwarded ${owner_repo} ${default_branch} → ${dest_branch}"

        if [[ "${SKIP_TEKTON:-false}" != "true" ]]; then
          # Transform Tekton files from default_version to version
          echo "INFO: Transforming Tekton files ${default_version} → ${version} on ${dest_branch}"
          transform_log="${ARTIFACT_DIR}/transform-${owner_repo//\//-}-${dest_branch}.log"

          TOTAL_TEKTON=$((TOTAL_TEKTON + 1))

          if transform_tekton_files "${owner}" "${repo}" "${product}" "${repo_branch_prefix}" "${dest_branch}" "${default_version}" "${version}" "${transform_log}" "${LAST_RELEASE_VERSION:-}"; then
            status=0
          else
            status=$?
          fi

          if [[ $status -ne 0 ]]; then
            exit_code=$((exit_code | status))
            FAILED_TEKTON+=("${owner_repo} (transform ${default_version} → ${version} on ${dest_branch})")
            echo "ERROR: Failed to transform Tekton files for ${owner_repo}"
            if [[ -f "${transform_log}" ]]; then
              echo "  Last 10 lines of log:"
              tail -10 "${transform_log}" | sed 's/^/    /'
            else
              echo "  ERROR: Log file not found: ${transform_log}"
            fi
          else
            SUCCESSFUL_TEKTON=$((SUCCESSFUL_TEKTON + 1))
            echo "SUCCESS: Transformed Tekton files for ${owner_repo} on ${dest_branch}"
          fi

          # Special case: kube-rbac-proxy also transform alternate product files
          if [[ "${owner_repo}" == "stolostron/kube-rbac-proxy" ]]; then
            # Determine alternate product and prefix
            alternate_product="mce"
            alternate_prefix="backplane"
            if [[ "${product}" == "mce" ]]; then
              alternate_product="acm"
              alternate_prefix="release"
            fi

            echo "INFO: kube-rbac-proxy - transforming ${alternate_product} files ${default_version} → ${version} on ${dest_branch}"
            transform_log_alt="${ARTIFACT_DIR}/transform-${owner_repo//\//-}-${dest_branch}-alt.log"

            TOTAL_TEKTON=$((TOTAL_TEKTON + 1))

            if transform_tekton_files "${owner}" "${repo}" "${alternate_product}" "${alternate_prefix}" "${dest_branch}" "${default_version}" "${version}" "${transform_log_alt}" "${LAST_RELEASE_VERSION:-}"; then
              status=0
            else
              status=$?
            fi

            if [[ $status -ne 0 ]]; then
              exit_code=$((exit_code | status))
              FAILED_TEKTON+=("${owner_repo} (transform ${alternate_product} ${default_version} → ${version} on ${dest_branch})")
              echo "ERROR: Failed to transform ${alternate_product} Tekton files for ${owner_repo}"
              if [[ -f "${transform_log_alt}" ]]; then
                echo "  Last 10 lines of log:"
                tail -10 "${transform_log_alt}" | sed 's/^/    /'
              else
                echo "  ERROR: Log file not found: ${transform_log_alt}"
              fi
            else
              SUCCESSFUL_TEKTON=$((SUCCESSFUL_TEKTON + 1))
              echo "SUCCESS: Transformed ${alternate_product} Tekton files for ${owner_repo} on ${dest_branch}"
            fi
          fi
        fi
      done
    fi
  done
done

TOTAL_CLEANED=0

# Cleanup stale ff-* branches from old PR fallback code
# Only needed when Tekton management is active (branches were created for
# Tekton file PRs); skip entirely when SKIP_TEKTON=true.
if [[ "${SKIP_TEKTON:-false}" == "true" ]]; then
  echo ""
  echo "INFO: Skipping stale ff-* branch cleanup (SKIP_TEKTON=true)"
  echo ""
else
echo ""
echo "=== Cleaning up stale ff-* branches ==="
echo ""

# File used to record successfully deleted branches for the summary report.
# A side-channel file (rather than appending to CLEANED_BRANCHES directly) is
# required because each repo's cleanup below runs in an isolated subshell;
# variables set inside a subshell are never visible to the parent shell.
CLEANUP_RESULTS_FILE="${ARTIFACT_DIR}/.cleanup-results"
: >"${CLEANUP_RESULTS_FILE}"

# Get unique repos we processed
declare -A PROCESSED_REPO_MAP
for product in mce acm globalhub; do
  if ! component_repos=$(get_component_repos "${product}"); then
    echo "ERROR: Failed to select component repositories for product '${product}' from ${REPO_MAP_PATH}" >&2
    exit 1
  fi

  for repo in ${component_repos}; do
    owner_repo=${repo#https://github.com/}
    owner=${owner_repo%/*}
    repo_name=${owner_repo#*/}

    skip_repo=false
    for skipped in "${SKIPPED_REPOS[@]}"; do
      if [[ "${owner_repo}" == "${skipped}" ]]; then
        skip_repo=true
        break
      fi
    done

    if [[ "${skip_repo}" == "true" ]]; then
      continue
    fi

    # Check if we have access
    if ! can_push_to_repo "${owner}" "${repo_name}"; then
      continue
    fi

    PROCESSED_REPO_MAP["${owner}/${repo_name}"]=1
  done
done

# Export GitHub token for gh CLI
if [[ -f "${GITHUB_TOKEN_FILE}" ]]; then
  token=$(cat "${GITHUB_TOKEN_FILE}")
  export GH_TOKEN="${token}"
fi

# Clean up stale ff-* branches for a single repo. Called inside a subshell by
# the loop below so that any hard failure here (a transient gh crash, an
# unexpected signal, etc.) is contained to that subshell and can never abort
# the remaining repos or fail the overall job. This phase only removes
# leftover branches from the old PR-based fast-forward flow; it is purely
# janitorial and must never gate job success.
cleanup_stale_branches_for_repo() {
  local owner=$1
  local repo=$2
  local owner_repo="${owner}/${repo}"

  echo "INFO: Checking ${owner_repo} for stale ff-* branches"

  if ! command -v gh >/dev/null 2>&1; then
    echo "WARNING: gh CLI not available, skipping cleanup for ${owner_repo}"
    return 0
  fi

  # List only refs whose name starts with "ff-" via the matching-refs
  # endpoint, instead of paginating every branch in the repo via
  # `branches --paginate` (which buffers the full branch list for every repo
  # in memory - unnecessary here, since we only ever care about a handful of
  # leftover ff-* branches, and this was previously the first
  # `gh api --paginate` call in the whole workflow to fetch an unbounded,
  # unfiltered list). Bound the call with a timeout so a hung or misbehaving
  # gh invocation can't stall this phase indefinitely.
  local gh_timeout_cmd=()
  if command -v timeout >/dev/null 2>&1; then
    gh_timeout_cmd=(timeout 60s)
  fi

  local stale_branches gh_status
  stale_branches=$("${gh_timeout_cmd[@]}" gh api "repos/${owner_repo}/git/matching-refs/heads/ff-" --paginate \
    --jq '.[].ref | sub("^refs/heads/"; "") | select(test("^ff-(release|backplane)-"))' 2>&1)
  gh_status=$?

  if [[ ${gh_status} -ne 0 ]]; then
    echo "WARNING: Failed to list ff-* branches for ${owner_repo}: ${stale_branches}"
    return 0
  fi

  if [[ -z "${stale_branches}" ]]; then
    return 0
  fi

  local branch pr_number
  while IFS= read -r branch; do
    [[ -z "${branch}" ]] && continue

    # Check if branch has open PR
    pr_number=$(gh pr list --repo "${owner_repo}" --head "${branch}" --json number --jq '.[0].number' 2>/dev/null || echo "")

    if [[ -n "${pr_number}" ]]; then
      # Close the PR first
      echo "INFO: Closing obsolete PR #${pr_number} for ${branch} in ${owner_repo}"
      gh pr close "${pr_number}" --repo "${owner_repo}" \
        --comment "Closing obsolete PR. Fast-forward workflow now pushes directly to release branches instead of creating PRs. This branch and PR are no longer needed." \
        2>/dev/null || echo "WARNING: Failed to close PR #${pr_number}"
    fi

    # Delete the branch
    echo "INFO: Deleting stale branch ${branch} from ${owner_repo}"
    if gh api -X DELETE "repos/${owner_repo}/git/refs/heads/${branch}" 2>/dev/null; then
      echo "${owner_repo}:${branch}" >>"${CLEANUP_RESULTS_FILE}"
    else
      echo "WARNING: Failed to delete ${branch} from ${owner_repo}"
    fi
  done <<< "${stale_branches}"

  return 0
}

# For each processed repo, clean up stale ff-* branches. Each repo's cleanup
# runs in its own subshell: if it dies unexpectedly (signal, gh crash, etc.)
# only that subshell is affected, `$?` reports what happened, and the loop
# moves on to the next repo instead of aborting the whole phase (and, in
# turn, the job).
for owner_repo in "${!PROCESSED_REPO_MAP[@]}"; do
  owner=${owner_repo%/*}
  repo=${owner_repo#*/}

  if (cleanup_stale_branches_for_repo "${owner}" "${repo}"); then
    :
  else
    cleanup_status=$?
    echo "WARNING: Cleanup for ${owner_repo} exited unexpectedly (status ${cleanup_status}), continuing with remaining repos"
  fi
done

if [[ -s "${CLEANUP_RESULTS_FILE}" ]]; then
  while IFS= read -r cleaned; do
    [[ -z "${cleaned}" ]] && continue
    CLEANED_BRANCHES+=("${cleaned}")
    TOTAL_CLEANED=$((TOTAL_CLEANED + 1))
  done <"${CLEANUP_RESULTS_FILE}"
fi
rm -f "${CLEANUP_RESULTS_FILE}"

if [[ ${TOTAL_CLEANED} -gt 0 ]]; then
  echo "INFO: Cleaned ${TOTAL_CLEANED} stale branches"
fi

fi  # end SKIP_TEKTON guard for stale branch cleanup

echo ""
echo "================================================================="
echo "                    FAST-FORWARD WORKFLOW SUMMARY"
echo "================================================================="
echo ""

# Repository summary
echo "Repositories:"
echo "  Total:        ${TOTAL_REPOS}"
echo "  Processed:    ${PROCESSED_REPOS}"
echo "  Skipped:      ${#SKIPPED_NO_ACCESS[@]}"
echo ""

# Fast-forward summary
echo "Fast-Forward Operations:"
echo "  Total:      ${TOTAL_FASTFORWARDS}"
echo "  Successful: ${SUCCESSFUL_FASTFORWARDS}"
echo "  Failed:     $((TOTAL_FASTFORWARDS - SUCCESSFUL_FASTFORWARDS))"
echo ""

# Tekton summary
echo "Tekton File Creation:"
if [[ "${SKIP_TEKTON:-false}" == "true" ]]; then
  echo "  Skipped (SKIP_TEKTON=true, builds handled by ART)"
else
  echo "  Total:      ${TOTAL_TEKTON}"
  echo "  Successful: ${SUCCESSFUL_TEKTON}"
  echo "  Failed:     $((TOTAL_TEKTON - SUCCESSFUL_TEKTON))"
fi
echo ""

# Cleanup summary
echo "Branch Cleanup:"
echo "  Stale ff-* branches deleted: ${TOTAL_CLEANED}"
echo ""

# List skipped repos
if [[ ${#SKIPPED_NO_ACCESS[@]} -gt 0 ]]; then
  echo "Skipped Repositories (No Write Access):"
  for repo in "${SKIPPED_NO_ACCESS[@]+"${SKIPPED_NO_ACCESS[@]}"}"; do
    echo "  - ${repo}"
  done
  echo ""

  # A repo skipped for lack of write access is an unexpected access problem
  # (revoked token, org membership change, repo transferred/deleted, etc.),
  # not an intentional exclusion (those are handled separately via
  # SKIPPED_REPOS / SKIP_VERSIONS_PATH and never reach SKIPPED_NO_ACCESS).
  # Mark the job as failed so Prow reports failure/error and the Slack
  # alert configured in _prowconfig.yaml fires, instead of this condition
  # silently persisting across every 2h run.
  echo "WARNING: ${#SKIPPED_NO_ACCESS[@]} repo(s) skipped due to no write access; marking job as failed for alerting"
  exit_code=$((exit_code | 1))
fi

# List failures if any
if [[ ${#FAILED_FASTFORWARDS[@]} -gt 0 ]]; then
  echo "Failed Fast-Forward Operations:"
  for failure in "${FAILED_FASTFORWARDS[@]+"${FAILED_FASTFORWARDS[@]}"}"; do
    echo "  - ${failure}"
  done
  echo ""
fi

if [[ ${#FAILED_TEKTON[@]} -gt 0 ]]; then
  echo "Failed Tekton File Creations:"
  for failure in "${FAILED_TEKTON[@]+"${FAILED_TEKTON[@]}"}"; do
    echo "  - ${failure}"
  done
  echo ""
fi

# List cleaned branches
if [[ ${#CLEANED_BRANCHES[@]} -gt 0 ]]; then
  echo "Cleaned Stale Branches:"
  for cleaned in "${CLEANED_BRANCHES[@]+"${CLEANED_BRANCHES[@]}"}"; do
    echo "  - ${cleaned}"
  done
  echo ""
fi

if [[ ${exit_code} -eq 0 ]]; then
  echo "================================================================="
  echo "                     ALL OPERATIONS SUCCESSFUL"
  echo "================================================================="
else
  echo "================================================================="
  echo "            WORKFLOW COMPLETED WITH FAILURES (exit ${exit_code})"
  echo "================================================================="
  echo ""
  echo "Check logs in ${ARTIFACT_DIR}/ for details"
fi

echo ""

exit ${exit_code}
