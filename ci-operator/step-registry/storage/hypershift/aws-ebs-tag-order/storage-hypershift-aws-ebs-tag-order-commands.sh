#!/bin/bash

# Live regression check: reordering the HostedCluster AWS resource tags must not
# roll out the AWS EBS CSI driver controller, while a real tag change and a tag
# removal must still reach freshly provisioned EBS volumes.
#
# It runs against the disposable HyperShift guest that this job created. On the
# management cluster it only reads and patches this job's HostedCluster and reads
# its control plane namespace. In the guest it only creates and deletes objects
# whose names carry this run's token.
#
# Exit codes: 0 PASS, 1 FAIL (regression or failed positive control or cleanup),
# 2 INCONCLUSIVE (a precondition for a verdict could not be shown).
# Only scrubbed summaries are written to ${ARTIFACT_DIR}/aws-ebs-tag-order.

set -euo pipefail
shopt -s inherit_errexit
set -o errtrace

readonly HC_NAMESPACE="clusters"
readonly CONTROLLER_DEPLOYMENT="aws-ebs-csi-driver-controller"
readonly DRIVER_CONTAINER="csi-driver"
readonly OPERATOR_DEPLOYMENT="aws-ebs-csi-driver-operator"
readonly OPERATOR_CONTAINER="aws-ebs-csi-driver-operator"
readonly EBS_PROVISIONER="ebs.csi.aws.com"
readonly MAX_HOSTEDCLUSTER_TAGS=25
readonly OWNER_LABEL="ci.openshift.io/aws-ebs-tag-order"
# Return codes of provision_volume and check_volume_tags.
readonly RC_NOT_BOUND=10 RC_NOT_OWNED=11 RC_TAGS_MISMATCH=12 RC_NOT_DESCRIBED=13 RC_API_ERROR=14

readonly MGMT_KUBECONFIG="${SHARED_DIR}/kubeconfig"
readonly GUEST_KUBECONFIG="${SHARED_DIR}/nested_kubeconfig"
readonly OUT="${ARTIFACT_DIR}/aws-ebs-tag-order"

PROPAGATION_TIMEOUT="${TAG_ORDER_PROPAGATION_TIMEOUT:-600}"
ROLLOUT_TIMEOUT="${TAG_ORDER_ROLLOUT_TIMEOUT:-900}"
SETTLE_SECONDS="${TAG_ORDER_SETTLE_SECONDS:-300}"
SAMPLE_INTERVAL="${TAG_ORDER_SAMPLE_INTERVAL:-30}"
STABLE_SAMPLES="${TAG_ORDER_STABLE_SAMPLES:-3}"
VOLUME_TIMEOUT="${TAG_ORDER_VOLUME_TIMEOUT:-600}"
CLEANUP_TIMEOUT="${TAG_ORDER_CLEANUP_TIMEOUT:-600}"

RESULT=""
REASON=""
PHASE="00-preflight"
CASE="digest"
ERR_LINE=""
TAGS_DIRTY=false
SC_CREATED=false
NS_CREATED=false
NS_UID=""
SC_UID=""
CONTROLLER_LAST_READ=""
OWNED_PROBLEM=""
OWNED_RETRYABLE=false
VOLUME_DETAIL=""
CLEANUP_OK=true
CLEANUP_PROBLEMS=""
# pending until the exit cleanup verified the test-owned objects: verified, failed or not-needed.
CLEANUP_STATE="pending"
declare -a PVCS=()
declare -A PVC_PV=() PVC_VOL=() PVC_DONE=() PVC_UID=()
declare -A CASE_STATUS=() CASE_MESSAGE=()
readonly CASE_ORDER=(digest preflight baseline propagation no-rollout positive-control restore cleanup)
declare -A CASE_TITLE=(
  [digest]="running aws-ebs-csi-driver-operator image is the image built by this job"
  [preflight]="pre-test tags, operator input, controller and CI AWS identity are settled and observable"
  [baseline]="adding test tags rolls out the controller and reaches a fresh EBS volume"
  [propagation]="reversed tag order reaches the operator input unchanged"
  [no-rollout]="reversed tag order does not roll out the controller"
  [positive-control]="changing and removing test tags rolls out and reaches a fresh EBS volume"
  [restore]="test-owned tags are restored"
  [cleanup]="test-owned PVCs, PVs and EBS volumes are deleted"
)

log() {
  printf '%s [%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${PHASE}" "$*"
}

now() {
  date +%s
}

# Sleep in the background so that TERM and INT traps run without delay.
nap() {
  sleep "$1" &
  wait "$!"
}

sha256() {
  sha256sum | cut -c1-64
}

# oc errors can name API endpoints, so they go to a private file and only a
# category is ever logged.
mgmt() {
  oc --kubeconfig="${MGMT_KUBECONFIG}" --request-timeout=60s "$@" 2> "${WORK}/oc.err"
}

guest() {
  oc --kubeconfig="${GUEST_KUBECONFIG}" --request-timeout=60s "$@" 2> "${WORK}/oc.err"
}

oc_error_category() {
  # Only the apiserver NotFound status proves absence; other errors may merely mention "not found".
  if grep -qF '(NotFound)' "${WORK}/oc.err" 2> /dev/null; then
    echo notfound
  elif grep -qiE 'forbidden|unauthorized' "${WORK}/oc.err" 2> /dev/null; then
    echo forbidden
  elif grep -qiE 'timeout|deadline|connection|no such host|EOF' "${WORK}/oc.err" 2> /dev/null; then
    echo unreachable
  elif grep -qiE 'denied|invalid|conflict|test operation' "${WORK}/oc.err" 2> /dev/null; then
    echo rejected
  else
    echo error
  fi
}

# selector_of FILE prints the matchLabels selector of a Deployment.
selector_of() {
  jq -r '.spec.selector.matchLabels // {} | to_entries | map("\(.key)=\(.value)") | join(",")' "$1"
}

# write_patch CURRENT NEW writes a JSON patch that replaces the HostedCluster
# tags only if they still equal CURRENT.
write_patch() {
  jq -n --slurpfile cur "$1" --slurpfile new "$2" '
    [{op: "test", path: "/spec/platform/aws/resourceTags", value: $cur[0]},
     {op: "replace", path: "/spec/platform/aws/resourceTags", value: $new[0]}]' > "${WORK}/patch.json"
}

record_case() {
  CASE_STATUS[$1]="$2"
  CASE_MESSAGE[$1]="${3:-}"
}

# note KEY JSON merges a scrubbed observation into the current phase artifact.
note() {
  local file="${OUT}/phase-${PHASE}.json"
  [[ -s "${file}" ]] || echo '{}' > "${file}"
  jq --arg k "$1" --argjson v "$2" '.[$k] = $v' "${file}" > "${file}.tmp"
  mv "${file}.tmp" "${file}"
}

conclude() {
  RESULT="$1"
  REASON="$2"
  log "${RESULT}: ${REASON}"
  case "${RESULT}" in
    PASS) exit 0 ;;
    FAIL) exit 1 ;;
    *) exit 2 ;;
  esac
}

fail() {
  record_case "${CASE}" failed "FAIL: $*"
  conclude FAIL "$*"
}

inconclusive() {
  record_case "${CASE}" failed "INCONCLUSIVE: $*"
  conclude INCONCLUSIVE "$*"
}

pass_case() {
  record_case "${CASE}" passed "$*"
  log "passed: ${CASE_TITLE[${CASE}]}"
}

# ---------------------------------------------------------------------------
# Tag lists. The HostedCluster list is kept as stored; comparisons use key and
# value in order.
# ---------------------------------------------------------------------------

readonly JQ_DEFS='
  def kv: map({key: .key, value: .value});
  def operator_input: kv | map(select(.key | startswith("kubernetes.io") | not));
  def is_test($p): .key | startswith($p);
  def scrub($p): {testTags: map(select(is_test($p)) | {key: .key, value: .value}),
                  otherTagCount: (map(select(is_test($p) | not)) | length)};
'

# scrub_tags FILE prints test tags in order and a count of the other tags.
scrub_tags() {
  jq -c --arg p "${KEY_PREFIX}" "${JQ_DEFS}"' kv | scrub($p)' "$1"
}

# other_tags_sha FILE hashes the entries that do not belong to this test.
other_tags_sha() {
  jq -S -c --arg p "${KEY_PREFIX}" "${JQ_DEFS}"' map(select(is_test($p) | not))' "$1" | sha256
}

# read_infra_tags [ATTEMPTS] writes the guest Infrastructure tags, the operator
# input, to infra-tags.json.
read_infra_tags() {
  local attempt
  for (( attempt = 1; attempt <= ${1:-3}; attempt++ )); do
    if guest get infrastructure cluster -o json |
         jq "${JQ_DEFS}"' .status.platformStatus.aws.resourceTags // [] | kv' > "${WORK}/infra-tags.json"; then
      return 0
    fi
    (( attempt < ${1:-3} )) && nap 10
  done
  return 1
}

