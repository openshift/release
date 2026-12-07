#!/bin/bash
set -euo pipefail

LOGIC_IIB="${MULTISTAGE_PARAM_OVERRIDE_OSL_IIB:-}"
EXPECTED_OCP_MINOR="${MULTISTAGE_PARAM_OVERRIDE_OSL_OCP_VERSION:-}"
LOGIC_STARTING_CSV="${MULTISTAGE_PARAM_OVERRIDE_OSL_STARTING_CSV:-}"
LOGIC_CHANNEL="${MULTISTAGE_PARAM_OVERRIDE_OSL_CHANNEL:-}"
LOGIC_DIGEST="${MULTISTAGE_PARAM_OVERRIDE_OSL_OPERATOR_DIGEST:-}"

if [[ "${JOB_TYPE:-}" == presubmit && "${JOB_NAME:-}" == rehearse-* &&
    -z "${LOGIC_IIB}${EXPECTED_OCP_MINOR}${LOGIC_STARTING_CSV}${LOGIC_CHANNEL}${LOGIC_DIGEST}" ]]; then
    echo "No OSL candidate supplied; running GA tests for rehearsal"
    exit 0
fi

LOGIC_CHANNEL="${LOGIC_CHANNEL:-stable}"
if [[ ! "${LOGIC_IIB}" =~ ^registry-proxy\.engineering\.redhat\.com/rh-osbs/iib@sha256:[0-9a-f]{64}$ ]]; then
    echo "ERROR: OSL_IIB must be a digest-pinned Logic IIB pullspec" >&2
    exit 1
fi
if [[ "${JOB_TYPE:-}" != periodic ||
    ( -n "${EXPECTED_OCP_MINOR}" && ! "${EXPECTED_OCP_MINOR}" =~ ^[0-9]+\.[0-9]+$ ) ||
    ! "${LOGIC_STARTING_CSV}" =~ ^logic-operator\.v[A-Za-z0-9][A-Za-z0-9._-]*$ ||
    ! "${LOGIC_CHANNEL}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ||
    ( -n "${LOGIC_DIGEST}" && ! "${LOGIC_DIGEST}" =~ ^sha256:[0-9a-f]{64}$ ) ]]; then
    echo "ERROR: invalid OSL job type, OCP minor, starting CSV, channel, or operator digest" >&2
    exit 1
fi

MIRROR_REGISTRY_DIR=/var/run/vault/mirror-registry
BREW_REGISTRY="${MIRROR_REGISTRY_DIR}/registry_brew.json"
STAGE_REGISTRY="${MIRROR_REGISTRY_DIR}/registry_stage.json"
WORKDIR=$(mktemp -d)
CATALOG_NAMESPACE=openshift-marketplace
LOGIC_CATALOG=osl-rc-logic

trap 'rm -rf "${WORKDIR}"' EXIT

require_registry_credentials() {
    local path="$1"
    local name="$2"
    [[ -s "${path}" ]] && jq -e \
        '(.user | strings | length > 0) and (.password | strings | length > 0)' \
        "${path}" >/dev/null || {
        echo "ERROR: expected ${name} with non-empty user and password" >&2
        exit 1
    }
}

