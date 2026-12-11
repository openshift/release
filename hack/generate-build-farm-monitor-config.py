#!/usr/bin/env python3
# Regenerates build-farm entries in ship-status configs from _clusters.yaml.
# Run from repo root.

import sys
import yaml

# Console URLs must match clusters/core-ci/ci-monitoring/build-farm-console-probe.yaml.
# Clusters with blocked: true in _clusters.yaml are emitted as commented YAML blocks.
CONSOLE_URLS = {
    "build01": "https://console.build01.ci.openshift.org",
    "build02": "https://console.build02.ci.openshift.org",
    "build03": "https://console-openshift-console.apps.build03.ci.devcluster.openshift.com",
    "build04": "https://console.build04.ci.openshift.org",
    "build05": "https://console-openshift-console.apps.build05.ci.devcluster.openshift.com",
    "build06": "https://console-openshift-console.apps.build06.ci.devcluster.openshift.com",
    "build07": "https://console-openshift-console.apps.build07.ci.devcluster.openshift.com",
    "build08": "https://console.build08.ci.openshift.org",
    "build09": "https://console-openshift-console.apps.build09.ci.devcluster.openshift.com",
    "build10": "https://console-openshift-console.apps.build10.ci.devcluster.openshift.com",
    "build11": "https://console-openshift-console.apps.build11.ci.devcluster.openshift.com",
    "build12": "https://console-openshift-console.apps.build12.ci.devcluster.openshift.com",
    "build13": "https://console.build13.ci.openshift.org",
    "hosted-mgmt": "https://console-openshift-console.apps.hosted-mgmt.ci.devcluster.openshift.com",
}

BUILD_ORDER = [f"build{i:02d}" for i in range(1, 14)]
MGMT_CLUSTERS = ["hosted-mgmt"]
CLUSTER_ORDER = BUILD_ORDER + MGMT_CLUSTERS

# Clusters that no longer run ci-scheduling-admission-webhook;
# exclude them from the scheduling-webhook availability monitor.
NO_SCHEDULING_WEBHOOK_MONITOR = {"build05"}


def splice(path, begin, end, body):
    with open(path, encoding="utf-8") as fh:
        t = fh.read()
    bi, ei = t.find(begin), t.find(end)
    if bi == -1 or ei == -1:
        sys.exit(f"markers not found in {path}")
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(t[:bi] + begin + body + end + t[ei + len(end) :])


def yaml_comment_block(body: str) -> str:
    out = []
    for line in body.splitlines(keepends=True):
        if line.endswith("\n"):
            core, nl = line[:-1], "\n"
        else:
            core, nl = line, ""
        if core.strip() == "":
            out.append("#\n")
        else:
            out.append("# " + core + nl)
    return "".join(out)


def console_query(console_url: str) -> str:
    return f"""\
        - query: 'probe_success{{job="blackbox",clusterName="core-ci",namespace="ci",instance="{console_url}"}} > 0'
          duration: "5m"
          step: "30s"
          severity: "Down"
"""


def monitor_entry(cluster_name: str, console_url: str) -> str:
    scheduling_webhook_query = ""
    if cluster_name not in NO_SCHEDULING_WEBHOOK_MONITOR:
        scheduling_webhook_query = """\
        - query: "kube_deployment_status_replicas_available{namespace=\\"ci-scheduling-webhook\\",deployment=\\"ci-scheduling-admission-webhook\\"} > 0 or absent(kube_deployment_status_replicas_available{namespace=\\"ci-scheduling-webhook\\",deployment=\\"ci-scheduling-admission-webhook\\"})"
          failure_query: "kube_deployment_status_replicas_available{namespace=\\"ci-scheduling-webhook\\",deployment=\\"ci-scheduling-admission-webhook\\"}"
          duration: "5m"
          step: "30s"
          severity: "Degraded"
"""
    return f"""\
  - component_slug: "build-farm"
    sub_component_slug: "{cluster_name}"
    prometheus_monitor:
      prometheus_location:
        cluster: in-cluster
        namespace: ci-monitoring
        service: thanos-query-frontend-ci-query
      queries:
{console_query(console_url)}\
        - query: 'rate(prowjob_state_transitions{{job="prow-controller-manager",clusterName="core-ci",namespace="ci",cluster="{cluster_name}",state="success"}}[2h]) > 0'
          duration: "2h"
          step: "5m"
          severity: "Degraded"
    junit_monitor:
      job_names:
        - "periodic-build-farm-canary-{cluster_name}"
      artifact_path: "artifacts/junit_canary.xml"
      alert_on_no_recent_run: true
      missing_artifact_unhealthy: true
      max_age: "2h"
      severity: "Degraded"
      artifact_url_style: "gcs"
      history_runs: 5
      failed_runs_threshold: 3
  - component_slug: "build-farm"
    sub_component_slug: "{cluster_name}"
    prometheus_monitor:
      prometheus_location:
        cluster: in-cluster
        namespace: ci-monitoring
        service: thanos-query-frontend-ci-query
      queries:
        - query: 'rate(prowjob_state_transitions{{job="prow-controller-manager",clusterName="core-ci",namespace="ci",cluster="{cluster_name}",state="success"}}[2h]) > 0'
          duration: "2h"
          step: "5m"
          severity: "Degraded"
  - component_slug: "build-farm"
    sub_component_slug: "{cluster_name}"
    prometheus_monitor:
      prometheus_location:
        cluster: "{cluster_name}"
        namespace: "openshift-monitoring"
        route: "thanos-querier"
      queries:
        - query: "kube_deployment_status_replicas_available{{namespace=\\"openshift-machine-api\\",deployment=\\"cluster-autoscaler-default\\"}} > 0 or absent(kube_deployment_status_replicas_available{{namespace=\\"openshift-machine-api\\",deployment=\\"cluster-autoscaler-default\\"}})"
          failure_query: "kube_deployment_status_replicas_available{{namespace=\\"openshift-machine-api\\",deployment=\\"cluster-autoscaler-default\\"}}"
          duration: "5m"
          step: "30s"
          severity: "Degraded"
        - query: "(increase(cluster_autoscaler_failed_scale_ups_total[30m]) or vector(0)) == 0"
          failure_query: "increase(cluster_autoscaler_failed_scale_ups_total[30m])"
          duration: "5m"
          step: "1m"
          severity: "Degraded"
        - query: "(cluster_autoscaler_unschedulable_pods_count or vector(0)) <= 20"
          failure_query: "cluster_autoscaler_unschedulable_pods_count"
          duration: "15m"
          step: "1m"
          severity: "Degraded"
{scheduling_webhook_query}"""


