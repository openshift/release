#!/bin/bash
set -euo pipefail
umask 077

scratch=$(mktemp -d)
trap 'rm -rf "${scratch}"' EXIT
export OCM_CONFIG="${scratch}/ocm.json"
export GOOGLE_APPLICATION_CREDENTIALS="${CLUSTER_PROFILE_DIR}/osd-ccs-gcp.json"
if [[ -s "${CLUSTER_PROFILE_DIR}/sso-client-id" && -s "${CLUSTER_PROFILE_DIR}/sso-client-secret" ]]; then
  ocm login --url staging --client-id "$(<"${CLUSTER_PROFILE_DIR}/sso-client-id")" \
    --client-secret "$(<"${CLUSTER_PROFILE_DIR}/sso-client-secret")" >/dev/null
else
  ocm login --url staging --token "$(<"${CLUSTER_PROFILE_DIR}/ocm-token")" >/dev/null
fi

base="/api/clusters_mgmt/v1/clusters/$(<"${SHARED_DIR}/cluster-id")"
cluster=$(ocm get "${base}")
source_version=$(jq -er '.openshift_version | select(test("^4\\.22\\.[0-9]+$"))' <<<"${cluster}")
wif=$(<"${SHARED_DIR}/wif-config-id")
jq -e --arg wif "${wif}" '.state == "ready" and .cloud_provider.id == "gcp" and
  .gcp.authentication.id == $wif and
  ([.gcp_network.vpc_name, .gcp_network.control_plane_subnet, .gcp_network.compute_subnet] |
  all(type == "string" and length > 0))' <<<"${cluster}" >/dev/null
export KUBECONFIG="${scratch}/kubeconfig"
ocm get "${base}/credentials" | jq -er '.kubeconfig' > "${KUBECONFIG}"
cv() { oc get clusterversion version --request-timeout=30s -o json; }
cv | jq -e --arg source "${source_version}" '.status.history[0] | .version == $source and .state == "Completed"' >/dev/null

ocm gcp update wif-config "${wif}" --mode auto --version 5.0 --output-dir "${scratch}" >/dev/null 2>&1 || { echo "WIF update for 5.0 failed" >&2; exit 1; }
ocm gcp verify wif-config "${wif}" >/dev/null 2>&1 || { echo "WIF verification failed" >&2; exit 1; }
echo '{"channel":"candidate-5.0"}' | ocm patch "${base}" >/dev/null

# Channel changes are asynchronous. Select the newest 5.0 release offered by
# both control planes, excluding conditional updates and other target streams.
target=""
deadline=$((SECONDS + 900))
while (( SECONDS < deadline )); do
  version=$(cv)
  cluster=$(ocm get "${base}")
  targets=$(jq -nr --argjson cv "${version}" --argjson c "${cluster}" '
    select($cv.spec.channel == "candidate-5.0" and $c.channel == "candidate-5.0") |
    $c.version.available_upgrades[]? as $v |
    select($v | test("^5\\.0\\.[0-9]+([-+][A-Za-z0-9.-]+)?$")) |
    select(any($cv.status.availableUpdates[]?; .version == $v)) | $v')
  target=$(sort -V <<<"${targets}" | tail -1)
  [[ -n "${target}" ]] && break
  sleep 30
done
[[ -n "${target}" ]] || { echo "No joint 5.0 upgrade offer for ${source_version} on candidate-5.0"; exit 1; }
echo "Selected ${source_version} -> ${target} on candidate-5.0"

policies="${base}/upgrade_policies"
ocm get "${policies}" | jq -e '.total == 0' >/dev/null
policy_body() {
  jq -n --arg target "${target}" --arg start "$(date -u -d '+10 minutes' +%FT%TZ)" \
    '{schedule_type:"manual",upgrade_type:"OSD",version:$target,next_run:$start}'
}
policy_body > "${scratch}/policy"
if ! ocm post "${policies}" -p dryRun=true --body "${scratch}/policy" >"${scratch}/response" 2>&1; then
  # Only acknowledge the verified WIF prerequisite and staging test fixtures.
  # Unknown gates need review before any agreements are posted.
  sed -n '/^{/,/^}/p' "${scratch}/response" > "${scratch}/error.json"
  [[ -s "${scratch}/error.json" ]] || { echo "OCM dry run returned no structured gate details" >&2; exit 1; }
  jq -e '.details | type == "array" and length > 0 and all(.[];
    .kind == "VersionGate" and .version_raw_id_prefix == "5.0" and
    ((.label == "api.openshift.com/gate-wif" and .value == "5.0") or
     ((.label | test("^api\\.openshift\\.com/gate-test-only-ci-[a-z0-9]+$")) and
      (.description | startswith("OCM test only ci-")) and .value == "test-value" and
      .warning_message == "test warning message")))' "${scratch}/error.json" >/dev/null || {
    echo "OCM dry run failed or returned an unrecognized upgrade gate" >&2
    exit 1
  }
  jq -c '.details[] | {version_gate:{id:.id}}' "${scratch}/error.json" |
    while IFS= read -r agreement; do
      ocm post "${base}/gate_agreements" <<<"${agreement}" >/dev/null
    done
fi
policy_body > "${scratch}/policy"
ocm post "${policies}" -p dryRun=true --body "${scratch}/policy" >/dev/null
ocm post "${policies}" --body "${scratch}/policy" >/dev/null

record="${ARTIFACT_DIR}/upgrade.json"
jq --arg source "${source_version}" '{from:$source,to:.version,channel:"candidate-5.0",scheduled_utc:.next_run}' "${scratch}/policy" > "${record}"
deadline=$((SECONDS + 10800))
while (( SECONDS < deadline )); do
  if version=$(cv) && cluster=$(ocm get "${base}"); then
    history=$(jq -c --arg target "${target}" '.status.history[0] | select(.version == $target)' <<<"${version}")
    if [[ -n "${history}" ]]; then
      jq --argjson h "${history}" '. + {state:$h.state,started_utc:$h.startedTime,completed_utc:$h.completionTime}' "${record}" > "${scratch}/record"
      cp "${scratch}/record" "${record}"
      if jq -e '.state == "Completed" and .completionTime != null' <<<"${history}" >/dev/null &&
         jq -e --arg target "${target}" '.state == "ready" and .openshift_version == $target' <<<"${cluster}" >/dev/null; then
        printf '%s\n' "${target}" > "${SHARED_DIR}/osd-gcp-upgraded-to"
        cat "${record}"
        exit 0
      fi
    fi
  fi
  sleep 45
done
echo "Timed out waiting for OCM and CVO to confirm ${target}" >&2
exit 1