worker_mcp_diagnostic_summary() {
    local summary=""
    summary=$(jq -r '
        def safe_count: if type == "number" and . >= 0 and floor == . then tostring else "unknown" end;
        .status as $status
        | "updated=\($status.updatedMachineCount | safe_count) ready=\($status.readyMachineCount | safe_count) unavailable=\($status.unavailableMachineCount | safe_count) degraded=\($status.degradedMachineCount | safe_count)"
    ' <<<"${1:-}" 2>/dev/null) || summary='worker status unavailable'
    printf '%s\n' "${summary:-worker status unavailable}"
}

worker_config_has_osl_mirror() {
    local config="$1"
    local machine_config
    machine_config=$(oc get mc "${config}" -o json 2>/dev/null) || return 1
    jq -e --slurpfile policy "${MIRROR_POLICY}" '
        .spec.config.storage.files[]?
        | select(.path == "/etc/containers/registries.conf")
        | .contents.source
        | select(type == "string" and startswith("data:") and contains(";base64,"))
        | split(",")[1] | @base64d | split("[[registry]]")[1:]
        | map([scan("(?m)^\\s*location\\s*=\\s*\"([^\"]+)\"") | .[0]]) as $locations
        | all($policy[0].spec.imageDigestMirrors[];
            . as $rule | any($locations[];
                .[0] == $rule.source and (.[1:] | index($rule.mirrors[0]) != null)))
    ' <<< "${machine_config}" >/dev/null 2>&1
}

worker_config_has_registry_credentials() {
    oc get mc "$1" -o json 2>/dev/null | node -e '
        const { readFileSync } = require("node:fs");
        const mc = JSON.parse(readFileSync(0, "utf8"));
        const url = mc.spec.config.storage.files
            .find(file => file.path === "/var/lib/kubelet/config.json")?.contents?.source;
        const match = /^data:([^,]*),(.*)$/.exec(url);
        if (!match) process.exit(1);

        const body = decodeURIComponent(match[2]);
        const actual = JSON.parse(match[1].endsWith(";base64") ? Buffer.from(body, "base64").toString("utf8") : body);
        const expected = JSON.parse(readFileSync(process.argv[1], "utf8"));
        process.exitCode = ["brew.registry.redhat.io", "registry.stage.redhat.io"].every(registry => {
            const auth = expected.auths?.[registry]?.auth;
            return typeof auth === "string" && auth !== "" && actual.auths?.[registry]?.auth === auth;
        }) ? 0 : 1;
    ' "${AUTHFILE}" >/dev/null 2>&1
}

create_catalogsource() {
    local name="$1"
    local image="$2"
    if ! oc -n "${CATALOG_NAMESPACE}" delete catalogsource "${name}" --ignore-not-found >/dev/null 2>&1; then
        echo "ERROR: failed to remove CatalogSource ${CATALOG_NAMESPACE}/${name}" >&2
        return 1
    fi
    if ! oc -n "${CATALOG_NAMESPACE}" apply -f - >/dev/null 2>&1 <<EOF
apiVersion: operators.coreos.com/v1alpha1
kind: CatalogSource
metadata:
  name: ${name}
  namespace: ${CATALOG_NAMESPACE}
spec:
  displayName: OSL RC Logic
  image: ${image}
  publisher: Red Hat
  sourceType: grpc
EOF
    then
        echo "ERROR: failed to create CatalogSource ${CATALOG_NAMESPACE}/${name}" >&2
        return 1
    fi
}

wait_for_worker_mcp_rollout() {
    local required_content="$1"
    local baseline="${2:-}"
    local state
    echo "Waiting for worker MachineConfigPool to apply ${required_content}"
    for _ in $(seq 1 60); do
        if state=$(oc get mcp worker -o json 2>/dev/null) && jq -e --arg baseline "${baseline}" '
            (.status.configuration.name | strings | length > 0)
            and ($baseline == "" or .status.configuration.name != $baseline)
            and .status.configuration.name == .spec.configuration.name
            and any(.status.conditions[]?; .type == "Updated" and .status == "True")
            and any(.status.conditions[]?; .type == "Updating" and .status == "False")
            and (.status.machineCount // 0) > 0
            and .status.updatedMachineCount == .status.machineCount
            and .status.readyMachineCount == .status.machineCount
            and .status.unavailableMachineCount == 0
            and .status.degradedMachineCount == 0
        ' <<< "${state}" >/dev/null 2>&1; then
            local config
            config=$(jq -r '.status.configuration.name' <<< "${state}")
            case "${required_content}" in
                credentials) if worker_config_has_registry_credentials "${config}"; then return 0; fi ;;
                mirror) if worker_config_has_osl_mirror "${config}"; then return 0; fi ;;
            esac
        fi
        sleep 10
    done
    if [[ "${required_content}" == mirror ]]; then
        echo "ERROR: worker MachineConfigPool did not apply the OSL image mirror within 10m" >&2
    else
        echo "ERROR: worker MachineConfigPool did not apply the registry credentials within 10m" >&2
    fi
    local status=""
    status=$(oc get mcp worker -o json 2>/dev/null || true)
    printf '  %s\n' "$(worker_mcp_diagnostic_summary "${status}")" >&2
    return 1
}

