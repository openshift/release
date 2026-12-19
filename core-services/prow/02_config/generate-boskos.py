#!/usr/bin/env python3

import argparse
import json
import yaml

CONFIG = {
    # MGMT-25680: only seal53 is routed from Prow during the initial POC.
    'assisted-qe-host': {
        'seal53': 1,
    },
    'ibmcloud-perfscale-jp-quota-slice': {
        'jp-osa': 10,
    },
    'ibmcloud-perfscale-quota-slice': {
        'us-south': 15,
    },
    'aws-us-east-1-quota-slice': {
        'us-east-1': 15,
    },
    'aws-quota-slice': {
        # Wild guesses.  We'll see when we hit quota issues
        'us-east-1': 50,
        'us-east-2': 35,
        'us-west-1': 35,
        'us-west-2': 35,
    },
    'aws-1-qe-quota-slice': {
        'us-east-1': 10,
    },
    'aws-2-quota-slice': {
        'us-east-1': 50,
        'us-east-2': 35,
        'us-west-1': 35,
        'us-west-2': 35,
    },
    'aws-3-quota-slice': {
        'us-east-1': 50,
        'us-east-2': 10,
        'us-west-1': 35,
        'us-west-2': 25,
    },
    'aws-4-quota-slice': {
        'us-east-1': 50,
        'us-east-2': 4,
        'us-west-1': 35,
        'us-west-2': 35,
    },
    'aws-5-quota-slice': {
        'us-east-1': 50,
        'us-east-2': 35,
        'us-west-1': 35,
        'us-west-2': 35,
    },
    'aws-cspi-qe-quota-slice': {
        'us-east-2': 30,
        'us-west-2': 30,
    },
    'aws-managed-cspi-qe-quota-slice': {
        'us-east-1': 10,
        'us-east-2': 10,
    },
    'aws-qe-quota-slice': {
        'us-east-1': 30,
        'ap-northeast-1': 15,
    },
    'aws-autorelease-qe-quota-slice': {
        'us-east-1': 7,
    },
    'aws-terraform-qe-quota-slice': {
        'ap-northeast-1': 2,
        'us-east-1': 2,
        'us-east-2': 2,
    },
    'aws-sd-qe-quota-slice': {
        'us-west-2': 10,
    },
    'aws-outpost-qe-quota-slice': {
        'us-east-1': 5,
    },
    'aws-china-qe-quota-slice': {
        'cn-north-1': 1,
        'cn-northwest-1': 1,
    },
    'aws-usgov-qe-quota-slice': {
        'us-gov-west-1': 10,
        'us-gov-east-1': 10,
    },
    'aws-c2s-qe-quota-slice': {
        'us-iso-east-1': 8,
    },
    'aws-sc2s-qe-quota-slice': {
        'us-isob-east-1': 5,
    },
    'aws-interop-qe-quota-slice': {
        'us-east-2': 5,
    },
    'aws-edge-zones-quota-slice': {
        'us-east-1': 10,
        'us-west-2': 10,
    },
    'aws-perfscale-qe-quota-slice': {
        'us-west-2': 20,
    },
    'rosa-e2e-01-quota-slice': {
        'us-east-1': 5,
        'us-west-2': 5,
        'us-east-2': 5
    },
    'rosa-e2e-02-quota-slice': {
        'us-west-2': 5,
        'us-east-2': 5
    },
    'rosa-e2e-03-quota-slice': {
        'us-west-2': 5,
        'us-east-2': 5
    },
    'metal-nno-doca2-quota-slice': {
        'metal-nno-doca2-rdu2': 1,
    },
    'metal-dpf-doca4-quota-slice': {
        'metal-dpf-doca4-rdu2': 1,
    },
    'metal-dpf-doca5-quota-slice': {
        'metal-dpf-doca5-rdu2': 1,
    },
    'metal-dpf-doca8-quota-slice': {
        'metal-dpf-doca8-rdu2': 1,
    },
    'metal-perfscale-cpt-quota-slice': {
        'metal-perfscale-cpt-rdu3': 1,
    },
    'metal-perfscale-jetlag-quota-slice': {
        'metal-perfscale-jetlag-rdu3': 1,
    },
    'metal-perfscale-osp-quota-slice': {
        'metal-perfscale-osp-rdu2': 1,
    },
    'metal-perfscale-osp-nfv-quota-slice': {
        'metal-perfscale-osp-nfv-bos2': 1,
    },
    'metal-perfscale-osp-selfsched-quota-slice': {
        'metal-perfscale-osp-selfsched': 3,
    },
    'metal-perfscale-selfsched-quota-slice': {
        'metal-perfscale-selfsched': 3,
    },
    'metal-perfscale-telco-quota-slice': {
        'metal-perfscale-telco-rdu2': 1,
    },
    'aws-restricted-qe-quota-slice': {
        'us-east-1': 5,
        'ap-northeast-1': 5,
    },
    'aws-eusc-quota-slice': {
        'eusc-de-east-1': 5,
    },
    'aws-perfscale-lrc-qe-quota-slice': {
        'us-west-2': 5,
    },
    'aws-serverless-quota-slice': {
        'us-east-1': 5,
        'us-east-2': 5,
    },
    'aws-sustaining-autorelease-412-quota-slice': {
        # We can re-configure later as per requirement
        'us-east-1': 60,
    },
    'aws-rhtap-qe-quota-slice': {
        'us-east-1': 10
    },
    'aws-konflux-qe-quota-slice': {
        'us-west-2': 10
    },
    'aws-konflux-stg-quota-slice': {
        'us-east-1': 25,
        'us-east-2': 25,
        'us-west-1': 25,
        'us-west-2': 25
    },
    'aws-konflux-prod-quota-slice': {
        'us-east-1': 100,
        'us-east-2': 100,
        'us-west-1': 100,
        'us-west-2': 100
    },
    'aws-rhtap-performance-quota-slice': {
        'eu-west-1': 10
    },
    'aws-pipelines-performance-quota-slice': {
        'eu-west-1': 20
    },
    'aws-rhdh-performance-quota-slice': {
        'eu-west-1': 10
    },
    'aws-rhdh-disconnected-quota-slice': {
        'us-east-2': 5
    },
    'aws-opendatahub-quota-slice': {
        # Wild guesses. We can re-configure later
        # https://docs.ci.openshift.org/docs/architecture/quota-and-leases/#adding-a-new-type-of-resource
        'us-east-1': 40,
        'us-east-2': 40,
        'us-west-1': 40,
        'us-west-2': 40,
    },
    'aws-telco-quota-slice': {
        # Wild guesses. We can re-configure later
        # https://docs.ci.openshift.org/docs/architecture/quota-and-leases/#adding-a-new-type-of-resource
        'us-east-1': 60,
        'us-east-2': 60,
        'us-west-1': 60,
        'us-west-2': 60,
    },
    'aws-confidential-qe-quota-slice': {
        'us-east-2': 6,
    },
    'aws-devfile-quota-slice': {
        'us-west-2': 10
    },
    'aws-mco-qe-quota-slice': {
        'us-east-1': 10,
        'us-east-2': 10,
        'us-west-1': 10,
        'us-west-2': 10,
    },
    'azure4-quota-slice': {
        'centralus': 8,
        'eastus': 8,
        'eastus2': 8,
        'northcentralus': 12,
        'southcentralus': 8,
        'westcentralus': 12,
        'westus': 8,
        'westus2': 12,
        'westus3': 12
    },
    'azure-2-quota-slice': {
        'centralus': 21,
        'eastus': 12,
        'eastus2': 21,
        'northcentralus': 12,
        'southcentralus': 8,
        'westcentralus': 12,
        'westus': 21,
        'westus2': 12,
        'westus3': 12
    },
    'azure-arm64-quota-slice': {
        'centralus': 33,
        'southcentralus': 8,
        'eastus': 8,
        'westus2': 8
    },
    'azure-cnv-devops-quota-slice': {
        'northcentralus': 10,
        'southcentralus': 10,
        'centralus': 10
    },
    'azure-perfscale-quota-slice': {
        'northcentralus': 10,
        'southcentralus': 10,
        'centralus': 10
    },
    'azurestack-quota-slice': {
        'ppe3': 2
    },
    'azurestack-dev-quota-slice': {
        'mtcazs': 4
    },
    'azurestack-qe-quota-slice': {
        'mtcazs': 4
    },
    'azuremag-quota-slice': {
        'usgovvirginia': 5
    },
    'azure-qe-quota-slice': {
        'northcentralus': 15,
        'westus2': 15,
        'centralus': 15
    },
    # Exactly one slot, deliberately. The Azure IL6 emulator is a single fixture -- one resource
    # group, one VNet, one pair of IPsec tunnels -- and the job rewrites that VNet's dnsServers,
    # which is a single scalar. Two concurrent runs cannot both hold it, so the job is serialised
    # here rather than papered over with retries. Growing this number requires a second emulator
    # fixture, not a config change.
    'azure-il6-quota-slice': {
        'ussecwest': 1
    },
    'azure-observability-quota-slice': {
        'westus': 25
    },
    'azure-hcp-qe-quota-slice': {
        'westus': 5,
        'eastus': 5,
        'uksouth': 5,
        'westeurope': 5,
    },
    'azure-hcp-ha-qe-quota-slice': {
        'westus2': 5,
        'southcentralus': 5,
        'eastasia': 5,
        'canadacentral': 5,
    },
    'azure-autorelease-qe-quota-slice': {
        'eastus2': 7
    },
    'azure-arm64-qe-quota-slice': {
        'centralus': 6,
        'eastus': 6,
        'eastus2': 4,
        'northeurope': 4
    },
    'azuremag-qe-quota-slice': {
        'usgovvirginia': 5,
        'usgovtexas': 5
    },
    'azure-sustaining-autorelease-412-quota-slice': {
        'eastus': 60,
    },
    'azure-confidential-qe-quota-slice': {
        'eastus': 6,
    },
    'azure-perfscale-qe-quota-slice': {
        'centralus': 6,
   },
    'aro-classic-int-quota-slice': {
        'default': 1,
    },
    'aro-classic-stg-quota-slice': {
        'default': 5,
    },
    'aro-classic-prod-quota-slice': {
        'default': 30
    },
    'aro-hcp-int-quota-slice': {
        'default': 1,
    },
    'aro-hcp-stg-quota-slice': {
        'default': 1,
    },
    'aro-hcp-prod-quota-slice': {
        'default': 10
    },
    'aro-hcp-dev-quota-slice': {
        'default': 14,
    },
    'aro-hcp-dev-image-push-quota-slice': {
        'default': 1,
    },
    'aro-hcp-test-msi-containers-dev': {},
    'aro-hcp-test-msi-containers-int': {},
    'aro-hcp-test-msi-containers-stg': {},
    'aro-hcp-test-msi-containers-prod': {},
    # BEGIN ARO-HCP E2E SLOT TYPES
    'aro-hcp-dev-shard0-slot': {},
    'aro-hcp-dev-shard1-slot': {},
    'aro-hcp-dev-shard2-slot': {},
    'aro-hcp-dev-shard3-slot': {},
    'aro-hcp-dev-shard5-slot': {},
    'aro-hcp-dev-shard6-slot': {},
    'aro-hcp-dev-shard7-slot': {},
    'aro-hcp-dev-shard8-slot': {},
    'aro-hcp-dev-shard9-slot': {},
    'aro-hcp-dev-shard10-slot': {},
    'aro-hcp-dev-hypershift-westus3-slot': {},
    'aro-hcp-dev-shard4-slot': {},
    'aro-hcp-dev-xs-hypershift-slot': {},
    'aro-hcp-int-westus3-shard0-slot': {},
    'aro-hcp-int-capz-slot': {},
    'aro-hcp-prod-shard0-slot': {},
    'aro-hcp-prod-shard1-slot': {},
    'aro-hcp-prod-shard2-slot': {},
    'aro-hcp-prod-shard3-slot': {},
    'aro-hcp-prod-shard4-slot': {},
    'aro-hcp-prod-shard5-slot': {},
    'aro-hcp-prod-capz-slot': {},
    'aro-hcp-prod-testtenant-slot': {},
    'aro-hcp-stg-shard0-slot': {},
    'aro-hcp-stg-shard1-slot': {},
    'aro-hcp-stg-capz-slot': {},
    'aro-hcp-dev-infrastructure-identities': {},
    # END ARO-HCP E2E SLOT TYPES
    'equinix-ocp-metal-quota-slice': {
        'default': 140,
    },
    'equinix-ocp-metal-qe-quota-slice': {
        'default': 40,
    },
    'aws-sandboxed-containers-operator-quota-slice': {
        'us-east-2': 10,
    },
    'oex-aws-qe-quota-slice': {
        'default': 40,
    },
    'hyperfleet-e2e-quota-slice': {
        'default': 20,
    },
    'equinix-ocp-hcp-quota-slice': {
        'default': 20,
    },
    'equinix-edge-enablement-quota-slice': {
        'default': 40,
    },
    'fleet-manager-qe-quota-slice': {
        'ap-northeast-1': 3,
    },
    'gcd-quota-slice': {
        'u-germany-northeast1': 7,
    },
    'gcp-qe-quota-slice': {
        'us-central1': 45,
    },
    'gcp-observability-quota-slice': {
        'us-central1': 25,
    },
    'gcp-qe-c3-metal-quota-slice': {
        'us-central1': 4,
    },
    'gcp-autorelease-qe-quota-slice': {
        'us-central1': 7,
    },
    'gcp-confidential-qe-quota-slice': {
        'us-central1': 6,
    },
    'gcp-sustaining-autorelease-412-quota-slice': {
        'us-east1': 60,
    },
    'gcp-opendatahub-quota-slice': {
        'us-central1': 30,
    },
    'gcp-telco-quota-slice': {
        'us-central1': 40,
    },
    'gcp-perfscale-qe-quota-slice': {
        'us-east1': 6,
    },
    'libvirt-s390x-1-quota-slice': {},
    'libvirt-s390x-2-quota-slice': {},
    'libvirt-s390x-amd64-quota-slice': {
        'libvirt-s390x-amd64-0-0': 1
    },
    # Orange zone (OZ) VPN heterogeneous: s390x CP/compute + amd64 workers (xkvmocp08);
    # capacity carved from lnxocp11 oz-0-1 + oz-0-3; explicit lease names (YZ owns amd64-0-0).
    'libvirt-s390x-vpn-amd64-quota-slice': {
        'libvirt-s390x-vpn-amd64-0-0': 1,
        'libvirt-s390x-vpn-amd64-0-1': 1
    },
    # Orange zone (OZ) VPN heterogeneous: s390x CP/compute + ARM64 workers (akvmocp03);
    # capacity carved from lnxocp11 oz-0-2 below; keep explicit arm64 lease name.
    'libvirt-s390x-vpn-arm64-quota-slice': {
        'libvirt-s390x-arm64-0-0': 1
    },
    # Orange zone (OZ) VPN IPv6: additional 5th concurrent lease on lnxocp12 (LPAR12).
    # vpn-oz keeps oz-1-0..oz-1-3; this profile adds vpn-ipv6-0-0 as new capacity.
    'libvirt-s390x-vpn-ipv6-quota-slice': {
        'libvirt-s390x-vpn-ipv6-0-0': 1
    },
    # Orange zone (OZ) VPN homogeneous amd64 (x-xx): masters + compute on xkvmocp08.
    # Sibling of hetero libvirt-s390x-vpn-amd64 (z-zx), which uses xkvmocp08 as day-2 only.
    # Capacity 2: host can fit ~3 full clusters; leave headroom while sharing with z-zx day-2.
    'libvirt-amd64-vpn-quota-slice': {
        'libvirt-amd64-vpn-0-0': 1,
        'libvirt-amd64-vpn-0-1': 1
    },
    'libvirt-s390x-vpn-quota-slice': {},
    'libvirt-s390x-vpn-oz-quota-slice': {},
    'libvirt-s390x-vpn-hcp-quota-slice': {},
    'libvirt-s390x-vpn-virt-quota-slice': {},
    'libvirt-s390x-vpn-virt-sno-quota-slice': {},
    'libvirt-ppc64le-s2s-quota-slice':{},
    'metal-quota-slice': {
        # Wild guesses.  We'll see when we hit quota issues
        'default': 1000,
    },
    'nutanix-quota-slice': {},
    'nutanix-qe-quota-slice': {},
    'nutanix-qe-dis-quota-slice': {},
    'nutanix-qe-zone-quota-slice': {},
    'nutanix-qe-gpu-quota-slice': {},
    'nutanix-qe-flow-quota-slice': {},
    'openstack-osuosl-quota-slice': {},
    'openstack-vexxhost-quota-slice': {
        # 3 * 512GB RAM, 96 cores (with 4x overcommit) hosts
        'default': 15,
    },
    'openstack-operators-vexxhost-quota-slice': {
        'default': 2,
    },
    'openstack-hwoffload-quota-slice': {
        'default': 3,
    },
    'openstack-nfv-quota-slice': {
        'default': 4,
    },
    'openstack-vh-mecha-central-quota-slice': {
        'default': 3,
    },
    'openstack-vh-bm-rhos-quota-slice': {
        'openstack-vh-mecha-central': 3,
        'openstack-hwoffload': 3,
    },
    'openstack-ppc64le-quota-slice': {},
    'openstack-rackspace-quota-slice': {
        'default': 1,
    },
    'ovirt-quota-slice': {},
    'ovirt-upgrade-quota-slice': {},
    'ovirt-clusterbot-quota-slice': {
        'default': 3,
    },
    'packet-quota-slice': {
        'default': 60,
    },
    'packet-edge-quota-slice': {
        'default': 50,
    },
    'power-s2s-quota-slice': {},
    'vsphere-dis-2-quota-slice':{},
    'vsphere-connected-2-quota-slice':{},
    'vsphere-elastic-quota-slice':{},
    'vsphere-elastic-poc-quota-slice':{},
    'osd-ephemeral-quota-slice': {
        'default': 15,
    },
    'aws-osd-msp-quota-slice': {
        'default': 15,
    },
    'aws-cpaas-quota-slice': {
        'us-east-1': 8,
        'us-east-2': 8,
        'us-west-2': 8,
        'eu-west-1': 8,
        'eu-west-2': 8
    },
    'hypershift-aws-quota-slice': {
        'default': 30,
    },
    'hypershift-aks-quota-slice': {
        'default': 30,
    },
    'hypershift-azure-quota-slice': {
        'default': 20,
    },
    'hypershift-gcp-quota-slice': {
        'default': 10,
    },
    'platform-gcp-quota-slice': {
        'default': 3,
    },
    'powervc-1-quota-slice': {
        'default': 4,
    },
    'powervs-1-quota-slice': {
        'mon01': 1,
        'osa21': 1,
    },
    'powervs-2-quota-slice': {
        'syd04': 1,
        'syd05': 1,
    },
    'powervs-3-quota-slice': {},
    'powervs-4-quota-slice': {
        'wdc06': 1,
    },
    'powervs-5-quota-slice': {},
    'powervs-6-quota-slice': {},
    'powervs-7-quota-slice': {},
    'powervs-8-quota-slice': {},
    'powervs-9-quota-slice': {},
    'powervs-10-quota-slice': {},
    'powervs-sno-quota-slice': {
        'dal14': 2,
    },
    'powervs-ops-quota-slice': {},
    'powervs-multi-1-quota-slice': {
        'lon04': 2,
    },
    'ibmcloud-cspi-qe-quota-slice': {
        'us-east': 40,
    },
    'ibmcloud-quota-slice': {
        'us-east': 7,
    },
    'ibmcloud-qe-quota-slice': {
        'jp-tok': 20,
    },
    'ibmcloud-qe-2-quota-slice': {
        'us-east': 10,
    },
    'ibmcloud-multi-ppc64le-quota-slice': {
        'eu-gb': 3,
    },
    'ibmcloud-multi-s390x-quota-slice': {
        'ca-tor': 3,
    },
    'ibmcloud-quay-quota-slice': {
        'us-east': 4,
    },
    'alibabacloud-quota-slice': {
        'us-east-1': 10,
    },
    'alibabacloud-qe-quota-slice': {
        'us-east-1': 10,
    },
    'alibabacloud-cn-qe-quota-slice': {
        'us-east-1': 10,
    },
    'hypershift-hive-quota-slice': {
        'default': 20,
    },
    'hypershift-hive-hosted-mgmt2-quota-slice': {
        'default': 100,
    },
    'aws-virtualization-quota-slice': {
        'us-east-1': 5,
        'us-east-2': 5,
        'us-west-1': 5,
        'us-west-2': 5,
    },
    'azure-virtualization-quota-slice': {
        'eastus': 10,
        'eastus2': 10,
        'westus': 10
    },
    'gcp-virtualization-quota-slice': {
        'us-central1': 50,
    },
    'oci-agent-qe-quota-slice': {
        'default': 50,
    },
    'oci-edge-quota-slice': {
        'default': 50,
    },
    'aws-perfscale-quota-slice': {
        'us-west-2': 10,
    },
    'aws-perfscale-okd-quota-slice': {
        'us-east-1': 1,
    },
    'aws-stackrox-quota-slice': {
        # Wild guesses.  We'll see when we hit quota issues
        'us-east-1': 50,
        'us-east-2': 35,
        'us-west-1': 35,
        'us-west-2': 35,
    },
    'aws-chaos-quota-slice': {
        'us-west-2': 10,
    },
    'gcp-chaos-quota-slice': {
        'us-central1': 10,
    },
    'aws-kubevirt-quota-slice': {
        'us-east-2': 10,
    },
    'hypershift-powervs-quota-slice': {
        'default': 3,
    },
    'hypershift-powervs-cb-quota-slice': {
        'default': 5,
    },
    'ossm-aws-quota-slice': {
        # Wild guesses.  We'll see when we hit quota issues
        'us-east-1': 50,
        'us-east-2': 50,
        'us-west-2': 50,
    },
    'medik8s-aws-quota-slice': {
        'us-east-1': 15,
        'us-east-2': 15,
        'us-west-2': 15,
    },
    'gitops-aws-quota-slice': {
        'us-west-2': 30
    },
    'che-aws-quota-slice': {
        # us-east-2 is reserved for the air-gapped clusters
        'us-east-1': 10,
        'us-west-1': 10,
    },
    'osl-gcp-quota-slice': {
        'us-central1': 10,
    },
    'devsandboxci-aws-quota-slice': {
        # Wild guesses.
        'us-east-1': 20,
        'us-east-2': 20,
    },
    'quay-aws-quota-slice': {
        'us-east-1': 20,
        'us-west-1': 20,
    },
    'aws-quay-qe-quota-slice': {
        'us-east-1': 30,
        'us-east-2': 30,
        'us-west-1': 30,
        'us-west-2': 30,
    },
    'gcp-quay-qe-quota-slice': {
        'us-central1': 30,
    },
    'azure-quay-qe-quota-slice': {
        'northcentralus': 10,
        'westus2': 10,
        'centralus': 10
    },
    'aws-ecoeng-nvidia-quota-slice': {
        'us-east-1': 5,
        'us-east-2': 5,
        'us-west-1': 5,
        'us-west-2': 5,
    },
    'aws-edge-infra-quota-slice': {
        'us-east-1': 5,
        'us-east-2': 5,
        'us-west-1': 5,
        'us-west-2': 5,
    },
    'aws-edge-hw-accel-quota-slice': {
        'us-east-1': 15,
        'us-east-2': 15,
        'us-west-1': 15,
        'us-west-2': 15,
    },
    'rh-openshift-ecosystem-quota-slice': {
        'us-east-1': 10,
        'us-east-2': 10,
        'us-west-1': 10,
        'us-west-2': 10,
    },
    'odf-aws-quota-slice': {
        'us-east-1': 25,
        'us-east-2': 25,
        'us-west-1': 25,
        'us-west-2': 25,
    },
    'odf-ibmcloud-quota-slice': {
        'us-east': 12,
        'us-south': 12,
    },
    'aws-ip-pools-us-east-1': {
        'default': 256,
    },
    'aws-observability-quota-slice': {
        'us-east-1': 25,
        'us-east-2': 25,
    },
    'aro-redhat-tenant-quota-slice': {
        'default': 1,
    },
    'aws-ovn-perfscale-quota-slice': {
        'us-east-1': 4,
    },
    'aws-rhoai-qe-quota-slice': {
        'us-east-1': 30,
        'us-east-2': 30,
    },
    'aws-managed-rosa-rhoai-qe-quota-slice': {
        'us-east-1': 30,
        'us-east-2': 30,
    },
    'aws-managed-osd-rhoai-qe-quota-slice': {
        'us-east-1': 30,
        'us-east-2': 30,
    },
    'ibmcloud-rhoai-qe-quota-slice': {
        'us-east': 40,
    },
    'aws-oadp-qe-quota-slice': {
        'us-east-1': 15,
        'us-east-2': 15,
    },
    'azure-oadp-qe-quota-slice': {
        'centralus': 10,
        'eastus': 10,
        'eastus2': 10,
    },
    'aws-lp-chaos-quota-slice': {
        'us-west-2': 10,
    },
    'metal-redhat-gs-quota-slice': {
        'default': 1,
    },
    'amd-gpu-quota-slice': {
        '10.6.135.55': 1,
    },
    'aws-osp-qe-quota-slice': {
        'us-east-1': 10,
    },
}

