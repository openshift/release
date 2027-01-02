#!/bin/bash

set -euo pipefail
shopt -s inherit_errexit

# Disable tracing for the whole step. Pull-secret material is handled below.
set +x

SKIP_FILE="${SHARED_DIR}/ztwim-upgrade-skip"
SELECTION_FILE="${SHARED_DIR}/ztwim-upgrade-selection.env"
VALIDATE_FILE="${SHARED_DIR}/ztwim-upgrade-validate.json"
rm -f "${SKIP_FILE}" "${SELECTION_FILE}" "${VALIDATE_FILE}"

if [[ -z "${ZTWIM_OCP_VERSION:-}" ]]; then
    echo "ZTWIM_OCP_VERSION is required" >&2
    exit 1
fi

UPGRADE_FILE="${ZTWIM_UPGRADE_FILE:-test/upgrade/catalogs.yaml}"
if [[ ! -f "${UPGRADE_FILE}" ]]; then
    echo "upgrade file not found: ${UPGRADE_FILE}" >&2
    exit 1
fi

if ! command -v python3 >/dev/null 2>&1; then
    echo "python3 is required to read ${UPGRADE_FILE}" >&2
    exit 1
fi

python3 - "${UPGRADE_FILE}" "${ZTWIM_OCP_VERSION}" "${SELECTION_FILE}" "${VALIDATE_FILE}" <<'PY'
import json
import re
import shlex
import sys

path, version, selection_path, validate_path = sys.argv[1:5]
proxy_host = "registry-proxy.engineering.redhat.com/"
brew_host = "brew.registry.redhat.io/"
digest_re = re.compile(r"sha256:[0-9a-f]{64}")

def strip_inline_comment(value):
    in_quote = None
    for index, char in enumerate(value):
        if in_quote:
            if char == in_quote:
                in_quote = None
            continue
        if char in ("'", '"'):
            in_quote = char
            continue
        if char == "#":
            return value[:index].rstrip()
    return value

def coerce(value):
    value = strip_inline_comment(value).strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in ("'", '"'):
        value = value[1:-1]
    if value == "true":
        return True
    if value == "false":
        return False
    return value

def parse_upgrade(text):
    root = {
        "mirror": {"mirrors": []},
        "catalogs": {},
        "images": {},
    }
    section = None
    current = None
    for raw in text.splitlines():
        stripped = strip_inline_comment(raw)
        if not stripped.strip() or stripped.lstrip().startswith("#"):
            continue
        indent = len(stripped) - len(stripped.lstrip(" "))
        line = stripped.strip()
        if indent == 0:
            key, _, val = line.partition(":")
            key = key.strip()
            val = val.strip()
            section = None
            current = None
            if key in ("mirror", "catalogs", "images") and val == "":
                section = key
            elif key in ("apiVersion", "kind"):
                root[key] = coerce(val)
            else:
                raise SystemExit(f"unexpected root field {key}")
            continue
        if section == "mirror" and indent == 2:
            key, _, val = line.partition(":")
            key = key.strip()
            if key == "mirrors" and val.strip() == "":
                continue
            root["mirror"][key] = coerce(val)
            continue
        if section == "mirror" and indent == 4 and line.startswith("- "):
            root["mirror"]["mirrors"].append(coerce(line[2:]))
            continue
        if section in ("catalogs", "images") and indent == 2 and line.endswith(":"):
            current = coerce(line[:-1].strip())
            root[section][current] = {}
            continue
        if section in ("catalogs", "images") and indent == 4 and current is not None:
            key, _, val = line.partition(":")
            root[section][current][key.strip()] = coerce(val)
            continue
        raise SystemExit(f"cannot parse line: {raw}")
    return root

def load_upgrade(text):
    try:
        import yaml
    except ImportError:
        yaml = None
    if yaml is not None:
        loaded = yaml.safe_load(text)
        if not isinstance(loaded, dict):
            raise SystemExit("upgrade file is not a YAML mapping")
        catalogs = loaded.get("catalogs") or {}
        images = loaded.get("images") or {}
        loaded["catalogs"] = {str(key): (value or {}) for key, value in catalogs.items()}
        loaded["images"] = {str(key): (value or {}) for key, value in images.items()}
        loaded.setdefault("mirror", {})
        return loaded
    return parse_upgrade(text)

def require(item, field):
    value = item.get(field)
    if not isinstance(value, str) or not value:
        raise SystemExit(f"catalog {version} is missing {field}")
    return value

with open(path, encoding="utf-8") as handle:
    document = load_upgrade(handle.read())

catalogs = document["catalogs"]
if version not in catalogs:
    with open(selection_path, "w", encoding="utf-8") as handle:
        handle.write("SKIP=1\n")
    sys.exit(0)

catalog = catalogs[version]
image = require(catalog, "image")
digest = require(catalog, "digest")
if not image.startswith(proxy_host):
    raise SystemExit(
        f"catalog {version} image must start with {proxy_host}"
    )
