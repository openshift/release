#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# Rosa-scoped variant of the shared ignition-bastionhost step for the
# rosa-e2e proxy row (ROSAENG-63352). The shared step unconditionally reads
# ${CLUSTER_PROFILE_DIR}/ssh-publickey, which the rosa-e2e cluster profiles
# do not carry (they hold only rosa CLI credentials), and there is no
# rosa-owned long-lived CI SSH key to add to the profile's GSM group. The
# bastion of this workflow is only used as an egress proxy (squid on
# 3128/3129), so this step generates a job-scoped SSH keypair instead:
# the public key lands in the ignition, the private key stays in
# ${SHARED_DIR}/bastion_ssh_privatekey for the lifetime of the job.
#
# The proxy credentials and the TLS material for the CONNECT port come from
# the same openshift-qe vault groups that aws-provision-bastionhost (which
# consumes the ignition built here and publishes proxy_private_url and
# proxy_public_url) uses, so the emitted proxy URLs keep working unchanged.
# The mirror-registry and rsyncd services of the shared step are omitted:
# the rosa-e2e proxy row does not use them.

workdir=$(mktemp -d)

CLUSTER_NAME="${NAMESPACE}-${UNIQUE_HASH}"
bastion_ignition_file="${workdir}/${CLUSTER_NAME}-bastion.ign"

function patch_ignition_file()
{
  local base_ignition=$1
  local patch_ignition=$2
  t=$(mktemp)
  # jq deepmerge
  # https://stackoverflow.com/questions/53661930/jq-recursively-merge-objects-and-concatenate-arrays
  jq -s 'def deepmerge(a;b):
  reduce b[] as $item (a;
    reduce ($item | keys_unsorted[]) as $key (.;
      $item[$key] as $val | ($val | type) as $type | .[$key] = if ($type == "object") then
        deepmerge({}; [if .[$key] == null then {} else .[$key] end, $val])
      elif ($type == "array") then
        (.[$key] + $val | unique)
      else
        $val
      end)
    );
  deepmerge({}; .)' "${base_ignition}" "${patch_ignition}" > "${t}"
  mv "${t}" "${base_ignition}"
  rm -f "${t}"
}

# base ignition
cat > "${bastion_ignition_file}" << EOF
{
  "ignition": {
    "config": {},
    "security": {
      "tls": {}
    },
    "timeouts": {},
    "version": "3.0.0"
  },
  "passwd": {
    "users": [
      {
        "name": "core",
        "sshAuthorizedKeys": []
      }
    ]
  },
  "storage": {
    "files": [
    ],
    "directories": [
    ]
  },
  "systemd": {
    "units": [
      {
        "enabled": false,
        "mask": true,
        "name": "zincati.service"
      }
    ]
  }
}
EOF


# ----------------------------------------------------------------
# PROXY ignition
# /srv/squid/etc/passwords
# /srv/squid/etc/mime.conf
# /srv/squid/etc/squid.conf
# /srv/squid/log/
# /srv/squid/cache
# ----------------------------------------------------------------

# Some websites (e.g: the backend of central ci registry) support dual-stack
# dns. When accessing these websites via proxy, if the proxy server does not
# have ipv6 outgoing capacity, the access probably timeout. Though the proxy
# configuration support failover, that would result in instablity for clients
# when the failover did not happen yet. So here make the proxy use ipv4 to
# resolve the dual-stack websites as the default behavior.

if [[ "$IP_FAMILY" == *"DualStackIPv6Primary"* ]]; then
    # when no setting, ipv6 DNS is preferred in squid process
    proxy_dns_config="dns_v4_first off"
else
    proxy_dns_config="dns_v4_first on"
fi

## PROXY Config
cat > ${workdir}/squid.conf << EOF
auth_param basic program /usr/lib64/squid/basic_ncsa_auth /etc/squid/passwords
auth_param basic realm proxy

acl authenticated proxy_auth REQUIRED
acl CONNECT method CONNECT
http_access allow authenticated
http_port 3128
https_port 3129 cert=/etc/squid/server_domain.crt key=/etc/squid/server_domain.pem cafile=/etc/squid/client_ca.crt
cache deny all
${proxy_dns_config}
EOF

## PROXY Service
cat > ${workdir}/squid.service << EOF
[Unit]
Description=OpenShift QE Squid Proxy Server
After=network.target syslog.target

[Service]
Type=simple
TimeoutStartSec=5m
ExecStartPre=-/usr/bin/podman rm "squid-proxy"

ExecStart=/usr/bin/podman run --name "squid-proxy" \
--net host \
-p 3128:3128 \
-p 3129:3129 \
-v /srv/squid/etc:/etc/squid:Z \
-v /srv/squid/cache:/var/spool/squid:Z \
-v /srv/squid/log:/var/log/squid:Z \
quay.io/openshifttest/squid-proxy:4.13-fc31

ExecReload=-/usr/bin/podman stop "squid-proxy"
ExecReload=-/usr/bin/podman rm "squid-proxy"
ExecStop=-/usr/bin/podman stop "squid-proxy"
Restart=always
RestartSec=30

[Install]
WantedBy=multi-user.target
EOF

if [[ "${CUSTOM_PROXY_CREDENTIAL}" == "true" ]]; then
    PROXY_CREDENTIAL_ARP1=$(< /var/run/vault/proxy/custom_proxy_creds_encrypted_apr1)
else
    PROXY_CREDENTIAL_ARP1=$(< /var/run/vault/proxy/proxy_creds_encrypted_apr1)