for i in range(2,7):
    for j in range(2):
        CONFIG['libvirt-s390x-{}-quota-slice'.format(j+1)]['libvirt-s390x-{}-{}'.format(i, j)] = 1

for i in range(3):
    for j in range(4):
        CONFIG['libvirt-s390x-vpn-quota-slice']['libvirt-s390x-{}-{}'.format(i, j)] = 1
del CONFIG['libvirt-s390x-vpn-quota-slice']['libvirt-s390x-2-0']
del CONFIG['libvirt-s390x-vpn-quota-slice']['libvirt-s390x-2-1']

# Orange zone (OZ) M83 LPARs lnxocp11-14: four concurrent clusters per LPAR
for i in range(4):
    for j in range(4):
        CONFIG['libvirt-s390x-vpn-oz-quota-slice']['libvirt-s390x-oz-{}-{}'.format(i, j)] = 1
# Move lnxocp14 slots 0-3 from vpn-oz to the HCP VPN profile (same lease names / host)
del CONFIG['libvirt-s390x-vpn-oz-quota-slice']['libvirt-s390x-oz-3-0']
del CONFIG['libvirt-s390x-vpn-oz-quota-slice']['libvirt-s390x-oz-3-1']
del CONFIG['libvirt-s390x-vpn-oz-quota-slice']['libvirt-s390x-oz-3-2']
del CONFIG['libvirt-s390x-vpn-oz-quota-slice']['libvirt-s390x-oz-3-3']
# Reserve lnxocp11 slots from vpn-oz for heterogeneous VPN profiles
# (ARM → arm64-0-0 ← oz-0-2; x86 → vpn-amd64-0-0/0-1 ← oz-0-3/oz-0-1)
del CONFIG['libvirt-s390x-vpn-oz-quota-slice']['libvirt-s390x-oz-0-1']
del CONFIG['libvirt-s390x-vpn-oz-quota-slice']['libvirt-s390x-oz-0-2']
del CONFIG['libvirt-s390x-vpn-oz-quota-slice']['libvirt-s390x-oz-0-3']

