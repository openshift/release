#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

echo "************ ofcir packet teardown command ************"

CIRFILE=$SHARED_DIR/cir
if [[ ! -s $CIRFILE ]]; then
    echo 'Missing OFCIR lease response; cannot verify whether a resource needs release.' >&2
    exit 1
fi
if grep -Eq '^No available pool found of type \[[a-zA-Z0-9_-]+\][[:space:]]*$' "$CIRFILE"; then
    echo 'OFCIR refused the lease request; no resource was allocated.'
    exit 0
fi
NAME=$(jq -er '.name | strings | select(test("^[a-zA-Z0-9][a-zA-Z0-9._-]*$"))' < "$CIRFILE")
echo "Releasing CIR $NAME"

if [ -e "$CIRFILE" ] ; then
    OFCIRURL="https://ofcir.apps-int.master.ci.devcluster.openshift.com/v1/ofcir"
    OFCIRTOKEN="$(cat "${CLUSTER_PROFILE_DIR}/ofcir-auth-token")"
    rv="$(head -n 1 "${SHARED_DIR}/install-status.txt" | awk '{print $1}' 2> /dev/null || echo 99)"
    curl --retry-all-errors --retry-delay 60 --retry 1 -kfX DELETE -H "X-OFCIRTOKEN: $OFCIRTOKEN" "$OFCIRURL/${NAME}?name=$JOB_NAME/$BUILD_ID&rv=$rv"
    exit 0
fi
