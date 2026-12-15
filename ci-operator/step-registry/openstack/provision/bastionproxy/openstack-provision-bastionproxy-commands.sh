#!/usr/bin/env bash

set -o nounset
set -o errexit
set -o pipefail

if [[ "$CONFIG_TYPE" != *"proxy"* ]]; then
    echo "Skipping step due to CONFIG_TYPE not matching proxy."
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
MACHINES_NET_ID=$(<"${SHARED_DIR}"/MACHINES_NET_ID)
MACHINES_SUBNET_ID=$(<"${SHARED_DIR}"/MACHINES_SUBNET_ID)
MACHINES_SUBNET_RANGE=$(<"${SHARED_DIR}"/MACHINES_SUBNET_RANGE)
OPENSTACK_EXTERNAL_NETWORK="${OPENSTACK_EXTERNAL_NETWORK:-$(<"${SHARED_DIR}/OPENSTACK_EXTERNAL_NETWORK")}"
BASTION_FLAVOR="${BASTION_FLAVOR:-$(<"${SHARED_DIR}/BASTION_FLAVOR")}"
BASTION_USER=${BASTION_USER:-cloud-user}
API_IP=$(<"${SHARED_DIR}"/API_IP)
INGRESS_IP=$(<"${SHARED_DIR}"/INGRESS_IP)

if [[ -f "${SHARED_DIR}/squid-credentials.txt" ]]; then
    echo "A proxy job that has squid-credentials already will need a public floating IP to work in CI, overriding OPENSTACK_EXTERNAL_NETWORK to be the public proxy network."
    OPENSTACK_EXTERNAL_NETWORK="${OPENSTACK_EXTERNAL_NETWORK}-proxy"
    if ! openstack network show "${OPENSTACK_EXTERNAL_NETWORK}" >/dev/null; then
	echo "ERROR: External network for the proxy does not exist: ${OPENSTACK_EXTERNAL_NETWORK}"
	exit 1
    fi 
fi

if ! openstack image show $BASTION_IMAGE >/dev/null; then
		echo "ERROR: Bastion image does not exist: $BASTION_IMAGE"
		exit 1
fi

if ! openstack flavor show $BASTION_FLAVOR >/dev/null; then
		echo "ERROR: Bastion flavor does not exist: $BASTION_FLAVOR"
		exit 1
fi

openstack keypair create --public-key ${CLUSTER_PROFILE_DIR}/ssh-publickey bastionproxy-${CLUSTER_NAME}-${CONFIG_TYPE} >/dev/null
>&2 echo "Created keypair: bastionproxy-${CLUSTER_NAME}-${CONFIG_TYPE}"

sg_id="$(openstack security group create -f value -c id bastionproxy-${CLUSTER_NAME}-${CONFIG_TYPE} \
  --description "Bastion security group for $CLUSTER_NAME")"
>&2 echo "Created bastion security group for ${CLUSTER_NAME}: ${sg_id}"
openstack security group rule create --ingress --protocol tcp --dst-port 22 --description "${CLUSTER_NAME} SSH" "$sg_id" >/dev/null
openstack security group rule create --ingress --protocol udp --dst-port 53 --description "${CLUSTER_NAME} DNS" "$sg_id" >/dev/null
openstack security group rule create --ingress --protocol udp --dst-port 123 --description "${CLUSTER_NAME} NTP" "$sg_id" >/dev/null
openstack security group rule create --ingress --protocol tcp --dst-port 3128 --remote-ip 0.0.0.0/0 --description "${CLUSTER_NAME} squid" "$sg_id" >/dev/null
openstack security group rule create --ingress --protocol tcp --dst-port 3130 --remote-ip 0.0.0.0/0 --description "${CLUSTER_NAME} squid" "$sg_id" >/dev/null
if [[ "$CONFIG_TYPE" == *"externallb"* ]]; then
  openstack security group rule create --ingress --protocol tcp --dst-port 6443 --description "OCP API" "$sg_id" >/dev/null
  openstack security group rule create --ingress --protocol tcp --dst-port 80 --description "OCP Ingress HTTP" "$sg_id" >/dev/null
  openstack security group rule create --ingress --protocol tcp --dst-port 443 --description "OCP Ingress HTTPS" "$sg_id" >/dev/null
  openstack security group rule create --ingress --protocol tcp --dst-port 22623 --description "OCP Machine Config Server" "$sg_id" >/dev/null
fi
>&2 echo "Created necessary security group rules in ${sg_id}"

server_params=" --image $BASTION_IMAGE --flavor $BASTION_FLAVOR \
  --security-group $sg_id --key-name bastionproxy-${CLUSTER_NAME}-${CONFIG_TYPE}"

