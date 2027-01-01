#!/bin/bash
set -euo pipefail

source_image=$OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE
target_image=$OPENSHIFT_UPGRADE_RELEASE_IMAGE_OVERRIDE
source_version=${OCP_SOURCE_VERSION:?Set OCP_SOURCE_VERSION to the source OCP major.minor}
target_version=${OCP_TARGET_VERSION:?Set OCP_TARGET_VERSION to the target OCP major.minor}
artifacts="${ARTIFACT_DIR}"

# ci-operator may resolve a release dependency to either a tag or a digest pullspec, so accept
# both. Identity is still exact: the payload is whatever the dependency names for this run, and
# ClusterVersion below must report completion on this precise pullspec.
if [[ -z "$target_image" || "$source_image" == "$target_image" ]]; then
  echo "The OCP upgrade requires a target payload distinct from the installed one" >&2
  exit 1
fi

report_conditions() {
  jq -r '.status.conditions[] | "  \(.type)=\(.status) \(.reason // "")"' "$1"
}

# condition_holds <type> <status> — true when the latest ClusterVersion read reports it.
condition_holds() {
  jq -e --arg type "$1" --arg status "$2" \
    'any(.status.conditions[]?; .type == $type and .status == $status)' \
    "${artifacts}/clusterversion-after.json" > /dev/null 2>&1
}

oc --request-timeout=15s get clusterversion version -o json > "${artifacts}/clusterversion-before.json"
jq -e --arg version_prefix "${source_version}." '
  .status.history[0] | .state == "Completed" and (.version | startswith($version_prefix))
' "${artifacts}/clusterversion-before.json" > /dev/null

echo "ClusterVersion before the upgrade:"
report_conditions "${artifacts}/clusterversion-before.json"

# Report the CVO overrides and leave every one of them in place. A cluster installed from an
# unsigned payload parks ClusterImagePolicy as an unmanaged override so those images can be
# pulled. Removing it to satisfy Upgradeable makes the CVO recreate ClusterImagePolicy, every
# node then enforces release-key signatures, and later unsigned pulls fail with
# SignatureValidationFailed. ClusterVersionOverridesSet is a precondition --force accepts.
echo "CVO overrides, left in place:"
jq -r '(.spec.overrides // [])[] | "  \(.kind)/\(.name) unmanaged=\(.unmanaged)"' \
  "${artifacts}/clusterversion-before.json"

# The payload is pulled by the cluster, not by this step. A missing entry for the exact registry
# host is reported but not treated as fatal: the credential can arrive through a broader entry,
# and CVO reports an authentication failure clearly enough if it really cannot pull.
target_registry=${target_image%%/*}
if ! oc --request-timeout=15s get secret/pull-secret -n openshift-config \
  -o jsonpath='{.data.\.dockerconfigjson}' | base64 -d |
  jq -e --arg registry "$target_registry" '(.auths // {}) | has($registry)' > /dev/null 2>&1; then
  echo "WARNING: the cluster pull secret has no entry for ${target_registry}." >&2
  echo "WARNING: if the payload cannot be pulled, expect an authentication failure below." >&2
fi

# An unsigned payload needs image policy to be unenforced. A cluster installed from a released
# payload does not carry that exemption, so warn precisely rather than letting the failure
# surface later as an unexplained image pull error in a subsequent step.
if ! jq -e '(.spec.overrides // []) | any(.kind == "ClusterImagePolicy" and .unmanaged == true)' \
  "${artifacts}/clusterversion-before.json" > /dev/null &&
  oc --request-timeout=15s get clusterimagepolicy openshift -o name > /dev/null 2>&1; then
  echo "WARNING: ClusterImagePolicy/openshift is enforced and is not an unmanaged override." >&2
  echo "WARNING: If ${target_registry} serves unsigned payloads, image pulls will fail with" >&2
  echo "WARNING: SignatureValidationFailed, most visibly when a later step unpacks a bundle." >&2
fi

# --force accepts both an unverifiable payload signature and the ClusterVersionOverridesSet
# precondition. --allow-not-recommended and --allow-upgrade-with-warnings accept conditional
# update risks that a minor upgrade raises. Set OCP_UPGRADE_FORCE to false when the target is a
# signed release and the update should be verified.
oc --request-timeout=1m adm upgrade --to-image="$target_image" \
  --force="${OCP_UPGRADE_FORCE:-true}" --allow-explicit-upgrade=true \
  --allow-not-recommended --allow-upgrade-with-warnings

# A queued upgrade sets spec.desiredUpdate. Without it the command was accepted but nothing was
# requested, which is a configuration fault rather than something to wait out.
sleep 10
oc --request-timeout=15s get clusterversion version -o json > "${artifacts}/clusterversion-queued.json"
if ! jq -e --arg image "$target_image" '.spec.desiredUpdate.image == $image' \
  "${artifacts}/clusterversion-queued.json" > /dev/null; then
  echo "The upgrade command was accepted but spec.desiredUpdate.image is not ${target_image}" >&2
  report_conditions "${artifacts}/clusterversion-queued.json" >&2
  exit 1
fi

# Identity is asserted on spec.desiredUpdate, which holds the pullspec this step asked for.
# status.history records the payload CVO retrieved, and CVO may store the digest it resolved a
# tag to, so that field carries the version and completion state only.
deadline=$((SECONDS + 14400))
# A refused or failing payload does not become a completed one by waiting, so stop early rather
# than spending the whole deadline. Both need several consecutive observations so that a
# transient condition during a rollout does not end the run.
refused=0
failing=0
until oc --request-timeout=15s get clusterversion version -o json > "${artifacts}/clusterversion-after.json" &&
  jq -e --arg image "$target_image" --arg version_prefix "${target_version}." '
    .spec.desiredUpdate.image == $image and
    (.status.history[0] | .state == "Completed" and (.version | startswith($version_prefix))) and
    any(.status.conditions[]?; .type == "Available" and .status == "True") and
    any(.status.conditions[]?; .type == "Progressing" and .status == "False")
  ' "${artifacts}/clusterversion-after.json" > /dev/null; do
  if condition_holds ReleaseAccepted False; then refused=$((refused + 1)); else refused=0; fi
  if condition_holds Failing True; then failing=$((failing + 1)); else failing=0; fi
  if (( refused >= 10 || failing >= 20 )); then
    jq -r '
      .status.conditions[] | select(.type == "ReleaseAccepted" or .type == "Failing")
      | "\(.type)=\(.status) reason=\(.reason) message=\(.message)"
    ' "${artifacts}/clusterversion-after.json" >&2
    echo "The OCP upgrade to ${target_image} cannot complete" >&2
    exit 1
  fi
  if (( SECONDS >= deadline )); then
    echo "The OCP upgrade did not complete on ${target_image}" >&2
    report_conditions "${artifacts}/clusterversion-after.json" >&2
    exit 1
  fi
  sleep 30
done
echo "ClusterVersion after the upgrade:"
report_conditions "${artifacts}/clusterversion-after.json"
