#!/bin/bash
set -euo pipefail

ns=${SUB_INSTALL_NAMESPACE:?Set SUB_INSTALL_NAMESPACE to the operator installation namespace}
catalog=${SUB_SOURCE:?Set SUB_SOURCE to the CatalogSource backing the Subscription}
subscription=${SUB_PACKAGE:?Set SUB_PACKAGE to the subscribed package name}
source_series=${WMCO_SOURCE_VERSION_SERIES:?Set WMCO_SOURCE_VERSION_SERIES to the source WMCO major.minor}
selector=${WINDOWS_NODE_SELECTOR:?Set WINDOWS_NODE_SELECTOR to the Windows nodes under test}
node_count=${WINDOWS_NODE_COUNT:?Set WINDOWS_NODE_COUNT to the number of Windows nodes expected}
artifacts="${ARTIFACT_DIR}"

# What "a healthy Windows node" means, as named jq helpers. windows-upgrade-nodes-verify carries
# the same vocabulary, because the registry gives refs no way to share a library.
# shellcheck disable=SC2016  # $name and $version are jq parameters, not shell expansions
node_predicates='
  def annotation($name): .metadata.annotations[$name] // "";
  def wmco_version_pattern($version):
    "^" + ($version | split(".") | join("[.]")) + "(-[0-9a-f]+)?$";
  def is_schedulable: .spec.unschedulable != true;
  def is_ready: any(.status.conditions[]?; .type == "Ready" and .status == "True");
  def is_at_wmco_version($version):
    annotation("windowsmachineconfig.openshift.io/version") as $reported
    | $reported == annotation("windowsmachineconfig.openshift.io/desired-version")
      and ($reported | test(wmco_version_pattern($version)));
  def is_healthy_at($version): is_schedulable and is_ready and is_at_wmco_version($version);
'

# nodes_are_healthy <nodes-json> <wmco-version>
nodes_are_healthy() {
  jq -e --argjson size "$node_count" --arg version "$2" \
    "$node_predicates"'
      (.items | length) == $size and all(.items[]; is_healthy_at($version))
    ' "$1" > /dev/null
}

oc --request-timeout=15s -n "$ns" get subscription "$subscription" -o json \
  > "${artifacts}/subscription-before.json"
source_csv=$(jq -er --arg catalog "$catalog" \
  'select(.spec.source == $catalog and .status.installedCSV == .status.currentCSV) | .status.installedCSV' \
  "${artifacts}/subscription-before.json")
if [[ ! "$source_csv" =~ ^"${subscription}.v${source_series}."[0-9]+$ ]]; then
  echo "Expected a WMCO ${source_series}.x source CSV, got ${source_csv}" >&2
  exit 1
fi
source_version=${source_csv#"${subscription}.v"}
oc wait -n "$ns" "csv/${source_csv}" --for='jsonpath={.status.phase}=Succeeded' --timeout=2m
oc --request-timeout=15s -n "$ns" get "csv/${source_csv}" -o json > "${artifacts}/source-csv.json"
# The CSV owns the Deployment names, so no step needs to assume they match the package name.
mapfile -t deployments < <(jq -r '.spec.install.spec.deployments[].name' "${artifacts}/source-csv.json")
if (( ${#deployments[@]} == 0 )); then
  echo "CSV ${source_csv} declares no deployments" >&2
  exit 1
fi
for deployment in "${deployments[@]}"; do
  oc -n "$ns" rollout status "deployment/${deployment}" --timeout=5m
done

oc --request-timeout=15s get nodes -l "$selector" -o json > "${artifacts}/nodes-before.json"
if ! nodes_are_healthy "${artifacts}/nodes-before.json" "$source_version"; then
  echo "Expected ${node_count} ready, schedulable Windows nodes with matching WMCO ${source_version} annotations; see nodes-before.json" >&2
  exit 1
fi

# Freeze automatic approval before either transition starts.
oc -n "$ns" patch subscription "$subscription" --type=merge \
  -p '{"spec":{"installPlanApproval":"Manual"}}'
cp "${artifacts}/nodes-before.json" "${SHARED_DIR}/windows-upgrade-nodes-before.json"
printf '%s\n' "$source_csv" > "${SHARED_DIR}/windows-upgrade-source-csv"
