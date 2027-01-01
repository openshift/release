#!/bin/bash

set -euo pipefail

source "${SHARED_DIR}/telco-kpis-common-functions.sh"

MOUNTED_GROUP_INVENTORY="/var/group_variables"

# The settings export replaces every step env value with the INFRA default
# (e.g. "image_sig_validation": ""), so preserve the step-level value first;
# an empty settings value then falls back to it, then to the default.
_step_image_sig="${IMAGE_SIG_VALIDATION:-}"

export_env_vars_from_json 'generate_ztp_siteconfigs' "${INFRA_SETTINGS:-}" "${INFRA_SETTINGS_DEFAULTS:-}"
apply_gangway_overrides

# apply_gangway_overrides handles a fixed allowlist that predates this
# step's knobs — apply the generate step's own Gangway overrides here.
if [[ -n "${MULTISTAGE_PARAM_OVERRIDE_SPOKE_PROFILES:-}" ]]; then
    export SPOKE_PROFILES="${MULTISTAGE_PARAM_OVERRIDE_SPOKE_PROFILES}"
    echo "Using Gangway override: SPOKE_PROFILES"
fi
if [[ -n "${MULTISTAGE_PARAM_OVERRIDE_OCP_VERSION:-}" ]]; then
    export OCP_VERSION="${MULTISTAGE_PARAM_OVERRIDE_OCP_VERSION}"
    echo "Using Gangway override: OCP_VERSION"
fi
if [[ -n "${MULTISTAGE_PARAM_OVERRIDE_IMAGE_SIG_VALIDATION:-}" ]]; then
    export IMAGE_SIG_VALIDATION="${MULTISTAGE_PARAM_OVERRIDE_IMAGE_SIG_VALIDATION}"
    echo "Using Gangway override: IMAGE_SIG_VALIDATION"
fi

# An empty image_sig_validation setting means "use the step value" (false by
# default: the spoke nodes keep verifying image signatures); same
# normalization for overwrite_branch.
export IMAGE_SIG_VALIDATION="${IMAGE_SIG_VALIDATION:-${_step_image_sig:-false}}"
export OVERWRITE_BRANCH="${OVERWRITE_BRANCH:-true}"

# Read one vault document from a mounted secret directory: the files inside
# are keys and the vault document is the file content (same layout the
# Jenkins vault tooling produces; the secretsync metadata file is skipped).
read_vault_doc() {
    local dir="$1"
    local filename
    filename=$(find "${dir}" -type f ! -name '*secretsync-vault-source-path*' | head -1)
    if [[ -z "${filename}" ]]; then
        echo "ERROR: no vault file found in ${dir}" >&2
        return 1
    fi
    cat "${filename}"
}

# Print the X.Y minor of a tag-based release image
# (…/ocp-release:5.1.0-rc.2-multi -> 5.1); prints nothing for digests.
release_image_minor() {
    local image="$1" tag
    [[ "${image}" == *"@sha256:"* ]] && return 0
    tag="${image##*:}"
    if [[ "${tag}" =~ ^([0-9]+\.[0-9]+)\.[0-9]+ ]]; then
        echo "${BASH_REMATCH[1]}"
    fi
}

