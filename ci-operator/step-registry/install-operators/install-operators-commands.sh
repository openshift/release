#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# Set the cluster proxy configuration, if its present.
if test -s "${SHARED_DIR}/proxy-conf.sh" ; then
    echo "setting the proxy"
    echo "source ${SHARED_DIR}/proxy-conf.sh"
    source "${SHARED_DIR}/proxy-conf.sh"
else
    echo "no proxy setting."
fi

# If not provided in the JSON, will use the following defaults.
DEFAULT_OPERATOR_SOURCE="redhat-operators"
DEFAULT_OPERATOR_SOURCE_DISPLAY="Red Hat Operators"
DEFAULT_OPERATOR_CHANNEL="!default"
DEFAULT_OPERATOR_INSTALL_NAMESPACE="openshift-operators"

collect_operator_install_diagnostics() {
    local operator_name="$1"
    local operator_source="$2"
    local operator_install_namespace="$3"
    local diagnostics_dir="${ARTIFACT_DIR:-/tmp/artifacts}/operator-install-diagnostics"
    local safe_operator_name="${operator_name//[^a-zA-Z0-9_.-]/_}"
    local safe_operator_source="${operator_source//[^a-zA-Z0-9_.-]/_}"

    mkdir -p "${diagnostics_dir}"

    run_diagnostic() {
        local name="$1"
        shift
        local output="${diagnostics_dir}/${name}"
        echo "Collecting ${name}: $*" >&2
        if "$@" >"${output}" 2>&1; then
            echo "Saved ${output}" >&2
        else
            local status=$?
            echo "Command exited with ${status}; saved ${output}" >&2
        fi
    }

    run_diagnostic marketplace-catalogsources.yaml oc get catalogsources \
        --namespace openshift-marketplace -o yaml
    run_diagnostic marketplace-pods.txt oc get pods \
        --namespace openshift-marketplace -o wide
    run_diagnostic marketplace-events.txt oc get events \
        --namespace openshift-marketplace --sort-by='.lastTimestamp'
    run_diagnostic "${safe_operator_source}-catalogsource.yaml" oc get catalogsource \
        "${operator_source}" --namespace openshift-marketplace -o yaml
    run_diagnostic "${safe_operator_source}-catalogsource-description.txt" oc describe catalogsource \
        "${operator_source}" --namespace openshift-marketplace
    run_diagnostic "${safe_operator_name}-packagemanifest.yaml" oc get packagemanifest \
        "${operator_name}" -o yaml
    run_diagnostic "${safe_operator_name}-namespace-resources.yaml" oc get \
        subscription,installplan,csv,operatorgroup,all --namespace "${operator_install_namespace}" -o yaml
    run_diagnostic "${safe_operator_name}-namespace-events.txt" oc get events \
        --namespace "${operator_install_namespace}" --sort-by='.lastTimestamp'
    run_diagnostic olm-resources.txt oc get deployment,daemonset,pod,service,endpoints \
        --namespace openshift-operator-lifecycle-manager -o wide
    run_diagnostic olm-events.txt oc get events \
        --namespace openshift-operator-lifecycle-manager --sort-by='.lastTimestamp'

    for deployment in catalog-operator olm-operator packageserver; do
        run_diagnostic "${deployment}.log" oc logs "deployment/${deployment}" \
            --namespace openshift-operator-lifecycle-manager --all-containers=true \
            --prefix=true --since=30m
        run_diagnostic "${deployment}-previous.log" oc logs "deployment/${deployment}" \
            --namespace openshift-operator-lifecycle-manager --all-containers=true \
            --prefix=true --previous
    done

    run_diagnostic marketplace-operator.log oc logs deployment/marketplace-operator \
        --namespace openshift-marketplace --all-containers=true --prefix=true --since=30m
    run_diagnostic marketplace-operator-previous.log oc logs deployment/marketplace-operator \
        --namespace openshift-marketplace --all-containers=true --prefix=true --previous

    echo "Operator installation diagnostics saved under ${diagnostics_dir}" >&2
}

# Read each operator in the JSON provided to an item in a BASH array.
readarray -t OPERATOR_ARRAY < <(jq --compact-output '.[]' <<< "$OPERATORS")

