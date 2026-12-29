#!/usr/bin/env bash

set -o nounset
set -o errexit
set -o pipefail

if [[ "$CONFIG_TYPE" != *"singlestackv6"* ]]; then
    echo "Skipping step due to CONFIG_TYPE not matching singlestackv6."
    exit 0
fi

retry() {
    local retries=$1
    local time=$2
    shift 2

    local count=0
    until "$@"; do
      exit=$?
      count=$(($count + 1))
      if [ $count -lt $retries ]; then
        sleep $time
      else
        return $exit
      fi
    done
    return 0
}

export OS_CLIENT_CONFIG_FILE="${SHARED_DIR}/clouds.yaml"
WORK_DIR=${WORK_DIR:-$(mktemp -d -t shiftstack-ci-XXXXXXXXXX)}
CLUSTER_NAME=$(<"${SHARED_DIR}"/CLUSTER_NAME)
CONTROL_PLANE_NETWORK="${CONTROL_PLANE_NETWORK:-$(<"${SHARED_DIR}/CONTROL_PLANE_NETWORK")}"
CONTROL_PLANE_SUBNET_V6="${CONTROL_PLANE_SUBNET_V6:-$(<"${SHARED_DIR}/CONTROL_PLANE_SUBNET_V6")}"
BASTION_FLAVOR="${BASTION_FLAVOR:-$(<"${SHARED_DIR}/BASTION_FLAVOR")}"
BASTION_USER=${BASTION_USER:-cloud-user}

if ! openstack image show $BASTION_IMAGE >/dev/null; then
		echo "ERROR: Bastion image does not exist: $BASTION_IMAGE"
		exit 1
fi

if ! openstack flavor show $BASTION_FLAVOR >/dev/null; then
		echo "ERROR: Bastion flavor does not exist: $BASTION_FLAVOR"
		exit 1
fi

# The cluster nodes live on this IPv6 subnet, which has no route to a public
# NTP server.
MACHINES_SUBNET_V6_CIDR="$(openstack subnet show -f value -c cidr "${CONTROL_PLANE_SUBNET_V6}")"
if [[ -z "${MACHINES_SUBNET_V6_CIDR}" ]]; then
		echo "ERROR: Could not find the CIDR of subnet ${CONTROL_PLANE_SUBNET_V6}"
		exit 1
fi

openstack keypair create --public-key ${CLUSTER_PROFILE_DIR}/ssh-publickey mirror-${CLUSTER_NAME}-${CONFIG_TYPE} >/dev/null
>&2 echo "Created keypair: mirror-${CLUSTER_NAME}-${CONFIG_TYPE}"

sg_id="$(openstack security group create -f value -c id mirror-${CLUSTER_NAME}-${CONFIG_TYPE} \
  --description "Mirror security group for $CLUSTER_NAME")"
>&2 echo "Created mirror security group for ${CLUSTER_NAME}: ${sg_id}"
openstack security group rule create --ingress --protocol tcp --dst-port 22 --description "${CLUSTER_NAME} SSH" "$sg_id" >/dev/null
openstack security group rule create --ingress --protocol tcp --ethertype IPv6 --remote-ip "::/0" --dst-port 5000 --description "${CLUSTER_NAME} mirror registry" "$sg_id" >/dev/null
openstack security group rule create --ingress --protocol udp --ethertype IPv6 --remote-ip "${MACHINES_SUBNET_V6_CIDR}" --dst-port 123 --description "${CLUSTER_NAME} NTP" "$sg_id" >/dev/null
>&2 echo "Created necessary security group rules in ${sg_id}"

server_params="--network $CONTROL_PLANE_NETWORK --image $BASTION_IMAGE --flavor $BASTION_FLAVOR \
  --security-group $sg_id --key-name mirror-${CLUSTER_NAME}-${CONFIG_TYPE} \
  --block-device source_type=blank,destination_type=volume,volume_size=70,delete_on_termination=true"

server_id="$(openstack server create --wait -f value -c id $server_params \
		"mirror-$CLUSTER_NAME-${CONFIG_TYPE}")"
>&2 echo "Created nova server mirror-${CLUSTER_NAME}-${CONFIG_TYPE}: ${server_id}"

