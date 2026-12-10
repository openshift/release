#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

echo "************ ofcir packet teardown command ************"

CIRFILE=$SHARED_DIR/cir
if [[ -s "${SHARED_DIR}/ofcir-lease-name" ]]; then
    NAME=$(<"${SHARED_DIR}/ofcir-lease-name")
elif [[ -e "$CIRFILE" ]]; then
    NAME=$(jq -er '.name | strings | select(length > 0)' < "$CIRFILE")
else
    echo "No OFCIR lease was recorded."
    exit 0
fi

echo "Releasing CIR $NAME"

OFCIRURL="https://ofcir.apps-int.master.ci.devcluster.openshift.com/v1/ofcir"
OFCIRTOKEN="$(cat "${CLUSTER_PROFILE_DIR}/ofcir-auth-token")"
rv="$(head -n 1 "${SHARED_DIR}/install-status.txt" | awk '{print $1}' 2> /dev/null || echo 99)"
release_url="$OFCIRURL/${NAME}?name=$JOB_NAME/$BUILD_ID&rv=$rv"
if [[ "${OFCIR_VERIFY_RELEASE:-false}" != "true" ]]; then
    curl --retry-all-errors --retry-delay 60 --retry 1 -kfX DELETE -H "X-OFCIRTOKEN: $OFCIRTOKEN" "$release_url"
    exit 0
fi

# A successful DELETE requests asynchronous cleanup. Do not retry the DELETE:
# OFCIR can return this host to the pool and lease it to a different job.
release_status=0
if code=$(curl --max-time 60 -kfsS -X DELETE -o /dev/null -w '%{http_code}' -H "X-OFCIRTOKEN: $OFCIRTOKEN" "$release_url") &&
        [[ "$code" == 2[0-9][0-9] ]]; then
    echo "OFCIR accepted the release request for $NAME."
else
    echo "Could not confirm that OFCIR accepted the release request for $NAME." >&2
    release_status=1
fi

deadline=$((SECONDS + 900))
last_state=unknown
while (( SECONDS < deadline )); do
    if state=$(curl --max-time 30 -kfsS -H "X-OFCIRTOKEN: $OFCIRTOKEN" "$OFCIRURL/$NAME" |
            jq -er --arg name "$NAME" 'select(.name == $name) | .status | strings | select(length > 0)'); then
        last_state=$state
        case "$state" in
            available)
                echo "OFCIR confirmed that $NAME returned to the pool."
                exit "$release_status"
                ;;
            error|maintenance)
                echo "OFCIR reported $state for $NAME before it returned to the pool." >&2
                exit 1
                ;;
        esac
    fi
    sleep 15
done
echo "Could not confirm that OFCIR returned $NAME to the pool; last state: $last_state." >&2
exit 1