# HCP on OZ lnxocp14 (dedicated): reuse former vpn-oz leases oz-3-0 through oz-3-3
CONFIG['libvirt-s390x-vpn-hcp-quota-slice']['libvirt-s390x-oz-3-0'] = 1
CONFIG['libvirt-s390x-vpn-hcp-quota-slice']['libvirt-s390x-oz-3-1'] = 1
CONFIG['libvirt-s390x-vpn-hcp-quota-slice']['libvirt-s390x-oz-3-2'] = 1
CONFIG['libvirt-s390x-vpn-hcp-quota-slice']['libvirt-s390x-oz-3-3'] = 1

# Heterogeneous on OZ lnxocp11: oz-0-2 → ARM; oz-0-3 + oz-0-1 → x86 VPN hetero (2 leases).
# Z control-plane + compute on lnxocp11; day-2 workers on akvmocp03 / xkvmocp08.
# GSM: arm64-0-0 ← oz-0-2; vpn-amd64-0-0 ← oz-0-3; vpn-amd64-0-1 ← oz-0-1.
# vpn-oz retains oz-0-0 on lnxocp11.

# IPv6 on OZ lnxocp12 (LPAR12): new 5th concurrent lease (vpn-oz keeps oz-1-0..oz-1-3).
# GSM: libvirt-s390x-vpn-ipv6-0-0 hostname/IPs on lnxocp12.