if [[ -f ${SHARED_DIR}"/BASTION_NET_ID" ]]; then
  BASTION_NET_ID=$(<"${SHARED_DIR}"/BASTION_NET_ID)
  server_params+=" --network $BASTION_NET_ID"
fi

PROXY_PORT_ID="$(openstack port create --security-group $sg_id --fixed-ip subnet=$MACHINES_SUBNET_ID,ip-address=$PROXY_INTERFACE --network $MACHINES_NET_ID $CLUSTER_NAME-proxy -f value -c id)"
>&2 echo "Created port $CLUSTER_NAME-proxy: ${PROXY_PORT_ID}"
echo ${PROXY_PORT_ID}>${SHARED_DIR}/PROXY_PORT_ID

server_params+=" --port $PROXY_PORT_ID"

server_id="$(openstack server create -f value -c id $server_params \
		"bastionproxy-$CLUSTER_NAME-${CONFIG_TYPE}")"
>&2 echo "Created nova server bastionproxy-${CLUSTER_NAME}-${CONFIG_TYPE}: ${server_id}"

bastion_fip="$(openstack floating ip create -f value -c floating_ip_address \
		--description "bastionproxy $CLUSTER_NAME FIP" \
		--tag bastionproxy-$CLUSTER_NAME \
		"$OPENSTACK_EXTERNAL_NETWORK")"
>&2 echo "Created floating IP ${bastion_fip}"
>&2 openstack server add floating ip "$server_id" "$bastion_fip"
echo ${bastion_fip} >> ${SHARED_DIR}/DELETE_FIPS
echo ${bastion_fip} > ${SHARED_DIR}/BASTION_FIP
echo ${BASTION_USER} > ${SHARED_DIR}/BASTION_USER
cp ${SHARED_DIR}/DELETE_FIPS ${ARTIFACT_DIR}

if [[ "${CONFIG_TYPE}" == *"externallb"* ]]; then
  PROXY_MAC_ADDRESS="$(openstack port show -f value -c mac_address $PROXY_PORT_ID)"
  echo "Configuring port $PROXY_PORT_ID with allowed addresses $API_IP and $INGRESS_IP"
  openstack port set --no-allowed-address --allowed-address ip-address=$API_IP,mac-address=$PROXY_MAC_ADDRESS --allowed-address ip-address=$INGRESS_IP,mac-address=$PROXY_MAC_ADDRESS $PROXY_PORT_ID
  cp ${SHARED_DIR}/BASTION_FIP ${SHARED_DIR}/LB_HOST
  cp ${SHARED_DIR}/BASTION_USER ${SHARED_DIR}/LB_USER
fi


# configure the local container environment to have the correct SSH configuration
if ! whoami &> /dev/null; then
    if [[ -w /etc/passwd ]]; then
        echo "${BASTION_USER}:x:$(id -u):0:${BASTION_USER} user:${HOME}:/sbin/nologin" >> /etc/passwd
    fi
fi

# shellcheck disable=SC2140
SSH_ARGS="-o ConnectTimeout=10 -o "StrictHostKeyChecking=no" -i ${CLUSTER_PROFILE_DIR}/ssh-privatekey"
SSH_CMD="ssh $SSH_ARGS $BASTION_USER@$bastion_fip"
SCP_CMD="scp $SSH_ARGS"

#if ! retry 60 5 $SSH_CMD uname -a >/dev/null; then
if ! retry 60 5 $SSH_CMD uname -a; then
		echo "ERROR: Bastion proxy is not reachable via $bastion_fip - check logs:"
    openstack console log show ${server_id}
		exit 1
fi

PASSWORD="$(< /var/run/bastionproxy/secret)"
SQUID_AUTH="${CLUSTER_NAME}:${PASSWORD}"
echo ${SQUID_AUTH}>${SHARED_DIR}/SQUID_AUTH

MACHINES_GATEWAY_IP=""
SQUID_IP=$bastion_fip
if [[ "${CONFIG_TYPE}" == *"proxy"* ]]; then
  SQUID_IP=$PROXY_INTERFACE
  echo ${PROXY_INTERFACE}>${SHARED_DIR}/PROXY_INTERFACE
  openstack subnet set --no-dns-nameservers --dns-nameserver ${PROXY_INTERFACE} ${MACHINES_SUBNET_ID}
  if [[ "${NETWORK_TYPE}" == "OVNKubernetes" ]]; then
    openstack subnet set --gateway ${PROXY_INTERFACE} ${MACHINES_SUBNET_ID}
  fi
  echo "Subnet ${MACHINES_SUBNET_ID} was updated to use ${SQUID_IP} as DNS server"
  if [[ "${NETWORK_TYPE}" == "Kuryr" ]]; then
    MACHINES_GATEWAY_IP="$(openstack subnet show -c gateway_ip -f value $MACHINES_SUBNET_ID)"
    echo "Subnet ${MACHINES_SUBNET_ID} has ${MACHINES_GATEWAY_IP} as gateway"
  fi
