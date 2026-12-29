#!/bin/bash

set -euo pipefail

source "${SHARED_DIR}/telco-kpis-common-functions.sh"

export_env_vars_from_json 'deploy_spoke_ztp' "${INFRA_SETTINGS:-}" "${INFRA_SETTINGS_DEFAULTS:-}"
apply_gangway_overrides

# apply_gangway_overrides handles a fixed allowlist that predates
# ZTP_PROFILE — apply this step's own Gangway overrides here.
if [[ -n "${MULTISTAGE_PARAM_OVERRIDE_ZTP_PROFILE:-}" ]]; then
    export ZTP_PROFILE="${MULTISTAGE_PARAM_OVERRIDE_ZTP_PROFILE}"
    echo "Using Gangway override: ZTP_PROFILE"
fi
if [[ -n "${MULTISTAGE_PARAM_OVERRIDE_SPOKE_PROFILES:-}" ]]; then
    export SPOKE_PROFILES="${MULTISTAGE_PARAM_OVERRIDE_SPOKE_PROFILES}"
    echo "Using Gangway override: SPOKE_PROFILES"
fi
if [[ -n "${MULTISTAGE_PARAM_OVERRIDE_OCP_VERSION:-}" ]]; then
    export OCP_VERSION="${MULTISTAGE_PARAM_OVERRIDE_OCP_VERSION}"
    echo "Using Gangway override: OCP_VERSION"
fi

