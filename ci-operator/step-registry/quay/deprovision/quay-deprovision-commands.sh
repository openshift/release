#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

sleep 8s

# The AWS terraform provider (used by the aws / awssts / S3CloudFront branches)
# has no credential source in the CI test pod: there is no IMDS role, so terraform
# destroy fails with "No valid credential sources found" and the S3 bucket leaks in
# the long-lived QE account. Export the static QE AWS credentials from the mounted
# secret, mirroring quay-deploy-aws-s3 which creates the bucket with them.
# Guarded so the gcp/azure branches are unaffected. Do not echo the key material.
if [[ -f /var/run/quay-qe-aws-secret/access_key ]]; then
    AWS_ACCESS_KEY_ID=$(cat /var/run/quay-qe-aws-secret/access_key)
    AWS_SECRET_ACCESS_KEY=$(cat /var/run/quay-qe-aws-secret/secret_key)
    export AWS_ACCESS_KEY_ID
    export AWS_SECRET_ACCESS_KEY
fi

if [[ "$QUAY_STORAGE_PROVIDER" == 'gcp' ]]; then
    # The deploy step creates the bucket with the gcp-quay-qe cluster profile's
    # service-account key (gce.json) in the cluster's project/region, and keeps it
    # out of the archived terraform. Restore the same credential for terraform
    # destroy from the profile; fall back to the legacy mounted secret if the
    # profile is not present. Do not echo the key material.
    mkdir -p QUAY_GCP && cd QUAY_GCP
    if [[ -r "${CLUSTER_PROFILE_DIR}/gce.json" ]]; then
        cp "${CLUSTER_PROFILE_DIR}/gce.json" auth.json
    else
        cp /var/run/quay-qe-gcp-secret/auth.json .
    fi
    cp ${SHARED_DIR}/terraform.tgz .
    tar -xzvf terraform.tgz && ls

    QUAY_GCP_STORAGE_ID=$(cat ${SHARED_DIR}/QUAY_GCP_STORAGE_ID)
    echo "Start to destroy quay gcp bucket $QUAY_GCP_STORAGE_ID ..."

    export TF_VAR_gcp_storage_bucket="${QUAY_GCP_STORAGE_ID}"
    terraform init
    terraform destroy -auto-approve || true          
fi

if [[ "$QUAY_STORAGE_PROVIDER" == 'azure' ]]; then
    # The deploy step keeps Azure service-principal credentials out of the
    # archived Terraform files. Restore them for terraform destroy from the same
    # source the deploy step used: the azure-quay-qe cluster profile's
    # osServicePrincipal.json (the installer SP that created the storage). Fall
    # back to the legacy mounted secret if the profile is not present. This script
    # does not enable command tracing.
    AZURE_AUTH_LOCATION="${CLUSTER_PROFILE_DIR}/osServicePrincipal.json"
    if [[ -r "${AZURE_AUTH_LOCATION}" ]]; then
        ARM_SUBSCRIPTION_ID=$(jq -r .subscriptionId "${AZURE_AUTH_LOCATION}")
        ARM_TENANT_ID=$(jq -r .tenantId "${AZURE_AUTH_LOCATION}")
        ARM_CLIENT_SECRET=$(jq -r .clientSecret "${AZURE_AUTH_LOCATION}")
        ARM_CLIENT_ID=$(jq -r .clientId "${AZURE_AUTH_LOCATION}")
    else
        ARM_SUBSCRIPTION_ID=$(cat /var/run/quay-qe-azure-secret/subscription_id)
        ARM_TENANT_ID=$(cat /var/run/quay-qe-azure-secret/tenant_id)
        ARM_CLIENT_SECRET=$(cat /var/run/quay-qe-azure-secret/client_secret)
        ARM_CLIENT_ID=$(cat /var/run/quay-qe-azure-secret/client_id)
    fi
    export ARM_SUBSCRIPTION_ID ARM_TENANT_ID ARM_CLIENT_SECRET ARM_CLIENT_ID

    mkdir -p QUAY_AZURE && cd QUAY_AZURE
    cp ${SHARED_DIR}/terraform.tgz .
    tar -xzvf terraform.tgz && ls

    QUAY_AZURE_STORAGE_ID=$(cat ${SHARED_DIR}/QUAY_AZURE_STORAGE_ID)
    echo "Start to destroy quay azure bucket $QUAY_AZURE_STORAGE_ID ..."

    # The storage account lives in the cluster's resource group (created there by
    # the deploy step, which is a terraform data source and is therefore never
    # destroyed here). Point terraform at that same RG so it can resolve and delete
    # the storage account/container. Fall back to the storage ID for older state
    # that used a dedicated RG.
    if [[ -s "${SHARED_DIR}/QUAY_AZURE_RESOURCE_GROUP" ]]; then
        TF_VAR_resource_group=$(cat "${SHARED_DIR}/QUAY_AZURE_RESOURCE_GROUP")
    else
        TF_VAR_resource_group="${QUAY_AZURE_STORAGE_ID}"
    fi
    export TF_VAR_resource_group
    export TF_VAR_storage_account="${QUAY_AZURE_STORAGE_ID}"
    export TF_VAR_storage_container="${QUAY_AZURE_STORAGE_ID}"
    terraform init
    terraform destroy -auto-approve || true
