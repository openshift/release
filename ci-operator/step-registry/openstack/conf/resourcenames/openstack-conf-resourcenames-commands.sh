#!/usr/bin/env bash

set -Eeuo pipefail

# Set the LEASED_RESOURCE as the CLUSTER_TYPE in case of
# using openstack-vh-bm-rhos static pool of resources
# https://issues.redhat.com/browse/OSASINFRA-3795
[[ "${LEASED_RESOURCE:-}" == openstack* ]] && CLUSTER_TYPE="${LEASED_RESOURCE}"

CLUSTER_TYPE="${CLUSTER_TYPE_OVERRIDE:-$CLUSTER_TYPE}"

declare -A external_network=(
	['openstack-vexxhost']='public'
	['openstack-operators-vexxhost']='public'
	['openstack-vh-mecha-central']='external'
	['openstack-nfv']='intel-dpdk'
	['openstack-hwoffload']='external'
	['openstack-rackspace']='PUBLICNET'
)

declare -A controlplane_flavor=(
	['openstack-vexxhost']='shiftstack-ci.master'
	['openstack-operators-vexxhost']='ci.m1.large'
	['openstack-vh-mecha-central']='m1.xlarge'
	['openstack-nfv']='m1.xlarge'
	['openstack-hwoffload']='m1.xlarge'
	['openstack-rackspace']='gp.0.4.16'
)

declare -A controlplane_flavor_alternate=(
	['openstack-vexxhost']='shiftstack-ci.master-alt'
	['openstack-vh-mecha-central']='m1.xlarge.2'
	['openstack-nfv']='m1.xlarge.2'
	['openstack-hwoffload']='m1.xlarge.2'
	['openstack-rackspace']='gp.0.4.16'
)

declare -A compute_flavor=(
	['openstack-vexxhost']='shiftstack-ci.worker'
	['openstack-operators-vexxhost']='ci.m1.large'
	['openstack-vh-mecha-central']='m1.xlarge'
	['openstack-nfv']='m1.xlarge.nfv'
	['openstack-hwoffload']='m1.xlarge'
	['openstack-rackspace']='gp.0.4.16'
)

# Optional root-volume types. An empty value leaves the existing boot source
# unchanged (except for the legacy tripleo fallback when ZONES is set).
declare -A controlplane_volume_type=(
	['openstack-rackspace']=''
)

declare -A compute_volume_type=(
	['openstack-rackspace']=''
)

# Optional share networks for Manila DHSS=true environments.
declare -A manila_share_network_id=(
	['openstack-vexxhost']='b4b69cfe-b06e-4b01-ac34-4faa4bf94503'
)

declare -A compute_azs=(
	['openstack-vexxhost']=''
	['openstack-operators-vexxhost']=''
	['openstack-vh-mecha-central']=''
	['openstack-nfv']=''
	['openstack-hwoffload']=''
	['openstack-rackspace']=''
)

declare -A bastion_flavor=(
	['openstack-vexxhost']='shiftstack-ci.bastion'
	['openstack-operators-vexxhost']='ci.m1.small'
	['openstack-vh-mecha-central']='m1.small'
	['openstack-nfv']='m1.small'
	['openstack-hwoffload']='m1.small'
	['openstack-rackspace']='gp.0.1.2'
)

if [[ -z "${OPENSTACK_EXTERNAL_NETWORK:-}" ]]; then
	if [[ -z "${CLUSTER_TYPE:-}" ]]; then
		echo 'Set CLUSTER_TYPE or OPENSTACK_EXTERNAL_NETWORK'
		exit 1
	fi

	if ! [[ -v external_network["$CLUSTER_TYPE"] ]]; then
		echo "OPENSTACK_EXTERNAL_NETWORK value for CLUSTER_TYPE '$CLUSTER_TYPE' not known."
		exit 1
	fi

	OPENSTACK_EXTERNAL_NETWORK="${external_network["$CLUSTER_TYPE"]}"
fi

if [[ -z "${OPENSTACK_CONTROLPLANE_FLAVOR:-}" ]]; then
	if [[ -z "${CLUSTER_TYPE:-}" ]]; then
		echo 'Set CLUSTER_TYPE or OPENSTACK_CONTROLPLANE_FLAVOR'
		exit 1
	fi

	if ! [[ -v controlplane_flavor["$CLUSTER_TYPE"] ]]; then
		echo "OPENSTACK_CONTROLPLANE_FLAVOR value for CLUSTER_TYPE '$CLUSTER_TYPE' not known."
		exit 1
	fi

	OPENSTACK_CONTROLPLANE_FLAVOR="${controlplane_flavor["$CLUSTER_TYPE"]}"
fi

# This is optional. Failure to set results in an empty file in SHARED_DIR
if [[ -z "${OPENSTACK_CONTROLPLANE_FLAVOR_ALTERNATE:-}" ]]; then
	if [[ -z "${CLUSTER_TYPE:-}" ]]; then
		echo 'Set CLUSTER_TYPE or OPENSTACK_CONTROLPLANE_FLAVOR_ALTERNATE to enable testing CPMS scaling'
	elif ! [[ -v controlplane_flavor_alternate["$CLUSTER_TYPE"] ]]; then
		echo "OPENSTACK_CONTROLPLANE_FLAVOR_ALTERNATE value for CLUSTER_TYPE '$CLUSTER_TYPE' not known. Set OPENSTACK_CONTROLPLANE_FLAVOR_ALTERNATE to enable testing CPMS scaling"
	else
		OPENSTACK_CONTROLPLANE_FLAVOR_ALTERNATE="${controlplane_flavor_alternate["$CLUSTER_TYPE"]}"
	fi