# Homogeneous amd64 (x-xx) on OZ xkvmocp08: full CP+compute (not day-2 of z-zx).
# GSM: libvirt-amd64-vpn-0-0 / 0-1 hostname/IPs on xkvmocp08. Bastion: sshd-10 / libvirt-10-xo.

# Orange zone (OZ) kubevirt06 (0) + kubevirt07 (1), 1 HA + 1 SNO lease each
for i in range(2):
    CONFIG['libvirt-s390x-vpn-virt-quota-slice']['libvirt-s390x-virt-{}-0'.format(i)] = 1
    CONFIG['libvirt-s390x-vpn-virt-sno-quota-slice']['libvirt-s390x-virt-sno-{}-0'.format(i)] = 1

for i in range(3):
    for j in range(4):
        CONFIG['libvirt-ppc64le-s2s-quota-slice']['libvirt-ppc64le-s2s-{}-{}'.format(i, j)] = 1
# Reserve one for internal debugging use
del CONFIG['libvirt-ppc64le-s2s-quota-slice']['libvirt-ppc64le-s2s-0-3']

for i in range(1):
    for j in range(4):
        CONFIG['power-s2s-quota-slice']['power-s2s-{}-{}'.format(i, j)] = 1
for i in range(3):
    CONFIG['nutanix-quota-slice']['nutanix-segment-{0:0>2}'.format(i)] = 1

