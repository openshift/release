#!/usr/bin/env bash

set -o nounset
set -o errexit
set -o pipefail

# A bounded, sanitized record of what this step observed locally. Without it an
# artifact directory holding no Hive logs cannot be told apart from a download
# that failed, and an empty operator-shas.txt cannot be told apart from one the
# step never got to write. It only ever holds the fixed outcome vocabulary below
# plus a local file count: never command output, cluster identifiers or
# credentials.
OUTCOME_FILE="${ARTIFACT_DIR}/gather-extra-outcome.txt"

# Append one "key=value" observation. Recording an observation must never change
# what the step itself does, so a failure to write is ignored rather than
# aborting the step or masking the status of the command being described. The
# copy below lands in the same directory, so the first record replaces the file
# rather than appending: an object of this name in the bucket must not end up
# mixed into the record, the way operator-shas.txt is also written from scratch.
outcome_started=false
record_outcome() {
	if [[ "${outcome_started}" == false ]]; then
		outcome_started=true
		printf '%s\n' "$1" >"${OUTCOME_FILE}" || true
		return 0
	fi
	printf '%s\n' "$1" >>"${OUTCOME_FILE}" || true
}

# Number of regular files currently under ARTIFACT_DIR. This is a local
# observation of what landed on disk; it makes no additional cloud calls and
# says nothing about what the source bucket holds. An entry find cannot read
# must not turn a real count into a failure, and the function always succeeds
# so that observing the directory cannot end the step.
count_artifact_files() {
	local count
	count=$({ find "${ARTIFACT_DIR}" -type f 2>/dev/null || true; } | wc -l)
	printf '%s\n' "$((count))"
}

export AWS_SHARED_CREDENTIALS_FILE="${CLUSTER_PROFILE_DIR}/.awscred"
AWS_ACCOUNT_ID=$(cat /var/run/hcm-job-logs-s3-bucket-storage/account_id)
HIVE_LOGS_BUCKET=$(cat /var/run/hcm-job-logs-s3-bucket-storage/bucket)
CLUSTER_NAME=$(cat "${SHARED_DIR}/cluster-name")
CLUSTER_ID=$(cat "${SHARED_DIR}/cluster-id")
ROLE_ARN=arn:aws:iam::${AWS_ACCOUNT_ID}:role/ocp-trt-nightly-hive-logs-read-only
ROLE_SESSION_NAME=OSDGatherExtraInstallLogs

# shellcheck disable=SC2183,SC2046
export $(printf "AWS_ACCESS_KEY_ID=%s AWS_SECRET_ACCESS_KEY=%s AWS_SESSION_TOKEN=%s" \
	$(aws sts assume-role \
		--role-arn "${ROLE_ARN}" \
		--role-session-name "${ROLE_SESSION_NAME}" \
		--query "Credentials.[AccessKeyId,SecretAccessKey,SessionToken]" \
		--output text))

files_before_hive_copy=$(count_artifact_files)

# copy from hive install bucket into artifacts dir
hive_copy_status=0
aws s3 cp --recursive \
	s3://"${HIVE_LOGS_BUCKET}"/"${CLUSTER_NAME}"-uhc-staging-"${CLUSTER_ID}" \
	"${ARTIFACT_DIR}"/ || hive_copy_status=$?

hive_files=$(($(count_artifact_files) - files_before_hive_copy))
if [[ "${hive_files}" -lt 0 ]]; then
	hive_files=0
fi

# A failed copy is reported as such even when it left files behind, because
# those files are a partial download rather than a complete collection.
if [[ "${hive_copy_status}" -ne 0 ]]; then
	record_outcome "hive-logs=download-failed"
elif [[ "${hive_files}" -eq 0 ]]; then
	record_outcome "hive-logs=downloaded-no-files"
else
	record_outcome "hive-logs=collected"
fi
record_outcome "hive-log-files=${hive_files}"

# The copy failing used to end the step here with nothing explaining why the
# operator list is missing, so say so before exiting with the original status.
if [[ "${hive_copy_status}" -ne 0 ]]; then
	record_outcome "operator-csv=not-reached"
	exit "${hive_copy_status}"
fi

# save csv list of operator images
csv_status=0
oc get csv -A -o json | jq -r '
	.items[] |
	select(.spec.install.spec.deployments != null) |
	"\(.metadata.name): " + (
		.spec.install.spec.deployments[] |
		.spec.template.spec.containers[] |
		.name
	)' | sort | uniq > "${ARTIFACT_DIR}"/operator-shas.txt || csv_status=$?

if [[ "${csv_status}" -ne 0 ]]; then
	record_outcome "operator-csv=failed"
elif [[ -s "${ARTIFACT_DIR}"/operator-shas.txt ]]; then
	record_outcome "operator-csv=success"
else
	record_outcome "operator-csv=empty"
fi

exit "${csv_status}"
