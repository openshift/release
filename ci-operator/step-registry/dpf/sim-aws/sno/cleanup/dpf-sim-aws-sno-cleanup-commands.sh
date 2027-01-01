#!/bin/bash
set -euo pipefail

record="${SHARED_DIR}/dpf-sno-boot-bucket"
[[ -s $record ]] || exit 0
bucket=$(<"$record")
[[ $bucket =~ ^[a-z0-9][a-z0-9-]+-agent-boot-[a-z0-9-]+$ ]]
# shellcheck disable=SC1091
source "${SHARED_DIR}/init-fn.sh"
install_awscli
export AWS_DEFAULT_REGION="${LEASED_RESOURCE:?AWS region lease required}"
export AWS_SHARED_CREDENTIALS_FILE="${CLUSTER_PROFILE_DIR}/.awscred"
aws s3 rb "s3://$bucket" --force
