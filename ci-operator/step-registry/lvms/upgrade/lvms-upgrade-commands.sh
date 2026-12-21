#!/bin/bash

set -euo pipefail

declare -r TARGET_LVMS_CHANNEL=${TARGET_LVMS_CHANNEL:-""}
declare -r LVMS_NAMESPACE=${LVMS_NAMESPACE:-"openshift-lvm-storage"}
declare -r TARGET_LVMS_SOURCE=${TARGET_LVMS_SOURCE:-"lvm-catalogsource"}
declare -r IDMS_NAME=${IDMS_NAME:-"lvm-operator-idms"}
declare TARGET_LVM_INDEX_IMAGE=${TARGET_LVM_INDEX_IMAGE:-""}
declare -r ZSTREAM_VERSION=${ZSTREAM_VERSION:-""}

declare -r LVMS_CATALOG_REPO="quay.io/redhat-user-workloads/logical-volume-manag-tenant/lvm-operator-catalog"

function get_target_version_from_channel() {
    local channel="${1}"
    echo "${channel}" | sed -E 's/^[a-z]+-//'
}

function setup_target_catalogsource() {
    if [[ -n "${ZSTREAM_VERSION}" ]]; then
        if ! TARGET_LVM_INDEX_IMAGE=$(< "${SHARED_DIR}/lvms-catalog-image"); then
            echo "ERROR: lvms-resolve-release-images did not provide a catalog image for ${ZSTREAM_VERSION}" >&2
            return 1
        fi
        if [[ ! "${TARGET_LVM_INDEX_IMAGE}" =~ ^"${LVMS_CATALOG_REPO}"@sha256:[0-9a-f]{64}$ ]]; then
            echo "ERROR: expected a digest-pinned LVMS catalog image in ${SHARED_DIR}/lvms-catalog-image" >&2
            return 1
        fi
    elif [[ -z "${TARGET_LVM_INDEX_IMAGE}" ]]; then
        local target_version
        target_version=$(get_target_version_from_channel "${TARGET_LVMS_CHANNEL}")
        TARGET_LVM_INDEX_IMAGE="${LVMS_CATALOG_REPO}:v${target_version}"
    fi

    echo "Creating/updating CatalogSource '${TARGET_LVMS_SOURCE}' with target index image: ${TARGET_LVM_INDEX_IMAGE}"

    local current_image
    current_image=$(oc get catalogsource "${TARGET_LVMS_SOURCE}" -n openshift-marketplace -o jsonpath='{.spec.image}' 2>/dev/null || true)

    if [[ -n "${current_image}" ]]; then
        echo "Current CatalogSource image: ${current_image}"
        if ! oc patch catalogsource "${TARGET_LVMS_SOURCE}" -n openshift-marketplace --type=merge \
            -p "{\"spec\":{\"image\":\"${TARGET_LVM_INDEX_IMAGE}\"}}"; then
            echo "ERROR: Failed to patch CatalogSource"
            return 1
        fi
    else
        echo "CatalogSource '${TARGET_LVMS_SOURCE}' has no index image, applying catalog source"
        oc apply -f - <<EOF
apiVersion: operators.coreos.com/v1alpha1
kind: CatalogSource
metadata:
  name: ${TARGET_LVMS_SOURCE}
  namespace: openshift-marketplace
spec:
  displayName: LVM CatalogSource
  image: ${TARGET_LVM_INDEX_IMAGE}
  publisher: OpenShift LVM
  sourceType: grpc
  updateStrategy:
    registryPoll:
      interval: 15m
EOF
    fi

    echo "Waiting for CatalogSource to be ready..."
    local -i counter=0
    while [ $counter -lt 600 ]; do
        counter+=20
        sleep 20

        local status
        status=$(oc get catalogsource "${TARGET_LVMS_SOURCE}" -n openshift-marketplace -o jsonpath='{.status.connectionState.lastObservedState}' 2>/dev/null || true)

        echo "CatalogSource status: ${status:-pending} (${counter}s)"

        if [[ "${status}" == "READY" ]]; then
            echo "CatalogSource ready"
            return 0
        fi
    done

    echo "ERROR: CatalogSource failed to become ready"
    oc get catalogsource "${TARGET_LVMS_SOURCE}" -n openshift-marketplace -o yaml > "${ARTIFACT_DIR}/lvms_catalogsource.yaml" 2>&1 || true
    return 1
}

