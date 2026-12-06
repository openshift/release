#!/bin/bash
# write_record forwards jq filters, so their $variables must remain literal.
# shellcheck disable=SC2016
set -euo pipefail

workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT
namespace=openshift-vertical-pod-autoscaler
package=vertical-pod-autoscaler
catalog=vpa-art
record="${SHARED_DIR}/vpa-tested-images.json"

# Keep the shared and artifact copies in sync after each update.
write_record() {
  jq "$@" "$record" > "$workdir/record.json"
  mv "$workdir/record.json" "$record"
  cp "$record" "${ARTIFACT_DIR}/tested-images.json"
}

# Keep a record even when catalog resolution or installation fails.
write_record -n --arg job "${JOB_NAME:-}" --arg build "${BUILD_ID:-}" \
  --arg stream "$VPA_ART_STREAM" --arg requested "$VPA_ART_FBC_IMAGE" \
  '{schema_version: 1, job_name: $job, build_id: $build, ocp_stream: $stream,
    catalog: {requested_ref: $requested}, operator: {package: "vertical-pod-autoscaler"},
    images: [], complete: false, missing: ["installation"]}'

oc get clusterversion version -o json > "$workdir/cluster.json"
if ! jq -e --arg stream "$VPA_ART_STREAM" \
  '.status.desired.version | startswith($stream + ".")' "$workdir/cluster.json" >/dev/null; then
  echo "Cluster version does not match VPA_ART_STREAM=$VPA_ART_STREAM" >&2
  exit 1
fi
write_record --slurpfile cluster "$workdir/cluster.json" \
  '.cluster = ($cluster[0].status.desired | {version, image})'

oc image info --filter-by-os=linux/amd64 "$VPA_ART_FBC_IMAGE" -o json > "$workdir/fbc.json"
digest=$(jq -er '.listDigest // .digest' "$workdir/fbc.json")
[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]
# Strip a tag or digest without mistaking a registry port for a tag.
repository="${VPA_ART_FBC_IMAGE%@*}"
image_name="${repository##*/}"
repository="${repository%/*}/${image_name%%:*}"
fbc="${repository}@${digest}"
bundle=$(jq -er '.config.config.Labels["com.redhat.art.bundle.pullspec"]' "$workdir/fbc.json")
[[ "$bundle" =~ ^registry[.]redhat[.]io/openshift5/ose-vertical-pod-autoscaler-operator-bundle@sha256:[0-9a-f]{64}$ ]]
write_record --arg resolved "$fbc" --arg bundle "$bundle" --slurpfile fbc "$workdir/fbc.json" \
  '.catalog += {resolved_ref: $resolved, platform_digest: $fbc[0].digest,
    nvr: $fbc[0].config.config.Labels["com.redhat.art.nvr"], channel: "stable"}
   | .operator.expected_bundle_ref = $bundle'
jq '{catalog, operator}' "$record"

# Never overwrite a pre-existing installation or redirect unrelated operators.
oc get subscriptions.operators.coreos.com --all-namespaces -o json > "$workdir/subscriptions.json"
if ! jq -e --arg package "$package" 'all(.items[]; .spec.name != $package)' "$workdir/subscriptions.json" >/dev/null; then
  echo "Refusing to replace an existing VPA Subscription" >&2
  exit 1
fi
oc get mcp -o json > "$workdir/mcp-before.json"
jq -e 'any(.items[]; .status.machineCount > 0)' "$workdir/mcp-before.json" >/dev/null
oc apply -f - <<'EOF'
apiVersion: config.openshift.io/v1
kind: ImageDigestMirrorSet
metadata:
  name: vpa-art-stage
spec:
  imageDigestMirrors:
  - source: registry.redhat.io/openshift5/ose-vertical-pod-autoscaler-operator-bundle
    mirrors:
    - registry.stage.redhat.io/openshift5/ose-vertical-pod-autoscaler-operator-bundle
    mirrorSourcePolicy: NeverContactSource
  - source: registry.redhat.io/openshift5/ose-vertical-pod-autoscaler-rhel9-operator
    mirrors:
    - registry.stage.redhat.io/openshift5/ose-vertical-pod-autoscaler-rhel9-operator
    mirrorSourcePolicy: NeverContactSource
  - source: registry.redhat.io/openshift5/ose-vertical-pod-autoscaler-rhel9
    mirrors:
    - registry.stage.redhat.io/openshift5/ose-vertical-pod-autoscaler-rhel9
    mirrorSourcePolicy: NeverContactSource
