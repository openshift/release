#!/bin/bash

trap 'CHILDREN=$(jobs -p); if test -n "${CHILDREN}"; then kill ${CHILDREN} && wait; fi' TERM

REGION=${REGION:-$LEASED_RESOURCE}

# Special setting for C2S/SC2S
if [[ "${CLUSTER_TYPE:-}" =~ ^aws-s?c2s$ ]]; then
  source_region=$(jq -r ".\"${REGION}\".source_region" "${CLUSTER_PROFILE_DIR}/shift_project_setting.json")
  REGION=$source_region
fi


function delete_enis()
{
    local filter_key=$1 filter_value=$2
    local eni_ids
    eni_ids=$(aws --region "$REGION" ec2 describe-network-interfaces \
        --filters "Name=${filter_key},Values=${filter_value}" \
        --query "NetworkInterfaces[].NetworkInterfaceId" --output text 2>/dev/null)
    for eni_id in ${eni_ids}; do
        echo "  Deleting ENI ${eni_id} ..."
        local att_id
        att_id=$(aws --region "$REGION" ec2 describe-network-interfaces \
            --network-interface-ids "${eni_id}" \
            --query "NetworkInterfaces[0].Attachment.AttachmentId" --output text 2>/dev/null)
        if [[ -n "${att_id}" && "${att_id}" != "None" ]]; then
            aws --region "$REGION" ec2 detach-network-interface --attachment-id "${att_id}" --force 2>/dev/null || true
            sleep 5
        fi
        aws --region "$REGION" ec2 delete-network-interface --network-interface-id "${eni_id}" 2>/dev/null || true
    done
}

function cleanup_vpc()
{
    local vpc_id=$1
    echo "Cleaning up VPC ${vpc_id} dependencies ..."

    local nat_ids
    nat_ids=$(aws --region "$REGION" ec2 describe-nat-gateways \
        --filter "Name=vpc-id,Values=${vpc_id}" \
        --query "NatGateways[?State!='deleted'].NatGatewayId" --output text 2>/dev/null)
    for nat_id in ${nat_ids}; do
        echo "  Deleting NAT gateway ${nat_id} ..."
        aws --region "$REGION" ec2 delete-nat-gateway --nat-gateway-id "${nat_id}" 2>/dev/null || true
        aws --region "$REGION" ec2 wait nat-gateway-deleted --nat-gateway-ids "${nat_id}" 2>/dev/null || true
    done

    local rt_ids
    rt_ids=$(aws --region "$REGION" ec2 describe-route-tables \
        --filters "Name=vpc-id,Values=${vpc_id}" \
        --query "RouteTables[?Associations[?Main!=\`true\`] || !Associations].RouteTableId" --output text 2>/dev/null)
    for rt_id in ${rt_ids}; do
        local rt_assocs
        rt_assocs=$(aws --region "$REGION" ec2 describe-route-tables \
            --route-table-ids "${rt_id}" \
            --query "RouteTables[0].Associations[?Main==\`false\`].RouteTableAssociationId" --output text 2>/dev/null)
        for assoc in ${rt_assocs}; do
            aws --region "$REGION" ec2 disassociate-route-table --association-id "${assoc}" 2>/dev/null || true
        done
        aws --region "$REGION" ec2 delete-route-table --route-table-id "${rt_id}" 2>/dev/null || true
    done

    delete_enis "vpc-id" "${vpc_id}"

    local sg_ids
    sg_ids=$(aws --region "$REGION" ec2 describe-security-groups \
        --filters "Name=vpc-id,Values=${vpc_id}" \
        --query "SecurityGroups[?GroupName!='default'].GroupId" --output text 2>/dev/null)
    for sg_id in ${sg_ids}; do
        echo "  Deleting security group ${sg_id} ..."
        aws --region "$REGION" ec2 delete-security-group --group-id "${sg_id}" 2>/dev/null || true
    done

    local subnet_ids
    subnet_ids=$(aws --region "$REGION" ec2 describe-subnets \
        --filters "Name=vpc-id,Values=${vpc_id}" \
        --query "Subnets[].SubnetId" --output text 2>/dev/null)
    for sid in ${subnet_ids}; do
        echo "  Deleting subnet ${sid} ..."
        aws --region "$REGION" ec2 delete-subnet --subnet-id "${sid}" 2>/dev/null || true
    done

    local igw_ids
    igw_ids=$(aws --region "$REGION" ec2 describe-internet-gateways \
        --filters "Name=attachment.vpc-id,Values=${vpc_id}" \
        --query "InternetGateways[].InternetGatewayId" --output text 2>/dev/null)
    for igw_id in ${igw_ids}; do
        echo "  Detaching and deleting IGW ${igw_id} ..."
        aws --region "$REGION" ec2 detach-internet-gateway --internet-gateway-id "${igw_id}" --vpc-id "${vpc_id}" 2>/dev/null || true
        aws --region "$REGION" ec2 delete-internet-gateway --internet-gateway-id "${igw_id}" 2>/dev/null || true
    done

    aws --region "$REGION" ec2 delete-vpc --vpc-id "${vpc_id}" 2>/dev/null || true
}

