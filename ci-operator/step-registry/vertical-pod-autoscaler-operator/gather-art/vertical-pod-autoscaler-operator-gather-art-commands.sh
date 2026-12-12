#!/bin/bash
# write_record forwards jq filters, so their $variables must remain literal.
# shellcheck disable=SC2016
set -euo pipefail
# Registry credentials must never appear in logs or artifacts.
set +x
umask 077

workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT
namespace=openshift-vertical-pod-autoscaler
record="${ARTIFACT_DIR}/tested-images.json"
missing=()

write_record() {
  jq "$@" "$record" > "$workdir/record.json"
  mv "$workdir/record.json" "$record"
}

if [[ -s "${SHARED_DIR}/vpa-tested-images.json" ]]; then
  cp "${SHARED_DIR}/vpa-tested-images.json" "$record"
else
  write_record -n '{schema_version: 1, catalog: {}, operator: {}, images: [], complete: false}'
fi
if [[ -s "${SHARED_DIR}/vpa-test-source.json" ]]; then
  write_record --slurpfile tests "${SHARED_DIR}/vpa-test-source.json" '.tests = $tests[0]'
else
  missing+=(test_source)
fi
if ! jq -e '.catalog.resolved_ref != null and .catalog.nvr != null' "$record" >/dev/null; then
  missing+=(catalog)
fi
if ! jq -e '.operator.bundle_ref != null and .operator.bundle_ref == .operator.expected_bundle_ref' "$record" >/dev/null; then
  missing+=(installed_bundle)
fi

# Keep diagnostics even if resolution or installation failed before the tests ran.
oc --request-timeout=15s get catalogsource vpa-art -n openshift-marketplace -o yaml > "${ARTIFACT_DIR}/catalogsource.yaml" || true
for resource in subscriptions.operators.coreos.com installplans.operators.coreos.com clusterserviceversions.operators.coreos.com deployments pods events verticalpodautoscalercontrollers.autoscaling.openshift.io; do
  oc --request-timeout=15s get "$resource" -n "$namespace" -o yaml > "${ARTIFACT_DIR}/${resource}.yaml" || true
done

expected=$(jq -c '[.expected_images[]?.requested_ref]' "$record")
echo '[]' > "$workdir/images.json"
for deployment in vertical-pod-autoscaler-operator vpa-recommender-default vpa-updater-default vpa-admission-plugin-default; do
  if ! oc --request-timeout=15s get deployment "$deployment" -n "$namespace" -o json > "$workdir/deployment.json"; then
    missing+=("deployment/$deployment")
    continue
  fi
  selector=$(jq -r '.spec.selector.matchLabels | to_entries | map(.key + "=" + .value) | join(",")' "$workdir/deployment.json")
  if ! oc --request-timeout=15s get pods -n "$namespace" -l "$selector" -o json > "${ARTIFACT_DIR}/${deployment}-pods.json"; then
    missing+=("pods/$deployment")
    continue
  fi
  jq --arg role "$deployment" --argjson expected "$expected" '
    [.items[] as $pod | $pod.spec.containers[] as $container
     | select($expected | index($container.image))
     | {role: $role, source: "pod", pod: $pod.metadata.name, container: $container.name,
        requested_ref: $container.image,
        image_id: ([$pod.status.containerStatuses[]? | select(.name == $container.name)
          | .imageID | select(. != "")][0] // null)}]
    ' "${ARTIFACT_DIR}/${deployment}-pods.json" > "$workdir/component.json"
  if ! jq -e 'length > 0 and all(.[]; .image_id != null)' "$workdir/component.json" >/dev/null; then
    missing+=("images/$deployment")
  fi
  jq -s '.[0] + .[1]' "$workdir/images.json" "$workdir/component.json" > "$workdir/combined.json"
  mv "$workdir/combined.json" "$workdir/images.json"
  oc --request-timeout=15s logs -n "$namespace" "deployment/$deployment" --all-containers --tail=1000 > "${ARTIFACT_DIR}/${deployment}.log" 2>&1 || true
done
write_record --slurpfile images "$workdir/images.json" '.images = $images[0]'

# CLI image inspection does not use the cluster's IDMS. Query stage directly,
# preserving each requested repository and digest. imageID may be a platform
# manifest digest rather than the multi-arch digest, so it is recorded separately.
echo '[]' > "$workdir/builds.json"
stage_credentials=/var/run/vault/mirror-registry/registry_stage.json
if [[ -s "$stage_credentials" ]] &&
  user=$(jq -er '.user | strings | select(length > 0)' "$stage_credentials") &&
  password=$(jq -er '.password | strings | select(length > 0)' "$stage_credentials"); then
  auth=$(printf '%s:%s' "$user" "$password" | base64 -w 0)
  jq -n --arg auth "$auth" '{auths: {"registry.stage.redhat.io": {auth: $auth}}}' > "$workdir/auth.json"
  while IFS= read -r image; do
    if [[ ! "$image" =~ ^registry[.]redhat[.]io/openshift5/ose-vertical-pod-autoscaler[^@]*@sha256:[0-9a-f]{64}$ ]]; then
      missing+=("image_digest/$image")
      continue
    fi
    stage_image="${image/registry.redhat.io/registry.stage.redhat.io}"
    if timeout 45s oc image info --registry-config="$workdir/auth.json" --filter-by-os=linux/amd64 "$stage_image" -o json > "$workdir/image.json"; then
      jq --arg requested "$image" --arg pulled "$stage_image" '
        {requested_ref: $requested, inspected_ref: $pulled, digest, list_digest: .listDigest,
         labels: (.config.config.Labels | with_entries(select(.key |
           IN("version", "release", "com.redhat.component", "com.redhat.art.nvr", "vcs-ref", "io.openshift.build.commit.id"))))}
        ' "$workdir/image.json" > "$workdir/build.json"
      jq -s '.[0] + [.[1]]' "$workdir/builds.json" "$workdir/build.json" > "$workdir/combined.json"
      mv "$workdir/combined.json" "$workdir/builds.json"
    else
      missing+=("image_metadata/$image")
    fi
  done < <(jq -r '[.operator.bundle_ref, .images[].requested_ref] | map(select(. != null)) | unique[]' "$record")
else
  missing+=(stage_credentials)
fi

missing_json='[]'
if [[ ${#missing[@]} -gt 0 ]]; then
  missing_json=$(printf '%s\n' "${missing[@]}" | jq -R . | jq -s .)
fi
write_record --argjson missing "$missing_json" --slurpfile builds "$workdir/builds.json" \
  '.image_builds = $builds[0] | .missing = $missing | .complete = ($missing | length == 0)'
echo 'VPA ART build identities:'
jq . "$record"
jq -e '.complete' "$record" >/dev/null
