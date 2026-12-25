#!/bin/bash

set -o errexit
set -o nounset
set -o pipefail

# CI equivalent of the Konflux run-opm-command task + FBC build:
# render catalog/konflux-template.yaml against the CI-built bundle, build the
# repo's unchanged catalog.Dockerfile, push the catalog to ttl.sh, and hand the
# image reference to the OLM v1 install step.
#
# Inputs supplied by ci-operator and the step registry:
#   OO_BUNDLE     Required: CI-built hyperfleet-operator-bundle image (dependency).
#   SHARED_DIR    Required: writes hyperfleet-catalog-image for the install step.
#   ARTIFACT_DIR  Required: writable directory for logs.
#   BUILD_ID      Required: Prow run ID used to isolate the ttl.sh tag.

: "${OO_BUNDLE:?ci-operator must provide the CI-built bundle image as OO_BUNDLE}"
: "${SHARED_DIR:?ci-operator must provide SHARED_DIR}"
: "${ARTIFACT_DIR:?ci-operator must provide ARTIFACT_DIR}"
: "${BUILD_ID:?ci-operator must provide BUILD_ID}"

CATALOG_IMG="ttl.sh/hyperfleet-operator-catalog-prow-${BUILD_ID}:24h"
export CATALOG_IMG

exec > >(tee "${ARTIFACT_DIR}/catalog-build.log") 2>&1

echo "==> Bundle image: ${OO_BUNDLE}"
echo "==> Catalog image: ${CATALOG_IMG}"

echo "==> Cluster pull secret for registry.redhat.io access (catalog base image)"
auth_dir=/tmp/hyperfleet-registry-auth
mkdir -p "${auth_dir}"
oc get secret pull-secret \
  -n openshift-config \
  -o jsonpath='{.data.\.dockerconfigjson}' |
  base64 --decode >"${auth_dir}/auth.json"
chmod 0600 "${auth_dir}/auth.json"
export REGISTRY_AUTH_FILE="${auth_dir}/auth.json"

echo "==> Configure rootless podman (the step runs as an arbitrary UID)"
storage_config="$(podman info --format '{{.Store.ConfigFile}}')"
test -r "${storage_config}"
export CONTAINERS_STORAGE_CONF=/tmp/hyperfleet-storage.conf
awk '
  /^\[storage.options.overlay\]$/ {
    in_overlay = 1
    found = 1
    print
    print "ignore_chown_errors = \"true\""
    next
  }
  /^\[/ {
    in_overlay = 0
  }
  in_overlay && /^[[:space:]]*ignore_chown_errors[[:space:]]*=/ {
    next
  }
  {
    print
  }
  END {
    if (!found) {
      print "[storage.options.overlay]"
      print "ignore_chown_errors = \"true\""
    }
  }
' "${storage_config}" >"${CONTAINERS_STORAGE_CONF}"
test "$(podman info --format '{{.Store.ConfigFile}}')" = "${CONTAINERS_STORAGE_CONF}"

echo "==> Pull the catalog base image before building"
podman pull registry.redhat.io/openshift4/ose-operator-registry-rhel9:v4.22

echo "==> Render the FBC (same opm render as Konflux's run-opm-command task)"
make catalog-render BUNDLE_IMG="${OO_BUNDLE}"

echo "==> Build the catalog image with the repo's catalog.Dockerfile"
make catalog-build CONTAINER_TOOL=podman APP_VERSION="ci-${BUILD_ID}" BUNDLE_IMG="${OO_BUNDLE}"

echo "==> Push the catalog image to ttl.sh"
make catalog-push CONTAINER_TOOL=podman

# Digest-pin the reference so the ClusterCatalog cannot drift with the tag.
catalog_ref="${CATALOG_IMG}"
if command -v skopeo >/dev/null 2>&1; then
  catalog_digest="$(skopeo inspect --format '{{.Digest}}' "docker://${CATALOG_IMG}")"
  # Use name@digest (no tag) so the reference is unambiguous to the catalog controller
  catalog_ref="${CATALOG_IMG%:*}@${catalog_digest}"
else
  echo "skopeo not found, handing off the mutable tag reference"
fi

echo "==> Handing off catalog image: ${catalog_ref}"
echo "${catalog_ref}" >"${SHARED_DIR}/hyperfleet-catalog-image"

echo "Success!"
