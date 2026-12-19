#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# Version comparison functions using sort -V
function version_lt() {
  # Returns 0 (true) if $1 < $2
  [[ "$1" == "$2" ]] && return 1
  [[ "$(printf '%s\n' "$1" "$2" | sort -V | head -n1)" == "$1" ]]
}

function version_ge() {
  # Returns 0 (true) if $1 >= $2
  [[ "$1" == "$2" ]] && return 0
  [[ "$(printf '%s\n' "$2" "$1" | sort -V | head -n1)" == "$2" ]]
}

# save the exit code for junit xml file generated in step gather-must-gather
# pre configuration steps before running installation, exit code 100 if failed,
# save to install-pre-config-status.txt
# post check steps after cluster installation, exit code 101 if failed,
# save to install-post-check-status.txt
EXIT_CODE=100
trap 'if [[ "$?" == 0 ]]; then EXIT_CODE=0; fi; echo "${EXIT_CODE}" > "${SHARED_DIR}/install-pre-config-status.txt"; CHILDREN=$(jobs -p); if test -n "${CHILDREN}"; then kill ${CHILDREN} && wait; fi; rm -rf /tmp/aws_cred_output /tmp/pull-secret /tmp/min_perms/ /tmp/jsoner.py /tmp/awscli-bootstrap' EXIT TERM INT

JSONER_PY="/tmp/jsoner.py"
GET_ACTIONS_PY="/tmp/get_actions.py"
CONFIG=${SHARED_DIR}/install-config.yaml

function create_jsoner_py()
{
	if [[ ! -f ${JSONER_PY} ]]; then
		cat <<EOF >"${JSONER_PY}"
import json
import sys

data = sys.stdin.read().splitlines()
out = {
	"Version": "2012-10-17",
	"Statement": [{
		"Effect": "Allow",
		"Resource": "*",
		"Action": data,
	}]
}
print(json.dumps(out, indent=2))
EOF
	fi
}

function create_get_actions_py()
{
	if [[ ! -f ${GET_ACTIONS_PY} ]]; then
		cat <<EOF >"${GET_ACTIONS_PY}"
import json
import sys
p = []
with open(sys.argv[1], 'r') as f:
    data = json.load(f)
    for s in data['Statement']:
        for a in s['Action']:
            if a not in p:
                p.append(a)
p.sort()
print('\n'.join(p))
EOF
	fi
}

# Extra IAM actions requested through AWS_INSTALL_MINIMAL_PERMISSIONS_EXTRA_ACTIONS,
# validated and de-duplicated by parse_extra_installer_actions.
EXTRA_INSTALLER_ACTIONS=()