for i in range(3):
    CONFIG['nutanix-qe-quota-slice']['nutanix-qe-segment-{0:0>2}'.format(i)] = 1

for i in range(3):
    CONFIG['nutanix-qe-dis-quota-slice']['nutanix-qe-dis-segment-{0:0>2}'.format(i)] = 1

for i in range(3):
    CONFIG['nutanix-qe-zone-quota-slice']['nutanix-qe-zone-segment-{0:0>2}'.format(i)] = 1

for i in range(3):
    CONFIG['nutanix-qe-gpu-quota-slice']['nutanix-qe-gpu-segment-{0:0>2}'.format(i)] = 1

for i in range(3):
    CONFIG['nutanix-qe-flow-quota-slice']['nutanix-qe-flow-segment-{0:0>2}'.format(i)] = 1

for i in range(2):
    CONFIG['openstack-osuosl-quota-slice']['openstack-osuosl-{0:0>2}'.format(i)] = 1

for i in range(4):
    CONFIG['openstack-ppc64le-quota-slice']['openstack-ppc64le-{0:0>2}'.format(i)] = 1

for i in range(10, 15):
    CONFIG['ovirt-quota-slice']['ovirt-{}'.format(i)] = 1

for i in range(1, 7):
    CONFIG['ovirt-upgrade-quota-slice']['ovirt-upgrade-{}'.format(i)] = 1

