#!/bin/bash
set -euo pipefail

export KUBECONFIG="${SHARED_DIR}/kubeconfig"
E2E_HOSTED_CLUSTER_NAME=$(<"${SHARED_DIR}/cluster-name")
E2E_EXPECTED_DETERMINISTIC_LB_IP=$(<"${SHARED_DIR}/kubevirt_deterministic_lb_ip")
: "${E2E_HOSTED_CLUSTER_NAME:?expected the KubeVirt HostedCluster name}"
: "${E2E_EXPECTED_DETERMINISTIC_LB_IP:?expected the reserved MetalLB address}"
export E2E_HOSTED_CLUSTER_NAME E2E_EXPECTED_DETERMINISTIC_LB_IP
export E2E_HOSTED_CLUSTER_NAMESPACE=clusters

# The v2 client loads the guest kubeconfig from the HostedCluster Secret, which
# does not have the proxy URL added to the shared nested kubeconfig.
# shellcheck disable=SC1091
source "${SHARED_DIR}/proxy-conf.sh"

report="${ARTIFACT_DIR}/junit_kubevirt-deterministic-lb.xml"
/hypershift/bin/test-e2e-v2 --ginkgo.label-filter=kubevirt-deterministic-lb-ip \
    --ginkgo.fail-on-empty --ginkgo.v --ginkgo.timeout=20m --e2e.junit-report="${report}"

python3 - "${report}" <<'PY'
import sys
import xml.etree.ElementTree as ET

cases = ET.parse(sys.argv[1]).findall(".//testcase")
if len(cases) != 1 or "KubeVirt Hosted Cluster Deterministic LoadBalancer IP" not in cases[0].get("name", ""):
    sys.exit("Expected exactly one KubeVirt deterministic LoadBalancer spec in JUnit")
case = cases[0]
if case.get("status") == "failed" and case.get("lifecycle") == "informing" and case.find("failure") is not None:
    print("KubeVirt deterministic LoadBalancer Informing spec failed; see the JUnit report")
elif case.get("status") != "passed" or any(case.find(tag) is not None for tag in ("failure", "error", "skipped")):
    sys.exit("The KubeVirt deterministic LoadBalancer spec did not run to completion; see the JUnit report")
PY
