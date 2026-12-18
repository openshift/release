#!/bin/bash
set -euo pipefail

export AWS_SHARED_CREDENTIALS_FILE="${CLUSTER_PROFILE_DIR}/.awscred"

CSI_DRIVER_NAMESPACE="openshift-cluster-csi-drivers"
CSI_DRIVER_CONTROLLER_SECRET="aws-efs-cloud-credentials"
CSI_DRIVER_CREDENTIALS_TIMEOUT="${CSI_DRIVER_CREDENTIALS_TIMEOUT:-600}"
S3FILES_CLIENT_POLICY_ARN="arn:aws:iam::aws:policy/AmazonS3FilesClientFullAccess"
S3FILES_CSI_DRIVER_POLICY_ARN="arn:aws:iam::aws:policy/AmazonS3FilesCSIDriverPolicy"
REGION="${LEASED_RESOURCE}"
# Created by storage-create-csi-aws-efs-sts-operator-role step, only in sts mode
STS_ROLE_ARN_FILE="${SHARED_DIR}/efs-csi-driver-operator-role-arn"

if test -f "${SHARED_DIR}/proxy-conf.sh"; then
    # shellcheck disable=SC1091
    source "${SHARED_DIR}/proxy-conf.sh"
fi

# Attach AmazonS3FilesClientFullAccess and AmazonS3FilesCSIDriverPolicy to the EFS CSI driver controller role



if [ -f "${STS_ROLE_ARN_FILE}" ]; then
    echo "Reading EFS CSI driver operator role ARN from ${STS_ROLE_ARN_FILE}"
    controller_role_arn=$(cat "${STS_ROLE_ARN_FILE}")
else
    echo "Waiting up to ${CSI_DRIVER_CREDENTIALS_TIMEOUT}s for ${CSI_DRIVER_CONTROLLER_SECRET}"
    deadline=$((SECONDS + CSI_DRIVER_CREDENTIALS_TIMEOUT))
    until oc get secret "${CSI_DRIVER_CONTROLLER_SECRET}" -n "${CSI_DRIVER_NAMESPACE}" >/dev/null 2>&1; do
        if [ "${SECONDS}" -ge "${deadline}" ]; then
            echo "Timed out waiting for secret ${CSI_DRIVER_CONTROLLER_SECRET} in namespace ${CSI_DRIVER_NAMESPACE}" >&2
            oc get credentialsrequests -n openshift-cloud-credential-operator || true
            exit 1
        fi
        sleep 5
    done

    controller_role_arn=$(
        oc get secret "${CSI_DRIVER_CONTROLLER_SECRET}" \
            -n "${CSI_DRIVER_NAMESPACE}" \
            -o jsonpath='{.data.role_arn}' | base64 -d
    )
    if [ -z "${controller_role_arn}" ]; then
        echo "Secret ${CSI_DRIVER_NAMESPACE}/${CSI_DRIVER_CONTROLLER_SECRET} does not contain role_arn" >&2
        exit 1
    fi
fi
controller_role_name="${controller_role_arn##*/}"

for policy_arn in "${S3FILES_CSI_DRIVER_POLICY_ARN}" "${S3FILES_CLIENT_POLICY_ARN}"; do
    echo "Attaching ${policy_arn##*/} to EFS CSI driver controller role ${controller_role_name}"
    aws iam attach-role-policy \
        --role-name "${controller_role_name}" \
        --policy-arn "${policy_arn}"
done


# Attach AmazonS3FilesClientFullAccess to the instance roles
# Based on ci-operator/step-registry/aws/verify/iam-profile/aws-verify-iam-profile-commands.sh.
INFRA_ID=$(oc get infrastructure cluster -o jsonpath='{.status.infrastructureName}')
control_plane_profile=$(aws --region "$REGION" ec2 describe-instances --filters "Name=tag:Name,Values=${INFRA_ID}-master*" | jq -r '.Reservations[].Instances[].IamInstanceProfile.Arn' | sort | uniq | awk -F '/' '{print $NF}')
compute_profile=$(aws --region "$REGION" ec2 describe-instances --filters "Name=tag:Name,Values=${INFRA_ID}-worker*" | jq -r '.Reservations[].Instances[].IamInstanceProfile.Arn' | sort | uniq | awk -F '/' '{print $NF}')

declare -A instance_role_names=()
for instance_profile in "${control_plane_profile}" "${compute_profile}"; do
    if [ -z "${instance_profile}" ]; then
        echo "Could not find control-plane and compute instance profiles on AWS instances" >&2
        exit 1
    fi

    role_name=$(
        aws iam get-instance-profile \
            --instance-profile-name "${instance_profile}" \
            --query 'InstanceProfile.Roles[0].RoleName' \
            --output text
    )
    if [ -z "${role_name}" ] || [ "${role_name}" = "None" ]; then
        echo "Instance profile ${instance_profile} does not contain an IAM role" >&2
        exit 1
    fi

    echo "Attaching AmazonS3FilesClientFullAccess to instance role ${role_name}"
    aws iam attach-role-policy \
        --role-name "${role_name}" \
        --policy-arn "${S3FILES_CLIENT_POLICY_ARN}"
done
