#!/bin/bash
set -o errexit -o nounset -o pipefail

CONFIG_DIRS=(
  ci-operator/config/redhat-developer/rhdh
  ci-operator/config/redhat-developer/rhdh-plugin-export-overlays
)
LIFECYCLE=/tmp/lifecycle.ts
LIFECYCLE_API_URL="https://access.redhat.com/product-life-cycles/api/v1/products?name=Red%20Hat%20Developer%20Hub"
export LIFECYCLE_API_URL
RELEASE_REPO=/tmp/release

curl -fsSL --retry 3 -o "${LIFECYCLE}" \
  https://raw.githubusercontent.com/redhat-developer/rhdh/main/scripts/lifecycle.ts

# Without a command the helper exits 2. A Node too old to run .ts exits 1,
# which is-eol would read as "not EOL".
status=0
node "${LIFECYCLE}" >/dev/null 2>&1 || status=$?
if [[ "${status}" -ne 2 ]]; then
  echo "lifecycle.ts did not run on $(node --version) (exit ${status})" >&2
  exit 1
fi

# is-eol answers "not EOL" when the API is down, which would pass silently.
curl -fsSL --retry 3 "${LIFECYCLE_API_URL}" | jq -e '.data[0].versions | length > 0' >/dev/null

# Trees only, no blobs: a few MB, and no GitHub API rate limit.
git clone --quiet --depth 1 --filter=tree:0 --no-checkout \
  https://github.com/openshift/release "${RELEASE_REPO}"

stale=()
for dir in "${CONFIG_DIRS[@]}"; do
  files=$(git -C "${RELEASE_REPO}" ls-tree --name-only HEAD "${dir}/")
  checked=0
  while read -r path; do
    file="${path##*/}"
    [[ "${file}" =~ -release-([0-9]+\.[0-9]+)\.yaml$ ]] || continue
    stream="${BASH_REMATCH[1]}"
    checked=$((checked + 1))
    # is-eol exits 0 when EOL, 1 when not EOL, 2+ on error.
    status=0
    node "${LIFECYCLE}" is-eol "${stream}" || status=$?
    case "${status}" in
      0) stale+=("${dir}/${file}") ;;
      1) echo "release-${stream} is not EOL: ${dir}/${file}" ;;
      *) exit "${status}" ;;
    esac
  done <<< "${files}"
  # A supported release always has a config, so none means the scan broke.
  if [[ "${checked}" -eq 0 ]]; then
    echo "No release-X.Y config found in ${dir}" >&2
    exit 1
  fi
done

if [[ ${#stale[@]} -eq 0 ]]; then
  echo "No Prow config left for an end-of-life RHDH release."
  exit 0
fi

text=":warning: RHDH releases past end of life still have Prow jobs in openshift/release:"
for path in "${stale[@]}"; do
  text+=$'\n'"• <https://github.com/openshift/release/blob/main/${path}|${path##*/}>"
done
text+=$'\n'"<!subteam^S07PGT6AC07> Remove each config, its branch protection and its generated jobs (make update). For rhdh, the rhdh-decommission-release skill does all three."
echo "${text}"

# Rehearsals run as presubmits: show the message, do not post it.
if [[ "${JOB_TYPE:-}" != "periodic" ]]; then
  echo "JOB_TYPE is '${JOB_TYPE:-}', not posting to Slack."
  exit 0
fi

webhook=$(cat /tmp/secrets/SLACK_ALERTS_WEBHOOK_URL)
jq -n --arg text "${text}" '{text: $text}' \
  | curl -fsS --retry 3 -X POST -H 'Content-type: application/json' --data @- "${webhook}"
