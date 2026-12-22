#!/bin/bash

set -euo pipefail
set +x
umask 077

readonly namespace=logical-volume-manag-tenant
readonly konflux_credentials=/var/run/konflux
readonly upstream=https://github.com/openshift/lvm-operator.git
readonly quay_path="quay.io/redhat-user-workloads/${namespace}"
# Same trusted binary as deploy-konflux-operator.
readonly opm_image=quay.io/openshift/origin-operator-registry@sha256:f3986f2395c248aaa36bfb33e44d258841013958106d1efb4c842ba78a3a8e2d

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

base_sha=${PULL_BASE_SHA:-}
head_sha=${PULL_PULL_SHA:-}
# DO NOT MERGE: only the snapshot-check rehearsal should use lvm-operator PR 4762.
if [[ "${JOB_NAME:-}" == rehearse-*-pull-ci-openshift-lvm-operator-release-management-snapshot-check-snapshot-check ]]; then
    base_sha=a160b35dda30460aaffecf3177ebece5022dc7c3
    head_sha=683718e56ef6227782d14fec1abb3e43c3056c8f
    printf 'Rehearsal: resolving Snapshots for openshift/lvm-operator#4762 at %s\n' "$head_sha"
fi
stream=${ZSTREAM_VERSION:-}
[[ "$base_sha" =~ ^[0-9a-f]{40}$ && "$head_sha" =~ ^[0-9a-f]{40}$ ]] \
    || fail 'PULL_BASE_SHA and PULL_PULL_SHA must be full presubmit commit SHAs'
[[ -z "$stream" || "$stream" =~ ^[0-9]+\.[0-9]+$ ]] || fail 'ZSTREAM_VERSION must be a major.minor version'
for field in sa-token server; do
    file="${konflux_credentials}/${field}"
    [[ -f "$file" && -r "$file" && -s "$file" ]] \
        || fail "Missing or unreadable konflux-bot credential file: ${field}"
done

scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
readonly kubeconfig="$scratch/kubeconfig"
# Reference the mounted token without copying it or passing it on the command line.
jq -n --arg server "$(<"${konflux_credentials}/server")" \
    --arg token_file "${konflux_credentials}/sa-token" '{
        apiVersion: "v1",
        kind: "Config",
        clusters: [{name: "konflux", cluster: {server: $server}}],
        contexts: [{name: "konflux", context: {cluster: "konflux", user: "konflux-bot"}}],
        "current-context": "konflux",
        users: [{name: "konflux-bot", user: {tokenFile: $token_file}}]
    }' > "$kubeconfig"

repo="$scratch/lvm-operator.git"
git init --bare --quiet --template= "$repo"
git -C "$repo" remote add origin "$upstream"
export GIT_TERMINAL_PROMPT=0
# Fetch commit history and trees to compute the merge base; only candidate
# blobs are fetched on demand. Never check out, build, or run PR content.
timeout 90s git -C "$repo" fetch --no-tags --filter=blob:none origin "$base_sha" "$head_sha" \
    || fail 'Could not fetch the Prow base and PR head commits from openshift/lvm-operator'
merge_base=$(git -C "$repo" merge-base --all "$base_sha" "$head_sha") \
    || fail 'The Prow base and PR head commits have no merge base'
[[ "$merge_base" =~ ^[0-9a-f]{40}$ ]] || fail 'The Prow base and PR head commits have multiple merge bases'
# Without rename detection, a renamed file is a deletion plus an addition.
# Read NUL-delimited metadata and paths to avoid interpreting PR filenames.
git -C "$repo" diff --raw --no-abbrev --no-renames --no-ext-diff -z --diff-filter=AMT \
    "$merge_base" "$head_sha" -- releases/ > "$scratch/changes"

parse_release() {
    # yq-v4 emits one JSON value per YAML document. Require unique string keys
    # before jq decodes JSON (which otherwise keeps only the last key).
    yq-v4 eval -o=json -I=0 '
        ([... | select(tag == "!!map") | keys
          | ((length == (unique | length)) and (map(tag == "!!str") | all))] | all) as $valid_keys
        | {"validKeys": $valid_keys, "release": .}
    ' - | jq -ers --arg ns "$namespace" '
        def dns:
            type == "string" and length <= 253 and
            test("\\A[a-z0-9]([a-z0-9-]*[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*\\z");
        select(length == 1 and .[0].validKeys) | .[0].release
        | select(.apiVersion == "appstudio.redhat.com/v1alpha1" and .kind == "Release"
                 and (.metadata.name | dns)
                 and (.metadata.namespace == $ns or (.metadata | has("namespace") | not))
                 and (.spec.releasePlan | dns)
                 and (.spec.snapshot | dns))
        | [.metadata.name, .spec.releasePlan, .spec.snapshot] | @tsv
    '
}

