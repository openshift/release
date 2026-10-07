#!/bin/bash
set -e
set -u
set -o pipefail

# Retries every read-only cluster interaction so a transient API failure or a
# hung connection does not fail the whole step (see OLS-5111 for the incident
# analysis: claimed-cluster API blips and an awk-exit SIGPIPE race killed
# bundle-e2e jobs with no actual FIPS finding).
# Usage: retry <retries> <delay_seconds> command...
# Stdout of each attempt is buffered and only emitted when that attempt
# succeeds, so a partially-successful attempt (output already flushed, then
# a connection error) cannot pollute the captured output of a later attempt
# (e.g. a duplicated FIPS flag would fail the '^[01]$' match downstream).
# Diagnostics go to stderr.
function retry() {
    local retries=$1 delay=$2
    shift 2
    local attempt=1 rc=0 output
    while true; do
        output=$("$@") && { printf '%s\n' "$output"; return 0; }
        rc=$?
        if (( attempt >= retries )); then
            echo "ERROR: command failed after ${attempt} attempts (rc=${rc}): $*" >&2
            return $rc
        fi
        echo "command failed (attempt ${attempt}/${retries}, rc=${rc}), retrying in ${delay}s: $*" >&2
        sleep "${delay}"
        ((attempt++))
    done
}

# Fail fast on hung connections instead of blocking until the entrypoint
# pipe breaks (the exit-141/SIGPIPE failures).
OC="oc --request-timeout=30s"
RETRIES=3
RETRY_DELAY=10

function set_proxy () {
    if test -s "${SHARED_DIR}/proxy-conf.sh" ; then
        echo "setting the proxy"
        # cat "${SHARED_DIR}/proxy-conf.sh"
        echo "source ${SHARED_DIR}/proxy-conf.sh"
        source "${SHARED_DIR}/proxy-conf.sh"
    else
        echo "no proxy setting."
    fi
}

function run_command() {
    local CMD="$1"
    echo "Running Command: ${CMD}"
    eval "${CMD}"
}

function create_pod() {
    cat <<EOF | ${OC} create -f -
    apiVersion: v1
    kind: Pod
    metadata:
      name: $pod_name
      namespace: $project
    spec:
      containers:
      - name: $pod_name
        image: $image
        securityContext:
          allowPrivilegeEscalation: false
          capabilities:
            drop:
            - ALL
      restartPolicy: OnFailure
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
        seccompProfile:
          type: RuntimeDefault
EOF
    if [ $? == 0 ]; then
        echo "create the $pod_name successfully" 
    else
        echo "!!! fail to create $pod_name pod."
        pass=false
    fi
}

function check_pod_log() {
    index=`echo ${pod_name: -5:-4}`
    # echo "index: $index"
    log=`retry ${RETRIES} ${RETRY_DELAY} ${OC} -n $project logs $pod_name --tail=2`
    if $fips_enabled; then
        if [[ $index = 1 && $log =~ "FIPS mode is enabled, but the required OpenSSL library is not available" ]]; then
            echo "PASS"
        elif [[ $index = 2 && $log =~ "FIPS mode is enabled, but this binary is not compiled with FIPS compliant mode enabled" ]]; then
            echo "PASS"
        elif [[ $index = 3 && $log =~ "FIPS mode is enabled, but this binary is not compiled with FIPS compliant mode enabled" ]]; then
            echo "PASS"
        elif [[ $index = 4 && $log =~ "This is a secret" ]]; then
            echo "PASS"
        else
            echo "The output of $pod_name is not as expected: $log"
            pass=false
        fi
    else
        if [[ $log =~ "This is a secret" ]]; then
            echo "PASS"
        else
            echo "Fail! the output of $pod_name is not as expected: $log"
            pass=false
        fi
    fi
}

images=("quay.io/openshifttest/fips-or-die:go1.16-s1-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.16-s2-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.16-s3-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.16-s4-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.17-s1-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.17-s2-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.17-s3-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.17-s4-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.18-s1-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.18-s2-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.18-s3-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.18-s4-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.19-el8-s1-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.19-el8-s2-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.19-el8-s3-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.19-el8-s4-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.19-el9-s1-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.19-el9-s2-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.19-el9-s3-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.19-el9-s4-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.20-el8-s1-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.20-el8-s2-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.20-el8-s3-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.20-el8-s4-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.20-el9-s1-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.20-el9-s2-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.20-el9-s3-1.2.0"
    "quay.io/openshifttest/fips-or-die:go1.20-el9-s4-1.2.0"
    )

set_proxy
run_command "retry ${RETRIES} ${RETRY_DELAY} ${OC} whoami"
run_command "retry ${RETRIES} ${RETRY_DELAY} ${OC} version -o yaml"

