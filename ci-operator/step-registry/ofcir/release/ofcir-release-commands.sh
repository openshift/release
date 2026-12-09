#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

echo "************ ofcir packet teardown command ************"

CIRFILE=$SHARED_DIR/cir
if [[ ! -e "$CIRFILE" ]]; then
    echo "No OFCIR lease was recorded."
    exit 0
fi

NAME=$(jq -er '.name | strings | select(length > 0)' < "$CIRFILE")
echo "Releasing CIR $NAME"

OFCIRURL="https://ofcir.apps-int.master.ci.devcluster.openshift.com/v1/ofcir"
OFCIRTOKEN="$(cat "${CLUSTER_PROFILE_DIR}/ofcir-auth-token")"
rv="$(head -n 1 "${SHARED_DIR}/install-status.txt" | awk '{print $1}' 2> /dev/null || echo 99)"
curl --retry-all-errors --retry-delay 60 --retry 1 -kfX DELETE -H "X-OFCIRTOKEN: $OFCIRTOKEN" "$OFCIRURL/${NAME}?name=$JOB_NAME/$BUILD_ID&rv=$rv"