IPV4_REGEX="((25[0-5]|(2[0-4]|1{0,1}[0-9]){0,1}[0-9])\.){3,3}(25[0-5]|(2[0-4]|1{0,1}[0-9]){0,1}[0-9])"
IPV6_REGEX="(([0-9a-fA-F]{1,4}:){7,7}[0-9a-fA-F]{1,4}|([0-9a-fA-F]{1,4}:){1,7}:|([0-9a-fA-F]{1,4}:){1,6}:[0-9a-fA-F]{1,4}|([0-9a-fA-F]{1,4}:){1,5}(:[0-9a-fA-F]{1,4}){1,2}|([0-9a-fA-F]{1,4}:){1,4}(:[0-9a-fA-F]{1,4}){1,3}|([0-9a-fA-F]{1,4}:){1,3}(:[0-9a-fA-F]{1,4}){1,4}|([0-9a-fA-F]{1,4}:){1,2}(:[0-9a-fA-F]{1,4}){1,5}|[0-9a-fA-F]{1,4}:((:[0-9a-fA-F]{1,4}){1,6})|:((:[0-9a-fA-F]{1,4}){1,7}|:)|fe80:(:[0-9a-fA-F]{0,4}){0,4}%[0-9a-zA-Z]{1,}|::(ffff(:0{1,4}){0,1}:){0,1}((25[0-5]|(2[0-4]|1{0,1}[0-9]){0,1}[0-9])\.){3,3}(25[0-5]|(2[0-4]|1{0,1}[0-9]){0,1}[0-9])|([0-9a-fA-F]{1,4}:){1,4}:((25[0-5]|(2[0-4]|1{0,1}[0-9]){0,1}[0-9])\.){3,3}(25[0-5]|(2[0-4]|1{0,1}[0-9]){0,1}[0-9]))"
mirror_ipv4="$(openstack server show -f value -c addresses mirror-$CLUSTER_NAME-${CONFIG_TYPE} | grep -oE $IPV4_REGEX)"
mirror_ipv6="$(openstack server show -f value -c addresses mirror-$CLUSTER_NAME-${CONFIG_TYPE} | grep -oE $IPV6_REGEX)"

# configure the local container environment to have the correct SSH configuration
if ! whoami &> /dev/null; then
    if [[ -w /etc/passwd ]]; then
        echo "${BASTION_USER}:x:$(id -u):0:${BASTION_USER} user:${HOME}:/sbin/nologin" >> /etc/passwd
    fi
fi

if [[ -f "${SHARED_DIR}/squid-credentials.txt" ]]; then
   proxy_host=$(yq -r ".clouds.${OS_CLOUD}.auth.auth_url" "$OS_CLIENT_CONFIG_FILE" | cut -d/ -f3 | cut -d: -f1)
   proxy_credentials=$(<"${SHARED_DIR}/squid-credentials.txt")
   echo "Using proxy $proxy_host for SSH connection"
else
  echo "Missing squid-credentials.txt file"
  exit 1
fi

ssh_via_proxy() {
    local command=$1
    ssh -o ConnectTimeout=10 -o StrictHostKeyChecking=no -i ${CLUSTER_PROFILE_DIR}/ssh-privatekey -o ProxyCommand="nc --proxy-auth ${proxy_credentials} --proxy ${proxy_host}:3128 %h %p" $BASTION_USER@$mirror_ipv4 "$command"
}

scp_via_proxy() {
    local src=$1
    local dest=$2
    scp -o ConnectTimeout=10 -o StrictHostKeyChecking=no -i ${CLUSTER_PROFILE_DIR}/ssh-privatekey -o ProxyCommand="nc --proxy-auth ${proxy_credentials} --proxy ${proxy_host}:3128 %h %p" $src $dest
}

if ! retry 60 5 ssh_via_proxy "uname -a"; then
		echo "ERROR: Bastion proxy is not reachable via $mirror_ipv4 - check logs:"
    openstack console log show ${server_id}
		exit 1
fi

MIRROR_REGISTRY_DNS_NAME="mirror-registry.${CLUSTER_NAME}.${BASE_DOMAIN}"
MIRROR_REGISTRY_CREDENTIALS=$(<"/var/run/vault/mirror-registry/registry_creds")
scp_via_proxy "/var/run/vault/mirror-registry/registry_creds_encrypted_htpasswd" $BASTION_USER@$mirror_ipv4:/tmp/htpasswd

