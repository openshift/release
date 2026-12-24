#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# The registry credential the image-based jobs push seed images with.
AUTH_FILE="/var/run/ibu-backup-secret/.backup-secret"
QUAY="quay.io"

if [[ "${SEED_IMAGE}" != "${QUAY}/"* ]]; then
  echo "SEED_IMAGE must be a ${QUAY} repository, got '${SEED_IMAGE}'"
  exit 1
fi
REPO="${SEED_IMAGE#"${QUAY}"/}"

work=$(mktemp -d)
umask 077

echo "Listing the tags of ${SEED_IMAGE}"
: > "${work}/tags.jsonl"
page=1
while true; do
  curl -sSf --retry 3 "https://${QUAY}/api/v1/repository/${REPO}/tag/?limit=100&page=${page}&onlyActiveTags=true" -o "${work}/page.json"
  jq -c '.tags[] | {name, manifest_digest, start_ts, size}' "${work}/page.json" >> "${work}/tags.jsonl"
  if [[ "$(jq -r '.has_additional' "${work}/page.json")" != "true" ]]; then
    break
  fi
  page=$((page + 1))
  if (( page > 2000 )); then
    echo "The tag list does not end, giving up"
    exit 1
  fi
done

# An image is deleted only when every tag on it is older than the limit and none of its tags
# is a tag to keep. A dated tag that shares its image with a floating tag stays.
now=$(date +%s)
jq -s -r --argjson now "${now}" --argjson max_age "$((SEED_PRUNE_AGE_DAYS * 86400))" --arg keep "${SEED_PRUNE_KEEP_PATTERN}" '
  group_by(.manifest_digest)[]
  | select(all(.[]; (.name | test($keep) | not) and (($now - .start_ts) > $max_age)))
  | [.[0].manifest_digest, (.[0].size // 0), (map(.name) | join(","))]
  | @tsv' "${work}/tags.jsonl" > "${work}/delete.tsv"

tags_total=$(wc -l < "${work}/tags.jsonl" | tr -d ' ')
tags_kept=$(jq -s --arg keep "${SEED_PRUNE_KEEP_PATTERN}" '[.[] | select(.name | test($keep))] | length' "${work}/tags.jsonl")
to_delete=$(wc -l < "${work}/delete.tsv" | tr -d ' ')
delete_gb=$(awk -F'\t' '{s += $2} END {printf "%.0f", s / 1e9}' "${work}/delete.tsv")

echo "Tags in the repository: ${tags_total}"
echo "Tags that match the keep pattern '${SEED_PRUNE_KEEP_PATTERN}': ${tags_kept}"
echo "Images older than ${SEED_PRUNE_AGE_DAYS} days with no tag to keep: ${to_delete} (${delete_gb} GB)"

if (( tags_kept == 0 )); then
  echo "The keep pattern matches no tag. Refusing to delete anything."
  exit 1
fi

if (( to_delete > SEED_PRUNE_MAX_DELETE )); then
  echo "More than ${SEED_PRUNE_MAX_DELETE} images would be deleted. Refusing: check the list, then raise SEED_PRUNE_MAX_DELETE for one run."
  cut -f3 "${work}/delete.tsv" | head -n 50
  exit 1
fi

if (( to_delete == 0 )); then
  echo "Nothing to delete"
  exit 0
fi

if [[ "${SEED_PRUNE_DRY_RUN}" == "true" ]]; then
  echo "Dry run, these tags would be deleted:"
  cut -f3 "${work}/delete.tsv"
  exit 0
fi

auth=$(jq -r '[.auths | to_entries[] | select(.key | test("^(https://)?quay\\.io")) | .value.auth // empty] | first // empty' "${AUTH_FILE}")
if [[ -z "${auth}" ]]; then
  echo "No ${QUAY} credential in the backup secret"
  exit 1
fi
printf 'Authorization: Basic %s\n' "${auth}" > "${work}/basic-header"

# Registry tokens are short lived, so a new one is requested every 200 deletes.
new_token() {
  local token
  token=$(curl -sSf --retry 3 -H @"${work}/basic-header" "https://${QUAY}/v2/auth?service=${QUAY}&scope=repository:${REPO}:pull,push,*" | jq -r '.token // empty')
  if [[ -z "${token}" ]]; then
    echo "Could not get a registry token for ${REPO}"
    exit 1
  fi
  printf 'Authorization: Bearer %s\n' "${token}" > "${work}/bearer-header"
}

deleted=0
failed=0
count=0
while IFS=$'\t' read -r digest _ names; do
  if (( count % 200 == 0 )); then
    new_token
  fi
  count=$((count + 1))
  code=$(curl -sS -o /dev/null -w '%{http_code}' -X DELETE -H @"${work}/bearer-header" "https://${QUAY}/v2/${REPO}/manifests/${digest}" || true)
  case "${code}" in
    200|202)
      deleted=$((deleted + 1))
      echo "deleted ${names}"
      ;;
    404)
      echo "already gone ${names}"
      ;;
    401|403)
      echo "The credential in the backup secret may not delete from ${REPO} (HTTP ${code})"
      exit 1
      ;;
    *)
      failed=$((failed + 1))
      echo "failed with HTTP ${code}: ${names}"
      ;;
  esac
done < "${work}/delete.tsv"

echo "Deleted ${deleted} of ${to_delete} images, ${failed} failed"
if (( failed > 0 )); then
  exit 1
fi