def mgmt_monitor_entry(cluster_name: str, console_url: str) -> str:
    return f"""\
  - component_slug: "build-farm"
    sub_component_slug: "{cluster_name}"
    prometheus_monitor:
      prometheus_location:
        cluster: in-cluster
        namespace: ci-monitoring
        service: thanos-query-frontend-ci-query
      queries:
{console_query(console_url)}\
  - component_slug: "build-farm"
    sub_component_slug: "{cluster_name}"
    prometheus_monitor:
      prometheus_location:
        cluster: "{cluster_name}"
        namespace: "openshift-monitoring"
        route: "thanos-querier"
      queries:
        - query: "kube_deployment_status_replicas_available{{namespace=\\"openshift-machine-api\\",deployment=\\"cluster-autoscaler-default\\"}} > 0 or absent(kube_deployment_status_replicas_available{{namespace=\\"openshift-machine-api\\",deployment=\\"cluster-autoscaler-default\\"}})"
          failure_query: "kube_deployment_status_replicas_available{{namespace=\\"openshift-machine-api\\",deployment=\\"cluster-autoscaler-default\\"}}"
          duration: "5m"
          step: "30s"
          severity: "Degraded"
        - query: "(increase(cluster_autoscaler_failed_scale_ups_total[30m]) or vector(0)) == 0"
          failure_query: "increase(cluster_autoscaler_failed_scale_ups_total[30m])"
          duration: "5m"
          step: "1m"
          severity: "Degraded"
        - query: "(cluster_autoscaler_unschedulable_pods_count or vector(0)) <= 20"
          failure_query: "cluster_autoscaler_unschedulable_pods_count"
          duration: "15m"
          step: "1m"
          severity: "Degraded"
"""


def dash_entry(cluster_name: str) -> str:
    display = "Build" + cluster_name[5:]
    return f"""\
      - name: "{display}"
        description: "Build cluster {cluster_name}"
        monitoring:
          frequency: 5m
          component_monitor: "core-ci-component-monitor"
          auto_resolve: true
        requires_confirmation: false
"""


def mgmt_dash_entry(cluster_name: str) -> str:
    display = "-".join(w.capitalize() for w in cluster_name.split("-"))
    return f"""\
      - name: "{display}"
        description: "Management cluster {cluster_name}"
        monitoring:
          frequency: 5m
          component_monitor: "core-ci-component-monitor"
          auto_resolve: true
        requires_confirmation: false
"""


with open("core-services/sanitize-prow-jobs/_clusters.yaml", encoding="utf-8") as f:
    data = yaml.safe_load(f)

blocked_by_name = {
    c["name"]: c.get("blocked", False) for entries in data.values() for c in entries if "name" in c
}

monitor_body = ""
dash_body = ""

for name in BUILD_ORDER:
    if name not in CONSOLE_URLS:
        continue
    console = CONSOLE_URLS[name]
    blocked = blocked_by_name.get(name, False)
    if blocked:
        monitor_body += yaml_comment_block(monitor_entry(name, console))
        monitor_body += "#\n"
        dash_body += yaml_comment_block(dash_entry(name))
        dash_body += "#\n"
    else:
        monitor_body += monitor_entry(name, console)
        dash_body += dash_entry(name)

for name in MGMT_CLUSTERS:
    if name not in CONSOLE_URLS:
        continue
    console = CONSOLE_URLS[name]
    monitor_body += mgmt_monitor_entry(name, console)
    dash_body += mgmt_dash_entry(name)

splice(
    "core-services/ship-status/component-monitor-config.yaml",
    "  # BEGIN: auto-generated build-farm entries (hack/generate-build-farm-monitor-config.py)\n",
    "  # END: auto-generated build-farm entries\n",
    monitor_body,
)
splice(
    "core-services/ship-status/dashboard-config.yaml",
    "    # BEGIN: auto-generated build-farm sub_components (hack/generate-build-farm-monitor-config.py)\n",
    "    # END: auto-generated build-farm sub_components\n",
    dash_body,
)

for name in CLUSTER_ORDER:
    if name not in CONSOLE_URLS:
        continue
    if blocked_by_name.get(name, False):
        print(f"  {name}: commented-out (blocked in _clusters.yaml)")
    else:
        print(f"  {name}: active")