# Iterate through each operator.
for operator_obj in "${OPERATOR_ARRAY[@]}"; do
    # Set variables for this operator.
    operator_name=$(jq --raw-output '.name' <<< "$operator_obj")
    operator_source=$(jq --raw-output '.source // ""' <<< "$operator_obj")
    operator_channel=$(jq --raw-output '.channel // ""' <<< "$operator_obj")
    operator_install_namespace=$(jq --raw-output '.install_namespace // ""' <<< "$operator_obj")
    operator_group=$(jq --raw-output '.operator_group // ""' <<< "$operator_obj")
    operator_target_namespaces=$(jq --raw-output '.target_namespaces // ""' <<< "$operator_obj")
    operator_config=$(jq --raw-output '.config // ""' <<< "$operator_obj")
    operator_skip_checking=$(jq --raw-output '.skip_checking// ""' <<< "$operator_obj")

    # If name not defined, exit.
    if [[ -z "${operator_name}" ]]; then
        echo "ERROR: name is not defined"
        exit 1
    fi

    # If source is not defined, use DEFAULT_OPERATOR_SOURCE.
    if [[ -z "${operator_source}" ]]; then
        operator_source="${DEFAULT_OPERATOR_SOURCE}"
    else
        # If source is any, use any available catalog
        if [[ "${operator_source}" == "!any" ]]; then
            # Prioritize the use of the default catalog
            operator_source=$(oc get packagemanifest | grep "${operator_name}.*${DEFAULT_OPERATOR_SOURCE_DISPLAY}" || echo)
            if [[ -n "${operator_source}" ]]; then
                operator_source="${DEFAULT_OPERATOR_SOURCE}" ;
            else
                operator_source=$(oc get packagemanifest ${operator_name} -ojsonpath='{.metadata.labels.catalog}' || echo)
                if [[ -z "${operator_source}" ]]; then
                    echo "ERROR: '${operator_name}' packagemanifest not found in any available catalog"
                    exit 1
                fi
            fi
            echo "Selecting '${operator_source}' catalog to install '${operator_name}'"
        fi
    fi

    # If install_namespace not defined, use DEFAULT_OPERATOR_INSTALL_NAMESPACE.
    if [[ -z "${operator_install_namespace}" ]]; then
        operator_install_namespace="${DEFAULT_OPERATOR_INSTALL_NAMESPACE}"
    fi

    # If channel is not defined, use DEFAULT_OPERATOR_CHANNEL.
    if [[ -z "${operator_channel}" ]]; then
        operator_channel="${DEFAULT_OPERATOR_CHANNEL}"
    fi

    echo "Getting '${operator_name}' packagemanifest from '${operator_channel}' channel using '${operator_source}' catalog"
    # If the channel is "!default", find the default channel of the operator
    if [[ "${operator_channel}" == "!default" ]]; then
        operator_channel=$(oc get packagemanifest \
            -l catalog=${operator_source} \
            -ojsonpath='{.items[?(.metadata.name=="'${operator_name}'")].status.defaultChannel}' 2>/dev/null || echo)
        if [[ -z "${operator_channel}" ]]; then
            echo "WARNING: Default channel not found in '${operator_name}' packagemanifest. Falling back to the first available channel."
            operator_channel=$(oc get packagemanifest \
                -l catalog=${operator_source} \
                -ojsonpath='{.items[?(.metadata.name=="'${operator_name}'")].status.channels[0].name}' 2>/dev/null || echo)
        fi
        if [[ -z "${operator_channel}" ]]; then
            echo "ERROR: No channel found in '${operator_name}' packagemanifest."
            echo "Checking if the ${operator_name} packagemanifest is available in other catalogs for debugging purpose:"
            set -x
            oc get packagemanifest "${operator_name}" || \
              echo "There is not any available packagemanifest for '${operator_name}' operator"
            if [[ "${operator_skip_checking}" == "true" ]]; then
                set +x
                echo "skip_checking is set, skipping '${operator_name}' operator installation."
                continue
            fi
            exit 1
        else
            echo "INFO: Using channel '${operator_channel}'"
        fi
    fi

    # If "!install" in target_namespaces, use the install namespace
    if [[ "${operator_target_namespaces}" == "!install" ]]; then
        operator_target_namespaces="${operator_install_namespace}"
    fi
    
    echo "Installing ${operator_name} from ${operator_source} channel ${operator_channel} into ${operator_install_namespace}${operator_target_namespaces:+, targeting $operator_target_namespaces}"

    # Create the install namespace
    oc apply -f - <<EOF
    apiVersion: v1
    kind: Namespace
    metadata:
        labels:
          openshift.io/cluster-monitoring: "true"
        name: "${operator_install_namespace}"
EOF

    # Deploy new operator group if operator group is defined
    if [[ -n "$operator_group" ]]; then
        if [[ -z "$operator_target_namespaces" ]]; then
            echo "Deploying OperatorGroup ${operator_group} in to ${operator_install_namespace}"
            oc apply -f - <<EOF
            apiVersion: operators.coreos.com/v1
            kind: OperatorGroup
            metadata:
                name: "${operator_group}"
                namespace: "${operator_install_namespace}"
EOF
        else
            echo "Deploying OperatorGroup ${operator_group} in to ${operator_install_namespace} with target namespaces: ${operator_target_namespaces}"
            oc apply -f - <<EOF
            apiVersion: operators.coreos.com/v1
            kind: OperatorGroup
            metadata:
                name: "${operator_group}"
                namespace: "${operator_install_namespace}"
            spec:
                targetNamespaces:
                - $(echo \"${operator_target_namespaces}\" | sed "s|,|\"\n  - \"|g")
EOF
        fi
    fi

    echo "Creating subscription for ${operator_name} operator using ${operator_source} source"
    # Subscribe to the operator
    if [[ -z "$operator_config" ]]; then
        cat <<EOF | oc apply -f -
        apiVersion: operators.coreos.com/v1alpha1
        kind: Subscription
        metadata:
            name: "${operator_name}"
            namespace: "${operator_install_namespace}"
        spec:
            channel: "${operator_channel}"
            installPlanApproval: Automatic
            name: "${operator_name}"
            source: "${operator_source}"
            sourceNamespace: openshift-marketplace