function cleanup_failed_stack()
{
    local stack_name=$1

    local vpc_ids
    vpc_ids=$(aws --region "$REGION" cloudformation describe-stack-resources \
        --stack-name "${stack_name}" \
        --query "StackResources[?ResourceType=='AWS::EC2::VPC'].PhysicalResourceId" \
        --output text 2>/dev/null)

    for vpc_id in ${vpc_ids}; do
        cleanup_vpc "${vpc_id}"
    done
}

function check_stack_deleted()
{
    local stack_name=$1
    local stack_status
    if stack_status=$(aws --region "$REGION" cloudformation describe-stacks \
        --stack-name "${stack_name}" \
        --query 'Stacks[0].StackStatus' --output text 2>&1); then
        [[ "${stack_status}" == "DELETE_COMPLETE" ]]
        return
    fi

    if [[ "${stack_status}" == *"does not exist"* ]]; then
        return 0
    fi

    echo "ERROR: Unable to determine whether stack ${stack_name} was deleted" >&2
    return 1
}

function has_retainable_apps_dns_failure()
{
    local stack_name=$1
    local resource_status_reason

    [[ "${stack_name}" == *-apps-dns ]] || return 1

    if ! resource_status_reason=$(aws --region "${REGION}" cloudformation list-stack-resources \
        --stack-name "${stack_name}" \
        --query "StackResourceSummaries[?ResourceStatus=='DELETE_FAILED' && LogicalResourceId=='InternalAppsRecord' && ResourceType=='AWS::Route53::RecordSet'].ResourceStatusReason | [0]" \
        --output text 2>/dev/null); then
        echo "ERROR: Unable to inspect failed resources for apps DNS stack ${stack_name}" >&2
        return 1
    fi

    [[ "${resource_status_reason}" == *"No hosted zone found with ID"* && \
       "${resource_status_reason}" == *"Route53"* && \
       "${resource_status_reason}" == *"Status Code: 404"* ]]
}

# Job artifacts are public and a CloudFormation ResourceStatusReason is arbitrary
# text: it can embed hostnames, S3 bucket names, IAM role names and paths, resource
# IDs, ARNs, request IDs and whole API responses. The diagnostics below therefore
# never emit that text. Every value they print comes from a closed allowlist: a
# fixed classification literal, a three digit HTTP status code, or a field value
# that matches a strict shape. Anything unrecognized becomes a fixed placeholder,
# so an unmatched reason fails closed instead of leaking.
#
# At most DELETE_FAILED_RESOURCE_LIMIT resources are reported, and any field longer
# than DELETE_FAILED_FIELD_MAX_CHARS is replaced by the placeholder rather than
# truncated, so the report stays bounded without emitting a partial value.
DELETE_FAILED_RESOURCE_LIMIT=5
DELETE_FAILED_FIELD_MAX_CHARS=400
DELETE_FAILED_FIELD_OMITTED="omitted"
DELETE_FAILED_REASON_OMITTED="details-omitted"