fi

echo "Deploying squid on $SQUID_IP"

>&2 cat << EOF > $WORK_DIR/deploy_squid.sh
#!/usr/bin/env bash
set -e
sudo dnf install -y squid dnsmasq chrony

sudo bash -c "cat << EOF >> /etc/dnsmasq.conf
listen-address=${SQUID_IP}
# The nodes cannot reach a public NTP server: point the pool name their stock
# chrony.conf already uses at this host, which serves NTP on udp/123.
address=/2.rhel.pool.ntp.org/${SQUID_IP}
EOF"

sudo bash -c "cat << EOF > /etc/squid/squid.conf
acl localnet src all
acl Safe_ports port 80
acl Safe_ports port 443
acl Safe_ports port 1025-65535
http_port 3128
https_port 3130 cert=/etc/squid/certs/domain.crt key=/etc/squid/certs/domain.key cafile=/etc/squid/certs/domain.crt
# Leave coredumps in the first cache dir
coredump_dir /var/spool/squid
auth_param basic program /usr/lib64/squid/basic_ncsa_auth /etc/squid/htpasswd
auth_param basic children 5
auth_param basic realm Squid Basic Authentication
auth_param basic credentialsttl 2 hours
acl auth_users proxy_auth REQUIRED
http_access deny !auth_users
http_access deny !Safe_ports
http_access allow localnet
http_access deny all
EOF"

sudo mkdir -p /etc/squid/certs
cd /etc/squid/certs
sudo openssl req -newkey rsa:4096 -nodes -sha256 -keyout domain.key -x509 -days 1 \
 -addext "subjectAltName = IP:$SQUID_IP" -subj "/C=US/ST=Denial/L=Springfield/O=RedHat/CN=shiftstack.com" -out domain.crt
sudo cp /etc/squid/certs/domain.crt /etc/pki/ca-trust/source/anchors/domain.crt
sudo update-ca-trust
sudo yum install -y httpd-tools
sudo htpasswd -bBc /etc/squid/htpasswd $CLUSTER_NAME $PASSWORD

sudo systemctl start squid
sudo systemctl start dnsmasq

# Serve NTP to the cluster nodes: their only route out is this host, which does
# not forward, so they cannot reach a public NTP server themselves.
echo "allow ${MACHINES_SUBNET_RANGE}" | sudo tee -a /etc/chrony.conf >/dev/null
sudo systemctl restart chronyd
EOF

if [[ $MACHINES_GATEWAY_IP != "" ]]; then
  cat >> $WORK_DIR/deploy_squid.sh <<EOL
#To reach the Pods Network it needs to go through the internal Router.
#The 10.128.0.0/14 is the default Pods subnet pool CIDR.
sudo ip route add 10.128.0.0/14 via $MACHINES_GATEWAY_IP
EOL
fi

$SCP_CMD $WORK_DIR/deploy_squid.sh $BASTION_USER@$bastion_fip:/tmp
$SSH_CMD chmod +x /tmp/deploy_squid.sh
$SSH_CMD bash -c /tmp/deploy_squid.sh
$SCP_CMD $BASTION_USER@$bastion_fip:/etc/squid/certs/domain.crt ${SHARED_DIR}/