EOF
    else
        cat <<EOF | oc apply -f -
        {
            "apiVersion": "operators.coreos.com/v1alpha1",
            "kind": "Subscription",
            "metadata": {
                "name": "${operator_name}",
                "namespace": "${operator_install_namespace}"
            },
            "spec": {
                "channel": "${operator_channel}",
                "installPlanApproval": "Automatic",
                "name": "${operator_name}",
                "source": "${operator_source}",
                "sourceNamespace": "openshift-marketplace",
                "config": ${operator_config}
            }
        }
EOF
    fi

    # Need to allow some time before checking if the operator is installed.
    sleep 60

    RETRIES=30
    CSV=
    for i in $(seq "${RETRIES}"); do
        if [[ -z "${CSV}" ]]; then
            CSV=$(oc get subscription -n "${operator_install_namespace}" "${operator_name}" -o jsonpath='{.status.installedCSV}')
        fi

        if [[ -z "${CSV}" ]]; then
            echo "Try ${i}/${RETRIES}: can't get the ${operator_name} yet. Checking again in 30 seconds"
            if (( i % 5 == 0 )); then
                echo "--- Subscription status for ${operator_name} ---"
                oc get subscription -n "${operator_install_namespace}" "${operator_name}" \
                    -o jsonpath='{range .status.conditions[*]}  Condition: type={.type} status={.status}{"\n"}{end}' 2>/dev/null || true
                echo "---"
            fi
            sleep 30
        fi

        if [[ $(oc get csv -n ${operator_install_namespace} ${CSV} -o jsonpath='{.status.phase}') == "Succeeded" ]]; then
            echo "${operator_name} is deployed"
            break
        else
            echo "Try ${i}/${RETRIES}: ${operator_name} is not deployed yet. Checking again in 30 seconds"
            sleep 30
        fi
    done

    if [[ -z "${CSV}" ]] || [[ $(oc get csv -n "${operator_install_namespace}" "${CSV}" -o jsonpath='{.status.phase}' 2>/dev/null) != "Succeeded" ]]; then
        if [[ -z "${CSV}" ]]; then
            echo "Error: Failed to deploy ${operator_name} - no CSV was ever created"
            echo "This typically means OLM could not resolve the subscription (wrong channel, missing bundle, or catalog issue)."
            echo
            echo "=== Subscription status ==="
            oc get subscription -n "${operator_install_namespace}" "${operator_name}" \
                -o jsonpath='Subscription: name={.metadata.name} channel={.spec.channel} currentCSV={.status.currentCSV} installedCSV={.status.installedCSV} installPlan={.status.installPlanRef.name}{"\n"}{range .status.conditions[*]}  Condition: type={.type} status={.status}{"\n"}{end}' 2>/dev/null || echo "Subscription not found"
            echo
            echo "=== Available channels for ${operator_name} ==="
            oc get packagemanifest "${operator_name}" -o jsonpath='{range .status.channels[*]}  Channel: name={.name}{"\n"}{end}' 2>/dev/null || echo "packagemanifest not found"
            echo
            echo "=== OLM Resolution events ==="
            oc get events -A --field-selector reason=ResolutionFailed --sort-by='.lastTimestamp' \
                -o jsonpath='{range .items[*]}  Event: timestamp={.lastTimestamp} namespace={.metadata.namespace} objectKind={.involvedObject.kind} objectName={.involvedObject.name} reason={.reason}{"\n"}{end}' 2>/dev/null | tail -10 || true
            echo
            echo "=== InstallPlans ==="
            oc get installplan -n "${operator_install_namespace}" \
                -o jsonpath='{range .items[*]}  InstallPlan: name={.metadata.name} phase={.status.phase}{"\n"}{end}' 2>/dev/null || echo "No InstallPlans found"
        else
            # CSV exists but not Succeeded — keep existing diagnostics
            echo "Error: Failed to deploy ${operator_name}"
            echo
            echo "Assert that the '${operator_name}' packagemanifest belongs to '${operator_source}' catalog"
            echo
            oc get packagemanifest | grep ${operator_name} || echo
            echo "CSV ${CSV} YAML"
            oc get csv "${CSV}" -n "${operator_install_namespace}" -o yaml
            echo
            echo "CSV ${CSV} Describe"
            oc describe csv "${CSV}" -n "${operator_install_namespace}"
        fi
        if [[ "${INSTALL_OPERATORS_DIAGNOSTICS:-false}" == "true" ]]; then
            collect_operator_install_diagnostics "${operator_name}" "${operator_source}" \
                "${operator_install_namespace}"
        fi
        if [[ "${operator_skip_checking}" == "true" ]]; then
            echo "'${operator_name}' installation failed, but maybe not all needed CRDs are available yet... continue"
        else
            exit 1
        fi
    else
        echo "Successfully installed ${operator_name}"
    fi
done