function create_idms() {
    local cluster_version cluster_major cluster_minor rhel_suffix mirror_api mirror_kind mirror_spec_field mirror_resource
    cluster_version=$(oc get clusterversion version -o jsonpath='{.status.desired.version}')
    IFS=. read -r cluster_major cluster_minor _ <<< "${cluster_version}"

    # LVMS product images track the cluster RHCOS base: rhel8 through 4.13, rhel9
    # from 4.14 on. Guard on the major too: a bare "minor <= 13" check treats
    # 5.0 (minor 0) as an old 4.x and wrongly selects the rhel8 + ICSP path.
    rhel_suffix="rhel9"
    [[ "${cluster_major}" -eq 4 && "${cluster_minor}" -le 13 ]] && rhel_suffix="rhel8"

    # ImageDigestMirrorSet (config.openshift.io/v1) exists from 4.13 on; 4.12 only has
    # the older ImageContentSourcePolicy. Both express digest mirrors the same way.
    mirror_api="config.openshift.io/v1"
    mirror_kind="ImageDigestMirrorSet"
    mirror_spec_field="imageDigestMirrors"
    mirror_resource="imagedigestmirrorset"
    if [[ "${cluster_major}" -eq 4 && "${cluster_minor}" -le 12 ]]; then
        mirror_api="operator.openshift.io/v1alpha1"
        mirror_kind="ImageContentSourcePolicy"
        mirror_spec_field="repositoryDigestMirrors"
        mirror_resource="imagecontentsourcepolicy"
    fi

    echo "Creating ${mirror_kind}: ${IDMS_NAME} (RHEL suffix: ${rhel_suffix})"

    if oc get "${mirror_resource}" "${IDMS_NAME}" &>/dev/null; then
        echo "${mirror_kind} ${IDMS_NAME} already exists, skipping creation"
        return 0
    fi

    cat <<EOF | oc apply -f -
apiVersion: ${mirror_api}
kind: ${mirror_kind}
metadata:
  name: ${IDMS_NAME}
spec:
  ${mirror_spec_field}:
  - mirrors:
    - quay.io/redhat-user-workloads/logical-volume-manag-tenant/lvm-operator
    source: registry.redhat.io/lvms4/lvms-${rhel_suffix}-operator
  - mirrors:
    - quay.io/redhat-user-workloads/logical-volume-manag-tenant/lvm-operator-bundle
    source: registry.redhat.io/lvms4/lvms-operator-bundle
  - mirrors:
    - quay.io/redhat-user-workloads/logical-volume-manag-tenant/lvms-must-gather
    source: registry.redhat.io/lvms4/lvms-must-gather-${rhel_suffix}
  - mirrors:
    - quay.io/redhat-user-workloads/logical-volume-manag-tenant/topolvm
    source: registry.redhat.io/lvms4/topolvm-${rhel_suffix}
EOF

    if [ $? -ne 0 ]; then
        echo "ERROR: Failed to create ${mirror_kind}"
        return 1
    fi

    echo "${mirror_kind} ${IDMS_NAME} created successfully"
    return 0
}

function get_lvms_csv_info() {
    oc get csv -n "${LVMS_NAMESPACE}" -o jsonpath='{range .items[*]}{.metadata.name},{.spec.version},{.status.phase}{"\n"}{end}' 2>/dev/null | grep lvms-operator | tail -1 || true
}

function get_lvms_version() {
    local csv_info
    csv_info=$(get_lvms_csv_info)
    echo "${csv_info}" | cut -d',' -f2
}