declare -A release_names=()
declare -a snapshots=() kinds=()
catalog_count=0
bundle_count=0
while IFS= read -r -d '' header && IFS= read -r -d '' path; do
    case "$path" in
        *.yaml|*.yml) ;;
        *) continue ;;
    esac
    printf -v display_path '%q' "$path"
    read -r _ mode _ blob _ <<< "$header"
    [[ "$mode" == 100644 || "$mode" == 100755 ]] || fail "Expected a regular Release manifest: $display_path"
    fields=$(timeout 30s git -C "$repo" cat-file blob "$blob" | parse_release 2>/dev/null) \
        || fail "Expected one valid LVMS Release manifest in $display_path"
    IFS=$'\t' read -r name plan snapshot <<< "$fields"
    if [[ -v release_names[$name] ]]; then
        fail "Release name ${name} appears in more than one changed manifest"
    fi
    release_names[$name]=1

    # The production ReleasePlan identifies the stream for both dotted and
    # dashed catalog Release names, and for bundle releases named rhba-v*.
    [[ "$plan" =~ ^lvm-operator(-catalog)?-production-releaseplan-([0-9]+)-([0-9]+)$ ]] \
        || fail "Unrecognized LVMS production ReleasePlan in $display_path"
    role=${BASH_REMATCH[1]}
    major=${BASH_REMATCH[2]}
    minor=${BASH_REMATCH[3]}
    [[ "$snapshot" == "lvm-operator${role}-${major}-${minor}-"* ]] \
        || fail "Snapshot name does not match the LVMS ReleasePlan stream in $display_path"
    if [[ -n "$stream" && "$stream" != "${major}.${minor}" ]]; then
        continue
    fi

    if [[ "$role" == -catalog ]]; then
        kinds+=(catalog)
        catalog_count=$((catalog_count + 1))
    else
        kinds+=(bundle)
        bundle_count=$((bundle_count + 1))
    fi
    snapshots+=("$snapshot")
done < "$scratch/changes"

if [[ -n "$stream" ]]; then
    (( catalog_count <= 1 )) || fail "Expected at most one catalog Release for ${stream}; found ${catalog_count}"
    (( bundle_count <= 1 )) || fail "Expected at most one bundle Release for ${stream}; found ${bundle_count}"
    (( catalog_count + bundle_count > 0 )) || fail "No catalog or RHBA Release in the PR for ${stream}"
elif (( ${#snapshots[@]} == 0 )); then
    echo 'No added or modified LVMS Release manifests to validate'
    exit 0
fi

resolve_image() {
    local snapshot=$1 kind=$2
    local image_repo="${quay_path}/lvm-operator-${kind}"
    # Do not expose kubeconfig data or log errors containing cluster details.
    if ! oc --kubeconfig="$kubeconfig" --cache-dir="$scratch/oc-cache" --namespace="$namespace" \
        --request-timeout=20s get snapshots.appstudio.redhat.com "$snapshot" -o json \
        > "$scratch/snapshot.json" 2>/dev/null; then
        fail "Could not read Konflux Snapshot ${snapshot}; verify it exists and konflux-bot is authorized to get Snapshots"
    fi
    jq -ers --arg repo "$image_repo" --arg namespace "$namespace" --arg snapshot "$snapshot" '
        select(length == 1) | .[0]
        | select(.metadata.name == $snapshot and .metadata.namespace == $namespace)
        | [.spec.components[].containerImage | strings
           | select(. == $repo or startswith($repo + "@") or startswith($repo + ":"))]
        | select(length == 1) | .[0][($repo | length):]
        | capture("\\A(?::[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127})?@(?<digest>sha256:[a-f0-9]{64})\\z")
        | $repo + "@" + .digest
    ' "$scratch/snapshot.json" 2>/dev/null \
        || fail "Expected exactly one digest-qualified ${kind} image in ${image_repo} for Konflux Snapshot ${snapshot}"
}

catalog_image=
bundle_image=
for i in "${!snapshots[@]}"; do
    kind=${kinds[$i]}
    snapshot=${snapshots[$i]}
    image=$(resolve_image "$snapshot" "$kind")
    printf 'Validated Konflux Snapshot %s: %s\n' "$snapshot" "$image"
    if [[ "$kind" == catalog ]]; then
        catalog_image=$image
    else
        bundle_image=$image
    fi
done

if [[ -z "$stream" ]]; then
    exit 0
fi

[[ -n "$catalog_image" ]] || fail "RHBA bundle validated for ${stream}, but catalog E2E requires a catalog Release in the PR"

if [[ -n "$bundle_image" ]]; then
    channel="stable-${stream}"
    if ! timeout 60s oc image extract "$opm_image" --path "/usr/bin/registry/opm:${scratch}" --confirm \
        || ! chmod +x "$scratch/opm"; then
        fail 'Could not install the trusted opm binary'
    fi
    TMPDIR="$scratch" timeout 90s "$scratch/opm" render "$catalog_image" > "$scratch/catalog.json" 2>/dev/null \
        || fail "Could not render the LVMS catalog for ${stream}"
    # OLM's Channel.Head selects the unique entry with no incoming replaces
    # or skips edges. Entry order and skipRange are not used to find the head.
    jq -es --arg channel "$channel" --arg digest "${bundle_image##*@}" '
        def exactly_one: select(length == 1) | .[0];
        [.[] | select(.package == "lvms-operator")] as $lvms
        | [$lvms[] | select(.schema == "olm.channel" and .name == $channel)] | exactly_one
        | .entries as $entries
        | [$entries[] | .replaces, (.skips // [])[] | strings] as $referenced
        | [$entries[].name | select(. as $name | $referenced | index($name) | not)] | exactly_one as $head
        | [$lvms[] | select(.schema == "olm.bundle" and .name == $head)] | exactly_one
        | .image | test("\\A[^@[:space:]]+@sha256:[a-f0-9]{64}\\z") and endswith("@" + $digest)
    ' "$scratch/catalog.json" >/dev/null 2>&1 \
        || fail "The LVMS catalog must have exactly one lvms-operator ${channel} channel head and its digest must match the bundle Snapshot"
    printf '%s\n' "$bundle_image" > "${SHARED_DIR}/lvms-bundle-image"
fi
printf '%s\n' "$catalog_image" > "${SHARED_DIR}/lvms-catalog-image"
