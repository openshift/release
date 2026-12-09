#!/bin/bash
set -o errexit -o nounset -o pipefail

CONFIG_DIRS=(
  ci-operator/config/redhat-developer/rhdh
  ci-operator/config/redhat-developer/rhdh-plugin-export-overlays
)
LIFECYCLE=/tmp/lifecycle.ts

curl -fsSL --retry 3 -o "${LIFECYCLE}" \
  https://raw.githubusercontent.com/redhat-developer/rhdh/main/scripts/lifecycle.ts

stale=()
for dir in "${CONFIG_DIRS[@]}"; do
  files=$(curl -fsSL --retry 3 "https://api.github.com/repos/openshift/release/contents/${dir}?ref=main" | jq -r '.[].name')
  while read -r file; do
    [[ "${file}" =~ -release-([0-9]+\.[0-9]+)\.yaml$ ]] || continue
    stream="${BASH_REMATCH[1]}"
    # is-eol exits 0 when EOL, 1 when supported or unknown, 2+ on error.
    status=0
    node "${LIFECYCLE}" is-eol "${stream}" || status=$?
    case "${status}" in
      0) stale+=("${dir}/${file}") ;;
      1) echo "release-${stream} is supported: ${dir}/${file}" ;;
      *) exit "${status}" ;;
    esac
  done <<< "${files}"
done

if [[ ${#stale[@]} -eq 0 ]]; then
  echo "No Prow config left for an end-of-life RHDH release."
  exit 0
fi

text=":warning: RHDH releases past end of life still have Prow jobs in openshift/release:"
for path in "${stale[@]}"; do
  text+=$'\n'"• <https://github.com/openshift/release/blob/main/${path}|${path##*/}>"
done
text+=$'\n'"Remove each config, its branch protection and its generated jobs (make update)."
echo "${text}"

webhook=$(cat /tmp/secrets/SLACK_ALERTS_WEBHOOK_URL)
jq -n --arg text "${text}" '{text: $text}' \
  | curl -fsS --retry 3 -X POST -H 'Content-type: application/json' --data @- "${webhook}"