for i in [990,1169,1166,1164,1146]:
    CONFIG['vsphere-dis-2-quota-slice']['bcr01a.dal12.{}'.format(i)] = 1

for i in [871,991,1165,1154,1148,1140]:
    CONFIG['vsphere-connected-2-quota-slice']['bcr01a.dal12.{}'.format(i)] = 1

for i in range(0,2):
    CONFIG['vsphere-elastic-poc-quota-slice']['vsphere-elastic-poc-{}'.format(i)] = 1

for i in range(0,80):
    CONFIG['vsphere-elastic-quota-slice']['vsphere-elastic-{}'.format(i)] = 1

for i in range(4):
    CONFIG['powervs-3-quota-slice']['dal10-powervs-3-quota-slice-{}'.format(i)] = 1

for i in range(4):
    CONFIG['powervs-5-quota-slice']['mad02-powervs-5-quota-slice-{}'.format(i)] = 1

for i in range(4):
    CONFIG['powervs-6-quota-slice']['lon04-powervs-6-quota-slice-{}'.format(i)] = 1

for i in range(4):
    CONFIG['powervs-7-quota-slice']['lon06-powervs-7-quota-slice-{}'.format(i)] = 1

for i in range(4):
    CONFIG['powervs-8-quota-slice']['fran-powervs-8-quota-slice-{}'.format(i)] = 1

