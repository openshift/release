#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY

AWS_ACCESS_KEY_ID=$(cat /usr/local/ci-secrets/konflux-devprod-rosa-credentials/aws-access-key-id)
AWS_SECRET_ACCESS_KEY=$(cat /usr/local/ci-secrets/konflux-devprod-rosa-credentials/aws-secret-access-key)
export AWS_REGION=us-east-1

cd "$(mktemp -d)"

# The AWS and IBM cleanups run independently: a download or execution failure
# in one cloud must not skip cleanup in the other. Both statuses are reported
# at the end.
aws_status=0
curl -fsSL https://raw.githubusercontent.com/konflux-ci/tekton-integration-catalog/main/scripts/mapt/delete-mapt-clusters.sh | bash || aws_status=$?

# The IBM sweep does not use the AWS credentials, so drop them before the IBM
# Cloud CLI installer runs and inherits the environment.
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_REGION

# Install the IBM Cloud CLI and VPC plugin for this step only.
ibm_status=0
{
    # Download the standalone IBM Cloud CLI tarball instead of the install
    # script, which requires sudo (unavailable in this container).
    IBM_CLI_VERSION="2.50.0" &&
    curl -fsSL "https://download.clis.cloud.ibm.com/ibm-cloud-cli-dn/${IBM_CLI_VERSION}/IBM_Cloud_CLI_${IBM_CLI_VERSION}_amd64.tar.gz" \
        -o /tmp/ibmcloud-cli.tar.gz &&
    tar xzf /tmp/ibmcloud-cli.tar.gz -C /tmp &&
    export PATH="/tmp/Bluemix_CLI/bin:${PATH}" &&
    ibmcloud config --check-version=false &&
    ibmcloud plugin install -f vpc-infrastructure &&
    IBMCLOUD_API_KEY=$(cat /usr/local/ci-secrets/konflux-devprod-ibm-credentials/ibmcloud-api-key) &&
    export IBMCLOUD_API_KEY &&
    curl -fsSL https://raw.githubusercontent.com/konflux-ci/tekton-integration-catalog/main/scripts/mapt/delete-mapt-ibmcloud-resources.sh | bash -s -- --sweep --age-hours 4
} || ibm_status=$?

if [[ $aws_status -ne 0 || $ibm_status -ne 0 ]]; then
    echo "MAPT cleanup failed: aws=${aws_status} ibm=${ibm_status}" >&2
    exit 1
fi