main() {
    # Install unified exit handler (handles CONTINUE_ON_FAIL and DEBUG_ON_FAIL)
    setup_telco_kpis_exit_handler

    # The extra-vars file carries the git token: remove it on any exit path,
    # not only the success path (registered with the shared handler; the
    # success path also removes it explicitly).
    _remove_gen_vars_file() { rm -f /tmp/generate-ztp-siteconfigs-vars.json; }
    add_cleanup_handler _remove_gen_vars_file

    if [[ "${SKIP:-false}" == "true" ]]; then
        echo "SKIPPED: generate-ztp-siteconfigs — skip=true in INFRA_SETTINGS"
        exit 0
    fi

    if [[ -z "${SPOKE_PROFILES:-}" ]]; then
        echo "ERROR: SPOKE_PROFILES is required (comma-separated <spoke>[:<profile>] entries)" >&2
        exit 1
    fi

    # The generator runs on the hub bastion (clone, render, push), like the
    # other telco-kpis playbooks; set up its inventory first.
    setup_ansible_inventory "${SPOKE_PROFILES%%[:,]*}" "${HUB_CLUSTER}"

    # Resolve the OCP minor version with the step-level precedence
    # LOCKDOWN_URI > OCP_RELEASE_IMAGE > OCP_VERSION, the same order the
    # mirror and deploy steps use for the release they install. The
    # generated ClusterInstance references a ClusterImageSet named after this
    # version, so it must match the release mirrored and deployed.
    if [[ -n "${LOCKDOWN_URI:-}" ]]; then
        resolve_ocp_version_from_lockdown "${LOCKDOWN_URI}"
        OCP_VERSION="${VERSION}"
    elif [[ -n "${OCP_RELEASE_IMAGE:-}" ]]; then
        local image_version
        image_version=$(release_image_minor "${OCP_RELEASE_IMAGE}")
        if [[ -n "${image_version}" ]]; then
            if [[ -n "${OCP_VERSION:-}" && "${OCP_VERSION}" != "${image_version}" ]]; then
                echo "ERROR: OCP_VERSION ${OCP_VERSION} disagrees with OCP_RELEASE_IMAGE (${image_version})" >&2
                exit 1
            fi
            OCP_VERSION="${image_version}"
        elif [[ -z "${OCP_VERSION:-}" ]]; then
            echo "ERROR: cannot read the OCP version from a digest-only OCP_RELEASE_IMAGE; set OCP_VERSION too" >&2
            exit 1
        fi
    else
        # OCP_VERSION alone: the mirror and deploy steps would install the
        # hub's own release, which nothing ties to OCP_VERSION. Refuse before
        # anything is mirrored instead of deploying mismatched manifests.
        echo "ERROR: set LOCKDOWN_URI or OCP_RELEASE_IMAGE: the mirror/deploy steps install only the release they resolve from those, so an OCP_VERSION-only run cannot guarantee the generated manifests match the deployed release" >&2
        exit 1
    fi
    if [[ -z "${OCP_VERSION:-}" ]]; then
        echo "ERROR: could not resolve the OCP version" >&2
        exit 1
    fi

    echo "Generating ZTP site configs: spokes=${SPOKE_PROFILES}, OCP=${OCP_VERSION}, hub=${HUB_CLUSTER}"

    # The Prow flow is single-spoke: the deploy step takes one SPOKE_CLUSTER.
    if [[ "${SPOKE_PROFILES}" == *","* ]]; then
        echo "ERROR: multi-spoke generation is not supported in Prow (single <spoke>[:<profile>] only)" >&2
        exit 1
    fi

    local spoke="${SPOKE_PROFILES%%:*}"
    local profile="baseline"
    if [[ "${SPOKE_PROFILES}" == *":"* ]]; then
        profile="${SPOKE_PROFILES##*:}"
    fi

    # One spoke identity for the whole workflow: the mirror and deploy steps
    # act on SPOKE_CLUSTER, so generating another spoke's config would deploy
    # its manifests onto the wrong node. Fail here, before anything mirrors.
    if [[ -n "${SPOKE_CLUSTER:-}" && "${SPOKE_CLUSTER}" != "${spoke}" ]]; then
        echo "ERROR: SPOKE_PROFILES spoke '${spoke}' does not match SPOKE_CLUSTER '${SPOKE_CLUSTER}'" >&2
        exit 1
    fi

    # Target branch: explicit override, else ztp/<version>-<spoke>-<profile>.
    local ztp_branch="${ZTP_GIT_BRANCH:-}"
    if [[ -z "${ztp_branch}" ]]; then
        ztp_branch="ztp/${OCP_VERSION}-${spoke}-${profile}"
        echo "Auto-derived ZTP branch: ${ztp_branch}"
    fi

    # Git token from the hypervisors vault (same secret the deploy flow uses
    # for the ArgoCD repository credential; it carries push rights). Handle
    # both mounted layouts: a single vault document (key: value lines) or a
    # per-key file named git_repo_token.
    local git_repo_token
    git_repo_token=$(read_vault_doc "${MOUNTED_GROUP_INVENTORY}/common/hypervisors" \
        | sed -n 's/^git_repo_token: *//p' | head -1 | tr -d '"' | tr -d "'")
    if [[ -z "${git_repo_token}" ]]; then
        local token_file
        token_file=$(find -L "${MOUNTED_GROUP_INVENTORY}/common/hypervisors" \
            -maxdepth 2 -type f -name git_repo_token ! -name '*secretsync*' 2>/dev/null | head -1)
        if [[ -n "${token_file}" ]]; then
            git_repo_token=$(tr -d "\"'" < "${token_file}" | tr -d '[:space:]')
        fi
    fi
    if [[ -z "${git_repo_token}" ]]; then
        echo "ERROR: git_repo_token not found in the hypervisors vault" >&2
        exit 1
    fi
    # The Python assembly reads the token from the environment. Never log it
    # (tracing stays off in this step; the vars file is mode 600 and removed
    # after use).
    export GIT_REPO_TOKEN="${git_repo_token}"

    # Assemble the generator extra-vars from the mounted vault documents:
    # per-spoke master0 (sanitized like the Jenkins job), masters, nodes, the
    # global SSH key and the hub bastion DNS.
    local vars_file="/tmp/generate-ztp-siteconfigs-vars.json"
    export ZTP_TARGET_BRANCH="${ztp_branch}"
    export ZTP_TARGET_REPO="${ZTP_GIT_REPO:-https://gitlab.cee.redhat.com/telcov10n/kpi.git}"
    python3 - "$spoke" "$profile" "$HUB_CLUSTER" > "${vars_file}" <<'PYEOF'
import json
import sys
import yaml
import os

spoke, profile, hub = sys.argv[1], sys.argv[2], sys.argv[3]


def vault_files(path):
    # Mounted secret dirs may carry ..data/..timestamp entries (projected
    # volumes) and a secretsync metadata file; return real key files only.
    found = []
    for root, dirs, files in os.walk(path):
        dirs[:] = [d for d in dirs if not d.startswith('.')]
        for name in files:
            if name.startswith('.') or 'secretsync-vault-source-path' in name:
                continue
            found.append(os.path.join(root, name))
    return sorted(found)


def load_doc(path):
    files = vault_files(path)
    if not files:
        raise SystemExit(f"no vault file found in {path}")
    with open(files[0]) as f:
        content = f.read().strip()
    try:
        doc = yaml.safe_load(content)
    except yaml.YAMLError:
        doc = None
    if isinstance(doc, dict):
        return doc
    # Per-key layout: every file is one key holding a scalar value.
    result = {}
    for entry in files:
        with open(entry) as f:
            result[os.path.basename(entry)] = f.read().strip()
    return result


def sanitize_master0(master0):
    # Drop provisioning-only fields (Jenkins parity): mac*, mac_*, *_string,
    # host_ip_keyword. They carry Jinja placeholders the generator must not
    # resolve.
    return {
        key: value for key, value in master0.items()
        if not (key == 'mac' or key == 'host_ip_keyword'
                or key.startswith('mac_') or key.endswith('_string'))
    }


master0 = sanitize_master0(load_doc(f"/var/host_variables/{spoke}/master0"))
masters = load_doc(f"/var/group_variables/{spoke}/masters")
nodes = load_doc(f"/var/group_variables/{spoke}/nodes")
common = load_doc("/var/group_variables/common/all")
bastion = load_doc(f"/var/host_variables/{hub}/bastion")

extra_vars = {
    "ocp_version": os.environ["OCP_VERSION"],
    "spoke_profiles": [{"spoke": spoke, "profile": profile}],
    "spoke_vaults": {spoke: {"master0": master0, "masters": masters, "nodes": nodes}},
    "spoke_dns": {spoke: bastion["ansible_host"]},
    "spoke_hubs": {spoke: os.environ["HUB_CLUSTER"]},
    "ssh_public_key": common["ssh_public_key"],
    "template_repo_url": "https://gitlab.cee.redhat.com/telcov10n/kpi.git",
    "template_repo_branch": "ztp-site-configs-templates",
    "template_repo_path": "configs/ztp-site-configs/templates",
    "target_repo_url": os.environ["ZTP_TARGET_REPO"],
    "target_git_branch": os.environ["ZTP_TARGET_BRANCH"],
    "target_repo_path": "ztp-site-configs",
    "git_repo_token": os.environ["GIT_REPO_TOKEN"],
    "commit_output_file": "/tmp/ztp-pushed-commit",
    "disable_image_signature_validation": os.environ.get("IMAGE_SIG_VALIDATION", "false"),
    "overwrite_branch": os.environ.get("OVERWRITE_BRANCH", "true"),
    "dry_run": False,
}
print(json.dumps(extra_vars))
PYEOF

    chmod 600 "${vars_file}"

    cd /eco-ci-cd

    local DEBUG_FLAG="-vv"
    if [[ "${DEBUG:-false}" == "true" ]]; then
        DEBUG_FLAG="-vvv"
    fi

    # Disable tracing around the vars file: it contains the git token.
    [[ $- == *x* ]] && WAS_TRACING=true || WAS_TRACING=false
    set +x

    rm -f /tmp/ztp-pushed-commit
    ansible-playbook ./playbooks/telco-kpis/generate-ztp-siteconfigs.yml \
        -i ./inventories/ocp-deployment/build-inventory.py \
        -e "@${vars_file}" \
        ${DEBUG_FLAG}

    $WAS_TRACING && set -x

    rm -f "${vars_file}"

    # Record the provenance hand-off for the deploy step: repo, branch, OCP
    # version, manifest paths and the pushed commit. The SHA identifies the
    # exact render; an earlier render whose branch ref was overwritten has no
    # retained ref and may eventually be garbage-collected by the server.
    # Values are shell-escaped: the deploy step sources this file.
    # The playbook records the pushed commit (read on the bastion after the
    # push), so this script makes no git calls of its own.
    unset GIT_REPO_TOKEN
    local commit=""
    if [[ -s /tmp/ztp-pushed-commit ]]; then
        commit=$(tr -d '[:space:]' < /tmp/ztp-pushed-commit)
    fi
    if [[ ! "${commit}" =~ ^[0-9a-f]{40}$ ]]; then
        echo "ERROR: the generator did not record the pushed commit for ${ztp_branch}" >&2
        exit 1
    fi

    {
        printf 'ZTP_GIT_REPO=%q\n' "${ZTP_TARGET_REPO}"
        printf 'ZTP_GIT_BRANCH=%q\n' "${ztp_branch}"
        printf 'ZTP_SPOKE=%q\n' "${spoke}"
        printf 'ZTP_HUB_CLUSTER=%q\n' "${HUB_CLUSTER}"
        printf 'ZTP_OCP_VERSION=%q\n' "${OCP_VERSION}"
        printf 'ZTP_CLUSTERS_PATH=%q\n' "ztp-site-configs/${OCP_VERSION}/${spoke}/${profile}/clusterinstance"
        printf 'ZTP_POLICIES_PATH=%q\n' "ztp-site-configs/${OCP_VERSION}/${spoke}/${profile}/acmpolicygenerator"
        printf 'ZTP_GIT_COMMIT=%q\n' "${commit}"
    } > "${SHARED_DIR}/ztp-branch.env"

    # Do not log the token; the env file and commit are safe to show.
    echo "Generated ZTP branch: ${ztp_branch} @ ${commit}"
    echo "Wrote ${SHARED_DIR}/ztp-branch.env for the deploy step"
}

main