for i in range(2):
    CONFIG['powervs-9-quota-slice']['sao04-powervs-9-quota-slice-{}'.format(i)] = 1

for i in range(4):
    CONFIG['powervs-10-quota-slice']['dal14-powervs-10-quota-slice-{}'.format(i)] = 1

for i in range(2):
    CONFIG['powervs-ops-quota-slice']['lon06-powervs-ops-quota-slice-{}'.format(i)] = 1

for i in range(300):
    CONFIG['aro-hcp-test-msi-containers-dev']['aro-hcp-test-msi-containers-dev-{}'.format(i)] = 1
for i in range(150):
    CONFIG['aro-hcp-test-msi-containers-int']['aro-hcp-test-msi-containers-int-{}'.format(i)] = 1
    CONFIG['aro-hcp-test-msi-containers-stg']['aro-hcp-test-msi-containers-stg-{}'.format(i)] = 1
    CONFIG['aro-hcp-test-msi-containers-prod']['aro-hcp-test-msi-containers-prod-{}'.format(i)] = 1

# BEGIN ARO-HCP E2E SLOT RESOURCES
for i in range(5):
    CONFIG['aro-hcp-dev-shard0-slot']['aro-hcp-dev-shard0-slot-{i:0>2}'.format(i=i)] = 1
for i in range(5):
    CONFIG['aro-hcp-dev-shard1-slot']['aro-hcp-dev-shard1-slot-{i:0>2}'.format(i=i)] = 1
for i in range(5):
    CONFIG['aro-hcp-dev-shard2-slot']['aro-hcp-dev-shard2-slot-{i:0>2}'.format(i=i)] = 1
for i in range(5):
    CONFIG['aro-hcp-dev-shard3-slot']['aro-hcp-dev-shard3-slot-{i:0>2}'.format(i=i)] = 1
for i in range(2):
    CONFIG['aro-hcp-dev-shard5-slot']['aro-hcp-dev-shard5-slot-{i:0>2}'.format(i=i)] = 1
for i in range(2):
    CONFIG['aro-hcp-dev-shard6-slot']['aro-hcp-dev-shard6-slot-{i:0>2}'.format(i=i)] = 1
for i in range(2):
    CONFIG['aro-hcp-dev-shard7-slot']['aro-hcp-dev-shard7-slot-{i:0>2}'.format(i=i)] = 1
for i in range(2):
    CONFIG['aro-hcp-dev-shard8-slot']['aro-hcp-dev-shard8-slot-{i:0>2}'.format(i=i)] = 1
for i in range(2):
    CONFIG['aro-hcp-dev-shard9-slot']['aro-hcp-dev-shard9-slot-{i:0>2}'.format(i=i)] = 1
for i in range(2):
    CONFIG['aro-hcp-dev-shard10-slot']['aro-hcp-dev-shard10-slot-{i:0>2}'.format(i=i)] = 1
for i in range(2):
    CONFIG['aro-hcp-dev-hypershift-westus3-slot']['aro-hcp-dev-hypershift-westus3-slot-{i:0>2}'.format(i=i)] = 1
for i in range(30):
    CONFIG['aro-hcp-dev-shard4-slot']['aro-hcp-dev-shard4-slot-{i:0>2}'.format(i=i)] = 1
for i in range(30):
    CONFIG['aro-hcp-dev-xs-hypershift-slot']['aro-hcp-dev-xs-hypershift-slot-{i:0>2}'.format(i=i)] = 1
for i in range(1):
    CONFIG['aro-hcp-int-westus3-shard0-slot']['aro-hcp-int-westus3-shard0-slot-{i:0>2}'.format(i=i)] = 1
for i in range(5):
    CONFIG['aro-hcp-int-capz-slot']['aro-hcp-int-capz-slot-{i:0>2}'.format(i=i)] = 1
for i in range(3):
    CONFIG['aro-hcp-prod-shard0-slot']['aro-hcp-prod-shard0-slot-{i:0>2}'.format(i=i)] = 1
for i in range(3):
    CONFIG['aro-hcp-prod-shard1-slot']['aro-hcp-prod-shard1-slot-{i:0>2}'.format(i=i)] = 1
for i in range(3):
    CONFIG['aro-hcp-prod-shard2-slot']['aro-hcp-prod-shard2-slot-{i:0>2}'.format(i=i)] = 1
for i in range(3):
    CONFIG['aro-hcp-prod-shard3-slot']['aro-hcp-prod-shard3-slot-{i:0>2}'.format(i=i)] = 1
for i in range(3):
    CONFIG['aro-hcp-prod-shard4-slot']['aro-hcp-prod-shard4-slot-{i:0>2}'.format(i=i)] = 1
for i in range(3):
    CONFIG['aro-hcp-prod-shard5-slot']['aro-hcp-prod-shard5-slot-{i:0>2}'.format(i=i)] = 1
for i in range(5):
    CONFIG['aro-hcp-prod-capz-slot']['aro-hcp-prod-capz-slot-{i:0>2}'.format(i=i)] = 1