fi

if [[ -z "${OPENSTACK_COMPUTE_FLAVOR:-}" ]]; then
	if [[ -z "${CLUSTER_TYPE:-}" ]]; then
		echo 'Set CLUSTER_TYPE or OPENSTACK_COMPUTE_FLAVOR'
		exit 1
	fi

	if ! [[ -v compute_flavor["$CLUSTER_TYPE"] ]]; then
		echo "OPENSTACK_COMPUTE_FLAVOR value for CLUSTER_TYPE '$CLUSTER_TYPE' not known."
		exit 1
	fi

	OPENSTACK_COMPUTE_FLAVOR="${compute_flavor["$CLUSTER_TYPE"]}"
fi

OPENSTACK_CONTROLPLANE_VOLUME_TYPE="${OPENSTACK_CONTROLPLANE_VOLUME_TYPE:-${controlplane_volume_type[${CLUSTER_TYPE}]:-}}"
OPENSTACK_COMPUTE_VOLUME_TYPE="${OPENSTACK_COMPUTE_VOLUME_TYPE:-${compute_volume_type[${CLUSTER_TYPE}]:-}}"
MANILA_SHARE_NETWORK_ID="${MANILA_SHARE_NETWORK_ID:-${manila_share_network_id[${CLUSTER_TYPE}]:-}}"

if [[ -z "${ZONES:-}" ]]; then
	if [[ -z "${CLUSTER_TYPE:-}" ]]; then
		echo 'Set CLUSTER_TYPE or ZONES'
		exit 1
	fi

	if ! [[ -v compute_azs["$CLUSTER_TYPE"] ]]; then
		echo "ZONES value for CLUSTER_TYPE '$CLUSTER_TYPE' not known."
		exit 1
	fi

	ZONES="${compute_azs["$CLUSTER_TYPE"]}"
fi

if [[ -z "${BASTION_FLAVOR:-}" ]]; then
	if [[ -z "${CLUSTER_TYPE:-}" ]]; then
		echo 'Set CLUSTER_TYPE or BASTION_FLAVOR'
		exit 1
	fi

	if ! [[ -v bastion_flavor["$CLUSTER_TYPE"] ]]; then
		echo "BASTION_FLAVOR value for CLUSTER_TYPE '$CLUSTER_TYPE' not known."
		exit 1
	fi

	BASTION_FLAVOR="${bastion_flavor["$CLUSTER_TYPE"]}"
fi

cat <<< "$OPENSTACK_EXTERNAL_NETWORK"              > "${SHARED_DIR}/OPENSTACK_EXTERNAL_NETWORK"
cat <<< "$OPENSTACK_CONTROLPLANE_FLAVOR"           > "${SHARED_DIR}/OPENSTACK_CONTROLPLANE_FLAVOR"
cat <<< "$OPENSTACK_CONTROLPLANE_FLAVOR_ALTERNATE" > "${SHARED_DIR}/OPENSTACK_CONTROLPLANE_FLAVOR_ALTERNATE"
cat <<< "$OPENSTACK_COMPUTE_FLAVOR"                > "${SHARED_DIR}/OPENSTACK_COMPUTE_FLAVOR"
cat <<< "$OPENSTACK_CONTROLPLANE_VOLUME_TYPE"      > "${SHARED_DIR}/OPENSTACK_CONTROLPLANE_VOLUME_TYPE"
cat <<< "$OPENSTACK_COMPUTE_VOLUME_TYPE"           > "${SHARED_DIR}/OPENSTACK_COMPUTE_VOLUME_TYPE"
cat <<< "$MANILA_SHARE_NETWORK_ID"                 > "${SHARED_DIR}/MANILA_SHARE_NETWORK_ID"
cat <<< "$ZONES"                                   > "${SHARED_DIR}/ZONES"
cat <<< "$BASTION_FLAVOR"                          > "${SHARED_DIR}/BASTION_FLAVOR"


# We have to truncate cluster name to 14 chars, because there is a limitation in the install-config
# Now it looks like "ci-op-rl6z646h-65230".
# We will remove "ci-op-" prefix from there to keep just last 14 characters. and it cannot start with a "-"
UNSAFE_CLUSTER_NAME="${NAMESPACE}-${UNIQUE_HASH}"
cat <<< "${UNSAFE_CLUSTER_NAME/ci-??-/}" > "${SHARED_DIR}/CLUSTER_NAME"

cat <<EOF
CLUSTER_TYPE: $CLUSTER_TYPE
OPENSTACK_EXTERNAL_NETWORK: $OPENSTACK_EXTERNAL_NETWORK
OPENSTACK_CONTROLPLANE_FLAVOR: $OPENSTACK_CONTROLPLANE_FLAVOR
OPENSTACK_CONTROLPLANE_FLAVOR_ALTERNATE: $OPENSTACK_CONTROLPLANE_FLAVOR_ALTERNATE
OPENSTACK_COMPUTE_FLAVOR: $OPENSTACK_COMPUTE_FLAVOR
OPENSTACK_CONTROLPLANE_VOLUME_TYPE: $OPENSTACK_CONTROLPLANE_VOLUME_TYPE
OPENSTACK_COMPUTE_VOLUME_TYPE: $OPENSTACK_COMPUTE_VOLUME_TYPE
CLUSTER_NAME: $(cat "${SHARED_DIR}/CLUSTER_NAME")
ZONES: $ZONES
BASTION_FLAVOR: $BASTION_FLAVOR
PROW_JOB_ID: $PROW_JOB_ID
EOF
