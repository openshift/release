#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail
set +x


source "${SHARED_DIR}/packet-conf.sh" && scp "${SSHOPTS[@]}" "${SHARED_DIR}/nested_kubeconfig" "root@${IP}:nested_kubeconfig"
# The sourced host configuration may enable tracing again.
set +x

# Collect all hosted cluster service NodePorts to add to squid's allowed_ssl_ports.
# These files are written by the hypershift-mce-agent-create-hostedcluster step.
EXTRA_PORTS=""
for portfile in "${SHARED_DIR}"/hosted_*_port; do
  if [ -f "$portfile" ]; then
    port=$(cat "$portfile")
    if [ -n "$port" ]; then
      EXTRA_PORTS="${EXTRA_PORTS} ${port}"
    fi
  fi
done
echo "Extra hosted cluster service ports for squid: ${EXTRA_PORTS}"

NUTANIX_PROXY=false
# The quota-slice lease identifies the Nutanix Agent workflow. Its context step
# must have recorded the ingress VIP before this shared proxy step runs.
if [[ -n "${NUTANIX_QUOTA_SLICE:-}" ]]; then
  if [[ ! -s "${SHARED_DIR}/nutanix_ingress_vip" ]]; then
    echo "The Nutanix ingress VIP file is missing."
    exit 1
  fi
  export KUBECONFIG="${SHARED_DIR}/kubeconfig"
  if [[ ! -s "${SHARED_DIR}/cluster-name" ]]; then
    echo "The Nutanix HostedCluster name is missing."
    exit 1
  fi
  cluster_name=$(<"${SHARED_DIR}/cluster-name")
  release_image=$(oc -n local-cluster get hostedcluster "${cluster_name}" -o jsonpath='{.spec.release.image}')
  base_domain=$(oc -n local-cluster get hostedcluster "${cluster_name}" -o jsonpath='{.spec.dns.baseDomain}')
  release_registry=${release_image%%/*}
  release_registry=${release_registry%%:*}
  if [[ "${release_image}" != */* || ! "${release_registry}" =~ ^[A-Za-z0-9.-]+$ ]]; then
    echo "The Nutanix HostedCluster release image has no valid registry host."
    exit 1
  fi
  if [[ ! "${base_domain}" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*[A-Za-z0-9]$ ]]; then
    echo "The Nutanix HostedCluster has no valid base domain."
    exit 1
  fi
  routes_json=$(oc get routes -A -o json)
  hosts=$(jq -r '.items[] | select(.metadata.namespace == "multicluster-engine" or .metadata.namespace == "openshift-multicluster-engine") | select((((.metadata.name // "") + " " + (.spec.to.name // "")) | test("assisted.*(service|image)|service.*assisted"; "i"))) | .spec.host // empty' <<<"${routes_json}" | sort -u)
  if [[ -z "${hosts}" ]]; then
    echo "No Assisted Service route was discovered; refusing to broaden the Squid ACL."
    exit 1
  fi
  # The ingress canary and other guest Routes use the hosted apps domain through Squid.
  # Builds clone from GitHub and resolve Red Hat builder images; guest pods extract the release image from its registry and R2 blob storage.
  # Konflux operator images are pulled through the staging registry mirror.
  hosts=$(printf '%s\n' "${hosts}" ".apps.${cluster_name}.${base_domain}" github.com "${release_registry}" \
    .r2.cloudflarestorage.com registry.access.redhat.com registry.redhat.io brew.registry.redhat.io \
    registry.stage.redhat.io .quay.io quay-proxy.ci.openshift.org | sort -u)

  printf '%s\n' "${hosts}" > "${SHARED_DIR}/nutanix_squid_allowed_hosts"
  scp "${SSHOPTS[@]}" "${SHARED_DIR}/nutanix_squid_allowed_hosts" "root@${IP}:/tmp/nutanix_squid_allowed_hosts"
  NUTANIX_PROXY=true
fi