# Map an arbitrary status reason onto one literal from a closed set. Matching runs
# against a lowercased copy of the reason, and the only thing this function can ever
# write is one of the literals spelled out below, so no part of the input can reach
# the job log through it. A reason that matches nothing yields the fixed placeholder
# rather than any of its own text.
#
# This is deliberately an allowlist and not a denylist. A denylist over free-form AWS
# error text cannot be complete: bucket names, IAM role and user names, KMS aliases and
# tag-derived strings are bare words with no shape that distinguishes them from English
# prose, so no pattern can separate them from the text that is safe to print.
#
# The first matching branch wins. Branch order is therefore load-bearing where a
# reason can satisfy two branches: an authorization failure is reported as
# access-denied rather than resource-not-found, and a "not empty" bucket as
# resource-not-empty rather than resource-in-use.
#
# A reason that matches nothing reports DELETE_FAILED_REASON_OMITTED. That is still
# actionable because it is paired with the resource type and the HTTP status code,
# which together identify the failing API call; an engineer who needs the reason
# text itself must read it from the AWS console or CLI against the stack, which is
# the same place this step read it from.
function classify_delete_failure()
{
    local reason=$1
    local lower
    lower=$(printf '%s' "${reason}" | tr '[:upper:]' '[:lower:]')

    case "${lower}" in
        *"has dependencies and cannot be deleted"*|*dependencyviolation*|*"has dependent objects"*)
            printf 'dependency-violation' ;;
        *"is not empty"*|*notempty*|*"must be empty"*|*"contains objects"*)
            printf 'resource-not-empty' ;;
        *"is not authorized"*|*accessdenied*|*unauthorizedoperation*|*"explicit deny"*|*"no permission"*)
            printf 'access-denied' ;;
        *"no hosted zone found"*|*"does not exist"*|*notfound*|*"cannot be found"*)
            printf 'resource-not-found' ;;
        *"is in use"*|*inuse*|*"currently in use"*|*"is being used"*)
            printf 'resource-in-use' ;;
        *deleteconflict*|*"must detach"*|*"must be detached"*|*"delete conflict"*)
            printf 'delete-conflict' ;;
        *throttl*|*"rate exceeded"*|*"too many requests"*)
            printf 'throttling' ;;
        *"timed out"*|*timeout*|*"exceeded the maximum"*)
            printf 'timeout' ;;
        *validationerror*|*invalidparameter*|*"invalid parameter"*|*"is invalid"*)
            printf 'invalid-request' ;;
        *"internal error"*|*internalfailure*|*"service unavailable"*)
            printf 'internal-error' ;;
        *)
            printf '%s' "${DELETE_FAILED_REASON_OMITTED}" ;;
    esac
}