for i in range(4):
    CONFIG['aro-hcp-prod-testtenant-slot']['aro-hcp-prod-testtenant-slot-{i:0>2}'.format(i=i)] = 1
for i in range(1):
    CONFIG['aro-hcp-stg-shard0-slot']['aro-hcp-stg-shard0-slot-{i:0>2}'.format(i=i)] = 1
for i in range(1):
    CONFIG['aro-hcp-stg-shard1-slot']['aro-hcp-stg-shard1-slot-{i:0>2}'.format(i=i)] = 1
for i in range(5):
    CONFIG['aro-hcp-stg-capz-slot']['aro-hcp-stg-capz-slot-{i:0>2}'.format(i=i)] = 1
for i in range(94):
    CONFIG['aro-hcp-dev-infrastructure-identities']['aro-hcp-dev-infrastructure-identities-{i:0>2}'.format(i=i)] = 1
# END ARO-HCP E2E SLOT RESOURCES

CLUSTER_PROFILE_SETS_CONFIG = {
    'openshift-org-aws': {
        'aws': {
            'install': 50,
            'quota': CONFIG['aws-quota-slice'],
        },
        'aws-2': {
            'install': 50,
            'quota': CONFIG['aws-2-quota-slice'],
        },
        'aws-3': {
            'install': 50,
            'quota': CONFIG['aws-3-quota-slice'],
        },
        'aws-4': {
            'install': 50,
            'quota': CONFIG['aws-4-quota-slice'],
        },
    },
    'openshift-org-azure': {
        'azure-2': {
            'install': 50,
            'quota': CONFIG['azure-2-quota-slice'],
        },
        'azure4': {
            'install': 50,
            'quota': CONFIG['azure4-quota-slice'],
        },
    },
    # Combined amd64+arm64 slots per project are capped by the GCP IAM
    # policy member limit, not by capacity. See OCPBUGS-132746.
    'openshift-org-gcp': {
        'gcp': {
            'install': 50,
            'quota': {
                'us-central1': 25,
                'us-east1': 20,
                'us-east4': 5,
                'us-west1': 5,
            },
        },
        'gcp-openshift-gce-devel-ci-2': {
            'install': 50,
            'quota': {
                'us-central1': 20,
                'us-east1': 15,
                'us-east4': 12,
                'us-west1': 13,
            },
        },
        'gcp-3': {
            'install': 50,
            'quota': {
                'us-central1': 20,
                'us-east1': 15,
                'us-east4': 12,
                'us-west1': 13,
            },
        },
    },
    'openshift-org-gcp-arm64': {
        'gcp': {
            'install': 50,
            'quota': {
                'us-central1': 20,
            },
        },
        'gcp-openshift-gce-devel-ci-2': {
            'install': 50,
            'quota': {
                'us-central1': 15,
            },
        },
        'gcp-3': {
            'install': 50,
            'quota': {
                'us-central1': 15,
            },
        },
    },
}

def cluster_profile_set_resources(clusterProfileSets):
    def profile_set_resource(profileSet, profileSetData):
        cps_resource = {
            'type': f'{profileSet}-quota-slice',
            'state': 'free',
            'names': [],
        }

        max_count = sum(map(lambda profileData: sum(profileData['regions'].values()) if 'regions' in profileData else 0, profileSetData.values()))
        width = len(str(max_count-1))
        counter = 0
        for profile, profileData in sorted(profileSetData.items()):
            if not 'quota' in profileData:
                continue
            for region, regionCount in sorted(profileData['quota'].items()):
                cps_resource['names'].extend([f'{profile}--{region}--{profileSet}-quota-slice-{counter+i:0>{width}}' for i in range(regionCount)])
                counter += regionCount

        yield cps_resource

    def install_resource(profileSet, profile, profileData):
        if not 'install' in profileData:
            return

        install_resource = {
            'type': f'{profileSet}--{profile}--install-quota-slice',
            'state': 'free'
        }
        installCount = profileData['install']
        width = len(str(installCount-1))
        install_resource['names'] = [f'{profileSet}--{profile}--install-quota-slice-{i:0>{width}}' for i in range(installCount)]
        yield install_resource

    resources = []
    for profileSet, profileSetData in sorted(clusterProfileSets.items()):
        resources.extend(profile_set_resource(profileSet, profileSetData))
        for profile, profileData in sorted(profileSetData.items()):
            resources.extend(install_resource(profileSet, profile, profileData))

    return resources

def generate_config():
    config = {
        'resources': [],
    }

    for typeName, data in sorted(CONFIG.items()):
        resource = {
            'type': typeName,
            'state': 'free',
        }
        if set(data.keys()) == {'default'}:
            resource['min-count'] = resource['max-count'] = data['default']
        else:
            resource['names'] = []
            for name, count in sorted(data.items()):
                if '--' in name:
                    raise ValueError('double-dashes are used internally, so {!r} is invalid'.format(name))
                if count > 1:
                    width = len(str(count-1))
                    resource['names'].extend(['{name}--{typeName}-{i:0>{width}}'.format(name=name,typeName=typeName, i=i, width=width) for i in range(count)])
                else:
                    resource['names'].append(name)
        config['resources'].append(resource)

    config['resources'].extend(cluster_profile_set_resources(CLUSTER_PROFILE_SETS_CONFIG))

    with open('_boskos.yaml', 'w') as f:
        f.write('# generated with generate-boskos.py; do not edit directly\n')
        yaml.dump(config, f, default_flow_style=False)

generate_config()