build_osl_mirror_policy() {
    local catalog="${WORKDIR}/catalog" documents="${WORKDIR}/catalog.jsonl"
    mkdir "${catalog}"
    if ! oc image extract "${BREW_IIB}" \
        --registry-config="${AUTHFILE}" --path "/configs/:${catalog}" --only-files --filter-by-os=linux/amd64 >/dev/null 2>&1; then
        echo "ERROR: failed to extract the candidate's file-based catalog from Brew" >&2
        return 1
    fi
    if ! find "${catalog}" -type f -name '*.json' -exec jq -c '.' {} + > "${documents}" ||
        ! find "${catalog}" -type f \( -name '*.yaml' -o -name '*.yml' \) \
            -exec yq -p yaml -o json -I 0 '.' {} + >> "${documents}"; then
        echo "ERROR: failed to parse the candidate's file-based catalog" >&2
        return 1
    fi

    jq -es --arg csv "${LOGIC_STARTING_CSV}" '
        "registry.redhat.io/openshift-serverless-1/" as $source
        | "brew.registry.redhat.io/rh-osbs/openshift-serverless-1-" as $mirror
        | map(select(.schema == "olm.bundle" and .package == "logic-operator" and .name == $csv))
        | if length == 1 then .[0] else error("no unique Logic bundle for the requested CSV") end
        | [.relatedImages[]?.image | strings | sub("[:@].*$"; "")
            | if startswith($source) then ltrimstr($source)
              elif startswith($mirror) then ltrimstr($mirror)
              else empty end] | unique
        | if length == 0 or any(.[]; test("^[a-z0-9]+([._-]+[a-z0-9]+)*$") | not)
          then error("missing or invalid OSL related image repositories") else . end
        | map({source: ($source + .), mirrors: [($mirror + .)]}) as $operands
        | {
            apiVersion: "config.openshift.io/v1",
            kind: "ImageDigestMirrorSet",
            metadata: {name: "osl-rc-brew-mirror"},
            spec: {imageDigestMirrors: ([
                {source: "registry-proxy.engineering.redhat.com", mirrors: ["brew.registry.redhat.io"]},
                {source: "registry.stage.redhat.io", mirrors: ["brew.registry.redhat.io"]}
            ] + $operands)}
        }
    ' "${documents}" > "${MIRROR_POLICY}"
}

if ! ACTUAL_OCP=$(oc version -o json | jq -er '.openshiftVersion') ||
    [[ ! "${ACTUAL_OCP}" =~ ^([0-9]+\.[0-9]+)\.[0-9]+([+-].*)?$ ]]; then
    echo "ERROR: unable to determine the claimed cluster's OCP version" >&2
    exit 1
fi
OCP_MINOR="${BASH_REMATCH[1]}"
if [[ -n "${EXPECTED_OCP_MINOR}" && "${EXPECTED_OCP_MINOR}" != "${OCP_MINOR}" ]]; then
    echo "ERROR: candidate targets OCP ${EXPECTED_OCP_MINOR}, but claimed cluster is ${OCP_MINOR}" >&2
    exit 1
fi
echo "Claimed cluster: OCP ${OCP_MINOR}"

require_registry_credentials "${BREW_REGISTRY}" registry_brew.json
require_registry_credentials "${STAGE_REGISTRY}" registry_stage.json

