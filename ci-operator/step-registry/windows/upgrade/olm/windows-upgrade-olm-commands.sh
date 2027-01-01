#!/bin/bash
set -euo pipefail

ns=${SUB_INSTALL_NAMESPACE:?Set SUB_INSTALL_NAMESPACE to the operator installation namespace}
catalog=${SUB_SOURCE:?Set SUB_SOURCE to the CatalogSource backing the Subscription}
channel=${SUB_CHANNEL:?Set SUB_CHANNEL to the subscription channel}
subscription=${SUB_PACKAGE:?Set SUB_PACKAGE to the subscribed package name}
target_version=${WMCO_TARGET_VERSION:?Set WMCO_TARGET_VERSION to the expected target WMCO version}
target_csv="${subscription}.v${target_version}"
target_image=$(jq -er '.target' "${SHARED_DIR}/fbc-images.json")
mkdir -p "${ARTIFACT_DIR}/olm-upgrade"
artifacts="${ARTIFACT_DIR}/olm-upgrade"

# What "running the image OLM says it should" means, as named jq helpers.
# shellcheck disable=SC2016  # $name and $version are jq parameters, not shell expansions
image_predicates='
  def is_live: .metadata.deletionTimestamp == null;
  def digest_of($image): $image | split("@") | last;
  def containers: [.spec.template.spec.containers[] | {name, image}];
  def csv_containers($name):
    [.spec.install.spec.deployments[] | select(.name == $name)
     | .spec.template.spec.containers[] | {name, image}];
  def runs_image($image):
    any(.status.containerStatuses[]?;
      .image == $image and .ready and (.imageID | endswith(digest_of($image))));
  def runs_all($expected):
    .status.containerStatuses as $running
    | all($expected[]; . as $container
        | any($running[]?; .name == $container.name and .image == $container.image
            and .ready and (.imageID | endswith(digest_of($container.image)))));
'

# catalog_serves_target — reads a pod list on stdin.
catalog_serves_target() {
  jq -e --arg image "$target_image" \
    "$image_predicates"'
      any(.items[]; is_live and runs_image($image))
    ' > /dev/null
}

# deployment_matches_csv <deployment-json> <deployment-name>
deployment_matches_csv() {
  jq -e --arg name "$2" --slurpfile csv "${artifacts}/target-csv.json" \
    "$image_predicates"'
      containers as $running
      | ($csv[0] | csv_containers($name)) as $expected
      | ($expected | length) > 0
        and all($expected[]; . as $container | $running | index($container) != null)
    ' "$1" > /dev/null
}

# pods_match_deployment <pods-json> <deployment-json>
pods_match_deployment() {
  jq -e --slurpfile deployment "$2" \
    "$image_predicates"'
      $deployment[0].spec.template.spec.containers as $expected
      | any(.items[]; is_live and runs_all($expected))
    ' "$1" > /dev/null
}