if not digest_re.fullmatch(digest):
    raise SystemExit(f"catalog {version} digest is not a sha256")
brew_image = brew_host + image[len(proxy_host):]
if "@" in brew_image:
    raise SystemExit(f"catalog {version} image must be a tag, not a digest")

mirror = document["mirror"]
mirrors = mirror.get("mirrors") or []
if mirrors != ["brew.registry.redhat.io"]:
    raise SystemExit("mirror.mirrors must be exactly brew.registry.redhat.io")
if mirror.get("source") != "registry.stage.redhat.io":
    raise SystemExit("mirror.source must be registry.stage.redhat.io")
if mirror.get("mirrorSourcePolicy") != "AllowContactingSource":
    raise SystemExit("mirror.mirrorSourcePolicy must be AllowContactingSource")

validated = []
for key, item in document["images"].items():
    if item.get("validate") is not True:
        continue
    component_image = item.get("image")
    if not isinstance(component_image, str) or "@sha256:" not in component_image:
        raise SystemExit(f"{key} has validate true but no sha256 image")
    component_digest = "sha256:" + component_image.split("@sha256:", 1)[1]
    if not digest_re.fullmatch(component_digest):
        raise SystemExit(f"{key} digest is not a sha256")
    validated.append({
        "key": key,
        "digest": component_digest,
        "image": component_image,
    })
if not validated:
    raise SystemExit("no images are marked validate true")

fields = {
    "SKIP": "0",
    "CATALOG_NAME": require(catalog, "name"),
    "CATALOG_NAMESPACE": require(catalog, "namespace"),
    "PACKAGE_NAME": require(catalog, "package"),
    "CHANNEL_NAME": require(catalog, "channel"),
    "BREW_IMAGE": brew_image,
    "CATALOG_DIGEST": digest,
    "MIRROR_SOURCE": mirror["source"],
    "MIRROR_MIRROR": mirrors[0],
    "MIRROR_POLICY": mirror["mirrorSourcePolicy"],
}
with open(selection_path, "w", encoding="utf-8") as handle:
    for key, value in fields.items():
        handle.write(f"{key}={shlex.quote(str(value))}\n")
with open(validate_path, "w", encoding="utf-8") as handle:
    json.dump(validated, handle)
    handle.write("\n")
PY

# shellcheck disable=SC1090
source "${SELECTION_FILE}"
if [[ "${SKIP}" == "1" ]]; then
    echo "No catalog for OpenShift ${ZTWIM_OCP_VERSION}; skipping."
    touch "${SKIP_FILE}"
    exit 0
fi

echo "OpenShift ${ZTWIM_OCP_VERSION} catalog ${CATALOG_NAME} image ${BREW_IMAGE}"

STAGE_CREDENTIALS="${ZTWIM_STAGE_CREDENTIALS:-/var/run/secrets/ci-pull-credentials/.dockerconfigjson}"
BREW_CREDENTIALS="${ZTWIM_BREW_CREDENTIALS:-/var/run/brew-pullsecret/.dockerconfigjson}"
for credentials in "${STAGE_CREDENTIALS}" "${BREW_CREDENTIALS}"; do
    if [[ ! -f "${credentials}" ]]; then
        echo "registry credentials file is missing: ${credentials}" >&2
        exit 1
    fi
done

pull_secret_dir="$(mktemp -d)"
trap 'rm -rf "${pull_secret_dir}"' EXIT
echo "Extracting the cluster pull secret"
oc extract secret/pull-secret -n openshift-config --confirm --to "${pull_secret_dir}" >/dev/null

# Merge stage and brew auth into the existing pull secret. Do not print it.
python3 - "${pull_secret_dir}/.dockerconfigjson" "${STAGE_CREDENTIALS}" "${BREW_CREDENTIALS}" "${pull_secret_dir}/new-dockerconfigjson" <<'PY'
import json
import sys

cluster_path, stage_path, brew_path, output_path = sys.argv[1:5]
stage_host = "registry.stage.redhat.io"
brew_host = "brew.registry.redhat.io"

def load(path):
    with open(path, encoding="utf-8") as handle:
        return json.load(handle)

def auths_of(document):
    return document.get("auths") or {}

def auth_value(entry):
    if not isinstance(entry, dict):
        return ""
    return entry.get("auth") or ""

cluster = load(cluster_path)
auths = cluster.setdefault("auths", {})

stage_auth = auth_value(auths_of(load(stage_path)).get(stage_host))
if not stage_auth:
    raise SystemExit(f"no credentials for {stage_host} in ci-pull-credentials")
auths.setdefault(stage_host, {})["auth"] = stage_auth
merged_hosts = [stage_host]

brew_auths = auths_of(load(brew_path))
for registry, entry in brew_auths.items():
    token = auth_value(entry)
    if not token:
        continue
    auths.setdefault(registry, {})["auth"] = token
    if registry not in merged_hosts:
        merged_hosts.append(registry)