# hc_get reads this job's HostedCluster and its tag list. Callers handle failure.
hc_get() {
  mgmt -n "${HC_NAMESPACE}" get hostedcluster "${CLUSTER_NAME}" -o json > "${WORK}/hc.json" || return 1
  jq -e '.spec.platform.aws.resourceTags // [] | arrays' "${WORK}/hc.json" > "${WORK}/hc-tags.json" || return 1
}

# compare_order OBSERVED DESIRED prints exact, reordered or different.
compare_order() {
  jq -n -r --slurpfile o "$1" --slurpfile d "$2" '
    if $o[0] == $d[0] then "exact"
    elif ($o[0] | sort_by(.key, .value)) == ($d[0] | sort_by(.key, .value)) then "reordered"
    else "different" end'
}

# build_tags NAME KEY=VALUE... writes the original list followed by the test tags.
build_tags() {
  local name="$1" pair entries='[]'
  shift
  for pair in "$@"; do
    entries="$(jq -c --arg k "${pair%%=*}" --arg v "${pair#*=}" '. + [{key: $k, value: $v}]' <<< "${entries}")"
  done
  jq -c --argjson add "${entries}" '. + $add' "${WORK}/original-tags.json" > "${WORK}/desired-${name}.json"
}

# apply_tags NAME patches the HostedCluster to desired-NAME.json, guarded by a
# JSON patch test of the current list, and checks what the API server stored.
apply_tags() {
  local name="$1" desired="${WORK}/desired-$1.json" attempt stored_order
  for attempt in 1 2; do
    if ! hc_get; then
      log "reading the HostedCluster failed ($(oc_error_category))"
      nap "${SAMPLE_INTERVAL}"
      continue
    fi
    if ! jq -e --slurpfile orig "${WORK}/original-tags.json" --arg p "${KEY_PREFIX}" \
           '.[0:($orig[0] | length)] == $orig[0] and all(.[($orig[0] | length):][]; .key | startswith($p))' \
           "${WORK}/hc-tags.json" > /dev/null; then
      inconclusive "HostedCluster tags not owned by this test changed during the test"
    fi
    write_patch "${WORK}/hc-tags.json" "${desired}"
    # Marked before the call: a client timeout may hide a change the server applied.
    TAGS_DIRTY=true
    if mgmt -n "${HC_NAMESPACE}" patch hostedcluster "${CLUSTER_NAME}" --type=json \
         --patch-file="${WORK}/patch.json" -o json > "${WORK}/hc-patched.json"; then
      jq '.spec.platform.aws.resourceTags // []' "${WORK}/hc-patched.json" > "${WORK}/hc-stored.json"
      jq "${JQ_DEFS} kv" "${WORK}/hc-stored.json" > "${WORK}/hc-stored-kv.json"
      jq "${JQ_DEFS} kv" "${desired}" > "${WORK}/desired-kv.json"
      stored_order="$(compare_order "${WORK}/hc-stored-kv.json" "${WORK}/desired-kv.json")"
      note "hostedClusterStored-${name}" "$(jq -c --arg o "${stored_order}" '{order: $o} + .' <<< "$(scrub_tags "${WORK}/hc-stored.json")")"
      if [[ "${stored_order}" != "exact" ]]; then
        inconclusive "the API server stored the ${name} tag list ${stored_order} from the request"
      fi
      log "HostedCluster tags set to the ${name} list"
      return 0
    fi
    log "HostedCluster tag update attempt ${attempt} was rejected ($(oc_error_category))"
    nap "${SAMPLE_INTERVAL}"
  done
  inconclusive "the HostedCluster tag update to the ${name} list was rejected"
}

# wait_propagated NAME waits until the hosted control plane and the guest
# Infrastructure, the operator's input, carry desired-NAME.json in order.
wait_propagated() {
  local name="$1" deadline hcp_order="" infra_order=""
  rm -f "${WORK}/hcp-tags.json" "${WORK}/infra-tags.json"
  jq "${JQ_DEFS} kv" "${WORK}/desired-${name}.json" > "${WORK}/want-hcp.json"
  jq "${JQ_DEFS} operator_input" "${WORK}/desired-${name}.json" > "${WORK}/want-infra.json"
  deadline=$(( $(now) + PROPAGATION_TIMEOUT ))
  while (( $(now) < deadline )); do
    if mgmt -n "${HCP_NAMESPACE}" get hostedcontrolplane "${CLUSTER_NAME}" -o json |
         jq "${JQ_DEFS}"' .spec.platform.aws.resourceTags // [] | kv' > "${WORK}/hcp-tags.json" &&
       read_infra_tags 1; then
      hcp_order="$(compare_order "${WORK}/hcp-tags.json" "${WORK}/want-hcp.json")"
      infra_order="$(compare_order "${WORK}/infra-tags.json" "${WORK}/want-infra.json")"
      if [[ "${hcp_order}" == "exact" && "${infra_order}" == "exact" ]]; then
        break
      fi
    fi
    nap "${SAMPLE_INTERVAL}"
  done
  note "propagation-${name}" "$(jq -n -c --arg h "${hcp_order:-unread}" --arg i "${infra_order:-unread}" \
    --argjson hcp "$(scrub_tags "${WORK}/hcp-tags.json" 2> /dev/null || echo null)" \
    --argjson infra "$(scrub_tags "${WORK}/infra-tags.json" 2> /dev/null || echo null)" \
    '{hostedControlPlane: ({order: $h} + ($hcp // {})), guestInfrastructure: ({order: $i} + ($infra // {}))}')"
  if [[ "${hcp_order}" == "exact" && "${infra_order}" == "exact" ]]; then
    log "the ${name} list reached the hosted control plane and the guest Infrastructure in order"
    return 0
  fi
  PROPAGATION_DETAIL="hosted control plane ${hcp_order:-unread}, guest Infrastructure ${infra_order:-unread}"
  return 1
}

# ---------------------------------------------------------------------------
# Controller Deployment observations.
# ---------------------------------------------------------------------------

readonly JQ_VOLUME='
  def vtags: (.Tags // []) | map({key: .Key, value: .Value}) | from_entries;
  def owned($pv; $pvc; $ns; $infra): vtags as $t
    | $pv != "" and $t["CSIVolumeName"] == $pv and $t["kubernetes.io/created-for/pvc/name"] == $pvc
      and $t["kubernetes.io/created-for/pvc/namespace"] == $ns
      and $t["kubernetes.io/cluster/" + $infra] == "owned";
'

readonly JQ_SNAPSHOT='
  def identity: {generation, observedGeneration, revision, specHash, extraTags, templateSha256,
                 currentReplicaSet: (if .currentReplicaSet == null then null
                                     else .currentReplicaSet | {name, uid, revision, podTemplateHash} end),
                 replicaSetUids: [.replicaSets[].uid]};
  def settled: . as $s
    | ($s.currentReplicaSet != null)
      and ($s.observedGeneration == $s.generation)
      and ($s.updatedReplicas == $s.replicas) and ($s.readyReplicas == $s.replicas)
      and ($s.availableReplicas == $s.replicas) and ($s.unavailableReplicas == 0)
      and all($s.replicaSets[] | select(.uid != $s.currentReplicaSet.uid); .replicas == 0 and .statusReplicas == 0)
      and ($s.podTemplateHashes == [$s.currentReplicaSet.podTemplateHash]);
  def pairs: (.extraTags[0] // "")
    | if . == "" then [] else split(",") | map(capture("^(?<key>[^=]*)=(?<value>.*)$") // {key: ., value: null}) end;
'

# controller_snapshot FILE records the controller Deployment, its ReplicaSets and pods.
controller_snapshot() {
  local out="$1" sel tsha nsha esha
  mgmt -n "${HCP_NAMESPACE}" get deployment "${CONTROLLER_DEPLOYMENT}" -o json > "${WORK}/dep.json" 2> /dev/null || return 1
  sel="$(selector_of "${WORK}/dep.json")"
  [[ -n "${sel}" ]] || return 1
  mgmt -n "${HCP_NAMESPACE}" get replicaset -l "${sel}" -o json > "${WORK}/rs.json" 2> /dev/null || return 1
  mgmt -n "${HCP_NAMESPACE}" get pods -l "${sel}" -o json > "${WORK}/pods.json" 2> /dev/null || return 1
  tsha="$(jq -S -c '.spec.template' "${WORK}/dep.json" | sha256)"
  nsha="$(jq -S -c --arg c "${DRIVER_CONTAINER}" \
    '.spec.template | (.spec.containers[] | select(.name == $c) | .args) |= map(select(startswith("--extra-tags=") | not))' \
    "${WORK}/dep.json" | sha256)"
  esha="$(jq -j --arg c "${DRIVER_CONTAINER}" \
    '[.spec.template.spec.containers[] | select(.name == $c) | .args[]? | select(startswith("--extra-tags="))] | join("\n")' \
    "${WORK}/dep.json" | sha256)"
  jq -n --slurpfile d "${WORK}/dep.json" --slurpfile r "${WORK}/rs.json" --slurpfile p "${WORK}/pods.json" \
    --arg c "${DRIVER_CONTAINER}" --arg tsha "${tsha}" --arg nsha "${nsha}" --arg esha "${esha}" '
    $d[0] as $dep | $dep.metadata.uid as $uid
    | ($dep.metadata.annotations["deployment.kubernetes.io/revision"] // "") as $rev
    | ([$r[0].items[] | select(any(.metadata.ownerReferences[]?; .uid == $uid))
        | {name: .metadata.name, uid: .metadata.uid,
           revision: (.metadata.annotations["deployment.kubernetes.io/revision"] // ""),
           podTemplateHash: (.metadata.labels["pod-template-hash"] // ""),
           replicas: (.spec.replicas // 0), statusReplicas: (.status.replicas // 0)}]
       | sort_by(.revision | tonumber? // 0)) as $rss
    | {generation: $dep.metadata.generation,
       observedGeneration: ($dep.status.observedGeneration // 0),
       revision: $rev,
       specHash: ($dep.metadata.annotations["operator.openshift.io/spec-hash"] // ""),
       extraTags: [$dep.spec.template.spec.containers[] | select(.name == $c) | .args[]?
                   | select(startswith("--extra-tags=")) | ltrimstr("--extra-tags=")],
       extraTagsSha256: $esha,
       templateSha256: $tsha,
       templateWithoutExtraTagsSha256: $nsha,
       replicas: ($dep.spec.replicas // 1),
       updatedReplicas: ($dep.status.updatedReplicas // 0),
       readyReplicas: ($dep.status.readyReplicas // 0),
       availableReplicas: ($dep.status.availableReplicas // 0),
       unavailableReplicas: ($dep.status.unavailableReplicas // 0),
       replicaSets: $rss,
       currentReplicaSet: (first($rss[] | select(.revision == $rev)) // null),
       podTemplateHashes: ([$p[0].items[] | select((.status.phase // "") as $ph | $ph != "Succeeded" and $ph != "Failed")
                            | .metadata.labels["pod-template-hash"] // ""] | unique)}' > "${out}"
}

# snapshot_retry FILE tolerates short API hiccups.
snapshot_retry() {
  local attempt
  for attempt in 1 2 3; do
    controller_snapshot "$1" && return 0
    nap 10
  done
  return 1
}

# scrub_snapshot FILE keeps identities and counts, and only test-owned extra tags.
scrub_snapshot() {
  jq -c --arg p "${KEY_PREFIX}" "${JQ_SNAPSHOT}"'
    {generation, observedGeneration, revision, specHash, extraTagsSha256,
     extraTagsArguments: (.extraTags | length),
     extraTags: {testPairsInOrder: [pairs[] | select(.key | startswith($p))],
                 otherPairCount: ([pairs[] | select(.key | startswith($p) | not)] | length)},
     replicas, updatedReplicas, readyReplicas, availableReplicas,
     currentReplicaSet, replicaSets: [.replicaSets[] | {name, uid, revision, podTemplateHash, replicas}]}' "$1"
}

# tags_match MODE FILE checks the test pairs in the controller --extra-tags.
tags_match() {
  jq -e --arg mode "$1" --arg p "${KEY_PREFIX}" --arg ka "${KEY_A}" --arg kb "${KEY_B}" \
    --arg va "${VALUE_A}" --arg vb "${VALUE_B}" --arg vc "${VALUE_A_CHANGED}" "${JQ_SNAPSHOT}"'
    (.extraTags | length) as $n | [pairs[] | select(.key | startswith($p))] as $t
    | if $mode == "any" then $n <= 1
      elif $mode == "clean" then $n <= 1 and ($t | length) == 0
      elif $mode == "added" then $n == 1 and ($t | sort_by(.key)) == [{key: $ka, value: $va}, {key: $kb, value: $vb}]
      elif $mode == "changed" then $n == 1 and $t == [{key: $ka, value: $vc}]
      else false end' "$2" > /dev/null
}

# newer_than BASE SNAPSHOT is true when SNAPSHOT is a later rollout than BASE.
newer_than() {
  jq -e -n --slurpfile b "$1" --slurpfile c "$2" \
    '$c[0].generation > $b[0].generation and $c[0].currentReplicaSet.uid != $b[0].currentReplicaSet.uid' > /dev/null
}

# controller_timeout MODE SNAPSHOT WHAT concludes after wait_controller timed out:
# INCONCLUSIVE when the latest read failed (the last snapshot is stale or missing)
# or when the Deployment got the expected --extra-tags but did not settle; FAIL
# only when the latest read is current and lacks the expected --extra-tags.
controller_timeout() {
  note "controllerAtTimeout" "$(scrub_snapshot "$2" 2> /dev/null || echo null)"
  if [[ "${CONTROLLER_LAST_READ}" != ok || ! -s "$2" ]]; then
    inconclusive "the controller Deployment could not be read at the end of the ${ROLLOUT_TIMEOUT}s wait, so its current $3 --extra-tags are unknown"
  fi
  if tags_match "$1" "$2"; then
    inconclusive "the controller got the $3 --extra-tags but its rollout did not settle within ${ROLLOUT_TIMEOUT}s"
  fi
  fail "the controller Deployment did not get the $3 --extra-tags within ${ROLLOUT_TIMEOUT}s"
}

# wait_controller MODE BASE OUT waits until the controller is rolled out with
# test tags matching MODE, newer than BASE (unless empty), and then unchanged
# for STABLE_SAMPLES consecutive samples.
wait_controller() {
  local mode="$1" base="$2" out="$3" deadline stable=0 previous="" current
  CONTROLLER_LAST_READ=""
  deadline=$(( $(now) + ROLLOUT_TIMEOUT ))
  while (( $(now) < deadline )); do
    if controller_snapshot "${WORK}/snap.json"; then
      CONTROLLER_LAST_READ=ok
      cp "${WORK}/snap.json" "${out}"
      if jq -e "${JQ_SNAPSHOT} settled" "${WORK}/snap.json" > /dev/null && tags_match "${mode}" "${WORK}/snap.json" &&
         { [[ -z "${base}" ]] || newer_than "${base}" "${WORK}/snap.json"; }; then
        current="$(jq -c "${JQ_SNAPSHOT} identity" "${WORK}/snap.json")"
        if [[ "${current}" == "${previous}" ]]; then
          stable=$(( stable + 1 ))
        else
          stable=1
          previous="${current}"
        fi
        if (( stable >= STABLE_SAMPLES )); then
          return 0
        fi
      else
        stable=0
        previous=""
      fi
    else
      # An unobserved interval cannot count towards consecutive stable samples.
      CONTROLLER_LAST_READ=failed
      stable=0
      previous=""
    fi
    nap "${SAMPLE_INTERVAL}"
  done
  return 1
}

# ---------------------------------------------------------------------------
# Operator image.
# ---------------------------------------------------------------------------

operator_digest_check() {
  local sel
  mgmt -n "${HCP_NAMESPACE}" get deployment "${OPERATOR_DEPLOYMENT}" -o json > "${WORK}/op-dep.json" 2> /dev/null || return 1
  sel="$(selector_of "${WORK}/op-dep.json")"
  [[ -n "${sel}" ]] || return 1
  mgmt -n "${HCP_NAMESPACE}" get pods -l "${sel}" -o json > "${WORK}/op-pods.json" 2> /dev/null || return 1
  jq -n --slurpfile d "${WORK}/op-dep.json" --slurpfile p "${WORK}/op-pods.json" \
    --arg c "${OPERATOR_CONTAINER}" --arg want "${EXPECTED_DIGEST}" '
    def digest: [capture("(?<d>sha256:[0-9a-f]{64})$").d] | first // "";
    ([$d[0].spec.template.spec.containers[] | select(.name == $c) | .image | digest] | first // "") as $spec
    | [$p[0].items[] | select(.metadata.deletionTimestamp == null and .status.phase == "Running")
       | [.status.containerStatuses[]? | select(.name == $c)] as $s
       | {uid: .metadata.uid, phase: .status.phase,
          ready: ([$s[] | .ready] | first // false),
          restarts: ([$s[] | .restartCount] | first // 0),
          digest: ([$s[] | .imageID | digest] | first // "")}] as $pods
    | {expectedDigest: $want, deploymentDigest: $spec, pods: $pods,
       match: ($spec == $want and ($pods | length) > 0 and all($pods[]; .digest == $want and .ready))}' > "${WORK}/operator.json"
  jq -e '.match' "${WORK}/operator.json" > /dev/null
}

# ---------------------------------------------------------------------------
# AWS volume checks. Raw AWS output and errors are never logged.
# ---------------------------------------------------------------------------

aws_error_category() {
  if grep -q 'InvalidVolume.NotFound' "${WORK}/aws.err"; then
    echo notfound
  elif grep -qE 'UnauthorizedOperation|AccessDenied|AuthFailure|InvalidClientTokenId|ExpiredToken' "${WORK}/aws.err"; then
    echo unauthorized
  elif grep -qE 'RequestLimitExceeded|Throttling' "${WORK}/aws.err"; then
    echo throttled
  else
    echo error
  fi
}

# volume_state VOLUME writes {State, Tags} to vol.json and prints present,
# notfound, unauthorized, throttled or error.
volume_state() {
  if aws ec2 describe-volumes --region "${HC_REGION}" --output json --volume-ids "$1" \
       --query 'Volumes[0].{State: State, Tags: Tags}' > "${WORK}/vol.json" 2> "${WORK}/aws.err"; then
    if jq -e '.State == "deleted"' "${WORK}/vol.json" > /dev/null; then
      echo notfound
    else
      echo present
    fi
  else
    aws_error_category
  fi
}

volume_ref() {
  printf 'sha256:%s' "$(printf '%s' "$1" | sha256 | cut -c1-12)"
}

# check_volume_tags PVC EXPECTATION evaluates the tags on the PVC's EBS volume.
check_volume_tags() {
  local pvc="$1" expectation="$2" state="" deadline
  deadline=$(( $(now) + 120 ))
  while (( $(now) < deadline )); do
    state="$(volume_state "${PVC_VOL[${pvc}]}")"
    [[ "${state}" == "present" ]] && break
    nap 10
  done
  if [[ "${state}" != "present" ]]; then
    note "volume-${pvc}" "$(jq -n -c --arg s "${state}" --arg v "$(volume_ref "${PVC_VOL[${pvc}]}")" '{volume: $v, describe: $s}')"
    return "${RC_NOT_DESCRIBED}"
  fi
  jq -c --arg pvc "${pvc}" --arg ns "${TEST_NAMESPACE}" --arg pv "${PVC_PV[${pvc}]}" --arg infra "${INFRA_ID}" \
    --arg vref "$(volume_ref "${PVC_VOL[${pvc}]}")" --arg mode "${expectation}" \
    --arg ka "${KEY_A}" --arg kb "${KEY_B}" --arg va "${VALUE_A}" --arg vb "${VALUE_B}" --arg vc "${VALUE_A_CHANGED}" \
    --argjson other "$(jq -c --arg p "${KEY_PREFIX}" "${JQ_SNAPSHOT}"' [pairs[] | select(.key | startswith($p) | not)]' "${WORK}/controller-current.json")" "${JQ_VOLUME}"'
    vtags as $t | owned($pv; $pvc; $ns; $infra) as $owned
    | (if $mode == "added" then $t[$ka] == $va and $t[$kb] == $vb
       else $t[$ka] == $vc and ($t | has($kb) | not) end) as $met
    | {pvc: $pvc, pv: $pv, volume: $vref, state: .State, ownershipProven: $owned, expectation: $mode,
       testTags: {($ka): $t[$ka], ($kb): $t[$kb]}, expectationMet: $met,
       otherExtraTagsPresent: all($other[]; $t[.key] == .value), otherExtraTagCount: ($other | length)}' \
    "${WORK}/vol.json" > "${WORK}/volume-${pvc}.json" || return "${RC_NOT_DESCRIBED}"
  note "volume-${pvc}" "$(cat "${WORK}/volume-${pvc}.json")"
  jq -e '.ownershipProven' "${WORK}/volume-${pvc}.json" > /dev/null || return "${RC_NOT_OWNED}"
  jq -e '.expectationMet' "${WORK}/volume-${pvc}.json" > /dev/null || return "${RC_TAGS_MISMATCH}"
  return 0
}

ensure_test_storage() {
  if [[ "${NS_CREATED}" != true ]]; then
    jq -n --arg name "${TEST_NAMESPACE}" --arg l "${OWNER_LABEL}" --arg token "${RUN_TOKEN}" \
      '{apiVersion: "v1", kind: "Namespace", metadata: {name: $name, labels: {($l): $token}}}' > "${WORK}/ns.json"
    # Marked before the call; cleanup deletes it only after proving this run's label and UID.
    NS_CREATED=true
    NS_UID="$(guest create -f "${WORK}/ns.json" -o jsonpath='{.metadata.uid}')"
  fi
  if [[ "${SC_CREATED}" != true ]]; then
    guest get storageclass gp3-csi -o json > "${WORK}/gp3.json"
    jq -e --arg p "${EBS_PROVISIONER}" '.provisioner == $p' "${WORK}/gp3.json" > /dev/null ||
      inconclusive "the gp3-csi StorageClass is not served by ${EBS_PROVISIONER}"
    jq -n --slurpfile g "${WORK}/gp3.json" --arg name "${TEST_STORAGECLASS}" --arg l "${OWNER_LABEL}" \
      --arg token "${RUN_TOKEN}" --arg p "${EBS_PROVISIONER}" '
      {apiVersion: "storage.k8s.io/v1", kind: "StorageClass",
       metadata: {name: $name, labels: {($l): $token}},
       provisioner: $p, parameters: ($g[0].parameters // {}),
       reclaimPolicy: "Delete", volumeBindingMode: "Immediate", allowVolumeExpansion: false}' > "${WORK}/sc.json"
    SC_CREATED=true
    SC_UID="$(guest create -f "${WORK}/sc.json" -o jsonpath='{.metadata.uid}')"
  fi
}

# provision_volume PVC creates a PVC that binds immediately and records its PV
# and EBS volume. Returns one of the RC_* codes on failure.
provision_volume() {
  local pvc="$1" deadline phase=""
  jq -n --arg name "${pvc}" --arg ns "${TEST_NAMESPACE}" --arg sc "${TEST_STORAGECLASS}" \
    --arg l "${OWNER_LABEL}" --arg token "${RUN_TOKEN}" '
    {apiVersion: "v1", kind: "PersistentVolumeClaim",
     metadata: {name: $name, namespace: $ns, labels: {($l): $token}},
     spec: {accessModes: ["ReadWriteOnce"], storageClassName: $sc, resources: {requests: {storage: "1Gi"}}}}' \
    > "${WORK}/pvc.json"
  # Tracked before the call so that cleanup covers a create the server applied.
  PVC_PV[${pvc}]=""
  PVC_VOL[${pvc}]=""
  PVC_UID[${pvc}]=""
  PVCS+=("${pvc}")
  PVC_UID[${pvc}]="$(guest create -f "${WORK}/pvc.json" -o jsonpath='{.metadata.uid}')" || return "${RC_API_ERROR}"
  deadline=$(( $(now) + VOLUME_TIMEOUT ))
  while (( $(now) < deadline )); do
    phase="$(guest -n "${TEST_NAMESPACE}" get pvc "${pvc}" -o jsonpath='{.status.phase}' 2> /dev/null || true)"
    [[ "${phase}" == "Bound" ]] && break
    nap 10
  done
  if [[ "${phase}" != "Bound" ]]; then
    note "provisioning-${pvc}" "$(guest -n "${TEST_NAMESPACE}" get events -o json 2> /dev/null |
      jq -c --arg pvc "${pvc}" '{phase: "not bound", eventReasons: ([.items[] | select(.involvedObject.name == $pvc) | .reason] | unique)}' ||
      echo '{"phase": "not bound"}')"
    return "${RC_NOT_BOUND}"
  fi
  PVC_PV[${pvc}]="$(guest -n "${TEST_NAMESPACE}" get pvc "${pvc}" -o jsonpath='{.spec.volumeName}')" || return "${RC_API_ERROR}"
  guest get pv "${PVC_PV[${pvc}]}" -o json > "${WORK}/pv.json" || return "${RC_API_ERROR}"
  pv_bound_to "${WORK}/pv.json" "${pvc}" || return "${RC_NOT_OWNED}"
  PVC_VOL[${pvc}]="$(jq -r '.spec.csi.volumeHandle' "${WORK}/pv.json")"
  log "PVC ${pvc} is bound to ${PVC_PV[${pvc}]} on volume $(volume_ref "${PVC_VOL[${pvc}]}")"
  return 0
}

pvc_path() {
  printf '/api/v1/namespaces/%s/persistentvolumeclaims/%s' "${TEST_NAMESPACE}" "$1"
}

pv_path() {
  printf '/api/v1/persistentvolumes/%s' "$1"
}

readonly JQ_CLAIM='
  def bound_to($ns; $n; $uid): .spec.claimRef.namespace == $ns and .spec.claimRef.name == $n
    and ($uid == "" or .spec.claimRef.uid == $uid);
'

# object_state PATH prints present (the object is in obj.json), absent (confirmed
# NotFound) or unknown (any other read error, never treated as absent).
object_state() {
  if guest get --raw "$1" > "${WORK}/obj.json"; then
    echo present
  elif [[ "$(oc_error_category)" == notfound ]]; then
    echo absent
  else
    echo unknown
  fi
}

# pv_bound_to PVJSON PVC is true when the PV is an EBS CSI volume whose claimRef
# names exactly this test PVC (and its UID when it was recorded).
pv_bound_to() {
  jq -e --arg p "${EBS_PROVISIONER}" --arg ns "${TEST_NAMESPACE}" --arg n "$2" --arg uid "${PVC_UID[$2]:-}" "${JQ_CLAIM}"'
    .spec.csi.driver == $p and (.spec.csi.volumeHandle | test("^vol-[0-9a-f]+$")) and bound_to($ns; $n; $uid)' \
    "$1" > /dev/null
}

# delete_owned PATH WHAT UID deletes one object only when it carries this run's
# owner label and, when UID is known, that UID; the observed UID is sent as a
# server-side precondition. It returns 0 when the object is absent, terminating or
# its deletion was accepted. Unreadable or unproven ownership is never deleted;
# the reason is left in OWNED_PROBLEM and OWNED_RETRYABLE says whether a later
# attempt may succeed (never for an ownership refusal or a precondition conflict).
delete_owned() {
  local path="$1" what="$2" want_uid="$3" state uid reason
  OWNED_PROBLEM=""
  OWNED_RETRYABLE=false
  state="$(object_state "${path}")"
  case "${state}" in
    absent) return 0 ;;
    unknown)
      reason="$(oc_error_category)"
      OWNED_PROBLEM="${what} could not be read (${reason}); not deleted"
      [[ "${reason}" == unreachable || "${reason}" == error ]] && OWNED_RETRYABLE=true
      return 1
      ;;
  esac
  uid="$(jq -r --arg l "${OWNER_LABEL}" --arg t "${RUN_TOKEN}" \
    'if (.metadata.labels // {})[$l] == $t then .metadata.uid // "" else "" end' "${WORK}/obj.json")"
  if [[ -z "${uid}" || ( -n "${want_uid}" && "${uid}" != "${want_uid}" ) ]]; then
    OWNED_PROBLEM="${what} exists but is not proven to belong to this run; not deleted"
    return 1
  fi
  if jq -e '.metadata.deletionTimestamp != null' "${WORK}/obj.json" > /dev/null; then
    return 0
  fi
  jq -n --arg uid "${uid}" '{kind: "DeleteOptions", apiVersion: "v1", preconditions: {uid: $uid}}' \
    > "${WORK}/delete-options.json"
  if guest delete --raw "${path}" -f "${WORK}/delete-options.json" > /dev/null; then
    return 0
  fi
  reason="$(oc_error_category)"
  # A failed DELETE counts only if a fresh read shows the object gone or terminating.
  state="$(object_state "${path}")"
  if [[ "${state}" == absent ]] ||
     { [[ "${state}" == present ]] && jq -e '.metadata.deletionTimestamp != null' "${WORK}/obj.json" > /dev/null; }; then
    return 0
  fi
  OWNED_PROBLEM="deleting ${what} failed (${reason})"
  [[ "${reason}" == unreachable || "${reason}" == error ]] && OWNED_RETRYABLE=true
  return 1
}

# wait_claim_gone PVC PV UNTIL waits until the PVC and, when known, its PV are
# confirmed absent. Read errors count as unknown and keep the wait going.
wait_claim_gone() {
  local pvc="$1" pv="$2" until="$3"
  while :; do
    if [[ "$(object_state "$(pvc_path "${pvc}")")" == absent ]] &&
       { [[ -z "${pv}" ]] || [[ "$(object_state "$(pv_path "${pv}")")" == absent ]]; }; then
      return 0
    fi
    (( $(now) < until )) || return 1
    nap 10
  done
}

# recover_binding PVC records the PV and EBS volume of a test PVC whose binding
# was not recorded, from the PVC itself or from the single PV whose claimRef names
# exactly this PVC, and only after verifying that binding.
recover_binding() {
  local pvc="$1" pv=""
  if [[ "$(object_state "$(pvc_path "${pvc}")")" == present ]]; then
    pv="$(jq -r '.spec.volumeName // empty' "${WORK}/obj.json")"
  fi
  if [[ -z "${pv}" ]] && guest get pv -o json > "${WORK}/pvs.json"; then
    pv="$(jq -r --arg ns "${TEST_NAMESPACE}" --arg n "${pvc}" --arg uid "${PVC_UID[${pvc}]:-}" "${JQ_CLAIM}"'
      [.items[] | select(bound_to($ns; $n; $uid)) | .metadata.name]
      | if length == 1 then .[0] else empty end' "${WORK}/pvs.json")"
  fi
  [[ -n "${pv}" ]] || return 1
  [[ "$(object_state "$(pv_path "${pv}")")" == present ]] || return 1
  pv_bound_to "${WORK}/obj.json" "${pvc}" || return 1
  PVC_PV[${pvc}]="${pv}"
  PVC_VOL[${pvc}]="$(jq -r '.spec.csi.volumeHandle' "${WORK}/obj.json")"
  log "recovered the binding of PVC ${pvc} to ${pv} on volume $(volume_ref "${PVC_VOL[${pvc}]}")"
}

# owned_volumes_by_tags PVC prints, as a sorted JSON array, the EBS volumes that
# carry this run's PVC, namespace and cluster tags (read-only DescribeVolumes).
owned_volumes_by_tags() {
  aws ec2 describe-volumes --region "${HC_REGION}" --output json \
    --filters "Name=tag:kubernetes.io/created-for/pvc/namespace,Values=${TEST_NAMESPACE}" \
              "Name=tag:kubernetes.io/created-for/pvc/name,Values=$1" \
              "Name=tag:kubernetes.io/cluster/${INFRA_ID},Values=owned" \
    --query 'Volumes[?State!=`deleted`].VolumeId' 2> "${WORK}/aws.err" | jq -c 'sort'
}

# delete_volume PVC DEADLINE deletes a test PVC and proves that the PVC, its PV
# and its EBS volume are gone; absence counts only on a confirmed NotFound. A
# binding that was not recorded is recovered first. Without an exact binding,
# volumes carrying this run's tags are looked up and any match is reported as
# unproven, never deleted. As a bounded fallback it deletes an EBS volume only
# when the PVC deletion was accepted, the volume is still available once the CSI
# driver had min(300s, VOLUME_TIMEOUT/2) since then, it backs the exactly bound
# PV, and its tags name that PV, this PVC, this namespace and this cluster.
delete_volume() {
  local pvc="$1" deadline="$2" pv vol state="unknown" soft gone=false fallback=false tagged="null" detail="" grace
  [[ -n "${PVC_VOL[${pvc}]}" ]] || recover_binding "${pvc}" || true
  pv="${PVC_PV[${pvc}]}"
  vol="${PVC_VOL[${pvc}]}"
  grace=$(( VOLUME_TIMEOUT / 2 < 300 ? VOLUME_TIMEOUT / 2 : 300 ))
  # Request deletion of the PVC, retrying transient failures; an ownership refusal
  # or a precondition conflict is never retried.
  while ! delete_owned "$(pvc_path "${pvc}")" "PVC ${pvc}" "${PVC_UID[${pvc}]:-}"; do
    detail="${OWNED_PROBLEM}"
    if [[ "${OWNED_RETRYABLE}" != true ]] || (( $(now) + grace >= deadline )); then
      VOLUME_DETAIL="${detail}"
      note "cleanup-${pvc}" "$(jq -n -c --arg pvc "${pvc}" --arg d "${detail}" '{pvc: $pvc, deletionRequested: false, problem: $d}')"
      return 1
    fi
    nap 10
  done
  detail=""
  # The CSI driver gets its grace period from the moment the deletion was accepted.
  soft=$(( $(now) + grace ))
  (( soft < deadline )) || soft="${deadline}"
  wait_claim_gone "${pvc}" "${pv}" "${soft}" || true
  if [[ -n "${vol}" ]]; then
    while :; do
      state="$(volume_state "${vol}")"
      [[ "${state}" == "notfound" ]] && break
      if [[ "${fallback}" == false && "${state}" == "present" ]] && (( $(now) >= soft )) &&
         jq -e --arg pv "${pv}" --arg pvc "${pvc}" --arg ns "${TEST_NAMESPACE}" --arg infra "${INFRA_ID}" "${JQ_VOLUME}"'
           .State == "available" and owned($pv; $pvc; $ns; $infra)' "${WORK}/vol.json" > /dev/null; then
        log "volume $(volume_ref "${vol}") was not deleted by the CSI driver; deleting that exact test-owned volume"
        fallback=true
        aws ec2 delete-volume --region "${HC_REGION}" --volume-id "${vol}" > /dev/null 2> "${WORK}/aws.err" ||
          log "fallback volume delete failed ($(aws_error_category))"
      fi
      (( $(now) < deadline )) || break
      nap 15
    done
  else
    # No exact binding: no volume is deleted here, but none may remain either.
    while :; do
      if tagged="$(owned_volumes_by_tags "${pvc}")"; then
        if [[ "${tagged}" == "[]" ]]; then
          state="notfound"
          break
        fi
        state="present without an exact PV binding"
      else
        tagged="null"
        state="unknown ($(aws_error_category))"
      fi
      (( $(now) < deadline )) || break
      nap 15
    done
  fi
  wait_claim_gone "${pvc}" "${pv}" "${deadline}" && gone=true
  [[ "${gone}" == true ]] || detail="the PVC or its PV is not confirmed absent"
  [[ "${state}" == "notfound" ]] || detail="${detail:+${detail}; }EBS volume ${state}"
  VOLUME_DETAIL="${detail}"
  note "cleanup-${pvc}" "$(jq -n -c --arg pvc "${pvc}" --arg pv "${pv}" \
    --arg v "$( [[ -n "${vol}" ]] && volume_ref "${vol}" || echo none)" --arg s "${state}" --arg d "${detail}" \
    --argjson gone "${gone}" --argjson fb "${fallback}" --argjson tagged "${tagged}" \
    '{pvc: $pvc, deletionRequested: true, pv: $pv, volume: $v, claimAndVolumeObjectDeleted: $gone, ebsVolume: $s,
      exactVolumeFallbackDelete: $fb, unboundOwnedVolumes: (if $tagged == null then null else ($tagged | length) end),
      problem: $d}')"
  if [[ "${gone}" == true && "${state}" == "notfound" ]]; then
    PVC_DONE[${pvc}]=true
    log "PVC ${pvc}, its PV and its EBS volume are deleted"
    return 0
  fi
  return 1
}

# ---------------------------------------------------------------------------
# Cleanup, summary and JUnit. These always run on exit.
# ---------------------------------------------------------------------------

cleanup_problem() {
  CLEANUP_OK=false
  CLEANUP_PROBLEMS="${CLEANUP_PROBLEMS:+${CLEANUP_PROBLEMS}; }$*"
  log "cleanup problem: $*"
}

restore_tags() {
  local deadline="$1" attempt
  for attempt in 1 2 3; do
    hc_get && break
    (( attempt < 3 )) || { cleanup_problem "could not read the HostedCluster to restore tags ($(oc_error_category))"; return; }
    nap 10
  done
  jq -c --arg p "${KEY_PREFIX}" "${JQ_DEFS}"' map(select(is_test($p) | not))' "${WORK}/hc-tags.json" > "${WORK}/restore.json"
  if ! jq -e -n --slurpfile a "${WORK}/hc-tags.json" --slurpfile b "${WORK}/restore.json" '$a[0] == $b[0]' > /dev/null; then
    write_patch "${WORK}/hc-tags.json" "${WORK}/restore.json"
    mgmt -n "${HC_NAMESPACE}" patch hostedcluster "${CLUSTER_NAME}" --type=json \
      --patch-file="${WORK}/patch.json" > /dev/null ||
      { cleanup_problem "removing test tags from the HostedCluster was rejected ($(oc_error_category))"; return; }
  fi
  if ! hc_get || ! jq -e -n --slurpfile a "${WORK}/hc-tags.json" --slurpfile b "${WORK}/original-tags.json" '$a[0] == $b[0]' > /dev/null; then
    cleanup_problem "HostedCluster tags do not equal the pre-test list"
    return
  fi
  # Check the operator input at least once, even when the deadline has passed.
  while :; do
    if read_infra_tags 1 &&
       jq -e --arg p "${KEY_PREFIX}" 'all(.[]; .key | startswith($p) | not)' "${WORK}/infra-tags.json" > /dev/null; then
      TAGS_DIRTY=false
      return
    fi
    (( $(now) < deadline )) || break
    nap 10
  done
  cleanup_problem "test tags were still on the guest Infrastructure at the cleanup deadline"
}

cleanup() {
  local deadline volume_deadline reserve=0 pvc
  deadline=$(( $(now) + CLEANUP_TIMEOUT ))
  if [[ "${TAGS_DIRTY}" == true ]]; then
    # Tag restoration keeps its own share of the budget, whatever the volume waits take.
    reserve=$(( CLEANUP_TIMEOUT / 3 < 240 ? CLEANUP_TIMEOUT / 3 : 240 ))
  fi
  volume_deadline=$(( deadline - reserve ))
  for pvc in "${PVCS[@]}"; do
    [[ "${PVC_DONE[${pvc}]:-false}" == true ]] && continue
    delete_volume "${pvc}" "${volume_deadline}" ||
      cleanup_problem "deletion of PVC ${pvc}, its PV or its EBS volume was not proven (${VOLUME_DETAIL:-no detail})"
  done
  if [[ "${TAGS_DIRTY}" == true ]]; then
    restore_tags "${deadline}"
  fi
  if [[ "${SC_CREATED}" == true ]]; then
    delete_owned "/apis/storage.k8s.io/v1/storageclasses/${TEST_STORAGECLASS}" "StorageClass ${TEST_STORAGECLASS}" "${SC_UID}" ||
      cleanup_problem "${OWNED_PROBLEM}"
  fi
  if [[ "${NS_CREATED}" == true ]]; then
    delete_owned "/api/v1/namespaces/${TEST_NAMESPACE}" "namespace ${TEST_NAMESPACE}" "${NS_UID}" ||
      cleanup_problem "${OWNED_PROBLEM}"
  fi
  if [[ "${CLEANUP_OK}" == true ]]; then
    CLEANUP_STATE=verified
    record_case cleanup passed "test PVCs, PVs and EBS volumes are confirmed deleted, tags restored, and deletion of the test StorageClass and namespace was accepted"
  else
    CLEANUP_STATE=failed
    record_case cleanup failed "FAIL: ${CLEANUP_PROBLEMS}"
  fi
}

xml_escape() {
  sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g' <<< "$1"
}

write_junit() {
  local id failures=0 tests=0 status message
  {
    for id in "${CASE_ORDER[@]}"; do
      tests=$(( tests + 1 ))
      status="${CASE_STATUS[${id}]:-skipped}"
      message="$(xml_escape "${CASE_MESSAGE[${id}]:-not reached}")"
      if [[ "${id}" == cleanup && "${CLEANUP_STATE}" == pending ]]; then
        status=failed
        message="cleanup has not been verified (the step ended before cleanup completed)"
      fi
      printf '  <testcase classname="aws-ebs-tag-order" name="%s">\n' "$(xml_escape "${CASE_TITLE[${id}]}")"
      case "${status}" in
        passed) printf '    <system-out>%s</system-out>\n' "${message}" ;;
        failed) failures=$(( failures + 1 )); printf '    <failure message="%s"></failure>\n' "${message}" ;;
        *) printf '    <skipped message="%s"></skipped>\n' "${message}" ;;
      esac
      printf '  </testcase>\n'
    done
  } > "${WORK}/cases.xml"
  {
    printf '<?xml version="1.0" encoding="UTF-8"?>\n'
    printf '<testsuite name="aws-ebs-tag-order" tests="%d" failures="%d">\n' "${tests}" "${failures}"
    cat "${WORK}/cases.xml"
    printf '</testsuite>\n'
  } > "${ARTIFACT_DIR}/junit_aws_ebs_tag_order.xml.tmp" &&
    mv "${ARTIFACT_DIR}/junit_aws_ebs_tag_order.xml.tmp" "${ARTIFACT_DIR}/junit_aws_ebs_tag_order.xml" ||
    rm -f "${ARTIFACT_DIR}/junit_aws_ebs_tag_order.xml.tmp"
}

write_summary() {
  local id cases='{}'
  for id in "${CASE_ORDER[@]}"; do
    cases="$(jq -c --arg k "${id}" --arg s "${CASE_STATUS[${id}]:-skipped}" --arg m "${CASE_MESSAGE[${id}]:-}" \
      '.[$k] = {status: $s, message: $m}' <<< "${cases}")"
  done
  jq -n --arg result "${RESULT}" --arg reason "${REASON}" --arg source "${TAG_ORDER_SOURCE_DESCRIPTION:-}" \
    --arg digest "${EXPECTED_DIGEST:-}" --arg token "${RUN_TOKEN:-}" --argjson cases "${cases}" \
    --arg cleanupState "${CLEANUP_STATE}" --arg cleanupProblems "${CLEANUP_PROBLEMS}" \
    --arg settle "${SETTLE_SECONDS}" --arg interval "${SAMPLE_INTERVAL}" '
    ($cleanupState == "pending" and $result == "PASS") as $unverified
    | {result: (if $unverified then "INCONCLUSIVE" else $result end),
     reason: (if $unverified then "the regression checks passed but cleanup has not been verified yet" else $reason end),
     sourceUnderTest: $source, operatorImageDigest: $digest, runToken: $token, checks: $cases,
     cleanupStatus: $cleanupState, cleanupProven: ($cleanupState == "verified" or $cleanupState == "not-needed"),
     cleanupProblems: $cleanupProblems,
     limitations: [
       "No rollout during the \($settle)s window after the reversed order reached the operator input is bounded evidence, sampled every \($interval)s; the window is bracketed by rollouts for real tag changes before and after it.",
       "The patched source commit is enforced by the image build of this job; this step checks that the running operator image digest equals that build.",
       "Tag removal is only checked on volumes provisioned after the change; tags on existing volumes are not removed by the operator.",
       "On the shared management cluster only the HostedCluster of this job was patched and its control plane namespace read."]}' \
    > "${OUT}/summary.json.tmp" && mv "${OUT}/summary.json.tmp" "${OUT}/summary.json" || rm -f "${OUT}/summary.json.tmp"
}

on_signal() {
  trap '' TERM INT
  if [[ -z "${RESULT}" ]]; then
    RESULT=INCONCLUSIVE
    REASON="interrupted by SIG$1 during phase ${PHASE}"
    record_case "${CASE}" failed "INCONCLUSIVE: ${REASON}"
  fi
  exit 2
}

on_exit() {
  local rc=$?
  trap - EXIT ERR
  # Cleanup is bounded by CLEANUP_TIMEOUT; the step grace period is the hard limit.
  trap '' TERM INT
  set +e
  if [[ -z "${RESULT}" ]]; then
    RESULT=INCONCLUSIVE
    REASON="unexpected error (exit ${rc}${ERR_LINE:+ at line ${ERR_LINE}}) during phase ${PHASE}; last oc error category: $( [[ -s "${WORK:-/nonexistent}/oc.err" ]] && oc_error_category || echo none)"
    record_case "${CASE}" failed "INCONCLUSIVE: ${REASON}"
  fi
  if [[ -n "${WORK:-}" && -n "${KEY_PREFIX:-}" ]]; then
    # Preliminary results survive a SIGKILL at the end of the grace period; until
    # cleanup is verified they never report a pass or proven cleanup.
    CLEANUP_STATE=pending
    write_summary
    write_junit
    PHASE="cleanup"
    cleanup
  else
    # Nothing test-owned exists before the run token is derived.
    CLEANUP_STATE=not-needed
  fi
  if [[ "${CLEANUP_OK}" != true && "${RESULT}" == PASS ]]; then
    RESULT=FAIL
    REASON="the regression checks passed but cleanup was not proven: ${CLEANUP_PROBLEMS}"
  fi
  write_summary
  write_junit
  log "result ${RESULT}: ${REASON}"
  [[ -n "${WORK:-}" ]] && rm -rf "${WORK}"
  case "${RESULT}" in
    PASS) exit 0 ;;
    FAIL) exit 1 ;;
    *) exit 2 ;;
  esac
}

# ---------------------------------------------------------------------------
# Phases.
# ---------------------------------------------------------------------------

preflight() {
  local expected_name image="${TAG_ORDER_EXPECTED_OPERATOR_IMAGE:-}" deadline f
  for f in "${MGMT_KUBECONFIG}" "${GUEST_KUBECONFIG}" "${SHARED_DIR}/cluster-name" "${AWS_SHARED_CREDENTIALS_FILE}"; do
    [[ -s "${f}" ]] || inconclusive "required input $(basename "${f}") is missing"
  done
  [[ -n "${PROW_JOB_ID:-}" ]] || inconclusive "PROW_JOB_ID is not set"
  CLUSTER_NAME="$(< "${SHARED_DIR}/cluster-name")"
  expected_name="$(printf '%s' "${PROW_JOB_ID}" | sha256 | cut -c1-20)"
  [[ "${CLUSTER_NAME}" == "${expected_name}" ]] || inconclusive "the hosted cluster was not created by this job"

  [[ "${image}" =~ @(sha256:[0-9a-f]{64})$ ]] || inconclusive "the operator image under test is not pinned by digest"
  EXPECTED_DIGEST="${BASH_REMATCH[1]}"

  hc_get || inconclusive "the HostedCluster of this job could not be read ($(oc_error_category))"
  jq -e '.spec.platform.type == "AWS"' "${WORK}/hc.json" > /dev/null || inconclusive "the HostedCluster is not on AWS"
  HC_REGION="$(jq -r '.spec.platform.aws.region // ""' "${WORK}/hc.json")"
  INFRA_ID="$(jq -r '.spec.infraID // ""' "${WORK}/hc.json")"
  [[ -n "${HC_REGION}" && -n "${INFRA_ID}" ]] || inconclusive "the HostedCluster has no AWS region or infra ID"
  HCP_NAMESPACE="${HC_NAMESPACE}-${CLUSTER_NAME}"
  mgmt -n "${HCP_NAMESPACE}" get hostedcontrolplane "${CLUSTER_NAME}" > /dev/null || inconclusive "the hosted control plane was not found"

  guest get nodes -o json | jq -c '{count: (.items | length), arch: ([.items[].metadata.labels["kubernetes.io/arch"]] | unique)}' > "${WORK}/nodes.json"
  note "guest" "$(jq -c '{nodes: .}' "${WORK}/nodes.json")"
  jq -e '.arch == ["amd64"] and .count > 0' "${WORK}/nodes.json" > /dev/null ||
    inconclusive "the guest is not a single-architecture amd64 cluster with ready nodes"

  deadline=$(( $(now) + PROPAGATION_TIMEOUT ))
  until operator_digest_check; do
    (( $(now) < deadline )) || break
    nap "${SAMPLE_INTERVAL}"
  done
  note "operatorImage" "$(jq -c '{expectedDigest, deploymentDigest, match, pods: [.pods[] | {uid, ready, restarts, digest}]}' "${WORK}/operator.json" 2> /dev/null || echo null)"
  jq -e '.match' "${WORK}/operator.json" > /dev/null 2>&1 ||
    inconclusive "the running aws-ebs-csi-driver-operator image is not the image built by this job"
  pass_case "operator image digest ${EXPECTED_DIGEST}"

  CASE="preflight"
  # Wait for the HostedCluster tag list to settle, including the cluster tag
  # that the HyperShift operator appends, before taking it as the original.
  deadline=$(( $(now) + PROPAGATION_TIMEOUT ))
  while :; do
    hc_get || inconclusive "the HostedCluster of this job could not be read ($(oc_error_category))"
    cp "${WORK}/hc-tags.json" "${WORK}/original-tags.json"
    nap "${SAMPLE_INTERVAL}"
    hc_get || inconclusive "the HostedCluster of this job could not be read ($(oc_error_category))"
    if jq -e -n --slurpfile a "${WORK}/original-tags.json" --slurpfile b "${WORK}/hc-tags.json" \
         --arg ct "kubernetes.io/cluster/${INFRA_ID}" '$a[0] == $b[0] and any($a[0][]; .key == $ct)' > /dev/null; then
      break
    fi
    (( $(now) < deadline )) || inconclusive "the HostedCluster tag list did not settle"
  done
  jq -e --arg p "${KEY_PREFIX}" 'length > 0 and all(.[]; .key | startswith($p) | not)' "${WORK}/original-tags.json" > /dev/null ||
    inconclusive "the HostedCluster already carries tags with this run's prefix"
  (( $(jq length "${WORK}/original-tags.json") + 2 <= MAX_HOSTEDCLUSTER_TAGS )) ||
    inconclusive "the HostedCluster has no room for two more resource tags"
  ORIGINAL_OTHER_SHA="$(other_tags_sha "${WORK}/original-tags.json")"
  note "originalTags" "$(jq -c -n --argjson n "$(jq length "${WORK}/original-tags.json")" --arg s "${ORIGINAL_OTHER_SHA}" '{count: $n, sha256: $s}')"

  cp "${WORK}/original-tags.json" "${WORK}/desired-original.json"
  wait_propagated original || inconclusive "the pre-test tags are not on the operator input: ${PROPAGATION_DETAIL}"
  wait_controller any "" "${WORK}/controller-initial.json" ||
    { note "controllerAtTimeout" "$(scrub_snapshot "${WORK}/controller-initial.json" 2> /dev/null || echo null)";
      inconclusive "the controller Deployment did not settle before the test"; }
  note "controller" "$(scrub_snapshot "${WORK}/controller-initial.json")"

  aws ec2 describe-instances --region "${HC_REGION}" --output json \
    --filters "Name=tag:kubernetes.io/cluster/${INFRA_ID},Values=owned" "Name=instance-state-name,Values=running" \
    --query 'length(Reservations[].Instances[])' > "${WORK}/instances.json" 2> "${WORK}/aws.err" ||
    inconclusive "the CI AWS identity cannot read the guest account ($(aws_error_category))"
  (( $(< "${WORK}/instances.json") > 0 )) || inconclusive "the CI AWS identity does not see this guest's instances"
  note "awsIdentity" "$(jq -c -n --argjson n "$(< "${WORK}/instances.json")" '{guestInstancesVisible: $n}')"
  pass_case "$(jq length "${WORK}/original-tags.json") pre-test tags; controller revision $(jq -r .revision "${WORK}/controller-initial.json")"
}

phase_baseline() {
  local rc=0
  CASE="baseline"
  build_tags added "${KEY_A}=${VALUE_A}" "${KEY_B}=${VALUE_B}"
  apply_tags added
  wait_propagated added || inconclusive "the added test tags did not reach the operator input: ${PROPAGATION_DETAIL}"
  wait_controller added "${WORK}/controller-initial.json" "${WORK}/controller-added.json" ||
    controller_timeout added "${WORK}/controller-added.json" "added"
  note "controller" "$(scrub_snapshot "${WORK}/controller-added.json")"
  cp "${WORK}/controller-added.json" "${WORK}/controller-current.json"

  ensure_test_storage
  provision_volume before-change || rc=$?
  (( rc == 0 )) && { check_volume_tags before-change added || rc=$?; }
  case "${rc}" in
    0) ;;
    "${RC_NOT_BOUND}") inconclusive "a fresh test volume did not bind with the added tags" ;;
    "${RC_NOT_OWNED}") inconclusive "ownership of the fresh test volume could not be proven" ;;
    "${RC_TAGS_MISMATCH}") inconclusive "the added test tags were not on a fresh EBS volume, so tag propagation to volumes is not established" ;;
    "${RC_API_ERROR}") inconclusive "the guest API failed while provisioning a test volume ($(oc_error_category))" ;;
    *) inconclusive "the fresh test volume could not be described by the CI AWS identity" ;;
  esac
  delete_volume before-change $(( $(now) + VOLUME_TIMEOUT )) ||
    log "deletion of PVC before-change is not proven yet; the exit cleanup retries it"
  pass_case "controller revision $(jq -r .revision "${WORK}/controller-added.json"); fresh volume carried both test tags"
}

phase_reversal() {
  local deadline samples=0 changed
  CASE="propagation"
  build_tags reversed "${KEY_B}=${VALUE_B}" "${KEY_A}=${VALUE_A}"
  apply_tags reversed
  wait_propagated reversed ||
    inconclusive "the reversed order did not reach the operator input (${PROPAGATION_DETAIL}); something canonicalized or did not propagate the order"
  pass_case "reversed order observed on the HostedCluster, hosted control plane and guest Infrastructure"

  CASE="no-rollout"
  operator_digest_check || inconclusive "the operator image changed before the reversal window"
  cp "${WORK}/operator.json" "${WORK}/operator-before.json"
  deadline=$(( $(now) + SETTLE_SECONDS ))
  while :; do
    snapshot_retry "${WORK}/controller-reversed.json" || inconclusive "the controller Deployment could not be read"
    changed="$(jq -r -n --slurpfile b "${WORK}/controller-added.json" --slurpfile c "${WORK}/controller-reversed.json" "${JQ_SNAPSHOT}"'
      ($b[0] | identity) as $bi | ($c[0] | identity) as $ci
      | if $bi == $ci then "none"
        elif $bi.extraTags != $ci.extraTags then "extra-tags"
        elif $b[0].templateWithoutExtraTagsSha256 != $c[0].templateWithoutExtraTagsSha256 then "template"
        else "metadata" end')"
    if [[ "${changed}" != "none" ]]; then
      note "controllerAfterReversal" "$(scrub_snapshot "${WORK}/controller-reversed.json")"
      note "change" "\"${changed}\""
      if [[ "${changed}" == "extra-tags" ]]; then
        read_infra_tags || inconclusive "the guest Infrastructure could not be read"
        [[ "$(compare_order "${WORK}/infra-tags.json" "${WORK}/want-infra.json")" == "exact" ]] ||
          inconclusive "--extra-tags changed while the operator input was no longer the reversed list"
        if jq -e -n --slurpfile b "${WORK}/controller-added.json" --slurpfile c "${WORK}/controller-reversed.json" "${JQ_SNAPSHOT}"'
             ($b[0] | pairs | sort_by(.key, .value)) == ($c[0] | pairs | sort_by(.key, .value))' > /dev/null; then
          fail "reversing the order of the same tags changed --extra-tags and rolled out the controller"
        fi
        inconclusive "--extra-tags changed to a different tag set during the reversal window"
      fi
      inconclusive "the controller changed for a reason other than --extra-tags (${changed}) during the window"
    fi
    read_infra_tags || inconclusive "the guest Infrastructure could not be read"
    [[ "$(compare_order "${WORK}/infra-tags.json" "${WORK}/want-infra.json")" == "exact" ]] ||
      inconclusive "the operator input changed during the reversal window"
    samples=$(( samples + 1 ))
    (( $(now) < deadline )) || break
    nap "${SAMPLE_INTERVAL}"
  done
  operator_digest_check || inconclusive "the operator image changed during the reversal window"
  note "controllerAfterReversal" "$(scrub_snapshot "${WORK}/controller-reversed.json")"
  note "window" "$(jq -n -c --argjson s "${samples}" --argjson w "${SETTLE_SECONDS}" \
    --slurpfile a "${WORK}/operator-before.json" --slurpfile b "${WORK}/operator.json" \
    '{seconds: $w, samples: $s, operatorPodsUnchanged: ([$a[0].pods[] | {uid, restarts}] == [$b[0].pods[] | {uid, restarts}])}')"
  (( samples >= 2 )) || inconclusive "too few samples in the reversal window"
  pass_case "generation, revision, spec hash, --extra-tags and ReplicaSets unchanged for ${SETTLE_SECONDS}s (${samples} samples)"
}

phase_positive_control() {
  local rc=0
  CASE="positive-control"
  build_tags changed "${KEY_A}=${VALUE_A_CHANGED}"
  apply_tags changed
  wait_propagated changed || inconclusive "the changed test tags did not reach the operator input: ${PROPAGATION_DETAIL}"
  wait_controller changed "${WORK}/controller-added.json" "${WORK}/controller-changed.json" ||
    controller_timeout changed "${WORK}/controller-changed.json" "changed and removed"
  note "controller" "$(scrub_snapshot "${WORK}/controller-changed.json")"
  cp "${WORK}/controller-changed.json" "${WORK}/controller-current.json"

  provision_volume after-change || rc=$?
  (( rc == 0 )) && { check_volume_tags after-change changed || rc=$?; }
  case "${rc}" in
    0) ;;
    "${RC_NOT_BOUND}") inconclusive "a fresh test volume did not bind after the settled tag change rollout" ;;
    "${RC_NOT_OWNED}") inconclusive "ownership of the fresh test volume could not be proven" ;;
    "${RC_TAGS_MISMATCH}") fail "a fresh EBS volume did not carry the changed tag value or still carried the removed tag" ;;
    "${RC_API_ERROR}") inconclusive "the guest API failed while provisioning a test volume ($(oc_error_category))" ;;
    *) inconclusive "the fresh test volume could not be described by the CI AWS identity" ;;
  esac
  delete_volume after-change $(( $(now) + VOLUME_TIMEOUT )) ||
    log "deletion of PVC after-change is not proven yet; the exit cleanup retries it"
  pass_case "controller revision $(jq -r .revision "${WORK}/controller-changed.json"); fresh volume carried the changed value and not the removed tag"
}

phase_restore() {
  CASE="restore"
  cp "${WORK}/original-tags.json" "${WORK}/desired-original.json"
  apply_tags original
  wait_propagated original || fail "the restored tags did not reach the operator input: ${PROPAGATION_DETAIL}"
  wait_controller clean "${WORK}/controller-changed.json" "${WORK}/controller-restored.json" ||
    controller_timeout clean "${WORK}/controller-restored.json" "restored"
  note "controller" "$(scrub_snapshot "${WORK}/controller-restored.json")"
  jq -e -n --slurpfile a "${WORK}/controller-initial.json" --slurpfile b "${WORK}/controller-restored.json" \
    '$a[0].extraTags == $b[0].extraTags' > /dev/null ||
    fail "the restored --extra-tags differ from the pre-test value for the same tag list"
  TAGS_DIRTY=false
  pass_case "HostedCluster tags equal the pre-test list and --extra-tags equals the pre-test value"
}

main() {
  trap 'on_signal TERM' TERM
  trap 'on_signal INT' INT
  trap 'ERR_LINE=${LINENO}' ERR
  trap on_exit EXIT

  mkdir -p "${OUT}"
  WORK="$(mktemp -d)"
  chmod 700 "${WORK}"
  export HOME="${WORK}/home"
  mkdir -p "${HOME}"

  local v
  for v in PROPAGATION_TIMEOUT ROLLOUT_TIMEOUT SETTLE_SECONDS SAMPLE_INTERVAL STABLE_SAMPLES VOLUME_TIMEOUT CLEANUP_TIMEOUT; do
    [[ "${!v}" =~ ^[1-9][0-9]*$ ]] || inconclusive "TAG_ORDER_${v} must be a positive integer"
  done
  (( CLEANUP_TIMEOUT <= 720 )) || inconclusive "TAG_ORDER_CLEANUP_TIMEOUT must not exceed 720 seconds (the grace period is 15m)"

  export AWS_SHARED_CREDENTIALS_FILE="/etc/hypershift-ci-jobs-awscreds/credentials"
  if [[ "${HYPERSHIFT_GUEST_INFRA_OCP_ACCOUNT:-false}" == "true" ]]; then
    AWS_SHARED_CREDENTIALS_FILE="${CLUSTER_PROFILE_DIR}/.awscred"
  fi
  export AWS_PAGER="" AWS_RETRY_MODE=standard AWS_MAX_ATTEMPTS=5

  RUN_TOKEN="$(printf '%s/aws-ebs-tag-order' "${PROW_JOB_ID:-}" | sha256 | cut -c1-10)"
  KEY_PREFIX="ci-tag-order-${RUN_TOKEN}"
  KEY_A="${KEY_PREFIX}-a"
  KEY_B="${KEY_PREFIX}-b"
  VALUE_A="alpha-${RUN_TOKEN}"
  VALUE_B="bravo-${RUN_TOKEN}"
  VALUE_A_CHANGED="alpha-changed-${RUN_TOKEN}"
  TEST_NAMESPACE="ci-tag-order-${RUN_TOKEN}"
  TEST_STORAGECLASS="ci-tag-order-${RUN_TOKEN}"
  log "source under test: ${TAG_ORDER_SOURCE_DESCRIPTION:-unspecified}; run token ${RUN_TOKEN}"

  PHASE="00-preflight"
  CASE="digest"
  preflight
  PHASE="01-baseline"
  phase_baseline
  PHASE="02-reversal"
  phase_reversal
  PHASE="03-positive-control"
  phase_positive_control
  PHASE="04-restore"
  phase_restore
  RESULT=PASS
  REASON="reordering the same tags did not roll out the controller; real changes did and reached fresh EBS volumes"
}

main
