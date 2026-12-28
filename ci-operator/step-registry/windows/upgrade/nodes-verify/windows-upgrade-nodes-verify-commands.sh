#!/bin/bash
set -euo pipefail

target_version=${WMCO_TARGET_VERSION:?Set WMCO_TARGET_VERSION to the WMCO version the nodes must report}
selector=${WINDOWS_NODE_SELECTOR:?Set WINDOWS_NODE_SELECTOR to the Windows nodes under test}
mkdir -p "${ARTIFACT_DIR}/nodes-verify"
artifacts="${ARTIFACT_DIR}/nodes-verify"

# What "a healthy Windows node" means, as named jq helpers. windows-upgrade-baseline carries the
# same vocabulary, because the registry gives refs no way to share a library.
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
  def node_uids: [.items[].metadata.uid] | sort;
'

# original_nodes_recovered <nodes-json> — the same hosts, healthy, at the expected version.
# An upgrade that silently replaced a host would pass a count check, so compare identities.
original_nodes_recovered() {
  jq -e --slurpfile before "${artifacts}/nodes-before.json" --arg version "$target_version" \
    "$node_predicates"'
      node_uids == ($before[0] | node_uids)
      and all(.items[]; is_healthy_at($version))
    ' "$1" > /dev/null
}

save_diagnostics() {
  oc --request-timeout=15s get nodes -l "$selector" -o yaml > "${artifacts}/nodes-last.yaml" || true
}
# Prow signals a step timeout with SIGTERM, which is when these artifacts matter most.
trap save_diagnostics EXIT TERM INT

cp "${SHARED_DIR}/windows-upgrade-nodes-before.json" "${artifacts}/nodes-before.json"

# WMCO reconfigures Windows nodes one at a time, and each node drains, swaps services and
# usually reboots, so budget for the whole pool rather than a single host.
deadline=$((SECONDS + 2700))
until oc --request-timeout=15s get nodes -l "$selector" -o json > "${artifacts}/nodes-after.json" &&
  original_nodes_recovered "${artifacts}/nodes-after.json"; do
  if (( SECONDS >= deadline )); then
    echo "The original Windows nodes did not recover at WMCO ${target_version}" >&2
    exit 1
  fi
  sleep 15
done

jq -n --arg version "$target_version" --slurpfile nodes "${artifacts}/nodes-after.json" '
  {wmcoVersion: $version, nodeUIDs: [$nodes[0].items[].metadata.uid]}
' > "${artifacts}/nodes-verify-result.json"
