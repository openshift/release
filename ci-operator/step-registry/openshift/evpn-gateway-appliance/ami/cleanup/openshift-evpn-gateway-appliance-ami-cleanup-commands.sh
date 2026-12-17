#!/bin/bash
set -euo pipefail
export AWS_SHARED_CREDENTIALS_FILE="${CLUSTER_PROFILE_DIR}/.awscred" AWS_DEFAULT_REGION="${REGION}"
stack="${NAMESPACE:?}-ega-ami"
filter="Name=tag:ega-ci-run,Values=$stack"

if ! resources=$(aws cloudformation describe-stack-resources --stack-name "$stack" 2>&1); then
  [[ "$resources" == *"does not exist"* ]] && exit 0
  echo "$resources" >&2
  exit 1
fi

cleanup_stack() {
  local rc=$? bucket
  bucket=$(jq -r '.StackResources[] | select(.LogicalResourceId=="Staging" and .ResourceStatus!="DELETE_COMPLETE") | .PhysicalResourceId // empty' <<< "$resources")
  if [[ -n "$bucket" ]] && ! aws s3api delete-object --bucket "$bucket" --key baseline.vmdk; then
    echo "S3 deletion failed for s3://$bucket/baseline.vmdk; inspect stack $stack in $REGION." >&2
    rc=1
  fi
  aws cloudformation delete-stack --stack-name "$stack" && aws cloudformation wait stack-delete-complete --stack-name "$stack" || rc=1
  exit "$rc"
}
trap cleanup_stack EXIT

instances=$(aws ec2 describe-instances --filters "$filter" Name=instance-state-name,Values=pending,running,stopping,stopped,shutting-down \
  --query 'Reservations[].Instances[].InstanceId' --output json | jq -r 'join(" ")')
if [[ -n "$instances" ]]; then
  read -r -a ids <<< "$instances"
  aws ec2 terminate-instances --instance-ids "${ids[@]}"
  aws ec2 wait instance-terminated --instance-ids "${ids[@]}"
fi
images=$(aws ec2 describe-images --owners self --filters "$filter" --query 'Images[].ImageId' --output text)
for image in $images; do aws ec2 deregister-image --image-id "$image"; done

tasks=$(aws ec2 describe-import-snapshot-tasks --output json | jq -r --arg stack "$stack" \
  '.ImportSnapshotTasks[] | select(.Description == $stack) | .ImportTaskId')
for task in $tasks; do
  for _ in $(seq 1 60); do
    detail=$(aws ec2 describe-import-snapshot-tasks --import-task-ids "$task" --query 'ImportSnapshotTasks[0].SnapshotTaskDetail')
    state=$(jq -er .Status <<< "$detail")
    case "$state" in
      active|pending) aws ec2 cancel-import-task --import-task-id "$task" || true ;;
      deleting) ;;
      deleted|completed) break ;;
      *) echo "$detail" >&2; exit 1 ;;
    esac
    sleep 10
  done
  [[ "$state" == deleted || "$state" == completed ]]
  if [[ "$state" == completed ]]; then
    snapshot=$(jq -er .SnapshotId <<< "$detail")
    owned=$(aws ec2 describe-snapshots --owner-ids self --filters "Name=snapshot-id,Values=$snapshot" --query 'Snapshots[].SnapshotId' --output text)
    if [[ -n "$owned" ]]; then
      for _ in $(seq 1 30); do
        if aws ec2 delete-snapshot --snapshot-id "$snapshot"; then owned=""; break; fi
        sleep 10
      done
      [[ -z "$owned" ]]
    fi
  fi
done
