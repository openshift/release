#!/bin/bash

set -euo pipefail
shopt -s inherit_errexit

SKIP_FILE="${SHARED_DIR}/ztwim-upgrade-skip"
SELECTION_FILE="${SHARED_DIR}/ztwim-upgrade-selection.env"
HEAD_FILE="${SHARED_DIR}/ztwim-upgrade-head"

if [[ -f "${SKIP_FILE}" ]]; then
    echo "No catalog for this OpenShift version; skipping."
    exit 0
fi
if [[ ! -f "${SELECTION_FILE}" ]]; then
    echo "prepare step did not write ${SELECTION_FILE}" >&2
    exit 1
fi

# shellcheck disable=SC1090
source "${SELECTION_FILE}"
if [[ "${SKIP:-1}" != "0" ]]; then
    echo "prepare step did not select a catalog" >&2
    exit 1
fi

NS="zero-trust-workload-identity-manager"
SUB="openshift-zero-trust-workload-identity-manager"
DEPLOY="zero-trust-workload-identity-manager-controller-manager"
CHANNEL_PATH="/configs/${PACKAGE_NAME}/channel.yaml"

catalog_pod="$(oc get pods -n "${CATALOG_NAMESPACE}" -l "olm.catalogSource=${CATALOG_NAME}" -o jsonpath='{.items[0].metadata.name}')"
if [[ -z "${catalog_pod}" ]]; then
    echo "catalog pod for ${CATALOG_NAME} was not found" >&2
    exit 1
fi
catalog_image_id="$(oc get pod -n "${CATALOG_NAMESPACE}" "${catalog_pod}" -o jsonpath='{.status.containerStatuses[0].imageID}' 2>/dev/null || true)"
if [[ "${catalog_image_id}" != *"${CATALOG_DIGEST}"* ]]; then
    echo "catalog pod ${catalog_pod} is not serving ${CATALOG_DIGEST} (imageID=${catalog_image_id:-<none>})" >&2
    exit 1
fi

echo "Reading ${CHANNEL_PATH} from ${catalog_pod}"
channel_file="$(mktemp)"
chain_file="$(mktemp)"
trap 'rm -f "${channel_file}" "${chain_file}"' EXIT
oc exec -n "${CATALOG_NAMESPACE}" "${catalog_pod}" -- cat "${CHANNEL_PATH}" > "${channel_file}"

python3 - "${channel_file}" > "${chain_file}" <<'PY'
import sys

entries = []
current = None
with open(sys.argv[1], encoding="utf-8") as handle:
    for raw in handle:
        line = raw.strip()
        if line.startswith("- name:"):
            current = {"name": line.split(":", 1)[1].strip().strip("'\"")}
            entries.append(current)
        elif line.startswith("replaces:") and current is not None:
            current["replaces"] = line.split(":", 1)[1].strip().strip("'\"")
if not entries:
    raise SystemExit("channel.yaml has no entries")

by_name = {}
for entry in entries:
    name = entry["name"]
    if name in by_name:
        raise SystemExit(f"duplicate channel entry {name}")
    by_name[name] = entry

# OLM allows the oldest remaining entry to replace a CSV that is no longer
# in this channel. Treat a missing or out-of-channel replaces as a start.
starts = []
next_of = {}
for entry in entries:
    previous = entry.get("replaces")
    if not previous or previous not in by_name:
        starts.append(entry)
        continue
    if previous in next_of:
        raise SystemExit(f"{previous} is replaced by both {next_of[previous]} and {entry['name']}")
    next_of[previous] = entry["name"]
if len(starts) != 1:
    names = ", ".join(entry["name"] for entry in starts) or "<none>"
    raise SystemExit(f"expected one channel start, found {names}")

ordered = [starts[0]["name"]]
seen = set(ordered)
while ordered[-1] in next_of:
    nxt = next_of[ordered[-1]]
    if nxt in seen:
        raise SystemExit("channel replaces cycle")
    ordered.append(nxt)
    seen.add(nxt)
if len(ordered) != len(entries):
    missing = ", ".join(name for name in by_name if name not in seen)
    raise SystemExit(f"channel is not a single line, unvisited: {missing}")
for name in ordered:
    print(name)
PY

