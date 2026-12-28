#!/bin/bash
set -euo pipefail

catalog=${SUB_SOURCE:?Set SUB_SOURCE to the CatalogSource name shared with operatorhub-subscribe}
fbc_repo=${FBC_REPO:?Set FBC_REPO to the file-based catalog repository without its release suffix}
mirror_root=${FBC_MIRROR_ROOT:?Set FBC_MIRROR_ROOT to the repository root holding the mirrored bundles}
source_version=${OCP_SOURCE_VERSION:?Set OCP_SOURCE_VERSION to the source OCP major.minor}
target_version=${OCP_TARGET_VERSION:?Set OCP_TARGET_VERSION to the target OCP major.minor}
# The catalog generations default to the OCP release branches. Pin them explicitly to upgrade the
# operator on a single OCP branch.
source_release=${FBC_SOURCE_REF:-release-${source_version/./-}}
target_release=${FBC_TARGET_REF:-release-${target_version/./-}}

# The Konflux catalogs are public, but authenticating matches the disconnected setup step and
# keeps a promoted or stage registry usable as a source without further changes.
auth=()
if [[ -r "${CLUSTER_PROFILE_DIR:-}/pull-secret" ]]; then
  auth=(-a "${CLUSTER_PROFILE_DIR}/pull-secret")
fi

resolve_fbc() {
  local pullspec=$1 repo digest
  repo=${pullspec%%@*}
  # Strip a tag only when the final path component carries one, so a registry port survives.
  if [[ "${repo##*/}" == *:* ]]; then
    repo=${repo%:*}
  fi
  if ! digest=$(oc image info --filter-by-os=linux/amd64 "${auth[@]}" -o json "$pullspec" |
    jq -er '.digest | select(test("^sha256:[0-9a-f]{64}$"))'); then
    echo "Could not resolve the FBC image digest for $pullspec" >&2
    return 1
  fi
  printf '%s@%s\n' "$repo" "$digest"
}

source_image=$(resolve_fbc "${FBC_SOURCE_IMAGE:-${fbc_repo}-${source_release}:latest}")
target_image=$(resolve_fbc "${FBC_TARGET_IMAGE:-${fbc_repo}-${target_release}:latest}")
if [[ "${source_image##*@}" == "${target_image##*@}" ]]; then
  echo "The FBC source and target digests must differ" >&2
  exit 1
fi
jq -n --arg source "$source_image" --arg target "$target_image" \
  '{source: $source, target: $target}' > "${ARTIFACT_DIR}/fbc-images.json"
cp "${ARTIFACT_DIR}/fbc-images.json" "${SHARED_DIR}/fbc-images.json"

# A pre-release catalog names promoted repositories that do not carry its content yet, so those
# references are mirrored to the build repositories. A released catalog needs no mirror: its
# content is already in the promoted repositories, and mirroring it would send a shipped digest
# to a build repository that cannot serve it. Mirror only the generations built by Konflux.
mirror_refs=()
for pair in "${source_image}:${source_release}" "${target_image}:${target_release}"; do
  if [[ "${pair%:*}" == "${fbc_repo}"* ]]; then
    mirror_refs+=("${pair##*:}")
  fi
done
if ((${#mirror_refs[@]})); then
  readarray -t mirror_refs < <(printf '%s\n' "${mirror_refs[@]}" | sort -u)
  {
    cat <<EOF
apiVersion: config.openshift.io/v1
kind: ImageDigestMirrorSet
metadata:
  name: ${catalog}
spec:
  imageDigestMirrors:
EOF
    for registry in registry.redhat.io registry.stage.redhat.io; do
      for repository in windows-machine-config-rhel9-operator windows-machine-config-operator-bundle; do
        printf '  - source: %s/openshift4-wincw/%s\n' "$registry" "$repository"
        mirror_name=windows-machine-config-operator
        if [[ "$repository" == *-bundle ]]; then
          mirror_name+=-bundle
        fi
        printf '    mirrors:\n'
        for ref in "${mirror_refs[@]}"; do
          printf '    - %s/%s-%s\n' "$mirror_root" "$mirror_name" "$ref"
        done
      done
    done
  } > "${ARTIFACT_DIR}/fbc-mirrors.yaml"
  oc apply -f "${ARTIFACT_DIR}/fbc-mirrors.yaml"
else
  echo "Both catalogs are released; no build-repository mirrors are needed" >&2
fi
oc apply -f - <<EOF
apiVersion: operators.coreos.com/v1alpha1
kind: CatalogSource
metadata:
  name: ${catalog}
  namespace: openshift-marketplace
spec:
  sourceType: grpc
  image: ${source_image}
EOF
oc wait -n openshift-marketplace "catalogsource/${catalog}" \
  --for='jsonpath={.status.connectionState.lastObservedState}=READY' --timeout=10m