ret=0
run_command "retry ${RETRIES} ${RETRY_DELAY} ${OC} extract secret/pull-secret -n openshift-config --confirm --to /tmp" || ret=$?
if [[ $ret -eq 0 ]]; then
    auths=`cat /tmp/.dockerconfigjson`
    if [[ $auths =~ "5000" ]]; then
        echo "This is a disconnected env, skip it."
        exit 0
    fi
fi

mapfile -t node_archs< <(retry ${RETRIES} ${RETRY_DELAY} ${OC} get nodes -o jsonpath --template '{range .items[*]}{.status.nodeInfo.architecture}{"\n"}{end}' | sort -R | uniq -d)
echo "The architectures included in the current cluster nodes are ${node_archs[*]}"
### Skip ppc64le and s390x temporarily becasue the test images are not manifest list images now.
NON_SUPPORTED_ARCHES=(arm64)
for arch in "${node_archs[@]}"; do
  if [[ "${NON_SUPPORTED_ARCHES[*]}" =~ $arch ]]; then
      echo "Skip this test since it doesn't support $arch."
      exit 0
  fi
done

project="fips-or-die-$RANDOM"
run_command "retry ${RETRIES} ${RETRY_DELAY} ${OC} new-project $project"
if [ $? == 0 ]; then
    echo "create $project project successfully" 
else
    echo "fail to create $project project."
fi

# check if FIPS enabled
fips_enabled=false
# NOTE: do not use `exit` inside awk here. The original
# `awk '$2=="Ready" {print $1; exit}'` closed the pipe while `oc get node`
# was still writing the remaining node lines, killing oc with SIGPIPE
# (exit 141) which - combined with pipefail and set -e - aborted the whole
# step. Consume all input and only print the first match instead.
echo "getting master node list"
node_name=$(retry ${RETRIES} ${RETRY_DELAY} ${OC} get node -l node-role.kubernetes.io/master= --no-headers | awk '$2=="Ready" && !found {print $1; found=1}')
if [[ -z "$node_name" ]]; then
  echo "ERROR: No Ready master node found"
  exit 1
fi
echo "checking FIPS status on a master node"
fips_flag=$(retry ${RETRIES} ${RETRY_DELAY} ${OC} debug node/$node_name -- chroot /host cat /proc/sys/crypto/fips_enabled 2>&1)
fips_value=$(echo "$fips_flag" | grep -oE '^[01]$')
if [[ $fips_value == "1" ]]; then
    fips_enabled=true
elif [[ $fips_value == "0" ]]; then
    fips_enabled=false
else
    echo "ERROR: Failed to check FIPS status. Output: $fips_flag"
    exit 1
fi
echo "Cluster FIPS enabled: $fips_enabled"

pass=true

# create pods
for image in "${images[@]}"; do 
    echo "image: $image"
    tag=$(echo $image | cut -d: -f2)
    echo "tag: $tag"
    pod_name=${tag//./}
    echo "pod name: $pod_name"
    create_pod
    sleep 1
done

# check pod's log
for image in "${images[@]}"; do 
    tag=$(echo $image | cut -d: -f2)
    pod_name=${tag//./}
    echo "checking Pod $pod_name"
    # waiting for pod ready, bounded by a wall-clock deadline: request time
    # and retry delays count against the budget so the total wait stays at
    # ~10 minutes instead of scaling with retries.
    deadline=$(( SECONDS + 600 ))
    wait_start=$SECONDS
    while [ $SECONDS -lt $deadline ]
    do
        sleep 20
        echo "waiting $(( SECONDS - wait_start ))s of 600s"
        # A transient API error here previously aborted the whole step
        # (set -e); retry and keep waiting instead.
        if ! STATUS=$(retry ${RETRIES} ${RETRY_DELAY} ${OC} -n $project get pod $pod_name -o=jsonpath="{.status.phase}"); then
            echo "WARNING: could not get status of $pod_name after ${RETRIES} attempts; continuing to wait"
            continue
        fi
        if [[ $STATUS = "Running" ]]; then
            echo "Pod $pod_name is Running."
            break
        fi
    done
    check_pod_log
done

mkdir -p "${ARTIFACT_DIR}/junit"
echo "Generating the Junit for fips-or-die scan"
filename="junit_fips-or-die"
testsuite="fips-or-die"
subteam="Security_and_Compliance"
if $pass; then
    cat >"${ARTIFACT_DIR}/${filename}.xml" <<EOF
    <testsuite name="${testsuite}" failures="0" errors="0" skipped="0" tests="1" time="$SECONDS">
        <testcase name="${subteam}:Fips-or-die check should succeedded or skipped"/>
    </testsuite>
EOF
else
    cat >"${ARTIFACT_DIR}/${filename}.xml" <<EOF
    <testsuite name="${testsuite}" failures="1" errors="0" skipped="0" tests="1" time="$SECONDS">
        <testcase name="${subteam}:Fips-or-die check should succeedded or skipped">
            <failure message="">Test fail, please check full log in Prow.</failure>
            <system-out>
            $log
            </system-out>
        </testcase>
    </testsuite>
EOF
fi
