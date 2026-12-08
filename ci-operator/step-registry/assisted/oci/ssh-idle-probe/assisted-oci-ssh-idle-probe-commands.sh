#!/bin/bash

set -o nounset
set -o pipefail

echo "************  assisted oci ssh idle probe command ************"

# shellcheck source=/dev/null
source "${SHARED_DIR}/packet-conf.sh"

BASE_SSH_OPTS=(-o ConnectTimeout=10 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -i "${SSH_KEY_FILE}")
SUMMARY="${ARTIFACT_DIR}/summary.txt"

echo "cluster probe started at $(date -u +%FT%TZ)" | tee "${SUMMARY}"

# Capture port 22 traffic on the CI machine over a connection that has keepalives, so the capture itself survives
ssh "${SSHOPTS[@]}" "root@${IP}" bash - << 'REMOTE'
dnf install -y tcpdump > /dev/null 2>&1
nohup tcpdump -i any -nn -w /root/ssh-idle-probe.pcap 'tcp port 22' > /dev/null 2>&1 &
sleep 2
pgrep -a tcpdump
REMOTE

# Each probe prints a line, stays silent for <silent_seconds>, then prints a second line.
# The remote side echoes SSH_CLIENT so the session can be matched to its TCP source port in the capture.
probe() {
  local name=$1 silent_seconds=$2
  shift 2
  local start rc
  start=$(date +%s)
  timeout -s KILL 20m ssh "${BASE_SSH_OPTS[@]}" "$@" "root@${IP}" \
    "echo \"${name} start \$(date -u +%T) client=\${SSH_CLIENT}\"; sleep ${silent_seconds}; echo \"${name} done \$(date -u +%T)\"" \
    > "${ARTIFACT_DIR}/${name}.out" 2>&1
  rc=$?
  echo "${name}: silent=${silent_seconds}s ssh_opts='$*' rc=${rc} elapsed=$(( $(date +%s) - start ))s output=[$(tr '\n' ' ' < "${ARTIFACT_DIR}/${name}.out")]" | tee -a "${SUMMARY}"
}

probe silent-300s-no-keepalive 300 -o ServerAliveInterval=0 &
probe silent-540s-no-keepalive 540 -o ServerAliveInterval=0 &
probe silent-660s-no-keepalive 660 -o ServerAliveInterval=0 &
probe silent-900s-no-keepalive 900 -o ServerAliveInterval=0 &
probe silent-900s-keepalive-30s 900 -o ServerAliveInterval=30 -o ServerAliveCountMax=10 &
wait

echo "cluster probe finished at $(date -u +%FT%TZ)" | tee -a "${SUMMARY}"

ssh "${SSHOPTS[@]}" "root@${IP}" "pkill tcpdump; sleep 2; tcpdump -nn -tttt -r /root/ssh-idle-probe.pcap" > "${ARTIFACT_DIR}/ssh-idle-probe-pcap.txt" 2>&1
scp "${SSHOPTS[@]}" "root@${IP}:/root/ssh-idle-probe.pcap" "${ARTIFACT_DIR}/ssh-idle-probe.pcap"

exit 0
