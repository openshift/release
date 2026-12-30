#!/bin/bash
set -euo pipefail

echo '************ ofcir packet teardown command ************'

broker_url=${OFCIR_URL:-https://ofcir.apps-int.master.ci.devcluster.openshift.com/v1/ofcir}
[[ $broker_url =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?/v1/ofcir$ ]] || { echo 'OFCIR: invalid broker URL' >&2; exit 1; }
broker_options=(--disable --insecure --proto '=https' --noproxy '*' --silent --max-time 65)
if [[ -e ${CLUSTER_PROFILE_DIR}/ofcir-ca.crt ]]; then
    [[ -s ${CLUSTER_PROFILE_DIR}/ofcir-ca.crt ]] || { echo 'OFCIR: empty broker CA bundle' >&2; exit 1; }
    broker_options+=(--cacert "${CLUSTER_PROFILE_DIR}/ofcir-ca.crt")
fi
lease_roles=(x86)
paired=${OFCIR_SECONDARY_ARM:-false}
if [[ $paired == true ]]; then
    lease_roles=(arm x86)
fi

release_lease() {
    local role=$1 requester=$JOB_NAME/$BUILD_ID id token status rv=99
    local prefix=$SHARED_DIR/ofcir-$role
    if [[ $role == arm ]]; then
        requester+=-dpf-arm
    fi
    if [[ -e $prefix-requested ]]; then
        if [[ $(<"$prefix-requested") != "$requester" ]]; then
            echo "OFCIR $role: saved requester does not match this job" >&2
            return 1
        fi
        if [[ ! -s $prefix-id ]]; then
            echo "OFCIR $role: acquisition outcome unknown; reconcile by requester" >&2
            return 1
        fi
        id=$(<"$prefix-id")
    elif [[ $paired == false && $role == x86 && -e $SHARED_DIR/cir ]]; then
        # Older stock acquire steps wrote only cir, without a request journal.
        id=$(jq -er '.name | strings | select(length > 0)' "$SHARED_DIR/cir") || return 1
        [[ -n $id ]] || return 1
    else
        echo "OFCIR $role: no lease was recorded"
        return 0
    fi
    if [[ $id == null || ! $id =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]]; then
        echo "OFCIR $role: invalid recorded lease ID" >&2
        return 1
    fi
    if ! token=$(<"${CLUSTER_PROFILE_DIR}/ofcir-auth-token") || [[ ! $token =~ ^[[:graph:]]+$ ]]; then
        echo "OFCIR $role: missing or malformed broker credential; lease state retained" >&2
        return 1
    fi
    if [[ $role == x86 && -s $SHARED_DIR/install-status.txt ]]; then
        read -r rv _ < "$SHARED_DIR/install-status.txt" || true
        [[ $rv =~ ^[0-9]+$ ]] || rv=99
    fi
    if ! status=$(curl "${broker_options[@]}" --output /dev/null --write-out '%{http_code}' \
        -X DELETE -H "X-OFCIRTOKEN: $token" "$broker_url/$id?name=$requester&rv=$rv"); then
        echo "OFCIR $role: release request failed; lease state retained" >&2
        return 1
    fi
    if [[ $status != 200 && $status != 202 && $status != 204 ]]; then
        echo "OFCIR $role: release not acknowledged; lease state retained" >&2
        return 1
    fi
    echo "OFCIR $role: release accepted"
}

rc=0
for role in "${lease_roles[@]}"; do
    release_lease "$role" || rc=1
done
exit "$rc"
