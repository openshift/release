#!/bin/bash
set -e
set -o pipefail
set -x
MOUNTED_HOST_INVENTORY="/var/host_variables"

function copy_to_shared_dir() {
	if [ -z "$1" ]
	then
		echo "missing directory to copy"
		exit 1
	fi

	echo "copying files to $1..."
	for filename in $1/*; do cp $filename "${SHARED_DIR}/$(basename $1)_$(basename $filename)"; done

}


process_inventory() {
    local directory="$1"
    local dest_file="$2"

    if [ -z "$directory" ]; then
        echo "Usage: process_inventory <directory> <dest_file>"
        return 1
    fi

    if [ ! -d "$directory" ]; then
        echo "Error: '$directory' is not a valid directory"
        return 1
    fi

    # Inventory values can contain credentials; do not print them in shell traces.
    set +x
    find "$directory" -type f | while IFS= read -r filename; do
        if [[ $filename == *"secretsync-vault-source-path"* ]]; then
          continue
        else
          echo "$(basename "${filename}")": \'"$(cat "$filename")"\'
        fi
    done > "${dest_file}"
    set -x

    echo "Processing complete. Check \"${dest_file}\""
}

save_param_overrides() {
    local overrides_file="${SHARED_DIR}/nrop-param-overrides.sh"
    local override name
    : > "${overrides_file}"
    NROP_CLUSTER_NAME_OVERRIDDEN=
    for override in ${!MULTISTAGE_PARAM_OVERRIDE_@}; do
        name=${override#MULTISTAGE_PARAM_OVERRIDE_}
        if [[ -n ${!override} ]]; then
            printf -v "${name}" '%s' "${!override}"
            export "${name?}"
            printf 'export %s=%q\n' "${name}" "${!override}" >> "${overrides_file}"
            if [[ ${name} == CLUSTER_NAME ]]; then
                NROP_CLUSTER_NAME_OVERRIDDEN=true
                printf 'export NROP_CLUSTER_NAME_OVERRIDDEN=true\n' >> "${overrides_file}"
            fi
        fi
    done
}

main() {
    save_param_overrides

    echo "RUN_POD_TESTS=${RUN_POD_TESTS}"
    echo "RUN_CONTAINER_TESTS=${RUN_CONTAINER_TESTS}"
    echo "RUN_REBOOT_TESTS=${RUN_REBOOT_TESTS}"
    if [[ "${RUN_POD_TESTS}" != "true" && "${RUN_CONTAINER_TESTS}" != "true" && "${RUN_REBOOT_TESTS}" != "true" ]]; then
        echo "No e2e phase is enabled, skipping e2e steps."
        touch "${SHARED_DIR}/skip.txt"
    fi

    echo "Set CLUSTER_NAME env var"
    if [[ -z ${NROP_CLUSTER_NAME_OVERRIDDEN:-} && -f ${SHARED_DIR}/cluster_name ]]; then
        CLUSTER_NAME=$(cat "${SHARED_DIR}/cluster_name")
    fi
    export CLUSTER_NAME=${CLUSTER_NAME}
    echo CLUSTER_NAME="${CLUSTER_NAME}"

    echo "Create group_vars directory"
    mkdir -pv /eco-ci-cd/inventories/ocp-deployment/group_vars

    find /var/group_variables/common/ -mindepth 1 -type d | while read -r dir; do
        echo "Process group inventory file: ${dir}"
        process_inventory "$dir" /eco-ci-cd/inventories/ocp-deployment/group_vars/"$(basename "${dir}")"
    done

    find /var/group_variables/"${CLUSTER_NAME}"/ -mindepth 1 -type d | while read -r dir; do
        echo "Process group inventory file: ${dir}"
        process_inventory "$dir" /eco-ci-cd/inventories/ocp-deployment/group_vars/"$(basename "${dir}")"
    done

    echo "Create host_vars directory"
    mkdir -pv /eco-ci-cd/inventories/ocp-deployment/host_vars

    mkdir -pv /tmp/"${CLUSTER_NAME}"
    # helix14 and helix17 share hlxcl9's hypervisor. ci-operator cannot mount it twice.
    if [[ "${CLUSTER_NAME}" == "helix14" || "${CLUSTER_NAME}" == "helix17" ]]; then
        echo "Using shared hypervisor from hlxcl9 for ${CLUSTER_NAME}"
        cp -r "${MOUNTED_HOST_INVENTORY}/hlxcl9/hypervisor" /tmp/"${CLUSTER_NAME}"/hypervisor
    else
        cp -r "${MOUNTED_HOST_INVENTORY}/${CLUSTER_NAME}/hypervisor" /tmp/"${CLUSTER_NAME}"/hypervisor
    fi
    cp -r "${MOUNTED_HOST_INVENTORY}/${CLUSTER_NAME}/"* /tmp/"${CLUSTER_NAME}"/
    ls -l /tmp/"${CLUSTER_NAME}"/
    MOUNTED_HOST_INVENTORY="/tmp"

    find ${MOUNTED_HOST_INVENTORY}/"${CLUSTER_NAME}"/ -mindepth 1 -type d | while read -r dir; do
        echo "Process group inventory file: ${dir}"
        process_inventory "$dir" /eco-ci-cd/inventories/ocp-deployment/host_vars/"$(basename "${dir}")"
    done

    echo "Store inventory in SHARED_DIR"
    copy_to_shared_dir /eco-ci-cd/inventories/ocp-deployment/host_vars
    copy_to_shared_dir /eco-ci-cd/inventories/ocp-deployment/group_vars

    echo "Flag process-inventory as completed"
    touch "${SHARED_DIR}/process-inventory-completed"
}

main
