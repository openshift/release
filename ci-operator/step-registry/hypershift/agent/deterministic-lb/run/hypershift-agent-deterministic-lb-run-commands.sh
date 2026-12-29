#!/bin/bash
set -euo pipefail

export KUBECONFIG="${SHARED_DIR}/kubeconfig"
E2E_HOSTED_CLUSTER_NAME=$(<"${SHARED_DIR}/cluster-name")
E2E_EXPECTED_DETERMINISTIC_LB_IP=$(<"${SHARED_DIR}/agent_deterministic_lb_ip")
: "${E2E_HOSTED_CLUSTER_NAME:?expected the Agent HostedCluster name}"
: "${E2E_EXPECTED_DETERMINISTIC_LB_IP:?expected the reserved MetalLB VIP}"
export E2E_HOSTED_CLUSTER_NAME E2E_EXPECTED_DETERMINISTIC_LB_IP
export E2E_HOSTED_CLUSTER_NAMESPACE=agent-deterministic-lb

# The runner reads the guest client config from the HostedCluster Secret, so
# it needs the dev-scripts proxy even though nested_kubeconfig already has it.
# shellcheck disable=SC1091
source "${SHARED_DIR}/proxy-conf.sh"
set +x

# Check the guest over the runner's proxied path before invoking Ginkgo.
oc --kubeconfig="${SHARED_DIR}/nested_kubeconfig" --request-timeout=30s get --raw=/readyz
oc --kubeconfig="${SHARED_DIR}/nested_kubeconfig" wait clusterversion/version \
    --for=condition=Available=True --timeout=20m

report="${ARTIFACT_DIR}/junit_agent-metallb-deterministic-lb.xml"
/hypershift/bin/test-e2e-v2 --ginkgo.label-filter=agent-metallb-deterministic-lb-ip \
    --ginkgo.fail-on-empty --ginkgo.v --ginkgo.timeout=20m --e2e.junit-report="${report}"

python3 - "${report}" <<'PY'
import sys
import xml.etree.ElementTree as ET

cases = ET.parse(sys.argv[1]).findall(".//testcase")
if len(cases) != 1 or "Agent Hosted Cluster Deterministic LoadBalancer IP" not in cases[0].get("name", ""):
    sys.exit("Expected exactly one Agent MetalLB spec in JUnit")
case = cases[0]
if case.get("status") == "failed" and case.get("lifecycle") == "informing" and case.find("failure") is not None:
    print("Agent MetalLB Informing spec failed; see the JUnit report")
elif case.get("status") != "passed" or any(case.find(tag) is not None for tag in ("failure", "error", "skipped")):
    sys.exit("The Agent MetalLB spec did not run to completion; see the JUnit report")
PY
