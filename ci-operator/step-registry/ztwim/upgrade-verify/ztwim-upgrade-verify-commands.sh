#!/bin/bash

set -euo pipefail
shopt -s inherit_errexit

SKIP_FILE="${SHARED_DIR}/ztwim-upgrade-skip"
VALIDATE_FILE="${SHARED_DIR}/ztwim-upgrade-validate.json"
HEAD_FILE="${SHARED_DIR}/ztwim-upgrade-head"

if [[ -f "${SKIP_FILE}" ]]; then
    echo "No catalog for this OpenShift version; skipping."
    exit 0
fi
if [[ ! -f "${VALIDATE_FILE}" || ! -f "${HEAD_FILE}" ]]; then
    echo "prepare or hop step did not record the catalog head" >&2
    exit 1
fi

NS="zero-trust-workload-identity-manager"
SUB="openshift-zero-trust-workload-identity-manager"
EXPECTED_HEAD="$(<"${HEAD_FILE}")"
installed="$(oc get subscription "${SUB}" -n "${NS}" -o jsonpath='{.status.installedCSV}')"
if [[ "${installed}" != "${EXPECTED_HEAD}" ]]; then
    echo "installedCSV ${installed:-<none>} is not ${EXPECTED_HEAD}" >&2
    exit 1
fi
echo "Verifying ${installed}"

workdir="$(mktemp -d)"
trap 'rm -rf "${workdir}"' EXIT
oc get csv "${installed}" -n "${NS}" -o json > "${workdir}/csv.json"
oc get pods -n "${NS}" -o json > "${workdir}/pods.json"

python3 - "${VALIDATE_FILE}" "${workdir}/csv.json" "${workdir}/pods.json" <<'PY'
import json
import sys

validate_path, csv_path, pods_path = sys.argv[1:4]
with open(validate_path, encoding="utf-8") as handle:
    components = json.load(handle)
with open(csv_path, encoding="utf-8") as handle:
    csv = json.load(handle)
with open(pods_path, encoding="utf-8") as handle:
    pods = json.load(handle)

related = []
for item in (csv.get("spec") or {}).get("relatedImages") or []:
    related.append(item.get("image") or "")
related_text = "\n".join(related)

running = []
for pod in pods.get("items") or []:
    if (pod.get("status") or {}).get("phase") != "Running":
        continue
    for status in (pod.get("status") or {}).get("containerStatuses") or []:
        if "running" not in ((status.get("state") or {})):
            continue
        running.append(status.get("imageID") or "")
        running.append(status.get("image") or "")
running_text = "\n".join(running)

failed = False
for component in components:
    key = component["key"]
    digest = component["digest"]
    image = component["image"]
    repository = image.split("@", 1)[0]
    repo_path = repository.split("/", 1)[-1]
    # e2e has already created the operands. Every validate:true image must
    # be running. Pods may show the stage host or the brew mirror; match sha256.
    in_related = digest in related_text
    if digest in running_text:
        where = "relatedImages and running" if in_related else "running"
        print(f"component {key}: {digest} is {where}")
        continue
    if any(repo_path in item for item in running):
        print(f"component {key}: {repo_path} is running without digest {digest}", file=sys.stderr)
    else:
        print(f"component {key}: digest {digest} is not running in the operator namespace", file=sys.stderr)
    failed = True

if failed:
    raise SystemExit(1)
PY

echo "Validated images match ${installed}"