# Extract the HTTP status code AWS appends to most service errors. The only values
# this can write are exactly three digits or the literal "none", so it cannot carry
# any text out of the reason. The trailing ([^0-9]|$) stops a longer digit run, such
# as an account number, from having its first three digits reported as a code.
function delete_failure_status_code()
{
    local reason=$1

    if [[ "${reason}" =~ [Ss]tatus[[:space:]][Cc]ode:[[:space:]]*([0-9][0-9][0-9])([^0-9]|$) ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
        return 0
    fi
    printf 'none'
}

# Emit a field only when it matches the shape its caller allows and stays within
# the length bound; otherwise emit the fixed placeholder. The patterns passed in
# below admit no whitespace, no control bytes and no punctuation beyond the "::" in
# a resource type, so a value carrying reason text or an identifier cannot satisfy
# one and is replaced wholesale. The anchors are string anchors, not line anchors,
# so an embedded newline cannot match either.
#
# This runs on every field rather than the reason alone, as defence in depth: it
# keeps a malformed row from reporting anything dynamic even if the row splitting
# above were ever wrong.
function safe_field()
{
    local value=$1 pattern=$2

    if [[ ${#value} -le ${DELETE_FAILED_FIELD_MAX_CHARS} && "${value}" =~ ${pattern} ]]; then
        printf '%s' "${value}"
        return 0
    fi
    printf '%s' "${DELETE_FAILED_FIELD_OMITTED}"
}

# Report which resources blocked a stack deletion, after every cleanup attempt has
# failed. This is read-only and best-effort: it uses the credentials the step
# already has, never mutates anything, and always returns success so cleanup,
# retries and the step exit status stay exactly as they were without diagnostics.
#
# The reason is still requested because it is the classifier's input, but it is
# never printed. The projection stays narrow so physical resource IDs, properties
# and tags are not even retrieved.
function report_delete_failed_resources()
{
    local stack_name=$1
    local raw rows total logical type status reason

    if ! raw=$(aws --region "$REGION" cloudformation list-stack-resources \
        --stack-name "${stack_name}" \
        --query "StackResourceSummaries[?ResourceStatus=='DELETE_FAILED'].[LogicalResourceId,ResourceType,ResourceStatus,ResourceStatusReason]" \
        --output json 2>/dev/null); then
        echo "DELETE_FAILED diagnostics unavailable for stack ${stack_name}: resource query failed"
        return 0
    fi

    # Take the record boundaries from the API rather than from parsing text. A
    # status reason is free text and may contain tabs and newlines; with --output
    # text those are indistinguishable from the delimiters, so a reason could forge
    # an extra record and place its own content in the leading columns. Asking for
    # JSON and letting jq emit the rows removes the ambiguity: @tsv escapes any
    # tab, newline, carriage return or backslash inside a field, so each resource
    # is exactly one line and every delimiter is a real one.
    #
    # Empty fields become "-" because IFS=$'\t' read treats tab as IFS whitespace
    # and would otherwise collapse adjacent tabs and shift every later column left.
    # "-" matches none of the field patterns below, so it is reported as omitted.
    if ! rows=$(printf '%s' "${raw}" \
        | jq -r '.[] | map(. // "" | if . == "" then "-" else . end) | @tsv' 2>/dev/null); then
        echo "DELETE_FAILED diagnostics unavailable for stack ${stack_name}: resource query unreadable"
        return 0
    fi

    if [[ -z "${rows}" ]]; then
        echo "No DELETE_FAILED resources reported for stack ${stack_name}"
        return 0
    fi

    total=$(printf '%s\n' "${rows}" | wc -l)
    echo "DELETE_FAILED resources for stack ${stack_name}: ${total}"
    while IFS=$'\t' read -r logical type status reason; do
        echo "  logicalResourceId=$(safe_field "${logical}" '^[A-Za-z0-9]+$')" \
             "resourceType=$(safe_field "${type}" '^(AWS|Custom)::[A-Za-z0-9]+(::[A-Za-z0-9]+)?$')" \
             "resourceStatus=$(safe_field "${status}" '^[A-Z][A-Z_]*$')" \
             "reasonClass=$(classify_delete_failure "${reason}")" \
             "httpStatusCode=$(delete_failure_status_code "${reason}")"
    done <<< "$(printf '%s\n' "${rows}" | head -n "${DELETE_FAILED_RESOURCE_LIMIT}")"

    if (( total > DELETE_FAILED_RESOURCE_LIMIT )); then
        echo "  ... $(( total - DELETE_FAILED_RESOURCE_LIMIT )) more DELETE_FAILED resource(s) omitted"
    fi
    return 0
}

function delete_stacks()
{
    local stack_list=$1
    local rc=0
    for stack_name in $(tac "${stack_list}"); do
        echo "Deleting stack ${stack_name} ..."
        aws --region "$REGION" cloudformation delete-stack --stack-name "${stack_name}" &
        wait "$!"
        aws --region "$REGION" cloudformation wait stack-delete-complete --stack-name "${stack_name}" &
        wait "$!"

        if check_stack_deleted "${stack_name}"; then
            echo "Stack ${stack_name} deleted successfully"
            continue
        fi

        local attempt
        for attempt in 1 2; do
            if has_retainable_apps_dns_failure "${stack_name}"; then
                echo "Stack ${stack_name} deletion failed because its Route53 hosted zone is absent; retaining InternalAppsRecord (attempt ${attempt}/2) ..."
                # DeleteStack accepts retained logical resource IDs only for stacks in DELETE_FAILED.
                aws --region "$REGION" cloudformation delete-stack --stack-name "${stack_name}" --retain-resources "InternalAppsRecord" &
            else
                echo "Stack ${stack_name} deletion failed, cleaning up VPC resources (attempt ${attempt}/2) ..."
                cleanup_failed_stack "${stack_name}"

                echo "Retrying stack deletion for ${stack_name} ..."
                aws --region "$REGION" cloudformation delete-stack --stack-name "${stack_name}" &
            fi
            wait "$!"
            aws --region "$REGION" cloudformation wait stack-delete-complete --stack-name "${stack_name}" &
            wait "$!"

            if check_stack_deleted "${stack_name}"; then
                echo "Stack ${stack_name} deleted successfully on retry"
                break
            fi
        done

        if ! check_stack_deleted "${stack_name}"; then
            echo "ERROR: Failed to delete stack ${stack_name} after 2 cleanup attempts"
            report_delete_failed_resources "${stack_name}"
            rc=1
        fi
    done
    return $rc
}

echo "Deleting AWS CloudFormation stacks"

stack_list="${SHARED_DIR}/to_be_removed_cf_stack_list"
if [ -e "${stack_list}" ]; then
    echo "Deleting stacks:"
    cat "${stack_list}"
    export AWS_SHARED_CREDENTIALS_FILE="${CLUSTER_PROFILE_DIR}/.awscred"
    delete_stacks "${stack_list}" || rc=1
fi

stack_list="${SHARED_DIR}/to_be_removed_cf_stack_list_shared_account"
if [ -e "${stack_list}" ]; then
    echo "Deleting stacks in shared account:"
    cat "${stack_list}"
    export AWS_SHARED_CREDENTIALS_FILE="${CLUSTER_PROFILE_DIR}/.awscred_shared_account"
    delete_stacks "${stack_list}" || rc=1
fi

exit ${rc:-0}
