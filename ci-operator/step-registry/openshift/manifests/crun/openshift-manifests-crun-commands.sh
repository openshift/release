#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# CRI-O releases that do not recognize the io.kubernetes.cri-o.LinkLogs
# annotation reject a drop-in that lists it in allowed_annotations, so jobs
# targeting those releases set CRUN_ENABLE_LINK_LOGS=false to omit only that
# entry. The default ("true") renders the full list.
case "${CRUN_ENABLE_LINK_LOGS-true}" in
true)
	link_logs_annotation=$'\n\t"io.kubernetes.cri-o.LinkLogs",'
	;;
false)
	link_logs_annotation=""
	;;
*)
	echo "CRUN_ENABLE_LINK_LOGS must be \"true\" or \"false\", got \"${CRUN_ENABLE_LINK_LOGS}\"" >&2
	exit 1
	;;
esac

cat > "/tmp/50-crun" << EOF
[crio.runtime]
default_runtime = "crun"
[crio.runtime.runtimes.crun]
runtime_root = "/run/crun"
allowed_annotations = [
	"io.containers.trace-syscall",
	"io.kubernetes.cri-o.Devices",${link_logs_annotation}
]
EOF

cat > "${SHARED_DIR}/manifest_mc-master-crun.yml" << EOF
apiVersion: machineconfiguration.openshift.io/v1
kind: MachineConfig
metadata:
  labels:
    machineconfiguration.openshift.io/role: master
  name: 99-master-crun
spec:
  config:
    ignition:
      version: 3.2.0
    storage:
      files:
      - contents:
          source: data:text/plain;charset=utf-8;base64,$(base64 -w0 </tmp/50-crun)
        filesystem: root
        mode: 0644
        path: /etc/crio/crio.conf.d/50-crun
EOF

sed 's/master/worker/g' "${SHARED_DIR}/manifest_mc-master-crun.yml" > "${SHARED_DIR}/manifest_mc-worker-crun.yml"
