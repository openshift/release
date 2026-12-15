#!/bin/bash

set -o errtrace
set -o errexit
set -o pipefail
set -o nounset

# Trap to kill children processes
trap 'CHILDREN=$(jobs -p); if test -n "${CHILDREN}"; then kill ${CHILDREN} && wait; fi' TERM ERR
# Save exit code for must-gather to generate junit
trap 'echo "$?" > "${SHARED_DIR}/install-status.txt"' TERM ERR

installation_disk=$(echo -n "${architecture:-amd64}" | sed 's/arm64/\/dev\/nvme0n1/;s/amd64/\/dev\/sda/')

if [[ "${AGENT_PLATFORM_TYPE:-}" == "external" ]]; then
  # Leave cloudControllerManager unset so the installer records it as None.
  # platformName is informational and must not be "oci", which would request an external CCM.
  platform_patch="$(cat <<EOF
platform:
  external:
    platformName: ${AGENT_PLATFORM_NAME:-lab}
EOF
)"
else
  platform_patch="$(cat <<EOF
platform:
  none: {}
EOF
)"
fi

cat > "${SHARED_DIR}/sno_bip_patch_install_config.yaml" <<EOF
${platform_patch}
bootstrapInPlace:
  installationDisk: ${installation_disk}
EOF

echo "Created install config patch to configure SNO bootstrap in place "