function update_subscription() {
    echo "Updating LVMS Subscription to channel '${TARGET_LVMS_CHANNEL}' from source '${TARGET_LVMS_SOURCE}'"

    local output
    if ! output=$(oc patch subscription lvms-operator -n "${LVMS_NAMESPACE}" --type=merge \
        -p "{\"spec\":{\"channel\":\"${TARGET_LVMS_CHANNEL}\",\"source\":\"${TARGET_LVMS_SOURCE}\"}}" 2>&1); then
        echo "ERROR: Failed to update subscription: ${output}"
        return 1
    fi
}

function wait_for_upgrade_complete() {
    # The upgrade is only complete once a DIFFERENT, strictly-newer CSV reaches
    # Succeeded. Matching the target minor (e.g. 4.12.x) is wrong for z-stream:
    # the pre-upgrade CSV (e.g. 4.12.9) already matches and is already Succeeded,
    # so we would return immediately or flake depending on whether OLM has begun
    # replacing it at the first poll. Anchor on the starting version instead.
    local baseline_version="${1}"
    echo "Waiting for LVMS to upgrade beyond ${baseline_version} ..."

    local -i counter=0
    while [ $counter -lt 1800 ]; do
        counter+=30
        sleep 30

        local csv_info version phase
        csv_info=$(get_lvms_csv_info)
        version=$(echo "${csv_info}" | cut -d',' -f2)
        phase=$(echo "${csv_info}" | cut -d',' -f3)

        echo "LVMS CSV: ${csv_info:-pending} (${counter}s)"

        if [[ "${phase}" == "Succeeded" && -n "${version}" && "${version}" != "${baseline_version}" \
              && "$(printf '%s\n%s\n' "${baseline_version}" "${version}" | sort -V | tail -1)" == "${version}" ]]; then
            echo "LVMS upgrade to ${version} succeeded"
            return 0
        fi

        if [[ "${phase}" == "Failed" ]]; then
            echo "ERROR: LVMS CSV failed"
            oc get csv -n "${LVMS_NAMESPACE}" -o yaml > "${ARTIFACT_DIR}/lvms_csv.yaml" 2>&1 || true
            oc get pods -n "${LVMS_NAMESPACE}" -o yaml > "${ARTIFACT_DIR}/lvms_pods.yaml" 2>&1 || true
            return 1
        fi
    done

    echo "ERROR: LVMS upgrade timed out (never progressed beyond ${baseline_version})"
    oc get csv -n "${LVMS_NAMESPACE}" -o yaml > "${ARTIFACT_DIR}/lvms_csv.yaml" 2>&1 || true
    oc get pods -n "${LVMS_NAMESPACE}" -o yaml > "${ARTIFACT_DIR}/lvms_pods.yaml" 2>&1 || true
    return 1
}

function main() {
    if [[ -z "${TARGET_LVMS_CHANNEL}" ]]; then
        echo "ERROR: TARGET_LVMS_CHANNEL is required"
        exit 1
    fi

    local current_version
    current_version=$(get_lvms_version)
    echo "LVMS upgrade: ${current_version:-unknown} -> ${TARGET_LVMS_CHANNEL}"

    # An upgrade test requires a known starting version. If the initial CSV read
    # yielded nothing, bail out: an empty baseline would let the wait and the
    # final checks accept the unchanged, pre-upgrade CSV as a successful upgrade.
    if [[ -z "${current_version}" ]]; then
        echo "ERROR: could not determine the installed LVMS version before upgrade"
        oc get csv -n "${LVMS_NAMESPACE}" -o yaml > "${ARTIFACT_DIR}/lvms_csv.yaml" 2>&1 || true
        return 1
    fi

    create_idms
    setup_target_catalogsource
    update_subscription
    wait_for_upgrade_complete "${current_version}"

    local new_version
    new_version=$(get_lvms_version)
    echo "LVMS upgrade completed: ${new_version}"

     # Prove an upgrade actually happened
    if [[ "${new_version}" == "${current_version}" ]]; then
        echo "ERROR: LVMS did not upgrade; still at ${current_version}"
        return 1
    fi
    if [[ "$(printf '%s\n%s\n' "${current_version}" "${new_version}" | sort -V | tail -1)" != "${new_version}" ]]; then
        echo "ERROR: ${new_version} is not newer than ${current_version}"
        return 1
    fi
}

main