mapfile -t CSV_CHAIN < "${chain_file}"

if [[ "${#CSV_CHAIN[@]}" -eq 0 ]]; then
    echo "channel chain is empty" >&2
    exit 1
fi

echo "Upgrade chain:"
printf '  %s\n' "${CSV_CHAIN[@]}"
HEAD_CSV="${CSV_CHAIN[-1]}"
START_CSV="${CSV_CHAIN[0]}"

oc apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: ${NS}
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: ${NS}
  namespace: ${NS}
spec: {}
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: ${SUB}
  namespace: ${NS}
spec:
  name: ${PACKAGE_NAME}
  channel: ${CHANNEL_NAME}
  source: ${CATALOG_NAME}
  sourceNamespace: ${CATALOG_NAMESPACE}
  installPlanApproval: Manual
  startingCSV: ${START_CSV}
EOF

approve_installplan_for() {
    local target="$1" ip=""
    for _ in $(seq 1 80); do
        ip="$(oc get installplan -n "${NS}" -o json | python3 -c '
import json
import sys
target = sys.argv[1]
document = json.load(sys.stdin)
for item in document.get("items") or []:
    spec = item.get("spec") or {}
    if spec.get("approved") is True:
        continue
    names = spec.get("clusterServiceVersionNames") or []
    if target in names:
        print(item["metadata"]["name"])
        break
' "${target}")"
        if [[ -n "${ip}" ]]; then
            break
        fi
        sleep 15
    done
    if [[ -z "${ip}" ]]; then
        echo "no unapproved InstallPlan for ${target}" >&2
        oc get installplan -n "${NS}" -o wide || true
        oc get subscription "${SUB}" -n "${NS}" -o yaml || true
        return 1
    fi
    echo "Approving InstallPlan ${ip} for ${target}"
    oc patch installplan "${ip}" -n "${NS}" --type=merge -p '{"spec":{"approved":true}}'
}

wait_csv_succeeded() {
    local csv="$1" phase=""
    for _ in $(seq 1 60); do
        phase="$(oc get csv "${csv}" -n "${NS}" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
        if [[ "${phase}" == "Succeeded" ]]; then
            echo "CSV ${csv} is Succeeded"
            return 0
        fi
        echo "CSV ${csv} phase=${phase:-<absent>}"
        sleep 20
    done
    echo "CSV ${csv} did not reach Succeeded within 20m (last phase: ${phase:-<absent>})" >&2
    oc get csv -n "${NS}" || true
    return 1
}

wait_deployment() {
    local available=""
    for _ in $(seq 1 30); do
        if oc get deployment "${DEPLOY}" -n "${NS}" >/dev/null 2>&1; then
            oc wait --for=condition=Available "deployment/${DEPLOY}" -n "${NS}" --timeout=10m
            return 0
        fi
        echo "Waiting for deployment ${DEPLOY}"
        sleep 10
    done
    echo "deployment ${DEPLOY} did not appear" >&2
    oc get deployment -n "${NS}" -o wide || true
    return 1
}

for csv in "${CSV_CHAIN[@]}"; do
    phase="$(oc get csv "${csv}" -n "${NS}" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    if [[ "${phase}" != "Succeeded" ]]; then
        approve_installplan_for "${csv}"
        wait_csv_succeeded "${csv}"
    else
        echo "CSV ${csv} is already Succeeded"
    fi
    wait_deployment
done

installed=""
for _ in $(seq 1 30); do
    installed="$(oc get subscription "${SUB}" -n "${NS}" -o jsonpath='{.status.installedCSV}' 2>/dev/null || true)"
    if [[ "${installed}" == "${HEAD_CSV}" ]]; then
        break
    fi
    echo "installedCSV=${installed:-<none>} waiting for ${HEAD_CSV}"
    sleep 10
done
if [[ "${installed}" != "${HEAD_CSV}" ]]; then
    echo "installedCSV ${installed:-<none>} is not the channel head ${HEAD_CSV}" >&2
    oc get subscription "${SUB}" -n "${NS}" -o yaml || true
    exit 1
fi

printf '%s\n' "${HEAD_CSV}" > "${HEAD_FILE}"
echo "Subscription is installed at ${HEAD_CSV}"