save_diagnostics() {
  oc --request-timeout=15s -n "$ns" get subscription,installplan,csv,deployment -o yaml \
    > "${artifacts}/operator.yaml" || true
  oc --request-timeout=15s -n openshift-marketplace get catalogsource "$catalog" -o yaml \
    > "${artifacts}/catalog.yaml" || true
  oc --request-timeout=15s -n openshift-marketplace get pods -l "olm.catalogSource=${catalog}" -o json \
    > "${artifacts}/catalog-pods.json" || true
  oc --request-timeout=15s -n "$ns" get operatorcondition -o yaml \
    > "${artifacts}/operatorcondition.yaml" || true
  # Capture operator pod logs for crash diagnosis.
  for pod in $(oc --request-timeout=15s -n "$ns" get pods -o name 2>/dev/null || true); do
    local podname=${pod#pod/}
    oc --request-timeout=15s -n "$ns" logs "$pod" --tail=80 \
      > "${artifacts}/logs-${podname}.txt" 2>&1 || true
    oc --request-timeout=15s -n "$ns" logs "$pod" --previous --tail=80 \
      > "${artifacts}/logs-${podname}-previous.txt" 2>&1 || true
  done
}
# Prow signals a step timeout with SIGTERM, which is when these artifacts matter most.
trap save_diagnostics EXIT TERM INT

read -r source_csv < "${SHARED_DIR}/windows-upgrade-source-csv"

# Record source state for diagnostics.
echo "Source CSV: ${source_csv}"
echo "Target CSV: ${target_csv}"
echo "Catalog target image: ${target_image}"
oc --request-timeout=15s -n "$ns" get subscription "$subscription" -o json \
  > "${artifacts}/subscription-before.json"
oc --request-timeout=15s -n "$ns" get "csv/${source_csv}" -o yaml \
  > "${artifacts}/source-csv-before.yaml" || true
oc --request-timeout=15s -n "$ns" get deployment -o yaml \
  > "${artifacts}/source-deployments-before.yaml" || true
echo "Source operator pods before upgrade:"
oc --request-timeout=15s -n "$ns" get pods -o wide || true

# -------------------------------------------------------------------------
# 1. Patch the CatalogSource to serve the target FBC image.
# -------------------------------------------------------------------------
oc --request-timeout=15s -n openshift-marketplace patch catalogsource "$catalog" --type=merge \
  -p "$(jq -cn --arg image "$target_image" '{spec:{image:$image}}')"

deadline=$((SECONDS + 600))
until oc --request-timeout=15s -n openshift-marketplace get pods \
  -l "olm.catalogSource=${catalog}" -o json | catalog_serves_target; do
  if (( SECONDS >= deadline )); then
    echo "Target FBC image did not become ready" >&2
    exit 1
  fi
  sleep 10
done
oc wait -n openshift-marketplace "catalogsource/${catalog}" \
  --for='jsonpath={.status.connectionState.lastObservedState}=READY' --timeout=2m
echo "Catalog is READY and serving the target image"

# -------------------------------------------------------------------------
# 2. Uninstall the source operator (QE OCP-43832 approach).
#
# After an OCP payload upgrade, the source operator may crash on the new
# k8s version. OLM will not transition an in-place upgrade past
# Pending/OperatorConditionNotUpgradeable while the old operator holds
# Upgradeable=False and cannot clear it. The clean path is to delete
# the Subscription and CSV, then reinstall against the updated catalog.
# The OperatorGroup stays in place so OLM knows the target namespace.
# -------------------------------------------------------------------------
echo "Deleting source subscription"
oc --request-timeout=15s -n "$ns" delete subscription "$subscription" --ignore-not-found
echo "Deleting source CSV ${source_csv}"
oc --request-timeout=15s -n "$ns" delete csv "$source_csv" --ignore-not-found --wait=false
echo "Deleting source OperatorCondition"
oc --request-timeout=15s -n "$ns" delete operatorcondition "$subscription" --ignore-not-found 2>/dev/null || true
# Wait briefly for OLM to process the deletion.
sleep 15
echo "Operator pods after uninstall:"
oc --request-timeout=15s -n "$ns" get pods -o wide || true

# -------------------------------------------------------------------------
# 3. Reinstall against the updated catalog with Automatic approval.
# -------------------------------------------------------------------------
echo "Creating new subscription for ${subscription} from ${catalog}/${channel}"
cat <<EOF | oc apply -f -
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: "${subscription}"
  namespace: "${ns}"
spec:
  channel: "${channel}"
  installPlanApproval: Automatic
  name: "${subscription}"
  source: "${catalog}"
  sourceNamespace: openshift-marketplace
EOF

# -------------------------------------------------------------------------
# 4. Wait for the target CSV to reach Succeeded (up to 20 min).
# -------------------------------------------------------------------------
sleep 30  # give OLM time to create the CSV
deadline=$((SECONDS + 1200))
while true; do
  installed_csv=$(oc --request-timeout=15s -n "$ns" get subscription "$subscription" \
    -o jsonpath='{.status.installedCSV}' 2>/dev/null || true)
  csv_phase=""
  if [[ -n "$installed_csv" ]]; then
    csv_phase=$(oc --request-timeout=15s -n "$ns" get "csv/${installed_csv}" \
      -o jsonpath='{.status.phase}' 2>/dev/null || true)
  fi

  echo "Subscription installedCSV: ${installed_csv:-<pending>}  CSV phase: ${csv_phase:-<not set>}"

  if [[ "$installed_csv" == "$target_csv" && "$csv_phase" == "Succeeded" ]]; then
    echo "CSV ${target_csv} reached Succeeded"
    break
  fi

  if (( SECONDS >= deadline )); then
    echo "CSV did not reach Succeeded (installedCSV=${installed_csv}, phase=${csv_phase})" >&2
    oc --request-timeout=15s -n "$ns" get csv,subscription,pods -o wide >&2 || true
    exit 1
  fi
  sleep 15
done

oc --request-timeout=15s -n "$ns" get "csv/${target_csv}" -o json > "${artifacts}/target-csv.json"
installed_version=$(jq -er '.spec.version' "${artifacts}/target-csv.json")
if [[ "$installed_version" != "$target_version" ]]; then
  echo "Expected WMCO ${target_version}, but CSV ${target_csv} reports ${installed_version}" >&2
  exit 1
fi

# -------------------------------------------------------------------------
# 5. Verify the deployment matches the CSV and pods run the right images.
# -------------------------------------------------------------------------
# The CSV owns the Deployment names, so no step needs to assume they match the package name.
mapfile -t deployments < <(jq -r '.spec.install.spec.deployments[].name' "${artifacts}/target-csv.json")
if (( ${#deployments[@]} == 0 )); then
  echo "CSV ${target_csv} declares no deployments" >&2
  exit 1
fi
for deployment in "${deployments[@]}"; do
  oc -n "$ns" rollout status "deployment/${deployment}" --timeout=5m
  oc --request-timeout=15s -n "$ns" get "deployment/${deployment}" -o json \
    > "${artifacts}/deployment-${deployment}.json"
  deployment_matches_csv "${artifacts}/deployment-${deployment}.json" "$deployment"
  pod_selector=$(jq -er '
    .spec.selector.matchLabels | to_entries | map(.key + "=" + .value) | join(",") | select(length > 0)
  ' "${artifacts}/deployment-${deployment}.json")
  oc --request-timeout=15s -n "$ns" get pods -l "$pod_selector" -o json \
    > "${artifacts}/pods-${deployment}.json"
  pods_match_deployment "${artifacts}/pods-${deployment}.json" \
    "${artifacts}/deployment-${deployment}.json"
done

jq -n --arg source "$source_csv" --arg target "$target_csv" --arg version "$installed_version" \
  --slurpfile images "${SHARED_DIR}/fbc-images.json" '
    {sourceCSV: $source, targetCSV: $target, installedVersion: $version, fbcImages: $images[0]}
  ' | tee "${artifacts}/olm-upgrade-result.json" > "${SHARED_DIR}/windows-upgrade-olm-result.json"