CLUSTER_AUTH="${WORKDIR}/cluster-auth.json"
AUTHFILE="${WORKDIR}/auth.json"
oc -n openshift-config get secret pull-secret -o jsonpath='{.data.\.dockerconfigjson}' | base64 -d > "${CLUSTER_AUTH}"
jq --slurpfile brew "${BREW_REGISTRY}" --slurpfile stage "${STAGE_REGISTRY}" '
    . * {
        auths: ((.auths // {}) + {
            "brew.registry.redhat.io": {"auth": (($brew[0].user + ":" + $brew[0].password) | @base64)},
            "registry.stage.redhat.io": {"auth": (($stage[0].user + ":" + $stage[0].password) | @base64)}
        })
    }
' "${CLUSTER_AUTH}" > "${AUTHFILE}"
BREW_IIB="brew.registry.redhat.io/rh-osbs/iib@${LOGIC_IIB##*@}"
if ! CATALOG_MINOR=$(oc image info "${BREW_IIB}" --registry-config="${AUTHFILE}" \
    --filter-by-os=linux/amd64 -o json 2>/dev/null |
    jq -er '.config.config | objects | .Labels["com.redhat.index.delivery.version"] | if . == null then "" else strings end'); then
    echo "ERROR: unable to read the candidate catalog's OCP minor label" >&2
    exit 1
fi
if [[ -z "${CATALOG_MINOR}" ]]; then
    if [[ -z "${EXPECTED_OCP_MINOR}" ]]; then
        echo "ERROR: candidate catalog has no OCP minor label; set OSL_OCP_VERSION" >&2
        exit 1
    fi
elif [[ ! "${CATALOG_MINOR}" =~ ^v?([0-9]+\.[0-9]+)$ ]]; then
    echo "ERROR: candidate catalog has an invalid OCP minor label" >&2
    exit 1
elif [[ "${BASH_REMATCH[1]}" != "${OCP_MINOR}" ]]; then
    echo "ERROR: candidate catalog targets OCP ${BASH_REMATCH[1]}, but claimed cluster is ${OCP_MINOR}" >&2
    exit 1
fi

MIRROR_POLICY="${WORKDIR}/mirror-policy.json"
build_osl_mirror_policy

if ! jq -e --slurpfile merged "${AUTHFILE}" '. == $merged[0]' "${CLUSTER_AUTH}" >/dev/null; then
    if ! MCP_BASELINE=$(oc get mcp worker -o jsonpath='{.status.configuration.name}') || [[ -z "${MCP_BASELINE}" ]]; then
        echo "ERROR: failed to capture worker MachineConfigPool configuration before the pull-secret update" >&2
        exit 1
    fi
    if ! oc -n openshift-config set data secret/pull-secret --from-file=.dockerconfigjson="${AUTHFILE}" >/dev/null 2>&1; then
        echo "ERROR: failed to update the cluster pull secret" >&2
        exit 1
    fi
    # Finish the secret's rollout before using the next configuration change to verify the mirrors.
    wait_for_worker_mcp_rollout credentials "${MCP_BASELINE}"
fi

if ! oc apply -f - < "${MIRROR_POLICY}" >/dev/null 2>&1; then
    echo "ERROR: failed to apply the OSL candidate ImageDigestMirrorSet" >&2
    exit 1
fi
# Reapplying an unchanged mirror policy may not produce a new rendered configuration.
wait_for_worker_mcp_rollout mirror

create_catalogsource "${LOGIC_CATALOG}" "${LOGIC_IIB}"
# These overrides were validated above and cannot contain shell metacharacters.
cat > "${SHARED_DIR}/osl-rc.env" <<EOF
export ORCHESTRATOR_STRICT_DATA_INDEX=true
export E2E_KEEP_NAMESPACES=true
export LOGIC_OPERATOR_SOURCE=${LOGIC_CATALOG}
export LOGIC_OPERATOR_CHANNEL=${LOGIC_CHANNEL}
export LOGIC_OPERATOR_STARTING_CSV=${LOGIC_STARTING_CSV}
export LOGIC_OPERATOR_IMAGE_DIGEST=${LOGIC_DIGEST}
EOF