# shellcheck disable=SC2087
ssh "${SSHOPTS[@]}" "root@${IP}" bash -s -- "${NUTANIX_PROXY}" ${EXTRA_PORTS} << 'EOF' |& sed -e 's/.*auths.*/*** PULL_SECRET ***/g'
# Route names and Squid destinations are internal; keep them out of the job log.
set +x

# Collect extra ports passed as arguments
NUTANIX_PROXY=$1
shift
EXTRA_PORTS=("$@")

API_URL=$(yq -r ".clusters[0].cluster.server" nested_kubeconfig)
API_SERVER=$(echo "$API_URL" | sed 's|^http[s]*://||' | sed 's|:[0-9]*$||')
API_PORT=$(echo "$API_URL" | sed 's|^http[s]*://||' | grep -o ':[0-9]*$' | tr -d ':')

if [[ ! $API_SERVER =~ \[ && ! $API_SERVER =~ \] && ! $API_SERVER =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    API_SERVER=".${API_SERVER}"
fi
sed -i "1 s|$| $API_SERVER|" $HOME/squid.conf

# Add the API server port to allowed_ssl_ports if it is not already listed
if [[ -n "$API_PORT" ]] && ! grep -q "acl allowed_ssl_ports port.*\b${API_PORT}\b" $HOME/squid.conf; then
    sed -i "s|^acl allowed_ssl_ports port.*|& $API_PORT|" $HOME/squid.conf
fi

# Add all hosted cluster service ports (oauth-openshift, konnectivity-server,
# ignition-server-proxy, etc.) to allowed_ssl_ports
for port in "${EXTRA_PORTS[@]}"; do
  if [[ -n "$port" ]] && ! grep -q "acl allowed_ssl_ports port.*\b${port}\b" $HOME/squid.conf; then
    sed -i "s|^acl allowed_ssl_ports port.*|& $port|" $HOME/squid.conf
  fi
done

if [[ "${NUTANIX_PROXY}" == "true" ]]; then
  if [[ ! -s /tmp/nutanix_squid_allowed_hosts ]]; then
    echo "The Nutanix Squid destination list is missing."
    exit 1
  fi
  while IFS= read -r host; do
    [[ -n "${host}" ]] || continue
    if [[ ! "${host}" =~ ^[A-Za-z0-9.-]+$ ]]; then
      echo "Refusing invalid Squid destination ${host}"
      exit 1
    fi
    if ! awk -v host="${host}" '
      NR == 1 { for (i = 4; i <= NF; i++) if ($i == host) found = 1 }
      END { exit !found }
    ' "$HOME/squid.conf"; then
      sed -i "1 s|$| ${host}|" "$HOME/squid.conf" || exit 1
    fi
  done < /tmp/nutanix_squid_allowed_hosts
  rm -f /tmp/nutanix_squid_allowed_hosts
  if ! grep -Fq 'acl s3_blob_storage dstdom_regex' "$HOME/squid.conf"; then
    sed -i \
      -e '/^http_access allow CONNECT cluster$/i acl s3_blob_storage dstdom_regex -i (^|\\.)s3([.-][a-z0-9-]+)*\\.amazonaws\\.com$' \
      -e '/^http_access allow CONNECT cluster$/a http_access allow CONNECT s3_blob_storage' \
      "$HOME/squid.conf"
  fi
fi
sudo setenforce 0
sudo podman stop -t 120 external-squid
sudo podman run -d --rm \
     --net host \
     --volume $HOME/squid.conf:/etc/squid/squid.conf \
     --name external-squid \
     --dns 127.0.0.1 \
     quay.io/openshifttest/squid-proxy:multiarch
EOF

CIRFILE=$SHARED_DIR/cir
PROXYPORT=8213
if [ -f $CIRFILE ] ; then
    PROXYPORT=$(jq -r ".extra | select( . != \"\") // {}" < $CIRFILE | jq ".ofcir_port_proxy // 8213" -r)
fi

echo "Adding proxy-url in kubeconfig"
sed -i "/- cluster/ a\    proxy-url: http://$IP:${PROXYPORT}/" "${SHARED_DIR}"/nested_kubeconfig
