#!/bin/bash
set -euo pipefail

export AWS_SHARED_CREDENTIALS_FILE="${CLUSTER_PROFILE_DIR}/.awscred"

CSI_DRIVER_NAMESPACE="openshift-cluster-csi-drivers"
CSI_DRIVER_CONTROLLER_SECRET="aws-efs-cloud-credentials"
CSI_DRIVER_CREDENTIALS_TIMEOUT="${CSI_DRIVER_CREDENTIALS_TIMEOUT:-600}"
S3FILES_CLIENT_POLICY_NAME="s3files-client-access"
S3FILES_CSI_DRIVER_POLICY_NAME="s3files-csi-driver"
S3FILES_CLIENT_POLICY_FILE="${SHARED_DIR}/s3files-client-policy.json"
S3FILES_CSI_DRIVER_POLICY_FILE="${SHARED_DIR}/s3files-csi-driver-policy.json"
REGION="${LEASED_RESOURCE}"
# Created by storage-create-csi-aws-efs-sts-operator-role step, only in sts mode
STS_ROLE_ARN_FILE="${SHARED_DIR}/efs-csi-driver-operator-role-arn"

if test -f "${SHARED_DIR}/proxy-conf.sh"; then
    # shellcheck disable=SC1091
    source "${SHARED_DIR}/proxy-conf.sh"
fi

# Same as the AWS managed AmazonS3FilesClientFullAccess policy, see
# https://docs.aws.amazon.com/aws-managed-policy/latest/reference/AmazonS3FilesClientFullAccess.html
cat > "${S3FILES_CLIENT_POLICY_FILE}" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "S3FilesPermissions",
      "Effect": "Allow",
      "Action": [
        "s3files:ClientMount",
        "s3files:ClientWrite",
        "s3files:ClientRootAccess"
      ],
      "Resource": "*"
    }
  ]
}
EOF

# Based on the AWS managed AmazonS3FilesCSIDriverPolicy policy, see
# https://docs.aws.amazon.com/aws-managed-policy/latest/reference/AmazonS3FilesCSIDriverPolicy.html
# Unlike the managed policy, it does not restrict the tags of the access points:
# the aws:RequestTag / aws:TagKeys / aws:ResourceTag conditions that limit the access
# points to the efs.csi.aws.com/cluster tag are removed, so any tags can be used.
cat > "${S3FILES_CSI_DRIVER_POLICY_FILE}" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "AllowList",
      "Effect": "Allow",
      "Action": [
        "s3files:ListAccessPoints",
        "s3files:ListFileSystems"
      ],
      "Resource": "*"
    },
    {
      "Sid": "AllowCreateAccessPoint",
      "Effect": "Allow",
      "Action": "s3files:CreateAccessPoint",
      "Resource": "*"
    },
    {
      "Sid": "AllowTagNewAccessPoints",
      "Effect": "Allow",
      "Action": "s3files:TagResource",
      "Resource": "*",
      "Condition": {
        "StringEquals": {
          "s3files:CreateAction": "CreateAccessPoint"
        }
      }
    },
    {
      "Sid": "AllowDeleteAccessPoint",
      "Effect": "Allow",
      "Action": "s3files:DeleteAccessPoint",
      "Resource": "*"
    }
  ]
}
EOF

# Add the s3files permissions as inline policies. They are removed together with the roles.
# Add the CSI driver and client policies to the EFS CSI driver controller role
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

echo "Adding ${S3FILES_CSI_DRIVER_POLICY_NAME} policy to EFS CSI driver controller role ${controller_role_name}"
aws iam put-role-policy \
    --role-name "${controller_role_name}" \
    --policy-name "${S3FILES_CSI_DRIVER_POLICY_NAME}" \
    --policy-document "file://${S3FILES_CSI_DRIVER_POLICY_FILE}"

echo "Adding ${S3FILES_CLIENT_POLICY_NAME} policy to EFS CSI driver controller role ${controller_role_name}"
aws iam put-role-policy \
    --role-name "${controller_role_name}" \
    --policy-name "${S3FILES_CLIENT_POLICY_NAME}" \
    --policy-document "file://${S3FILES_CLIENT_POLICY_FILE}"


# Add the client policy to the instance roles
# Based on ci-operator/step-registry/aws/verify/iam-profile/aws-verify-iam-profile-commands.sh.
INFRA_ID=$(oc get infrastructure cluster -o jsonpath='{.status.infrastructureName}')
control_plane_profile=$(aws --region "$REGION" ec2 describe-instances --filters "Name=tag:Name,Values=${INFRA_ID}-master*" | jq -r '.Reservations[].Instances[].IamInstanceProfile.Arn' | sort | uniq | awk -F '/' '{print $NF}')
compute_profile=$(aws --region "$REGION" ec2 describe-instances --filters "Name=tag:Name,Values=${INFRA_ID}-worker*" | jq -r '.Reservations[].Instances[].IamInstanceProfile.Arn' | sort | uniq | awk -F '/' '{print $NF}')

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

    echo "Adding ${S3FILES_CLIENT_POLICY_NAME} policy to instance role ${role_name}"
    aws iam put-role-policy \
        --role-name "${role_name}" \
        --policy-name "${S3FILES_CLIENT_POLICY_NAME}" \
        --policy-document "file://${S3FILES_CLIENT_POLICY_FILE}"
done