if not auth_value(auths.get(brew_host)):
    for fallback in ("registry.redhat.io", "registry.connect.redhat.com"):
        token = auth_value(brew_auths.get(fallback)) or auth_value(auths.get(fallback))
        if token:
            auths.setdefault(brew_host, {})["auth"] = token
            merged_hosts.append(brew_host)
            break

if not auth_value(auths.get(brew_host)):
    raise SystemExit(
        f"no credentials for {brew_host} in brew-registry-pullsecret "
        "(and no registry.redhat.io fallback)"
    )

with open(output_path, "w", encoding="utf-8") as handle:
    json.dump(cluster, handle)
print("merged pull-secret hosts: " + ",".join(merged_hosts))
PY
chmod 600 "${pull_secret_dir}/new-dockerconfigjson"

echo "Merging stage and brew credentials into the cluster pull secret"
oc set data secret/pull-secret -n openshift-config \
    --from-file=.dockerconfigjson="${pull_secret_dir}/new-dockerconfigjson" >/dev/null

echo "Applying ImageDigestMirrorSet ztwim-stage-to-brew-mirror"
oc apply -f - <<EOF
apiVersion: config.openshift.io/v1
kind: ImageDigestMirrorSet
metadata:
  name: ztwim-stage-to-brew-mirror
spec:
  imageDigestMirrors:
  - mirrors:
    - ${MIRROR_MIRROR}
    source: ${MIRROR_SOURCE}
    mirrorSourcePolicy: ${MIRROR_POLICY}
EOF

# Pull-secret and IDMS changes are copied onto nodes by MCO. Right after the
# patch the pools are often still Updated=True for the old config, so wait for
# that flag would return immediately. Sleep so a rollout can start, then wait
# until every node is Ready and the pools are Updated again.
echo "Waiting 2 minutes for Machine Config Operator to start applying the pull secret and mirror"
sleep 120

echo "Waiting until all nodes are Ready"
nodes_ready=0
for i in $(seq 1 60); do
    if ! NODE_STATE="$(oc get nodes --no-headers 2>/dev/null)"; then
        echo "could not list nodes, attempt ${i}/60"
        sleep 30
        continue
    fi
    if echo "${NODE_STATE}" | grep -Eq 'NotReady|SchedulingDisabled'; then
        echo "not all nodes Ready, attempt ${i}/60"
        sleep 30
        continue
    fi
    echo "All nodes Ready"
    nodes_ready=1
    break
done
if [[ "${nodes_ready}" != "1" ]]; then
    echo "nodes did not become Ready after the pull-secret and mirror update" >&2
    oc get nodes -o wide || true
    oc get mcp -o wide || true
    exit 1
fi

echo "Waiting for MachineConfigPools to become Updated"
if ! oc wait mcp --all --for=condition=Updated=True --timeout=15m; then
    echo "MachineConfigPools did not become Updated" >&2
    oc get mcp -o wide || true
    oc get nodes -o wide || true
    exit 1
fi

echo "Applying CatalogSource ${CATALOG_NAME}"
oc apply -f - <<EOF
apiVersion: operators.coreos.com/v1alpha1
kind: CatalogSource
metadata:
  name: ${CATALOG_NAME}
  namespace: ${CATALOG_NAMESPACE}
spec:
  sourceType: grpc
  image: ${BREW_IMAGE}
  displayName: Red Hat Brew Stage Catalog
  publisher: grpc
  priority: 1000
  grpcPodConfig:
    securityContextConfig: restricted
EOF

echo "Waiting for catalog ${CATALOG_NAME} to become READY and serve ${CATALOG_DIGEST}"
ready=0
for _ in $(seq 1 60); do
    state="$(oc get catalogsource "${CATALOG_NAME}" -n "${CATALOG_NAMESPACE}" -o jsonpath='{.status.connectionState.lastObservedState}' 2>/dev/null || true)"
    image_id="$(oc get pods -n "${CATALOG_NAMESPACE}" -l "olm.catalogSource=${CATALOG_NAME}" -o jsonpath='{.items[0].status.containerStatuses[0].imageID}' 2>/dev/null || true)"
    echo "catalog state=${state:-<none>} imageID=${image_id:-<none>}"
    if [[ "${state}" == "READY" && "${image_id}" == *"${CATALOG_DIGEST}"* ]]; then
        ready=1
        break
    fi
    sleep 20
done
if [[ "${ready}" != "1" ]]; then
    echo "catalog ${CATALOG_NAME} did not become READY at ${CATALOG_DIGEST}" >&2
    oc get catalogsource "${CATALOG_NAME}" -n "${CATALOG_NAMESPACE}" -o yaml || true
    oc get pods -n "${CATALOG_NAMESPACE}" -l "olm.catalogSource=${CATALOG_NAME}" -o wide || true
    exit 1
fi

echo "Catalog ${CATALOG_NAME} is READY at ${CATALOG_DIGEST}"