fi


if [[ "$QUAY_STORAGE_PROVIDER" == 'dellecs' ]]; then
    QUAY_DELLECS_ENDPOINT=$(cat "${SHARED_DIR}/QUAY_DELLECS_ENDPOINT" 2>/dev/null \
        || cat /var/run/quay-qe-dellecs-secret/endpoint 2>/dev/null \
        || echo "https://object.ecstestdrive.com/")
    QUAY_DELLECS_REGION=$(cat "${SHARED_DIR}/QUAY_DELLECS_REGION" 2>/dev/null || echo "us-east-1")
    buckets=()
    if [[ -s "${SHARED_DIR}/QUAY_DELLECS_BUCKETS" ]]; then
        mapfile -t buckets < "${SHARED_DIR}/QUAY_DELLECS_BUCKETS"
    fi
    if [[ -s "${SHARED_DIR}/QUAY_DELLECS_BUCKET" ]]; then
        buckets+=("$(cat "${SHARED_DIR}/QUAY_DELLECS_BUCKET")")
    fi
    # Deduplicate. Delete every candidate even if its create-bucket call failed:
    # the server may have created the bucket before returning an error.
    declare -A seen=()
    pending=()
    for bucket in "${buckets[@]}"; do
        [[ -n "${bucket}" && -z "${seen[${bucket}]:-}" ]] || continue
        seen["${bucket}"]=1
        pending+=("${bucket}")
    done

    if [[ ${#pending[@]} -eq 0 ]]; then
        echo "No Dell ECS bucket state in ${SHARED_DIR}; nothing to deprovision."
    else
        # Do not echo the key material; this script runs without `set -x`.
        AWS_ACCESS_KEY_ID="$(cat /var/run/quay-qe-dellecs-secret/accesskey)"
        AWS_SECRET_ACCESS_KEY="$(cat /var/run/quay-qe-dellecs-secret/secretkey)"
        export AWS_ACCESS_KEY_ID
        export AWS_SECRET_ACCESS_KEY
        export AWS_DEFAULT_REGION="${QUAY_DELLECS_REGION}"
        export AWS_EC2_METADATA_DISABLED=true

        for bucket in "${pending[@]}"; do
            echo "Start to destroy quay Dell ECS bucket ${bucket} ..."
            aws --endpoint-url "${QUAY_DELLECS_ENDPOINT}" --region "${QUAY_DELLECS_REGION}" \
                s3 rm "s3://${bucket}" --recursive || true
            aws --endpoint-url "${QUAY_DELLECS_ENDPOINT}" --region "${QUAY_DELLECS_REGION}" \
                s3api delete-bucket --bucket "${bucket}" || true
        done
    fi
fi

if [[ "$QUAY_STORAGE_PROVIDER" == 'aws' ]]; then
    mkdir -p QUAY_AWS && cd QUAY_AWS
    cp ${SHARED_DIR}/terraform.tgz .
    tar -xzvf terraform.tgz && ls

    QUAY_AWS_S3_BUCKET=$(cat ${SHARED_DIR}/QUAY_AWS_S3_BUCKET)
    echo "Start to destroy quay aws bucket $QUAY_AWS_S3_BUCKET ..."

    export TF_VAR_aws_bucket="${QUAY_AWS_S3_BUCKET}"
    terraform init
    terraform destroy -auto-approve || true          
fi

if [[ "$QUAY_STORAGE_PROVIDER" == 'awssts' ]]; then
    mkdir -p QUAY_AWSSTS && cd QUAY_AWSSTS
    cp "${SHARED_DIR}/terraform.tgz" .
    tar -xzvf terraform.tgz && ls

    QUAY_AWS_S3_BUCKET=$(cat "${SHARED_DIR}/QUAY_AWS_STS_S3_BUCKET")
    randomnum=$(cat "${SHARED_DIR}/QUAY_AWS_STS_RANDOM")
    QUAY_AWS_STS_ROLE_NAME="quay_prow_role${randomnum}"
    QUAY_AWS_STS_USER="quay_prow_automation${randomnum}"
    export TF_VAR_aws_bucket="${QUAY_AWS_S3_BUCKET}"
    export TF_VAR_aws_sts_role_name="${QUAY_AWS_STS_ROLE_NAME}"
    export TF_VAR_aws_sts_user_name="${QUAY_AWS_STS_USER}"

    echo "Start to destroy quay aws sts ..."
    terraform init
    terraform destroy -auto-approve || true
fi

if [[ "$QUAY_STORAGE_PROVIDER" == 'ibmcloud' ]]; then
    if [[ ! -s "${SHARED_DIR}/terraform.tgz" || ! -s "${SHARED_DIR}/QUAY_IBMCLOUD_COS_BUCKET" || ! -s "${SHARED_DIR}/QUAY_IBMCLOUD_COS_INSTANCE" ]]; then
        echo "No IBM Cloud COS deploy state found in SHARED_DIR; skipping cleanup." >&2
    else
    # The IBM Cloud Terraform provider authenticates via the IBMCLOUD_API_KEY
    # environment variable. Restore it from the cluster profile (the same key
    # the deploy step used). This script does not enable command tracing.
    IBMCLOUD_API_KEY_FILE="${CLUSTER_PROFILE_DIR}/ibmcloud-api-key"
    if [[ -r "${IBMCLOUD_API_KEY_FILE}" ]]; then
        IBMCLOUD_API_KEY=$(cat "${IBMCLOUD_API_KEY_FILE}")
        export IBMCLOUD_API_KEY
    else
        echo "WARNING: ${IBMCLOUD_API_KEY_FILE} not found; terraform destroy may fail" >&2
        IBMCLOUD_API_KEY=""
    fi

    mkdir -p QUAY_IBMCLOUD_COS && cd QUAY_IBMCLOUD_COS
    cp "${SHARED_DIR}/terraform.tgz" .
    tar -xzvf terraform.tgz && ls

    QUAY_COS_BUCKET=$(cat "${SHARED_DIR}/QUAY_IBMCLOUD_COS_BUCKET")
    COS_INSTANCE_NAME=$(cat "${SHARED_DIR}/QUAY_IBMCLOUD_COS_INSTANCE")
    echo "Start to destroy IBM Cloud COS bucket ${QUAY_COS_BUCKET} ..."

    export TF_VAR_ibmcloud_api_key="${IBMCLOUD_API_KEY}"
    export TF_VAR_cos_bucket_name="${QUAY_COS_BUCKET}"
    export TF_VAR_cos_instance_name="${COS_INSTANCE_NAME}"
    if [[ -s "${SHARED_DIR}/QUAY_IBMCLOUD_COS_REGION" ]]; then
        TF_VAR_cos_region=$(cat "${SHARED_DIR}/QUAY_IBMCLOUD_COS_REGION")
        export TF_VAR_cos_region
    fi
    terraform init
    cos_destroy_rc=1
    for attempt in 1 2 3; do
        echo "terraform destroy attempt ${attempt}/3 ..." >&2
        cos_destroy_rc=0
        terraform destroy -auto-approve || cos_destroy_rc=$?
        [[ "${cos_destroy_rc}" -eq 0 ]] && break
        echo "terraform destroy attempt ${attempt} failed (rc=${cos_destroy_rc})" >&2
        sleep 10
    done
    if [[ "${cos_destroy_rc}" -ne 0 ]]; then
        echo "ERROR: IBM Cloud COS terraform destroy failed after 3 attempts (rc=${cos_destroy_rc}). Resources may be leaked." >&2
        exit "${cos_destroy_rc}"
    fi
    fi
fi

if [[ "$QUAY_STORAGE_PROVIDER" == 'S3CloudFront' ]]; then
    mkdir -p QUAY_S3CloundFront && cd QUAY_S3CloundFront
    cp "${SHARED_DIR}/terraform.s3cf.tgz" .
    tar -xzvf terraform.s3cf.tgz && ls

    QUAY_AWS_S3_CF_BUCKET=$(cat "${SHARED_DIR}/QUAY_AWS_S3_CF_BUCKET")
    randomnum=$(cat "${SHARED_DIR}/QUAY_AWS_CF_RANDOM")
    export TF_VAR_aws_bucket="${QUAY_AWS_S3_CF_BUCKET}"
    export TF_VAR_quay_s3_origin_id="quay_origin_id${randomnum}"

    echo "Start to destroy quay aws s3 cloudfront ..."
    terraform init
    terraform destroy -auto-approve || true
fi
