#!/bin/bash

set -euo pipefail
tracing_enabled=false
if [[ $- == *x* ]]; then tracing_enabled=true; fi
# Prism credentials are used throughout VM discovery, deletion, and verification.
set +x

context_file="$SHARED_DIR/nutanix_context.sh"
trap 'status=$?; if (( status == 0 )) && [[ ! -e "$SHARED_DIR/nutanix_ingress_tunnel_state.json" ]]; then rm -f "$context_file" "$SHARED_DIR/nutanix_ingress_vip"; fi' EXIT

if [[ -z "${NUTANIX_QUOTA_SLICE:-}" ]]; then
  echo "NUTANIX_QUOTA_SLICE is required from the workflow lease."
  exit 1
fi
lease_resource=${NUTANIX_QUOTA_SLICE}

if [[ ! -s "$context_file" ]]; then
  if [[ -s "$SHARED_DIR/nutanix_worker_names" || -s "$SHARED_DIR/nutanix_image_name" ||
        -e "$SHARED_DIR/nutanix_worker_create_started" ||
        -s "$SHARED_DIR/nutanix_infraenv_name" || -s "$SHARED_DIR/nutanix_worker_macs.json" ||
        -s "$SHARED_DIR/nutanix_ingress_tunnel_state.json" ]]; then
    echo "Nutanix resources may exist but the private Nutanix context is unavailable; cleanup cannot be verified for $lease_resource."
    exit 1
  fi
  exit 0
fi

# shellcheck source=/dev/null
source "$context_file"
if [[ ! -s "$SHARED_DIR/cluster-name" ]]; then
  if [[ -s "$SHARED_DIR/nutanix_worker_macs.json" || -s "$SHARED_DIR/nutanix_worker_names" ||
        -e "$SHARED_DIR/nutanix_worker_create_started" ||
        -s "$SHARED_DIR/nutanix_infraenv_name" ]]; then
    echo "Nutanix resources may exist but the HostedCluster name is unavailable."
    exit 1
  fi
  exit 0
fi
CLUSTER_NAME=$(cat "$SHARED_DIR/cluster-name")
if [[ ! "$CLUSTER_NAME" =~ ^[a-z0-9-]+$ ]]; then
  echo "The recorded HostedCluster name is invalid."
  exit 1
fi