main() {
    # Install unified exit handler (handles CONTINUE_ON_FAIL and DEBUG_ON_FAIL)
    setup_telco_kpis_exit_handler

    echo "Deploying spoke ${SPOKE_CLUSTER} via ZTP from hub ${HUB_CLUSTER}"

    setup_ansible_inventory "${SPOKE_CLUSTER}" "${HUB_CLUSTER}"

    # Release version precedence (step level): LOCKDOWN_URI >
    # OCP_RELEASE_IMAGE (minor read from a tag-based image) > version setting.
    # ocp_version names the ClusterImageSet the generated ClusterInstance
    # references, so it must be known whenever a release is selected.
    if [[ -n "${LOCKDOWN_URI:-}" ]]; then
        resolve_ocp_version_from_lockdown "${LOCKDOWN_URI}"
    elif [[ -n "${OCP_RELEASE_IMAGE:-}" && "${OCP_RELEASE_IMAGE}" != *"@sha256:"* ]]; then
        local image_tag="${OCP_RELEASE_IMAGE##*:}"
        if [[ "${image_tag}" =~ ^([0-9]+\.[0-9]+)\.[0-9]+ ]]; then
            export VERSION="${BASH_REMATCH[1]}"
            echo "OCP version from OCP_RELEASE_IMAGE: ${VERSION}"
        fi
    elif [[ -n "${OCP_RELEASE_IMAGE:-}" && -z "${VERSION:-}" && -n "${OCP_VERSION:-}" ]]; then
        # Digest-only image: its tag carries no version. OCP_VERSION applies
        # only alongside a release image, never as a release source alone.
        export VERSION="${OCP_VERSION}"
        echo "OCP version for the digest-only OCP_RELEASE_IMAGE: ${VERSION}"
    fi

    cd /eco-ci-cd

    local kubeconfig="/home/telcov10n/project/generated/${HUB_CLUSTER}/auth/kubeconfig"

    local DEBUG_FLAG="-vv"
    if [[ "${DEBUG:-false}" == "true" ]]; then
        DEBUG_FLAG="-vvv"
    fi

    # Branch/paths precedence: explicit (INFRA_SETTINGS / Gangway override)
    # > ${SHARED_DIR}/ztp-branch.env written by the generate step >
    # derived from the generated-branch model.
    local ztp_branch="${ZTP_GIT_BRANCH:-}"
    local ztp_clusters_path="${ZTP_CLUSTERS_PATH:-}"
    local ztp_policies_path="${ZTP_POLICIES_PATH:-}"
    local ztp_git_repo="${ZTP_GIT_REPO:-}"
    if [[ -f "${SHARED_DIR}/ztp-branch.env" ]]; then
        # shellcheck disable=SC1091
        source "${SHARED_DIR}/ztp-branch.env"
    fi
    ztp_branch="${ztp_branch:-${ZTP_GIT_BRANCH:-}}"
    ztp_clusters_path="${ztp_clusters_path:-${ZTP_CLUSTERS_PATH:-}}"
    ztp_policies_path="${ztp_policies_path:-${ZTP_POLICIES_PATH:-}}"
    # No INFRA default for the repo (an explicit setting must still win over
    # the hand-off), so fall back here after the hand-off merge.
    ztp_git_repo="${ztp_git_repo:-${ZTP_GIT_REPO:-https://gitlab.cee.redhat.com/telcov10n/kpi.git}}"

    # The generate step's hand-off records the spoke and version it rendered
    # for. A different spoke would deploy another node's manifests; a
    # different version would pair the manifests with another release.
    if [[ -n "${ZTP_SPOKE:-}" && "${ZTP_SPOKE}" != "${SPOKE_CLUSTER}" ]]; then
        echo "ERROR: the generated ZTP config is for spoke ${ZTP_SPOKE} but this deploy targets ${SPOKE_CLUSTER}" >&2
        exit 1
    fi
    if [[ -n "${ZTP_OCP_VERSION:-}" && -n "${VERSION:-}" && "${ZTP_OCP_VERSION}" != "${VERSION}" ]]; then
        echo "ERROR: the generated ZTP config targets OCP ${ZTP_OCP_VERSION} but this deploy resolves VERSION ${VERSION}; regenerate the branch or align the versions" >&2
        exit 1
    fi
    # The generate hand-off records the hub that rendered the branch; a
    # different hub here means the ClusterInstance carries another hub's DNS.
    if [[ -n "${ZTP_HUB_CLUSTER:-}" && "${ZTP_HUB_CLUSTER}" != "${HUB_CLUSTER}" ]]; then
        echo "ERROR: the generated config was rendered for hub ${ZTP_HUB_CLUSTER} but this deploy runs from hub ${HUB_CLUSTER}; regenerate the branch from ${HUB_CLUSTER} or deploy it from ${ZTP_HUB_CLUSTER}" >&2
        exit 1
    fi

    # With a digest-only release image, the generate step resolved the
    # version (it requires OCP_VERSION for digests); reuse it so the
    # ClusterImageSet is named after the version the manifests reference.
    if [[ -z "${VERSION:-}" && -n "${ZTP_OCP_VERSION:-}" ]]; then
        export VERSION="${ZTP_OCP_VERSION}"
        echo "OCP version from the generate hand-off: ${VERSION}"
    fi

    # Profile precedence: explicit ZTP_PROFILE (settings/Gangway) > the
    # SPOKE_PROFILES profile component (a run with generation skipped has no
    # hand-off, so its requested profile must still drive the derivation) >
    # baseline.
    local profile="${ZTP_PROFILE:-}"
    if [[ -z "${profile}" && -n "${SPOKE_PROFILES:-}" && "${SPOKE_PROFILES}" == *":"* ]]; then
        profile="${SPOKE_PROFILES##*:}"
        echo "Using profile ${profile} from SPOKE_PROFILES"
    fi
    profile="${profile:-baseline}"
    # Any derived value (branch or either path) embeds the version; refuse to
    # build ztp-site-configs//<spoke>/... style paths. Runs that pass the
    # branch and both paths explicitly need no version here.
    if [[ -z "${VERSION:-}" ]] && { [[ -z "${ztp_branch}" ]] || [[ -z "${ztp_clusters_path}" ]] || [[ -z "${ztp_policies_path}" ]]; }; then
        echo "ERROR: cannot derive the ZTP branch/paths: VERSION is empty (set a lockdown_uri, a tag-based ocp_release_image or version, or pass the branch and both paths)" >&2
        exit 1
    fi
    if [[ -z "${ztp_branch}" ]]; then
        ztp_branch="ztp/${VERSION}-${SPOKE_CLUSTER}-${profile}"
        echo "Auto-derived ZTP branch: ${ztp_branch}"
    fi
    if [[ -z "${ztp_clusters_path}" ]]; then
        ztp_clusters_path="ztp-site-configs/${VERSION}/${SPOKE_CLUSTER}/${profile}/clusterinstance"
    fi
    if [[ -z "${ztp_policies_path}" ]]; then
        ztp_policies_path="ztp-site-configs/${VERSION}/${SPOKE_CLUSTER}/${profile}/acmpolicygenerator"
    fi
    echo "ZTP branch: ${ztp_branch}"
    echo "ZTP clusters path: ${ztp_clusters_path}"
    echo "ZTP policies path: ${ztp_policies_path}"

    local extra_vars=(
        -e "kubeconfig=${kubeconfig}"
        -e "ocp_version=${VERSION}"
        -e "spoke_cluster=${SPOKE_CLUSTER}"
        -e "hub_cluster=${HUB_CLUSTER}"
        -e "force_cleanup=${FORCE_CLEANUP:-false}"
        -e "ztp_git_repo_url=${ztp_git_repo}"
        -e "ztp_git_branch=${ztp_branch}"
        -e "ztp_clusters_git_path=${ztp_clusters_path}"
        -e "ztp_policies_git_path=${ztp_policies_path}"
        -e "masters_secret_name=masters-bmc-secret"
        -e "bmc_secret_name=baremetal-bmc-secret"
    )

    if [[ -n "${LOCKDOWN_URI:-}" ]]; then
        extra_vars+=(-e "lockdown_uri=${LOCKDOWN_URI}")
    elif [[ -n "${OCP_RELEASE_IMAGE:-}" ]]; then
        if [[ "${OCP_RELEASE_IMAGE}" != *"@sha256:"* ]]; then
            echo "OCP_RELEASE_IMAGE is tag-based — wrapper will resolve to digest format"
        fi
        extra_vars+=(-e "raw_ocp_release_image=${OCP_RELEASE_IMAGE}")
    fi

    ansible-playbook ./playbooks/telco-kpis/deploy-spoke-ztp.yml \
        -i ./inventories/ocp-deployment/build-inventory.py \
        "${extra_vars[@]}" \
        ${DEBUG_FLAG}

    echo "Spoke ${SPOKE_CLUSTER} ZTP deployment completed"
}

main