# Parse AWS_INSTALL_MINIMAL_PERMISSIONS_EXTRA_ACTIONS (a whitespace- and/or
# comma-separated list) into EXTRA_INSTALLER_ACTIONS. Every entry must be an
# explicit IAM action in service:Action form, e.g. ec2:CreatePlacementGroup.
# Wildcards are rejected so the installer user stays least-privilege.
function parse_extra_installer_actions()
{
	local action i prefix
	local action_re='^[a-z0-9]+(-[a-z0-9]+)*:[A-Za-z0-9]+$'
	local -a entries=() invalid=()

	EXTRA_INSTALLER_ACTIONS=()
	mapfile -t entries < <(printf '%s' "${AWS_INSTALL_MINIMAL_PERMISSIONS_EXTRA_ACTIONS:-}" | tr ',[:space:]' '\n' | sed '/^$/d')
	for i in "${!entries[@]}"; do
		action="${entries[i]}"
		# IAM service prefixes are case-insensitive: normalize them to lowercase
		# (EC2:CreatePlacementGroup becomes ec2:CreatePlacementGroup) so they
		# validate and de-duplicate like their lowercase form.
		if [[ "${action}" == *:* ]]; then
			prefix="${action%%:*}"
			entries[i]="${prefix,,}:${action#*:}"
		fi
		if [[ ! "${entries[i]}" =~ ${action_re} ]]; then
			invalid+=("${action}")
		fi
	done
	if [[ ${#invalid[@]} -gt 0 ]]; then
		echo "ERROR: AWS_INSTALL_MINIMAL_PERMISSIONS_EXTRA_ACTIONS contains invalid IAM action(s):$(printf " '%s'" "${invalid[@]}")"
		echo "ERROR: Each entry must be an explicit IAM action in service:Action form (for example ec2:CreatePlacementGroup); wildcards are not allowed."
		return 1
	fi
	if [[ ${#entries[@]} -gt 0 ]]; then
		mapfile -t EXTRA_INSTALLER_ACTIONS < <(printf '%s\n' "${entries[@]}" | sort -u)
	fi
}

# Append EXTRA_INSTALLER_ACTIONS to the installer action list file $1 and log
# which actions were added and which the generated policy already grants.
function append_extra_installer_actions()
{
	local list_file="$1"
	local action
	local -a added=() present=()

	if [[ ${#EXTRA_INSTALLER_ACTIONS[@]} -eq 0 ]]; then
		return 0
	fi
	for action in "${EXTRA_INSTALLER_ACTIONS[@]}"; do
		# IAM action names are case-insensitive.
		if grep -qixF -e "${action}" "${list_file}"; then
			present+=("${action}")
		else
			added+=("${action}")
			echo "${action}" >>"${list_file}"
		fi
	done
	echo "Added ${#added[@]} extra IAM action(s) from AWS_INSTALL_MINIMAL_PERMISSIONS_EXTRA_ACTIONS to the installer policy: ${added[*]:-none}"
	if [[ ${#present[@]} -gt 0 ]]; then
		echo "Already granted by the generated installer policy, not added again: ${present[*]}"
	fi
}

if [ "${FIPS_ENABLED:-false}" = "true" ]; then
    export OPENSHIFT_INSTALL_SKIP_HOSTCRYPT_VALIDATION=true
fi


if [[ "${AWS_INSTALL_USE_MINIMAL_PERMISSIONS}" == "yes" ]]; then

	# Validate the requested extra actions before doing any expensive work.
	parse_extra_installer_actions

	# Prefer ci-operator STS credentials when present. Setting both
	# AWS_SHARED_CREDENTIALS_FILE (.awscred) and AWS_CONFIG_FILE (STS role
	# chain) makes openshift-install fail to resolve credentials (interactive
	# "AWS Access Key ID" prompt / EC2 client EOF). See DPTP-4756 / #80755.
	#
	# openshift-install create permissions-policy also does not consume the
	# multi-hop STS shared config alone (DPTP-5558). Materialize session
	# credentials via the AWS CLI immediately before invoking the installer.
	STS_CONFIG="/var/run/secrets/aws/config/config"
	USE_STS_CREDENTIALS=false
	if [[ -f "${STS_CONFIG}" ]]; then
		export AWS_CONFIG_FILE="${STS_CONFIG}"
		export AWS_SDK_LOAD_CONFIG=1
		unset AWS_SHARED_CREDENTIALS_FILE AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN || true
		USE_STS_CREDENTIALS=true
		echo "Using STS credentials from ${AWS_CONFIG_FILE}"
		if [[ -z "${AWS_DEFAULT_REGION:-}" && -z "${AWS_REGION:-}" ]]; then
			export AWS_DEFAULT_REGION="${LEASED_RESOURCE:-us-east-1}"
		fi
	else
		export AWS_SHARED_CREDENTIALS_FILE="${CLUSTER_PROFILE_DIR}/.awscred"
		unset AWS_CONFIG_FILE || true
		echo "Using static credentials from ${AWS_SHARED_CREDENTIALS_FILE}"
	fi

	RELEASE_IMAGE_INSTALL="${RELEASE_IMAGE_INITIAL:-}"
	if [[ -z "${RELEASE_IMAGE_INSTALL}" ]]; then
		# If there is no initial release, we will be installing latest.
		RELEASE_IMAGE_INSTALL="${RELEASE_IMAGE_LATEST:-}"
	fi
	cp ${CLUSTER_PROFILE_DIR}/pull-secret /tmp/pull-secret
	oc registry login --to /tmp/pull-secret
	ocp_version=$(oc adm release info --registry-config /tmp/pull-secret ${RELEASE_IMAGE_INSTALL} -ojsonpath='{.metadata.version}' | cut -d. -f 1,2)
	rm /tmp/pull-secret

	# Do NOT change USER_POLICY_FILENAME
	#   It's the same as the output of openshift-install create permissions-policy 
	# 
	USER_POLICY_FILENAME="aws-permissions-policy-creds.json"
	USER_POLICY_FILE="${SHARED_DIR}/${USER_POLICY_FILENAME}"
	PERMISION_LIST="${ARTIFACT_DIR}/permision_list.txt"

	if version_lt "${ocp_version}" "4.18"; then
		# There is no installer support for generating permissions prior to 4.18, so we generate one ourselves

		cat <<EOF >"${PERMISION_LIST}"
autoscaling:DescribeAutoScalingGroups
ec2:AllocateAddress
ec2:AssociateAddress
ec2:AssociateDhcpOptions
ec2:AssociateRouteTable
ec2:AttachInternetGateway
ec2:AttachNetworkInterface
ec2:AuthorizeSecurityGroupEgress
ec2:AuthorizeSecurityGroupIngress
ec2:CopyImage
ec2:CreateDhcpOptions
ec2:CreateInternetGateway
ec2:CreateNatGateway
ec2:CreateNetworkInterface
ec2:CreateRoute
ec2:CreateRouteTable
ec2:CreateSecurityGroup
ec2:CreateSnapshot
ec2:CreateSubnet
ec2:CreateSnapshot
ec2:CreateTags
ec2:CreateVolume
ec2:CreateVpc
ec2:CreateVpcEndpoint
ec2:DeleteDhcpOptions
ec2:DeleteInternetGateway
ec2:DeleteNatGateway
ec2:DeleteNetworkInterface
ec2:DeleteRoute
ec2:DeleteRouteTable
ec2:DeleteSecurityGroup
ec2:DeleteSnapshot
ec2:DeleteSubnet
ec2:DeleteTags
ec2:DeleteVolume
ec2:DeleteVpc
ec2:DeleteVpcEndpoints
ec2:DeregisterImage
ec2:DescribeAccountAttributes
ec2:DescribeAddresses
ec2:DescribeAvailabilityZones
ec2:DescribeDhcpOptions
ec2:DescribeImages
ec2:DescribeInstanceAttribute
ec2:DescribeInstanceCreditSpecifications
ec2:DescribeInstances
ec2:DescribeInstanceTypeOfferings
ec2:DescribeInstanceTypes
ec2:DescribeInternetGateways
ec2:DescribeKeyPairs
ec2:DescribeNatGateways
ec2:DescribeNetworkAcls
ec2:DescribeNetworkInterfaces
ec2:DescribePrefixLists
ec2:DescribeRegions
ec2:DescribeRouteTables
ec2:DescribeSecurityGroups
ec2:DescribeSnapshots
ec2:DescribeSubnets
ec2:DescribeTags
ec2:DescribeVolumes
ec2:DescribeVpcAttribute
ec2:DescribeVpcClassicLink
ec2:DescribeVpcClassicLinkDnsSupport
ec2:DescribeVpcEndpoints
ec2:DescribeVpcs
ec2:DetachInternetGateway
ec2:DisassociateRouteTable
ec2:GetEbsDefaultKmsKeyId
ec2:ModifyInstanceAttribute
ec2:ModifyNetworkInterfaceAttribute
ec2:ModifySubnetAttribute
ec2:ModifyVpcAttribute
ec2:ReleaseAddress
ec2:ReplaceRouteTableAssociation
ec2:RevokeSecurityGroupEgress
ec2:RevokeSecurityGroupIngress
ec2:RunInstances
ec2:TerminateInstances
elasticloadbalancing:AddTags
elasticloadbalancing:ApplySecurityGroupsToLoadBalancer
elasticloadbalancing:AttachLoadBalancerToSubnets
elasticloadbalancing:ConfigureHealthCheck
elasticloadbalancing:CreateListener
elasticloadbalancing:CreateLoadBalancer
elasticloadbalancing:CreateLoadBalancerListeners
elasticloadbalancing:CreateTargetGroup
elasticloadbalancing:DeleteLoadBalancer
elasticloadbalancing:DeleteTargetGroup
elasticloadbalancing:DeregisterInstancesFromLoadBalancer
elasticloadbalancing:DeregisterTargets
elasticloadbalancing:DescribeInstanceHealth
elasticloadbalancing:DescribeListeners
elasticloadbalancing:DescribeLoadBalancerAttributes
elasticloadbalancing:DescribeLoadBalancers
elasticloadbalancing:DescribeTags
elasticloadbalancing:DescribeTargetGroupAttributes
elasticloadbalancing:DescribeTargetGroups
elasticloadbalancing:DescribeTargetHealth
elasticloadbalancing:ModifyLoadBalancerAttributes
elasticloadbalancing:ModifyTargetGroup
elasticloadbalancing:ModifyTargetGroupAttributes
elasticloadbalancing:RegisterInstancesWithLoadBalancer
elasticloadbalancing:RegisterTargets
elasticloadbalancing:SetLoadBalancerPoliciesOfListener
iam:AddRoleToInstanceProfile
iam:CreateInstanceProfile
iam:CreateRole
iam:DeleteAccessKey
iam:DeleteInstanceProfile
iam:DeleteRole
iam:DeleteRolePolicy
iam:DeleteUser
iam:DeleteUserPolicy
iam:GetInstanceProfile
iam:GetRole
iam:GetRolePolicy
iam:GetUser
iam:GetUserPolicy
iam:ListAccessKeys
iam:ListAttachedRolePolicies
iam:ListInstanceProfiles
iam:ListInstanceProfilesForRole
iam:ListRolePolicies
iam:ListRoles
iam:ListUserPolicies
iam:ListUsers
iam:PassRole
iam:PutRolePolicy
iam:PutUserPolicy
iam:RemoveRoleFromInstanceProfile
iam:SimulatePrincipalPolicy
iam:TagRole
iam:TagUser
iam:UntagRole
route53:ChangeResourceRecordSets
route53:ChangeTagsForResource
route53:CreateHostedZone
route53:DeleteHostedZone
route53:GetChange
route53:GetHostedZone
route53:ListHostedZones
route53:ListHostedZonesByName
route53:ListResourceRecordSets
route53:ListTagsForResource
route53:UpdateHostedZoneComment
s3:AbortMultipartUpload
s3:CreateBucket
s3:DeleteBucket
s3:DeleteObject
s3:GetAccelerateConfiguration
s3:GetBucketAcl
s3:GetBucketCors
s3:GetBucketLocation
s3:GetBucketLogging
s3:GetBucketObjectLockConfiguration
s3:GetBucketPublicAccessBlock
s3:GetBucketReplication
s3:GetBucketRequestPayment
s3:GetBucketTagging
s3:GetBucketVersioning
s3:GetBucketWebsite
s3:GetEncryptionConfiguration
s3:GetLifecycleConfiguration
s3:GetObject
s3:GetObjectAcl
s3:GetObjectTagging
s3:GetObjectVersion
s3:GetReplicationConfiguration
s3:HeadBucket
s3:ListBucket
s3:ListBucketMultipartUploads
s3:ListBucketVersions
s3:PutBucketAcl
s3:PutBucketPublicAccessBlock
s3:PutBucketTagging
s3:PutEncryptionConfiguration
s3:PutLifecycleConfiguration
s3:PutObject
s3:PutObjectAcl
s3:PutObjectTagging
servicequotas:ListAWSDefaultServiceQuotas
tag:GetResources
EOF

		if [[ ${CREDENTIALS_MODE} == "Mint" ]] || [[ ${CREDENTIALS_MODE} == "" ]]; then
			echo "iam:CreateAccessKey" >> "${PERMISION_LIST}"
			echo "iam:CreateUser" >> "${PERMISION_LIST}"
		fi

		# additional permisions for 4.11+
		if version_ge "${ocp_version}" "4.11"; then
			# base
			echo "ec2:DeletePlacementGroup" >>"${PERMISION_LIST}"
			echo "s3:GetBucketPolicy" >>"${PERMISION_LIST}"
		fi

		# additional permisions for 4.14+
		if version_ge "${ocp_version}" "4.14"; then
			# base
			echo "ec2:DescribeSecurityGroupRules" >>"${PERMISION_LIST}"
		fi

		# additional permisions for 4.15+
		if version_ge "${ocp_version}" "4.15"; then
			# base
			echo "iam:TagInstanceProfile" >>"${PERMISION_LIST}"
		fi

		# additional permisions for 4.16+
		if version_ge "${ocp_version}" "4.16"; then
			# base
			echo "elasticloadbalancing:SetSecurityGroups" >>"${PERMISION_LIST}"
			echo "s3:PutBucketPolicy" >>"${PERMISION_LIST}"
		fi

		# Shared-VPC (4.14+)
		# https://issues.redhat.com/browse/OCPBUGS-17751
		# platform.aws.hostedZoneRole
		if grep -q "hostedZoneRole" "${CONFIG}"; then
			echo "sts:AssumeRole" >>"${PERMISION_LIST}"
		fi

		# byo public ipv4 pool (4.16+)
		# platform.aws.publicIpv4Pool
		if grep -q "publicIpv4Pool" "${CONFIG}"; then
			echo "ec2:DisassociateAddress" >>"${PERMISION_LIST}"
		fi

		# byo IAM Profile (4.17+)
		# https://issues.redhat.com/browse/OCPBUGS-44848
		# platform.aws.defaultMachinePlatform.iamProfile
		# compute[0].platform.aws.iamProfile
		# controlPlane.platform.aws.iamProfile
		if grep -q "iamProfile" "${CONFIG}"; then
			echo "tag:UntagResources" >>"${PERMISION_LIST}"
			echo "iam:UntagInstanceProfile" >>"${PERMISION_LIST}"
		fi

		# Shared network
		# platform.aws.subnets
		if grep -q "subnets" "${CONFIG}"; then
			echo "tag:UntagResources" >>"${PERMISION_LIST}"
		fi

	else
		dir=/tmp/min_perms/

		mkdir -p ${dir}

		echo "install-config.yaml"
		echo "-------------------"
		grep -vi "password\|username\|pullSecret\|auth\|httpProxy\|httpsProxy" "${SHARED_DIR}/install-config.yaml"

		# Make a copy of the install-config.yaml since the installer will consume it.
		cp "${SHARED_DIR}/install-config.yaml" ${dir}/

		export INSTALLER_BINARY="openshift-install"
		if [[ -n "${CUSTOM_OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE:-}" ]]; then
		  echo "Extracting installer from ${CUSTOM_OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}"
		  oc adm release extract -a "${CLUSTER_PROFILE_DIR}/pull-secret" "${CUSTOM_OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}" --command=openshift-install --to="/tmp" || exit 1
		  export INSTALLER_BINARY="/tmp/openshift-install"
		fi

		${INSTALLER_BINARY} version

		if [[ "${USE_STS_CREDENTIALS}" == "true" ]]; then
			if ! command -v aws >/dev/null 2>&1; then
				# Installer image has no AWS CLI; bootstrap a local copy only for STS.
				echo "Bootstrapping AWS CLI for STS credential materialization"
				aws_tmp="/tmp/awscli-bootstrap"
				rm -rf "${aws_tmp}"
				mkdir -p "${aws_tmp}"
				arch="$(uname -m)"
				case "${arch}" in
					aarch64|arm64) arch=aarch64 ;;
					*) arch=x86_64 ;;
				esac
				curl -sSLo "${aws_tmp}/awscliv2.zip" "https://awscli.amazonaws.com/awscli-exe-linux-${arch}.zip"
				python3 -c "import zipfile; zipfile.ZipFile('${aws_tmp}/awscliv2.zip').extractall('${aws_tmp}')"
				chmod +x "${aws_tmp}/aws/dist/aws"
				export PATH="${aws_tmp}/aws/dist:${PATH}"
			fi
			# Disable tracing due to credential handling
			[[ $- == *x* ]] && WAS_TRACING=true || WAS_TRACING=false
			set +x
			sts_env="$(mktemp)"
			if ! aws configure export-credentials --format env >"${sts_env}"; then
				${WAS_TRACING} && set -x
				echo "ERROR: failed to materialize STS session credentials for openshift-install"
				rm -f "${sts_env}"
				exit 1
			fi
			# shellcheck disable=SC1090
			source "${sts_env}"
			rm -f "${sts_env}"
			${WAS_TRACING} && set -x
			# Hand the installer env credentials only; do not leave AWS_CONFIG_FILE
			# set alongside them (dual credential sources break resolution).
			unset AWS_CONFIG_FILE || true
			echo "Materialized STS session credentials for openshift-install"
		fi

		${INSTALLER_BINARY} create permissions-policy --dir ${dir}

		# Save policy to artifact dir for debugging
		mv ${dir}/${USER_POLICY_FILENAME} ${ARTIFACT_DIR}/${USER_POLICY_FILENAME}.original.json

		# AWS: the policy created by permissions-policy may exceed the 6144 limition
		# https://issues.redhat.com/browse/OCPBUGS-45612
		# Merge multi-Sid into one Sid
		create_get_actions_py
		python3 $GET_ACTIONS_PY ${ARTIFACT_DIR}/${USER_POLICY_FILENAME}.original.json > ${PERMISION_LIST}

		rm -rf "${dir}"
	fi

	# Both paths above wrote PERMISION_LIST. Append the caller-requested actions
	# before the list is sorted, de-duplicated and rendered into the policy.
	append_extra_installer_actions "${PERMISION_LIST}"

	create_jsoner_py
	
	# generate policy file and save it to shared dir so later steps have access to it.
	cat "${PERMISION_LIST}" | sort | uniq | python3 ${JSONER_PY} >"${USER_POLICY_FILE}"

	# Save policy as a step artifact
	cp ${USER_POLICY_FILE} ${ARTIFACT_DIR}/${USER_POLICY_FILENAME}
	echo "Created policy profile ${USER_POLICY_FILE}"

else
	echo "Custom AWS user with minimal permissions is disabled for installer. Using AWS user from cluster profile."
	if [[ -n "${AWS_INSTALL_MINIMAL_PERMISSIONS_EXTRA_ACTIONS:-}" ]]; then
		echo "AWS_INSTALL_MINIMAL_PERMISSIONS_EXTRA_ACTIONS is ignored because AWS_INSTALL_USE_MINIMAL_PERMISSIONS is not \"yes\"."
	fi
fi



if [[ "${AWS_CCOCTL_USE_MINIMAL_PERMISSIONS}" == "yes" ]]; then

	USER_POLICY_FILENAME="aws-permissions-policy-creds-ccoctl.json"
	USER_POLICY_FILE="${SHARED_DIR}/${USER_POLICY_FILENAME}"

	PERMISION_LIST="${ARTIFACT_DIR}/permision_list_ccoctl.txt"
	cat <<EOF > "${PERMISION_LIST}"
cloudfront:ListCloudFrontOriginAccessIdentities
cloudfront:ListDistributions
cloudfront:ListTagsForResource
iam:CreateOpenIDConnectProvider
iam:CreateRole
iam:DeleteOpenIDConnectProvider
iam:DeleteRole
iam:DeleteRolePolicy
iam:GetOpenIDConnectProvider
iam:GetRole
iam:GetUser
iam:ListOpenIDConnectProviders
iam:ListRolePolicies
iam:ListRoles
iam:PutRolePolicy
iam:TagOpenIDConnectProvider
iam:TagRole
s3:CreateBucket
s3:DeleteBucket
s3:DeleteObject
s3:GetBucketAcl
s3:GetBucketTagging
s3:GetObject
s3:GetObjectAcl
s3:GetObjectTagging
s3:ListBucket
s3:PutBucketAcl
s3:PutBucketPolicy
s3:PutBucketPublicAccessBlock
s3:PutBucketTagging
s3:PutObject
s3:PutObjectAcl
s3:PutObjectTagging
EOF
	if [[ "${STS_USE_PRIVATE_S3}" == "yes" ]]; then
		# enable option --create-private-s3-bucket
		echo "cloudfront:CreateCloudFrontOriginAccessIdentity" >> "${PERMISION_LIST}"
		echo "cloudfront:CreateDistribution" >> "${PERMISION_LIST}"
		echo "cloudfront:DeleteCloudFrontOriginAccessIdentity" >> "${PERMISION_LIST}"
		echo "cloudfront:DeleteDistribution" >> "${PERMISION_LIST}"
		echo "cloudfront:GetCloudFrontOriginAccessIdentity" >> "${PERMISION_LIST}"
		echo "cloudfront:GetCloudFrontOriginAccessIdentityConfig" >> "${PERMISION_LIST}"
		echo "cloudfront:GetDistribution" >> "${PERMISION_LIST}"
		echo "cloudfront:TagResource" >> "${PERMISION_LIST}"
		echo "cloudfront:UpdateDistribution" >> "${PERMISION_LIST}"
  	fi

	create_jsoner_py
	# generate policy file
	cat "${PERMISION_LIST}" | sort | uniq | python3 ${JSONER_PY} >"${USER_POLICY_FILE}"
	echo "Created policy profile ${USER_POLICY_FILE}"
else
	echo "Custom AWS user with minimal permissions is disabled for ccoctl tool. Using AWS user from cluster profile."
fi