# TODO: Remove this workaround once the installer's OpenStack bootstrap Ignition
# shim honours additionalTrustBundle for HTTPS proxy trust independently of cacert.
# For now the cloud CA bundle must also contain the proxy CA. Select only the
# cloud's required system roots: the full trust store exceeds Nova's user-data limit.
if [[ ! -f "${SHARED_DIR}/osp-ca.crt" ]]; then
  (
    ca_workdir=$(mktemp -d)

    # Unlike "service list" or "endpoint list", catalog reads the authenticated
    # user's token catalog and does not require Keystone administrator privileges.
    openstack catalog list -f json > "$ca_workdir/catalog.json"
    openstack configuration show -f json -c region_name -c auth.auth_url > "$ca_workdir/config.json"
    region=$(jq -r '.region_name // ""' "$ca_workdir/config.json")
    jq -r --arg region "$region" '
      .[].Endpoints[] | select(.interface == "public") |
      select($region == "" or (.region // .region_id) == $region) | .url
    ' "$ca_workdir/catalog.json" > "$ca_workdir/urls"
    jq -er '."auth.auth_url"' "$ca_workdir/config.json" >> "$ca_workdir/urls"

    # Retain only HTTPS authorities, including explicit ports and bracketed IPv6.
    while IFS= read -r url; do
      [[ $url != https://* ]] && continue
      authority=${url#https://}
      authority=${authority%%[/?#]*}
      if [[ $authority =~ ^(\[[0-9a-fA-F:.]+\]|[[:alnum:]._-]+)(:([0-9]+))?$ ]]; then
        printf '%s %s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[3]:-443}"
      else
        echo "Invalid public OpenStack endpoint authority" >&2
        exit 1
      fi
    done < "$ca_workdir/urls" | sort -u > "$ca_workdir/endpoints"
    if [[ ! -s "$ca_workdir/endpoints" ]]; then
      echo "No HTTPS OpenStack endpoints found" >&2
      exit 1
    fi

    # Split only the locally trusted roots. Never trust a certificate merely
    # because an endpoint sent it; servers normally omit their root certificate.
    awk -v directory="$ca_workdir" '
      /-----BEGIN CERTIFICATE-----/ { file = sprintf("%s/root-%04d.pem", directory, ++count) }
      file { print > file }
      /-----END CERTIFICATE-----/ { close(file); file = "" }
    ' /etc/pki/tls/certs/ca-bundle.crt
    roots=("$ca_workdir"/root-*.pem)
    if [[ ! -f ${roots[0]} ]]; then
      echo "No system CA roots found" >&2
      exit 1
    fi
    touch "$ca_workdir/selected.pem"
    root_count=0
    endpoint_count=0
    while read -r authority port; do
      host=${authority#\[}
      host=${host%\]}
      if ! timeout 30s openssl s_client -connect "$authority:$port" -servername "$host" \
          -showcerts </dev/null > "$ca_workdir/peer.pem" 2> "$ca_workdir/peer.log"; then
        echo "Failed to retrieve an OpenStack endpoint certificate chain" >&2
        exit 1
      fi
      rm -f "$ca_workdir/leaf.pem" "$ca_workdir/intermediates.pem"
      awk -v directory="$ca_workdir" '
        /-----BEGIN CERTIFICATE-----/ {
          file = directory (++count == 1 ? "/leaf.pem" : "/intermediates.pem")
        }
        file { print >> file }
        /-----END CERTIFICATE-----/ { close(file); file = "" }
      ' "$ca_workdir/peer.pem"
      if [[ ! -s "$ca_workdir/leaf.pem" ]]; then
        echo "OpenStack endpoint did not provide a certificate" >&2
        exit 1
      fi

      verify_args=(-purpose sslserver -verify_hostname "$host")
      if [[ $host == *:* || $host =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then
        verify_args=(-purpose sslserver -verify_ip "$host")
      fi
      if [[ -s "$ca_workdir/intermediates.pem" ]]; then
        verify_args+=(-untrusted "$ca_workdir/intermediates.pem")
      fi
      verify_endpoint() {
        # -trusted disables default trust sources, so success identifies a root
        # in the supplied file, not an unrelated certificate from the system store.
        openssl verify -trusted "$1" "${verify_args[@]}" "$ca_workdir/leaf.pem" >/dev/null 2>&1
      }
      if ! verify_endpoint "$ca_workdir/selected.pem"; then
        verified=false
        for root in "${roots[@]}"; do
          if verify_endpoint "$root"; then
            cat "$root" >> "$ca_workdir/selected.pem"
            root_count=$((root_count + 1))
            verified=true
            break
          fi
        done
        if [[ $verified != true ]]; then
          echo "OpenStack endpoint certificate is not verifiable with system roots" >&2
          exit 1
        fi
      fi
      endpoint_count=$((endpoint_count + 1))
    done < "$ca_workdir/endpoints"
    cat "$ca_workdir/selected.pem" > "${SHARED_DIR}/osp-ca.crt"
    echo "Selected $root_count system CA roots for $endpoint_count OpenStack endpoints"
    rm -rf "$ca_workdir"
  )
fi
printf '\n' >> "${SHARED_DIR}/osp-ca.crt"
cat "${SHARED_DIR}/domain.crt" >> "${SHARED_DIR}/osp-ca.crt"
yq --yaml-output --in-place ".clouds.\"${OS_CLOUD}\".cacert = \"${SHARED_DIR}/osp-ca.crt\"" "${OS_CLIENT_CONFIG_FILE}"

echo "Bastion proxy is ready!"

# Extra UserManaged LB VM/FIP when EXTERNAL_LB_COUNT>=2. Squid stays on primary only.
if [[ "${CONFIG_TYPE}" == *"externallb"* && "${EXTERNAL_LB_COUNT:-1}" -ge 2 ]]; then
  if [[ "${EXTERNAL_LB_COUNT}" -gt 2 ]]; then
    echo "ERROR: EXTERNAL_LB_COUNT=${EXTERNAL_LB_COUNT} is not supported yet (max 2)"
    exit 1
  fi

  ADDITIONAL_LB_INTERFACE="${ADDITIONAL_LB_INTERFACE:-172.16.0.6}"
  LB2_NAME="bastionproxy-${CLUSTER_NAME}-${CONFIG_TYPE}-2"
  LB2_PORT_NAME="${CLUSTER_NAME}-proxy-2"

  echo "Provisioning additional LB endpoint ${LB2_NAME} (EXTERNAL_LB_COUNT=${EXTERNAL_LB_COUNT})"

  lb2_port_id="$(openstack port create --security-group $sg_id \
    --fixed-ip subnet=$MACHINES_SUBNET_ID,ip-address=$ADDITIONAL_LB_INTERFACE \
    --network $MACHINES_NET_ID $LB2_PORT_NAME -f value -c id)"
  >&2 echo "Created port ${LB2_PORT_NAME}: ${lb2_port_id}"
  echo "${lb2_port_id}" > "${SHARED_DIR}/PROXY_PORT_ID_2"

  lb2_server_params=" --image $BASTION_IMAGE --flavor $BASTION_FLAVOR \
    --security-group $sg_id --key-name bastionproxy-${CLUSTER_NAME}-${CONFIG_TYPE}"
  if [[ -f ${SHARED_DIR}"/BASTION_NET_ID" ]]; then
    lb2_server_params+=" --network $BASTION_NET_ID"
  fi
  lb2_server_params+=" --port $lb2_port_id"

  lb2_server_id="$(openstack server create -f value -c id $lb2_server_params "${LB2_NAME}")"
  >&2 echo "Created nova server ${LB2_NAME}: ${lb2_server_id}"
  echo "${LB2_NAME}" > "${SHARED_DIR}/BASTION_SERVER_2"

  lb2_fip="$(openstack floating ip create -f value -c floating_ip_address \
    --description "bastionproxy $CLUSTER_NAME LB2 FIP" \
    --tag bastionproxy-$CLUSTER_NAME \
    "$OPENSTACK_EXTERNAL_NETWORK")"
  >&2 echo "Created floating IP ${lb2_fip} for ${LB2_NAME}"
  # Record before attach so cleanup works if attach fails.
  echo "${lb2_fip}" >> "${SHARED_DIR}/DELETE_FIPS"
  printf '%s\n%s\n' "$(<"${SHARED_DIR}/BASTION_FIP")" "${lb2_fip}" > "${SHARED_DIR}/LB_HOSTS"
  printf '%s\n%s\n' "${PROXY_INTERFACE}" "${ADDITIONAL_LB_INTERFACE}" > "${SHARED_DIR}/LB_PRIVATE_IPS"
  cp "${SHARED_DIR}/DELETE_FIPS" "${ARTIFACT_DIR}"
  cp "${SHARED_DIR}/LB_HOSTS" "${ARTIFACT_DIR}"
  cp "${SHARED_DIR}/LB_PRIVATE_IPS" "${ARTIFACT_DIR}"
  >&2 openstack server add floating ip "$lb2_server_id" "$lb2_fip"

  LB2_MAC_ADDRESS="$(openstack port show -f value -c mac_address $lb2_port_id)"
  echo "Configuring port $lb2_port_id with allowed addresses $API_IP and $INGRESS_IP"
  openstack port set --no-allowed-address \
    --allowed-address ip-address=$API_IP,mac-address=$LB2_MAC_ADDRESS \
    --allowed-address ip-address=$INGRESS_IP,mac-address=$LB2_MAC_ADDRESS \
    $lb2_port_id

  SSH_CMD_LB2="ssh $SSH_ARGS $BASTION_USER@$lb2_fip"
  if ! retry 60 5 $SSH_CMD_LB2 uname -a; then
    echo "ERROR: Additional LB is not reachable via $lb2_fip - check logs:"
    openstack console log show "${lb2_server_id}"
    exit 1
  fi

  echo "Additional LB endpoint is ready: ${lb2_fip}"
  echo "LB_HOSTS:"
  cat "${SHARED_DIR}/LB_HOSTS"
fi