echo "Deploying the mirror registry"
>&2 cat << EOF > $WORK_DIR/deploy_mirror.sh
#!/usr/bin/env bash
set -e
sudo mkfs.xfs /dev/vdc
sudo mkdir -p /opt/registry/{auth,certs,data}
sudo mount /dev/vdc /opt/registry/data
sudo openssl req -newkey rsa:4096 -nodes -sha256 -keyout /opt/registry/certs/domain.key -x509 -days 1 -subj "/CN=mirror-$CLUSTER_NAME-${CONFIG_TYPE}" -addext "subjectAltName=DNS:$MIRROR_REGISTRY_DNS_NAME,DNS:mirror-$CLUSTER_NAME-${CONFIG_TYPE}" -out /opt/registry/certs/domain.crt
sudo cp /opt/registry/certs/domain.crt /etc/pki/ca-trust/source/anchors/domain.crt   
sudo mv /tmp/htpasswd /opt/registry/auth/htpasswd
sudo update-ca-trust
sudo dnf install -y podman
sudo podman create --name registry -p 5000:5000 --net host \
    -e "REGISTRY_AUTH=htpasswd" \
    -e "REGISTRY_AUTH_HTPASSWD_PATH=/auth/htpasswd" \
    -e "REGISTRY_AUTH_HTPASSWD_REALM='Registry Realm'" \
    -v /opt/registry/auth:/auth:Z \
    -v /opt/registry/certs:/certs:Z \
    -v /opt/registry/data:/var/lib/registry:z \
    -e REGISTRY_HTTP_TLS_CERTIFICATE=/certs/domain.crt \
    -e REGISTRY_HTTP_TLS_KEY=/certs/domain.key \
    quay.io/libpod/registry:2.8.2
sudo podman start registry
curl -u "$MIRROR_REGISTRY_CREDENTIALS" --connect-timeout 5 --max-time 10 --retry 5 --retry-delay 0 --retry-max-time 40 https://mirror-$CLUSTER_NAME-${CONFIG_TYPE}:5000/v2/_catalog

# Serve NTP to the cluster nodes: they are IPv6-only and the IPv6 network has no
# route to a public NTP server, so chrony on the nodes never synchronises and
# NodeClockNotSynchronising fires. The mirror also has IPv4 egress, so it syncs
# from the public pool over IPv4 only. If even that is unreachable, "local
# stratum 10" still lets it serve its own (hypervisor-backed) clock, so the nodes
# stay synchronised to a common source.
sudo dnf install -y chrony
sudo tee /etc/chrony.conf >/dev/null << 'CHRONY'
pool 2.rhel.pool.ntp.org iburst ipv4
driftfile /var/lib/chrony/drift
makestep 1.0 3
rtcsync
allow ${MACHINES_SUBNET_V6_CIDR}
local stratum 10
logdir /var/log/chrony
CHRONY
sudo systemctl enable chronyd
sudo systemctl restart chronyd

if chronyc waitsync 12 0 0 5 >/dev/null; then
  echo "NTP: the mirror is synchronised to an upstream NTP server"
else
  echo "NTP: the mirror is not synchronised to an upstream NTP server after 60s; serving its local clock (local stratum 10) to the nodes"
fi
chronyc -n sources || true
chronyc -n tracking || true
EOF

scp_via_proxy $WORK_DIR/deploy_mirror.sh $BASTION_USER@$mirror_ipv4:/tmp
ssh_via_proxy "chmod +x /tmp/deploy_mirror.sh"
ssh_via_proxy "bash -c /tmp/deploy_mirror.sh"

echo "${MIRROR_REGISTRY_DNS_NAME}:5000" >"${SHARED_DIR}/mirror_registry_url"
scp_via_proxy $BASTION_USER@$mirror_ipv4:/opt/registry/certs/domain.crt ${SHARED_DIR}/additional_trust_bundle
echo $mirror_ipv4 > "${SHARED_DIR}/MIRROR_SSH_IP"
echo $mirror_ipv6 > "${SHARED_DIR}/MIRROR_REGISTRY_IP"

# Point the cluster nodes' chrony at the mirror. ipi-install-install copies
# ${SHARED_DIR}/manifest_*.yml into the install manifests, so this applies from
# the nodes' first boot.
chrony_conf_b64="$(base64 -w0 << EOF
server ${mirror_ipv6} iburst
driftfile /var/lib/chrony/drift
makestep 1.0 3
rtcsync
logdir /var/log/chrony
EOF
)"
for role in master worker; do
  cat > "${SHARED_DIR}/manifest_99-${role}-chrony-mirror.yml" << EOF
apiVersion: machineconfiguration.openshift.io/v1
kind: MachineConfig
metadata:
  name: 99-${role}-chrony-mirror
  labels:
    machineconfiguration.openshift.io/role: ${role}
spec:
  config:
    ignition:
      version: 3.2.0
    storage:
      files:
      - path: /etc/chrony.conf
        mode: 420
        overwrite: true
        contents:
          source: data:text/plain;charset=utf-8;base64,${chrony_conf_b64}
EOF
done
echo "Configured the cluster nodes to use NTP server ${mirror_ipv6}"

echo "Mirror is ready!"