# The InfraEnv step records worker names and MACs before the workers step can
# create VMs. Recover exact run-owned names when worker provisioning failed or
# its UUID records were never returned to the CI shared directory.
worker_macs_file="$SHARED_DIR/nutanix_worker_macs.json"
worker_names_file="$SHARED_DIR/nutanix_worker_names"
if [[ -e "$worker_macs_file" ]]; then
  if [[ ! -s "$worker_macs_file" ]] || ! jq -e --arg cluster "$CLUSTER_NAME" '
    . as $workers |
    ($workers | type) == "array" and
    ($workers | length) > 0 and
    all($workers | to_entries[];
      .value.name == ($cluster + "-worker-" + (.key | tostring)) and
      (.value.mac // "" | test("^02(:[0-9a-f]{2}){5}$"))) and
    ([$workers[].mac] | unique | length) == ($workers | length)
  ' "$worker_macs_file" >/dev/null; then
    echo "The recorded Nutanix worker MAC reservations are invalid; refusing VM cleanup."
    exit 1
  fi
  if [[ -s "$worker_names_file" ]]; then
    if ! cmp -s "$worker_names_file" <(jq -r '.[].name' "$worker_macs_file"); then
      echo "The recorded Nutanix worker names do not match the MAC reservations."
      exit 1
    fi
  else
    jq -r '.[].name' "$worker_macs_file" > "$worker_names_file"
  fi
fi

image_name_file="$SHARED_DIR/nutanix_image_name"
if [[ -s "$SHARED_DIR/nutanix_infraenv_name" ]]; then
  infraenv_name=$(<"$SHARED_DIR/nutanix_infraenv_name")
  if [[ "$infraenv_name" != "$CLUSTER_NAME-nutanix" ]]; then
    echo "The recorded Nutanix InfraEnv name does not match this HostedCluster."
    exit 1
  fi
  expected_image_name="$infraenv_name.iso"
  if [[ -s "$image_name_file" ]]; then
    if [[ "$(<"$image_name_file")" != "$expected_image_name" ]]; then
      echo "The recorded Nutanix image name does not match this InfraEnv."
      exit 1
    fi
  else
    printf '%s\n' "$expected_image_name" > "$image_name_file"
  fi
fi

RUN_LABEL_KEY=ci.openshift.io/hcp-agent-nutanix-run
export KUBECONFIG="$SHARED_DIR/kubeconfig"
management_cleanup_failed=false

if [[ -s "$SHARED_DIR/nutanix_agent_namespace" || -s "$SHARED_DIR/nutanix_infraenv_name" || -s "$SHARED_DIR/nutanix_pull_secret_name" ]]; then
  AGENT_NAMESPACE=${AGENT_NAMESPACE:-hypershift-agents}
  if [[ -s "$SHARED_DIR/nutanix_agent_namespace" ]]; then
    AGENT_NAMESPACE=$(cat "$SHARED_DIR/nutanix_agent_namespace")
  fi
  oc delete agents -n "$AGENT_NAMESPACE" -l "$RUN_LABEL_KEY=$CLUSTER_NAME" --ignore-not-found --wait=true --timeout=2m || true
  if ! remaining_agents=$(oc get agents -n "$AGENT_NAMESPACE" -l "$RUN_LABEL_KEY=$CLUSTER_NAME" -o name 2>/dev/null); then
    management_cleanup_failed=true
  elif [[ -n "$remaining_agents" ]]; then
    echo "Run-owned Agents remain in namespace $AGENT_NAMESPACE."
    management_cleanup_failed=true
  fi
  if [[ -s "$SHARED_DIR/nutanix_worker_macs.json" ]]; then
    oc delete nmstateconfigs -n "$AGENT_NAMESPACE" -l "$RUN_LABEL_KEY=$CLUSTER_NAME" \
      --ignore-not-found --wait=true --timeout=2m || true
    if ! remaining_nmstateconfigs=$(oc get nmstateconfigs -n "$AGENT_NAMESPACE" \
      -l "$RUN_LABEL_KEY=$CLUSTER_NAME" -o name 2>/dev/null); then
      management_cleanup_failed=true
    elif [[ -n "$remaining_nmstateconfigs" ]]; then
      echo "Run-owned NMStateConfigs remain in namespace $AGENT_NAMESPACE."
      management_cleanup_failed=true
    fi
  fi
  if [[ -s "$SHARED_DIR/nutanix_infraenv_name" ]]; then
    INFRAENV_NAME=$(cat "$SHARED_DIR/nutanix_infraenv_name")
    if ! infraenv_json=$(oc get infraenv "$INFRAENV_NAME" -n "$AGENT_NAMESPACE" --ignore-not-found -o json 2>/dev/null); then
      management_cleanup_failed=true
    elif [[ -n "$infraenv_json" ]]; then
      infraenv_run=$(jq -r --arg key "$RUN_LABEL_KEY" '.metadata.labels[$key] // empty' <<<"$infraenv_json")
      if [[ "$infraenv_run" == "$CLUSTER_NAME" ]]; then
        oc delete infraenv "$INFRAENV_NAME" -n "$AGENT_NAMESPACE" --ignore-not-found --wait=true --timeout=2m || true
        if ! remaining_infraenv=$(oc get infraenv "$INFRAENV_NAME" -n "$AGENT_NAMESPACE" --ignore-not-found -o name 2>/dev/null); then
          management_cleanup_failed=true
        elif [[ -n "$remaining_infraenv" ]]; then
          echo "Run-owned InfraEnv $INFRAENV_NAME remains in namespace $AGENT_NAMESPACE."
          management_cleanup_failed=true
        fi
      else
        echo "InfraEnv $INFRAENV_NAME is not labeled as owned by this run; leaving it untouched."
        management_cleanup_failed=true
      fi
    fi
  fi
  if [[ -s "$SHARED_DIR/nutanix_pull_secret_name" ]]; then
    PULL_SECRET_NAME=$(cat "$SHARED_DIR/nutanix_pull_secret_name")
    if ! secret_json=$(oc get secret "$PULL_SECRET_NAME" -n "$AGENT_NAMESPACE" --ignore-not-found -o json 2>/dev/null); then
      management_cleanup_failed=true
    elif [[ -n "$secret_json" ]]; then
      secret_run=$(jq -r --arg key "$RUN_LABEL_KEY" '.metadata.labels[$key] // empty' <<<"$secret_json")
      if [[ "$secret_run" == "$CLUSTER_NAME" ]]; then
        oc delete secret "$PULL_SECRET_NAME" -n "$AGENT_NAMESPACE" --ignore-not-found || true
        if ! remaining_secret=$(oc get secret "$PULL_SECRET_NAME" -n "$AGENT_NAMESPACE" --ignore-not-found -o name 2>/dev/null); then
          management_cleanup_failed=true
        elif [[ -n "$remaining_secret" ]]; then
          echo "Run-owned pull secret $PULL_SECRET_NAME remains in namespace $AGENT_NAMESPACE."
          management_cleanup_failed=true
        fi
      else
        echo "Pull secret $PULL_SECRET_NAME is not labeled as owned by this run; leaving it untouched."
        management_cleanup_failed=true
      fi
    fi
  fi
fi

vm_uuids_file="$SHARED_DIR/vm_uuids.txt"
image_uuid_file="$SHARED_DIR/image_uuid.txt"

# Prism v3 list responses are paginated. Check every page for exact-name matches.
find_prism_uuid_by_name() {
  local endpoint=$1 kind=$2 name=$3 offset=0 page_size=500 response total count page_matches uuid
  local -a matches=()
  while :; do
    response=$(curl --silent --show-error --fail --insecure --user "$NUTANIX_USERNAME:$NUTANIX_PASSWORD" \
      -H 'Content-Type: application/json' -X POST "$NUTANIX_PC_URL/api/nutanix/v3/$endpoint/list" \
      --data "$(jq -nc --arg kind "$kind" --argjson offset "$offset" --argjson length "$page_size" \
        '{kind:$kind,offset:$offset,length:$length}')") || return 1
    total=$(jq -er '.metadata.total_matches | select(type == "number" and . >= 0)' <<<"$response") || return 1
    count=$(jq -er '.entities | if type == "array" then length else error("Missing Prism entities") end' <<<"$response") || return 1
    if (( offset + count > total || (count == 0 && offset < total) )); then
      echo "Prism returned an incomplete $endpoint page; cleanup cannot be verified." >&2
      return 1
    fi
    page_matches=$(jq -r --arg name "$name" '.entities[] | select(.spec.name == $name) | .metadata.uuid' <<<"$response") || return 1
    while IFS= read -r uuid; do
      [[ -n "$uuid" ]] && matches+=("$uuid")
    done <<<"$page_matches"
    offset=$((offset + count))
    (( offset >= total )) && break
  done
  if (( ${#matches[@]} > 1 )); then
    echo "More than one Prism $kind has the exact run-owned name $name; refusing broad cleanup." >&2
    return 1
  fi
  if (( ${#matches[@]} == 1 )); then
    [[ "${matches[0]}" =~ ^[0-9a-fA-F-]{36}$ ]] || return 1
    printf '%s\n' "${matches[0]}"
  fi
}

find_owned_worker_uuid() {
  local vm_name=$1 uuid expected_mac vm_json
  uuid=$(find_prism_uuid_by_name vms vm "$vm_name") || return 1
  [[ -n "$uuid" ]] || return 0

  if [[ ! -s "$worker_macs_file" || -z "${SUBNET_UUID:-}" ]] ||
     ! expected_mac=$(jq -er --arg name "$vm_name" '.[] | select(.name == $name) | .mac' "$worker_macs_file"); then
    echo "No MAC reservation or subnet is available to verify ownership of VM $vm_name." >&2
    return 1
  fi
  vm_json=$(curl --silent --show-error --fail --insecure --max-time 30 \
    --user "$NUTANIX_USERNAME:$NUTANIX_PASSWORD" "$NUTANIX_PC_URL/api/nutanix/v3/vms/$uuid") || return 1
  # A VM still being created has not settled: its deletion can race with the
  # create task, so ownership alone must not treat the create as finished.
  if jq -e '(.status.state // "") == "PENDING" or (.status.resources.power_state // "") == "PENDING"' \
    <<<"$vm_json" >/dev/null; then
    echo "VM $vm_name is still being created; its state is not settled." >&2
    return 1
  fi
  if ! jq -e --arg name "$vm_name" --arg mac "$expected_mac" --arg subnet "$SUBNET_UUID" '
    .spec.name == $name and any(.spec.resources.nic_list[]?;
      .subnet_reference.uuid == $subnet and (.mac_address // "" | ascii_downcase) == $mac)
  ' <<<"$vm_json" >/dev/null; then
    echo "VM $vm_name does not match the reserved MAC on the worker subnet." >&2
    return 1
  fi
  printf '%s\n' "$uuid"
}

record_vm_uuid() {
  local uuid=$1
  if [[ -f "$vm_uuids_file" ]] && grep -Fxq "$uuid" "$vm_uuids_file"; then return 0; fi
  if [[ -s "$vm_uuids_file" && -n "$(tail -c 1 "$vm_uuids_file")" ]]; then
    printf '\n' >> "$vm_uuids_file"
  fi
  printf '%s\n' "$uuid" >> "$vm_uuids_file"
}

wait_for_worker_create() {
  local task=$1 response status deadline=$((SECONDS + 360))
  while (( SECONDS < deadline )); do
    if response=$(curl --silent --show-error --fail --insecure --max-time 15 \
      --user "$NUTANIX_USERNAME:$NUTANIX_PASSWORD" \
      "$NUTANIX_PC_URL/api/nutanix/v3/tasks/$task"); then
      status=$(jq -r '.status // empty' <<< "$response") || return 1
      case "$status" in
        SUCCEEDED|FAILED|ABORTED|CANCELLED|CANCELED) return 0 ;;
      esac
    fi
    sleep 10
  done
  return 1
}

worker_cleanup_incomplete=false
unaccounted_workers=false
if [[ -e "$SHARED_DIR/nutanix_worker_create_started" ]]; then
  if [[ ! -s "$worker_names_file" ]]; then
    echo "No worker names were recorded after provisioning started; cleanup cannot be verified."
    exit 1
  fi
  while IFS= read -r vm_name || [[ -n "$vm_name" ]]; do
    [[ -n "$vm_name" ]] || continue
    if [[ ! "$vm_name" =~ ^$CLUSTER_NAME-worker-[0-9]+$ ]]; then
      echo "A recorded worker name is invalid; refusing VM cleanup."
      exit 1
    fi
    record="$SHARED_DIR/nutanix_worker_create-$vm_name.json"
    if [[ ! -e "$record" ]]; then
      # A missing record does not prove the create was never submitted: the
      # marker is written before any per-worker record, and a submission can
      # still be outstanding or its record lost when cleanup runs. Fall back
      # to the name/MAC/subnet ownership check.
      if uuid=$(find_owned_worker_uuid "$vm_name"); then
        if [[ -n "$uuid" ]]; then
          jq -n --arg uuid "$uuid" '{recoveredVmUUID: $uuid}' > "$record.tmp"
          mv "$record.tmp" "$record"
          record_vm_uuid "$uuid"
          continue
        fi
        # No owned VM was found, but the create may still be outstanding; an
        # empty listing is inconclusive, so keep the discovery image.
        echo "No create record and no owned VM for $vm_name; its create may still be outstanding."
      fi
      worker_cleanup_incomplete=true
      continue
    fi
    if uuid=$(jq -er '.recoveredVmUUID | strings | select(test("^[0-9a-fA-F-]{36}$"))' "$record" 2>/dev/null); then
      record_vm_uuid "$uuid"
      continue
    fi
    if create_ids=$(jq -er '
      [.taskStatus, .vmUUID] |
      select(all(.[]; type == "string")) |
      select(.[0] == "SUCCEEDED" or .[0] == "FAILED" or .[0] == "ABORTED" or
             .[0] == "CANCELLED" or .[0] == "CANCELED") |
      select(.[1] | test("^[0-9a-fA-F-]{36}$")) | @tsv
    ' "$record" 2>/dev/null); then
      # Provisioning already observed this task reach a terminal state, so
      # teardown must not depend on the historical task being queryable.
      IFS=$'\t' read -r _ uuid <<< "$create_ids"
      record_vm_uuid "$uuid"
      continue
    fi
    if jq -e '.createErrored == true' "$record" >/dev/null 2>&1; then
      # The submitter observed this create fail, so no submission is
      # outstanding: an owned VM still present is a lost response whose
      # create took effect, and a reconfirmed empty listing means Prism
      # never created it, so the discovery image need not be retained.
      errored_uuid=""
      errored_absent=false
      for attempt in 1 2; do
        if errored_uuid=$(find_owned_worker_uuid "$vm_name"); then
          [[ -n "$errored_uuid" ]] && break
          if (( attempt == 2 )); then errored_absent=true; break; fi
        elif (( attempt == 2 )); then
          break
        fi
        # Reconfirm once: a create accepted just before the observed error
        # can still be appearing in the Prism inventory.
        sleep 60
      done
      if [[ -n "$errored_uuid" ]]; then
        jq -n --arg uuid "$errored_uuid" '{recoveredVmUUID: $uuid}' > "$record.tmp"
        mv "$record.tmp" "$record"
        record_vm_uuid "$errored_uuid"
        continue
      fi
      if [[ "$errored_absent" == true ]]; then
        echo "Prism rejected the create for $vm_name and no owned VM exists."
        continue
      fi
      echo "The Prism outcome for the failed create of $vm_name is unknown."
      worker_cleanup_incomplete=true
      continue
    fi
    if create_ids=$(jq -er '
      [.taskUUID, .vmUUID] |
      select(all(.[]; type == "string" and test("^[0-9a-fA-F-]{36}$"))) | @tsv
    ' "$record" 2>/dev/null); then
      IFS=$'\t' read -r task_uuid uuid <<< "$create_ids"
      if wait_for_worker_create "$task_uuid"; then
        # Use the VM UUID from Prism's response even if the list has not
        # caught up. A failed create can also leave a partially created VM.
        # Persist the terminal result so cleanup retries can re-verify VM
        # absence without the historical task being queryable.
        jq -n --arg uuid "$uuid" '{recoveredVmUUID: $uuid}' > "$record.tmp"
        mv "$record.tmp" "$record"
        record_vm_uuid "$uuid"
        continue
      fi
    elif uuid=$(find_owned_worker_uuid "$vm_name") && [[ -n "$uuid" ]]; then
      # Keep the verified UUID tied to this worker across cleanup retries,
      # including after the VM has disappeared from the Prism inventory.
      jq -n --arg uuid "$uuid" '{recoveredVmUUID: $uuid}' > "$record.tmp"
      mv "$record.tmp" "$record"
      record_vm_uuid "$uuid"
      continue
    fi
    echo "The Prism create outcome for $vm_name is unknown."
    worker_cleanup_incomplete=true
  done < "$worker_names_file"
elif [[ -s "$worker_names_file" ]]; then
  # Check the InfraEnv reservations even if the workers step lost all its state.
  recorded_vm_count=0
  if [[ -s "$vm_uuids_file" ]]; then
    recorded_vm_count=$(awk 'NF && !seen[$0]++ { count++ } END { print count + 0 }' "$vm_uuids_file")
  fi
  expected_vm_count=$(awk 'NF { count++ } END { print count + 0 }' "$worker_names_file")
  if (( recorded_vm_count < expected_vm_count )); then
    while IFS= read -r vm_name || [[ -n "$vm_name" ]]; do
      [[ -n "$vm_name" ]] || continue
      if ! uuid=$(find_owned_worker_uuid "$vm_name"); then
        worker_cleanup_incomplete=true
      elif [[ -n "$uuid" ]]; then
        record_vm_uuid "$uuid"
      fi
    done < "$worker_names_file"
    if [[ ! -s "$vm_uuids_file" ]] ||
       (( $(awk 'NF && !seen[$0]++ { count++ } END { print count + 0 }' "$vm_uuids_file") < expected_vm_count )); then
      unaccounted_workers=true
    fi
  fi
elif [[ -e "$vm_uuids_file" || -e "$image_uuid_file" ]]; then
  echo "No worker names are available to recover Prism create requests."
  worker_cleanup_incomplete=true
fi

if [[ -s "$image_name_file" ]] &&
   [[ ! -s "$image_uuid_file" || ! "$(<"$image_uuid_file")" =~ ^[0-9a-fA-F-]{36}$ ]]; then
  image_name=$(cat "$SHARED_DIR/nutanix_image_name")
  uuid=$(find_prism_uuid_by_name images image "$image_name") || exit 1
  if [[ -n "$uuid" ]]; then
    printf '%s\n' "$uuid" > "$image_uuid_file"
  fi
fi

# Workers boot from the discovery image. If it exists or the workers step
# saved UUID files, a missing VM in the listing leaves its create unverified.
if [[ "$unaccounted_workers" == true && ( -e "$vm_uuids_file" || -e "$image_uuid_file" ) ]]; then
  worker_cleanup_incomplete=true
fi

mkdir -p "$ARTIFACT_DIR"
vm_uuids_artifact="$ARTIFACT_DIR/nutanix-vm-uuids.txt"
image_uuid_artifact="$ARTIFACT_DIR/nutanix-image-uuid.txt"
: > "$vm_uuids_artifact"
: > "$image_uuid_artifact"
if [[ -f "$vm_uuids_file" ]]; then cp "$vm_uuids_file" "$vm_uuids_artifact"; fi
if [[ -f "$image_uuid_file" ]]; then cp "$image_uuid_file" "$image_uuid_artifact"; fi

if [[ -s "$vm_uuids_artifact" || -s "$image_uuid_artifact" ]]; then
  if [[ -n "${AGENT_QE_INFRA_ANSIBLE_DIR:-}" ]]; then
    ANSIBLE_FILES_DIR=${AGENT_QE_INFRA_ANSIBLE_DIR}
  else
    ANSIBLE_FILES_DIR=/go/src/github.com/openshift-eng/agent-qe-infra/ansible-files
  fi
  if [[ ! -f "$ANSIBLE_FILES_DIR/vars/ci_nutanix.yml" ]]; then
    echo "Cannot delete recorded Nutanix UUIDs without the agent-qe-infra extra ref."
    exit 1
  fi
  cleanup_vars=$(jq -Rs --arg image_uuid "$(<"$image_uuid_artifact")" '
    {vm_uuids: split("\n") | map(select(length > 0)), image_uuid: $image_uuid} |
    if all(.vm_uuids[]; test("^[0-9a-fA-F-]{36}$")) and (.image_uuid | test("^([0-9a-fA-F-]{36})?$"))
    then . else error("Invalid Nutanix UUID in cleanup state") end
  ' "$vm_uuids_artifact")
  WORK_DIR=/tmp/hcp-agent-nutanix
  mkdir -p "$WORK_DIR"
  cleanup_playbook=/tmp/hcp-agent-nutanix-cleanup.yml
  cat > "$cleanup_playbook" <<EOF
- name: Delete only run-recorded Nutanix resources
  hosts: localhost
  gather_facts: false
  connection: local
  vars_files:
    - "$ANSIBLE_FILES_DIR/vars/ci_nutanix.yml"
  module_defaults:
    group/nutanix.ncp.ntnx:
      nutanix_username: "{{ lookup('env', 'NUTANIX_USERNAME') }}"
      nutanix_password: "{{ lookup('env', 'NUTANIX_PASSWORD') }}"
      nutanix_host: "{{ lookup('env', 'NUTANIX_HOST') }}"
      validate_certs: false
  tasks:
    - name: Delete recorded worker VMs
      nutanix.ncp.ntnx_vms:
        vm_uuid: "{{ item }}"
        state: absent
      loop: "{{ vm_uuids }}"
      ignore_errors: true
      tags: workers
    - name: Delete recorded discovery image
      nutanix.ncp.ntnx_images:
        image_uuid: "{{ image_uuid }}"
        state: absent
        wait: true
      when: image_uuid | length > 0
      ignore_errors: true
      tags: image
EOF
fi

run_prism_cleanup() {
  ANSIBLE_COLLECTIONS_PATH="/output/.ansible/collections:/usr/share/ansible/collections${ANSIBLE_COLLECTIONS_PATH:+:$ANSIBLE_COLLECTIONS_PATH}" \
    HOME="$WORK_DIR" ANSIBLE_LOCAL_TEMP=/tmp ANSIBLE_REMOTE_TEMP=/tmp \
    ANSIBLE_ROLES_PATH="$ANSIBLE_FILES_DIR/roles" \
    ansible-playbook -i localhost, --extra-vars "$cleanup_vars" --tags "$1" "$cleanup_playbook"
}

function wait_for_uuid_absent() {
  local endpoint=$1
  local uuid=$2
  local code
  for ((attempt = 1; attempt <= 20; attempt++)); do
    code=$(curl --silent --show-error --insecure --user "$NUTANIX_USERNAME:$NUTANIX_PASSWORD" \
      -o /dev/null -w '%{http_code}' "$NUTANIX_PC_URL/api/nutanix/v3/$endpoint/$uuid") || return 1
    if [[ "$code" == "404" ]]; then
      return 0
    fi
    sleep 15
  done
  return 1
}

if [[ -s "$vm_uuids_artifact" ]]; then run_prism_cleanup workers; fi
while IFS= read -r uuid || [[ -n "$uuid" ]]; do
  [[ -n "$uuid" ]] || continue
  if ! wait_for_uuid_absent vms "$uuid"; then
    echo "Nutanix VM UUID $uuid is still present or its deletion could not be verified for lease $lease_resource."
    exit 1
  fi
done < "$vm_uuids_artifact"

if [[ "$worker_cleanup_incomplete" == true ]]; then
  echo "Worker cleanup is incomplete; retaining the discovery image and state for lease $lease_resource."
  exit 1
fi

if [[ -s "$image_uuid_artifact" ]]; then
  image_uuid=$(<"$image_uuid_artifact")
  run_prism_cleanup image
  if ! wait_for_uuid_absent images "$image_uuid"; then
    echo "Nutanix image UUID $image_uuid is still present or its deletion could not be verified for lease $lease_resource."
    exit 1
  fi
fi

if [[ "$management_cleanup_failed" == "true" ]]; then
  echo "Nutanix resources are gone, but run-owned management resources remain or could not be verified for lease $lease_resource."
  exit 1
fi

rm -f "$SHARED_DIR/nutanix_pull_secret_created"
rm -rf /tmp/hcp-agent-nutanix
if [[ -e "$SHARED_DIR/nutanix_ingress_tunnel_state.json" ]]; then
  touch "$SHARED_DIR/nutanix_destroy_complete"
else
  rm -f "$SHARED_DIR/nutanix_context.sh" "$SHARED_DIR/nutanix_ingress_vip"
fi
printf "Deleted this run's Nutanix resources for lease %s; CI-operator releases the lease after the workflow.\n" "$lease_resource"
if [[ "$tracing_enabled" == true ]]; then set -x; fi
