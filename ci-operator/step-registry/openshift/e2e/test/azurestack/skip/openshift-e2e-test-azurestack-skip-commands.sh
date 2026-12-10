#!/usr/bin/env bash
set -euo pipefail

: "${ARTIFACT_DIR:?ARTIFACT_DIR must be set}"

mkdir -p "${ARTIFACT_DIR}/junit"

cat >"${ARTIFACT_DIR}/junit/junit_azurestack_e2e_skipped.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<testsuites tests="1" skipped="1" failures="0" errors="0" time="0">
  <testsuite name="azurestack-e2e" tests="1" skipped="1" failures="0" errors="0" time="0">
    <testcase classname="azurestack-e2e" name="openshift/conformance/parallel" time="0">
      <skipped message="The conformance suite is not part of this Azure Stack Hub lifecycle job." />
    </testcase>
  </testsuite>
</testsuites>
EOF

cat >"${ARTIFACT_DIR}/e2e-azurestack-status.txt" <<'EOF'
status: skipped
reason: The conformance suite is not part of this Azure Stack Hub lifecycle job.
retained: IPI configuration, installation, node readiness, cluster deprovision, and Azure resource-group deletion.
EOF

echo "SKIPPED: the conformance suite is not part of this Azure Stack Hub lifecycle job. IPI setup, readiness, cluster deprovision, and Azure resource-group deletion remain enabled."