fi
PROXY_CREDENTIAL_CONTENT="$(echo -e ${PROXY_CREDENTIAL_ARP1} | base64 -w0)"
PROXY_CONFIG_CONTENT=$(cat ${workdir}/squid.conf | base64 -w0)
PROXY_SERVICE_CONTENT=$(sed ':a;N;$!ba;s/\n/\\n/g' ${workdir}/squid.service | sed 's/\"/\\"/g')
PROXY_CRT_CONTENT=$(cat "/var/run/vault/mirror-registry/server_domain.crt" | base64 -w0)
PROXY_KEY_CONTENT=$(cat "/var/run/vault/mirror-registry/server_domain.pem" | base64 -w0)
PROXY_CA_CONTENT=$(cat "/var/run/vault/mirror-registry/client_ca.crt" | base64 -w0)

# proxy ignition
proxy_ignition_patch=$(mktemp)
cat > "${proxy_ignition_patch}" << EOF
{
  "storage": {
    "files": [
      {
        "path": "/srv/squid/etc/passwords",
        "contents": {
          "source": "data:text/plain;base64,${PROXY_CREDENTIAL_CONTENT}"
        },
        "mode": 420
      },
      {
        "path": "/srv/squid/etc/squid.conf",
        "contents": {
          "source": "data:text/plain;base64,${PROXY_CONFIG_CONTENT}"
        },
        "mode": 420
      },
      {
        "path": "/srv/squid/etc/server_domain.crt",
        "contents": {
          "source": "data:text/plain;base64,${PROXY_CRT_CONTENT}"
        },
        "mode": 420
      },
      {
        "path": "/srv/squid/etc/server_domain.pem",
        "contents": {
          "source": "data:text/plain;base64,${PROXY_KEY_CONTENT}"
        },
        "mode": 420
      },
      {
        "path": "/srv/squid/etc/client_ca.crt",
        "contents": {
          "source": "data:text/plain;base64,${PROXY_CA_CONTENT}"
        },
        "mode": 420
      },
      {
        "path": "/srv/squid/etc/mime.conf",
        "contents": {
          "source": "data:text/plain;base64,"
        },
        "mode": 420
      }
    ],
    "directories": [
      {
        "path": "/srv/squid/log",
        "mode": 493
      },
      {
        "path": "/srv/squid/cache",
        "mode": 493
      }
    ]
  },
  "systemd": {
    "units": [
      {
        "contents": "${PROXY_SERVICE_CONTENT}",
        "enabled": true,
        "name": "squid.service"
      }
    ]
  }
}
EOF

# patch proxy setting to ignition
patch_ignition_file "${bastion_ignition_file}" "${proxy_ignition_patch}"
rm -f "${proxy_ignition_patch}"

# update ssh keys: generate a job-scoped keypair instead of reading
# ${CLUSTER_PROFILE_DIR}/ssh-publickey (see the comment at the top).

# ssh-keygen requires the current uid to resolve to a user via getpwuid(),
# but CI pods run with a randomly generated uid that is absent from
# /etc/passwd ("No user exists for uid ..."). Same fix as the
# ipi-conf-sshkey and baremetalds-packet-setup steps: add a passwd entry
# when possible, otherwise fall back to nss_wrapper.
: "${HOME:=/tmp}"
if ! whoami &> /dev/null; then
    if [[ -w /etc/passwd ]]; then
        echo "${USER_NAME:-default}:x:$(id -u):0:${USER_NAME:-default} user:${HOME}:/sbin/nologin" >> /etc/passwd
    else
        nss_wrapper_lib=$(find /usr/lib64 /usr/lib -name 'libnss_wrapper.so' 2>/dev/null | head -1)
        if [[ -n "${nss_wrapper_lib}" ]]; then
            grep -v -e "^default" -e "^$(id -u):" /etc/passwd > "/tmp/passwd" 2>/dev/null || true
            echo "${USER_NAME:-default}:x:$(id -u):0:${USER_NAME:-default} user:${HOME}:/sbin/nologin" >> "/tmp/passwd"
            export LD_PRELOAD="${nss_wrapper_lib}"
            export NSS_WRAPPER_PASSWD="/tmp/passwd"
            export NSS_WRAPPER_GROUP="/etc/group"
        else
            echo "ERROR: cannot run ssh-keygen: no passwd entry for uid $(id -u), /etc/passwd is not writable and no nss_wrapper library is available." >&2
            exit 1
        fi
    fi
fi
ssh-keygen -q -t ed25519 -N "" -C "rosa-e2e-bastion-${CLUSTER_NAME}" -f "${workdir}/bastion_id_ed25519"
chmod 600 "${workdir}/bastion_id_ed25519"
cp "${workdir}/bastion_id_ed25519" "${SHARED_DIR}/bastion_ssh_privatekey"
ssh_pub_key_content=$(cat "${workdir}/bastion_id_ed25519.pub")

tmp_file=$(mktemp)
jq --arg k "${ssh_pub_key_content}" '.passwd.users[0].sshAuthorizedKeys = [$k]' < "${bastion_ignition_file}" > "${tmp_file}"
mv "${tmp_file}" "${bastion_ignition_file}"

cp "${bastion_ignition_file}" "${SHARED_DIR}/${CLUSTER_NAME}-bastion.ign"
echo "Ignition file '${SHARED_DIR}/${CLUSTER_NAME}-bastion.ign' created (JOB-scoped SSH keypair embedded; private key kept at \${SHARED_DIR}/bastion_ssh_privatekey)"

rm -rf "${workdir}"