EOF

# Require a new rendered config, not Updated=True left over from the credentials step.
for ((attempt=0; attempt<120; attempt++)); do
  oc get mcp -o json > "$workdir/mcp-after.json"
  if jq -e --slurpfile before "$workdir/mcp-before.json" '
    . as $after | all($before[0].items[] | select(.status.machineCount > 0);
      . as $old | any($after.items[];
        .metadata.name == $old.metadata.name
        and .spec.configuration.name != $old.spec.configuration.name
        and .status.configuration.name == .spec.configuration.name
        and .status.updatedMachineCount == .status.machineCount
        and any(.status.conditions[]; .type == "Updated" and .status == "True")
        and all(.status.conditions[]; .type != "Degraded" or .status != "True")))
    ' "$workdir/mcp-after.json" >/dev/null; then
    break
  fi
  sleep 10
done
if [[ "$attempt" == 120 ]]; then
  echo "VPA stage mirror configuration did not finish rolling out" >&2
  exit 1
fi

oc create namespace "$namespace"
oc apply -f - <<EOF
apiVersion: operators.coreos.com/v1alpha1
kind: CatalogSource
metadata:
  name: ${catalog}
  namespace: openshift-marketplace
spec:
  sourceType: grpc
  image: ${fbc}
  displayName: VPA ART 5.0
  publisher: Red Hat ART
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: ${package}
  namespace: ${namespace}
spec:
  targetNamespaces:
  - ${namespace}
EOF
oc wait -n openshift-marketplace catalogsource/"$catalog" \
  --for=jsonpath='{.status.connectionState.lastObservedState}'=READY --timeout=10m

oc apply -f - <<EOF
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: ${package}
  namespace: ${namespace}
spec:
  name: ${package}
  channel: stable
  source: ${catalog}
  sourceNamespace: openshift-marketplace
  installPlanApproval: Automatic
EOF

for ((attempt=0; attempt<90; attempt++)); do
  oc get subscription "$package" -n "$namespace" -o json > "$workdir/subscription.json"
  csv=$(jq -r '.status.installedCSV // empty' "$workdir/subscription.json")
  if [[ -n "$csv" ]] && oc get csv "$csv" -n "$namespace" -o json > "$workdir/csv.json"; then
    if jq -e '.status.phase == "Succeeded"' "$workdir/csv.json" >/dev/null; then
      break
    fi
  fi
  # ResolutionFailed can be stale after catalog startup. Let OLM retry it.
  if jq -e 'any(.status.conditions[]?; .status == "True" and
    .type == "InstallPlanFailed")' "$workdir/subscription.json" >/dev/null; then
    jq '.status.conditions' "$workdir/subscription.json" >&2
    exit 1
  fi
  sleep 10
done
if [[ "$attempt" == 90 ]]; then
  echo "Timed out installing VPA from the pinned ART catalog" >&2
  jq '.status' "$workdir/subscription.json" >&2
  exit 1
fi

plan=$(jq -er '.status.installPlanRef.name' "$workdir/subscription.json")
oc get installplan "$plan" -n "$namespace" -o json > "$workdir/installplan.json"
if ! jq -e --arg csv "$csv" --arg bundle "$bundle" \
  'any(.status.bundleLookups[]?; .identifier == $csv and .path == $bundle)' \
  "$workdir/installplan.json" >/dev/null; then
  echo "InstallPlan $plan did not install expected ART bundle $bundle for CSV $csv" >&2
  jq '.status.bundleLookups' "$workdir/installplan.json" >&2
  exit 1
fi

write_record --arg csv "$csv" --arg bundle "$bundle" --slurpfile installed "$workdir/csv.json" \
  '.operator += {csv: $csv, bundle_ref: $bundle, version: $installed[0].spec.version}
   | .expected_images = [$installed[0].spec.relatedImages[]? | {name, requested_ref: .image}]
   | .missing = ["running_images"]'
cp "$workdir/subscription.json" "$workdir/csv.json" "$workdir/installplan.json" "${ARTIFACT_DIR}/"

# The operator creates the default VPA controller. Leave all components enabled.
for deployment in vertical-pod-autoscaler-operator vpa-recommender-default vpa-updater-default vpa-admission-plugin-default; do
  oc wait -n "$namespace" --for=create "deployment/$deployment" --timeout=5m
  oc rollout status -n "$namespace" "deployment/$deployment" --timeout=5m
done

echo "Installed VPA ART build:"
jq '{catalog, operator, expected_images}' "$record"
