"""Fake az, curl, openssl, sleep and oc executables for hack/test_azure_api_diag.py.

They read inert fixture data from FAKE_* environment variables set by the
tests and never contact any service.
"""

FAKE_AZ = r'''#!/usr/bin/env python3
import json
import os
import sys

argv = sys.argv[1:]
state = os.environ["FAKE_STATE"]
with open(os.path.join(state, "az-calls"), "a", encoding="utf-8") as calls:
    calls.write(json.dumps(argv) + "\n")
fx = json.loads(os.environ["FAKE_FIXTURE"])
sub, infra = fx["subscription"], fx["infra"]
rg = f"/subscriptions/{sub}/resourceGroups/{infra}-rg/providers"


def opt(name):
    return argv[argv.index(name) + 1] if name in argv else ""


def samples_done():
    try:
        with open(os.path.join(state, "curl-count"), encoding="utf-8") as handle:
            return int(handle.read().strip() or 0)
    except FileNotFoundError:
        return 0


def leak_error(code):
    sys.stderr.write(f"ERROR: (AuthorizationFailed) client '{fx['client']}' field "
                     f"{fx['sp_field']} cannot read {rg}/x on {fx['host']} {fx['public_ip']}\n")
    sys.exit(code)


if argv[:1] == ["login"]:
    if os.environ.get("FAKE_AZ_LOGIN_FAIL"):
        sys.stderr.write(f"AADSTS7000215: invalid_client {fx['client']} field {fx['sp_field']}\n")
        sys.exit(1)
    print(json.dumps([{"id": sub, "tenantId": fx["tenant"], "user": {"name": fx["client"]}}]))
    sys.exit(0)
if argv[:1] == ["logout"]:
    sys.exit(0)
if argv[:3] == ["network", "lb", "list"]:
    def lb(name, public, rules):
        frontend = {"name": name + "-fe", "privateIPAddress": None if public else "10.0.0.100"}
        if public:
            frontend["publicIPAddress"] = {"id": rg + "/Microsoft.Network/publicIPAddresses/" + name + "-pip",
                                           "ipAddress": fx["public_ip"]}
        return {"id": rg + "/Microsoft.Network/loadBalancers/" + name, "name": name,
                "frontendIPConfigurations": [frontend],
                "probes": [{"name": "api-probe", "protocol": "Https", "port": 6443, "requestPath": "/readyz",
                            "intervalInSeconds": 5, "numberOfProbes": 2, "probeThreshold": 2},
                           {"name": "mcs-probe", "protocol": "Https", "port": 22623,
                            "requestPath": "/healthz?ref=" + fx["sp_field"], "intervalInSeconds": 5,
                            "numberOfProbes": 2}],
                "loadBalancingRules": [{"frontendPort": port, "backendPort": port,
                                        "probe": {"id": rg + "/lb/probes/" + probe}} for port, probe in rules]}
    print(json.dumps([lb(infra, True, [(6443, "api-probe"), (80, "api-probe")]),
                      lb(infra + "-internal", False, [(6443, "api-probe"), (22623, "mcs-probe")]),
                      {"id": rg + "/Microsoft.Network/loadBalancers/" + infra + "-outbound", "name": infra + "-outbound",
                       "frontendIPConfigurations": [], "probes": [], "loadBalancingRules": []}]))
    sys.exit(0)
if argv[:3] == ["network", "nic", "list"]:
    nics = [{"name": f"{infra}-master-{i}-nic",
             "virtualMachine": {"id": rg + f"/Microsoft.Compute/virtualMachines/{infra}-master-{i}"},
             "ipConfigurations": [{"privateIPAddress": ip}]} for i, ip in enumerate(fx["master_ips"])]
    for name, ip in ((f"{infra}-worker-eastus1-abcde", fx["worker_ip"]), (f"{infra}-worker-eastus2-fghij", fx["worker2_ip"])):
        nics.append({"name": name + "-nic", "virtualMachine": {"id": rg + "/Microsoft.Compute/virtualMachines/" + name},
                     "ipConfigurations": [{"privateIPAddress": ip}]})
    print(json.dumps(nics))
    sys.exit(0)
if argv[:2] == ["vm", "list"]:
    storage = "https://storage.example.invalid/" if os.environ.get("FAKE_AZ_USER_MANAGED") else None
    boot = {"diagnosticsProfile": {"bootDiagnostics": {"enabled": True, "storageUri": storage}}}
    print(json.dumps([{"name": f"{infra}-master-{i}", **boot} for i in range(3)] +
                     [{"name": f"{infra}-worker-eastus1-abcde", **boot}, {"name": f"{infra}-worker-eastus2-fghij", **boot}]))
    sys.exit(0)
if argv[:2] == ["vm", "get-instance-view"]:
    if os.environ.get("FAKE_AZ_ODD_STATE"):
        print(json.dumps(["ProvisioningState/" + fx["sp_field"], "PowerState/" + fx["host"]]))
        sys.exit(0)
    print(json.dumps(["ProvisioningState/succeeded", "PowerState/running"]))
    sys.exit(0)
if argv[:3] == ["vm", "boot-diagnostics", "get-boot-log"]:
    if os.environ.get("FAKE_AZ_FAIL_BOOTLOG"):
        leak_error(1)
    text = "\n".join(["[    0.000000] Linux version 5.14.0-570.el9.x86_64 (mockbuild@" + fx["host"] + ")",
                      f"{infra}-master-0 login: address {fx['master_ips'][0]} note {fx['serial_text']}",
                      "https://serial.example.invalid/console?ref=" + fx["url_marker"],
                      "systemd[1]: Failed to start fixture.service", "reboot: Restarting system"])
    if os.environ.get("FAKE_SERIAL_GROW"):
        counter = os.path.join(state, "bootlog-count")
        calls = int(open(counter, encoding="utf-8").read()) if os.path.exists(counter) else 0
        open(counter, "w", encoding="utf-8").write(str(calls + 1))
        if str(calls) in os.environ.get("FAKE_SERIAL_FAIL_CALLS", "").split(","):
            leak_error(1)
        if calls >= int(os.environ.get("FAKE_SERIAL_RESET_FROM", "1000000")):
            print("Linux version 6\n[  OK  ] Started Kubernetes Kubelet.")
            sys.exit(0)
        text += "\n" + "\n".join(["[  OK  ] Started Kubernetes Kubelet.", "[  OK  ] Stopped Kubernetes Kubelet.",
                                   "[  OK  ] Started Container Runtime Interface for OCI (CRI-O).",
                                   "reboot: Restarting system"] * calls)
    print(json.dumps(text) if os.environ.get("FAKE_AZ_BOOTLOG_JSON") else text)
    sys.exit(0)
if argv[:3] == ["monitor", "metrics", "list"]:
    metric = opt("--metrics")
    if os.environ.get("FAKE_AZ_FAIL_METRICS") and metric == "DipAvailability":
        leak_error(1)
    if os.environ.get("FAKE_AZ_SLOW") and metric == "DipAvailability":
        import time
        time.sleep(float(os.environ["FAKE_AZ_SLOW"]))
    from datetime import datetime, timedelta
    def parse(value):
        return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ")
    backfill = (parse(opt("--end-time")) - parse(opt("--start-time"))).total_seconds() > 480
    failing = os.environ.get("FAKE_FAIL_BACKFILL", "")
    if backfill and (failing == "all" or (failing == "vip" and metric == "VipAvailability")):
        leak_error(1)
    if os.environ.get("FAKE_MALFORMED") and metric == "DipAvailability":
        print(json.dumps({"value": [{"timeseries": [5, {"metadatavalues": "x", "data": "y"}, {
            "metadatavalues": [{"name": 7, "value": fx["sp_field"]}, {"name": {"value": "BackendPort"}, "value": "6443"},
                               {"name": {"value": "BackendIPAddress"}, "value": "not-an-address " + fx["sp_field"]}],
            "data": [{"timeStamp": 5, "average": "x"}, 7]}]}, "oops"]}))
        sys.exit(0)
    done = samples_done()
    outage_after = int(os.environ.get("FAKE_OUTAGE_AFTER", "1000000"))
    window_start, window_end = parse(opt("--start-time")), parse(opt("--end-time"))
    # Data lives at fixed absolute minutes: index m is anchor + m minutes, where
    # the anchor is fixed by the first metric query. Point m becomes available
    # after sample m, as Azure ingestion would make it.
    anchor_file = os.path.join(state, "metric-anchor")
    if not os.path.exists(anchor_file):
        open(anchor_file, "w", encoding="utf-8").write((window_end - timedelta(minutes=6)).strftime("%Y-%m-%dT%H:%M:%SZ"))
    anchor = parse(open(anchor_file, encoding="utf-8").read())
    available = max(done, 1) + (3 if os.environ.get("FAKE_FINAL_EXTRA") else 0)
    first = 0
    if backfill and os.environ.get("FAKE_BACKFILL_POINTS"):
        first = available - int(os.environ["FAKE_BACKFILL_POINTS"])

    def stamp(m):
        return (anchor + timedelta(minutes=m)).strftime("%Y-%m-%dT%H:%M:%SZ")

    def down(m, ip):
        position = m - first if os.environ.get("FAKE_BACKFILL_POINTS") and backfill else m
        return position >= outage_after or (os.environ.get("FAKE_MIXED") and ip == fx["master_ips"][1] and m >= 1)

    def points(ip=None, indexes=None):
        indexes = range(first, available) if indexes is None else indexes
        data = [{"timeStamp": stamp(m), "average": 0.0 if down(m, ip) else 100.0} for m in indexes
                if anchor + timedelta(minutes=m) < window_end]
        if os.environ.get("FAKE_DELAYED") and not backfill and ip == fx["master_ips"][1] and len(data) > 1:
            data = data[:-1]
        if os.environ.get("FAKE_BACKFILL_NULLS") and backfill and ip == fx["master_ips"][0]:
            data = [{"timeStamp": d["timeStamp"], "average": None} for d in data]
        if os.environ.get("FAKE_DUPLICATES") and data:
            data = data[:-1] + [{"timeStamp": data[-1]["timeStamp"], "average": 55.0}, data[-1],
                                {"timeStamp": data[-1]["timeStamp"], "average": None}]
        # Azure returns a null average for minutes it has not ingested yet.
        present = {d["timeStamp"] for d in data}
        data += [{"timeStamp": stamp(m), "average": None} for m in range(first, available + 6)
                 if anchor + timedelta(minutes=m) < window_end and stamp(m) not in present]
        data.sort(key=lambda d: d["timeStamp"])
        if os.environ.get("FAKE_BAD_TIMESTAMPS"):
            data = data + [{"timeStamp": "2026-11-26T09:00:00+02:00", "average": 100.0},
                           {"timeStamp": {"note": fx["sp_field"]}, "average": 1.0},
                           {"timeStamp": "2026-11-26T09:01:00Z", "average": "100"}, 7]
        return data
    series = []
    if metric == "DipAvailability":
        for ip in fx["master_ips"]:
            for port in (6443, 22623):
                series.append({"metadatavalues": [{"name": {"value": "BackendIPAddress"}, "value": ip},
                                                  {"name": {"value": "BackendPort"}, "value": str(port)}],
                               "data": points(ip)})
        series.append({"metadatavalues": [{"name": {"value": "BackendIPAddress"}, "value": fx["worker_ip"]},
                                          {"name": {"value": "BackendPort"}, "value": "80"}], "data": points()})
        if os.environ.get("FAKE_PARTIAL_BACKEND"):
            series.append({"metadatavalues": [{"name": {"value": "BackendIPAddress"}, "value": fx["unmapped_ips"][0]},
                                              {"name": {"value": "BackendPort"}, "value": "6443"}],
                           "data": points(indexes=range(0, 2))})
        for n in range(int(os.environ.get("FAKE_MANY_UNMAPPED", "0"))):
            series.append({"metadatavalues": [{"name": {"value": "BackendIPAddress"}, "value": f"10.0.0.{230 + n}"},
                                              {"name": {"value": "BackendPort"}, "value": "6443"}], "data": points()})
        if os.environ.get("FAKE_EXTRA_BACKENDS"):
            for ip in [fx["worker_ip"], fx["worker2_ip"]] + fx["unmapped_ips"]:
                series.append({"metadatavalues": [{"name": {"value": "BackendIPAddress"}, "value": ip},
                                                  {"name": {"value": "BackendPort"}, "value": "6443"}],
                               "data": points()})
    elif metric == "VipAvailability":
        for port in (6443, 22623, 80):
            series.append({"metadatavalues": [{"name": {"value": "FrontendIPAddress"}, "value": fx["public_ip"]},
                                              {"name": {"value": "FrontendPort"}, "value": str(port)}],
                           "data": points()})
    else:
        series.append({"metadatavalues": [], "data": [{"timeStamp": "2026-11-26T05:40:00Z", "average": 12.4}]})
    print(json.dumps({"value": [{"id": rg + "/metric", "name": {"value": metric}, "timeseries": series}]}))
    sys.exit(0)
sys.stderr.write("unexpected az call\n")
sys.exit(2)
'''


FAKE_CURL = r'''#!/bin/bash
count=$(( $(cat "${FAKE_STATE}/curl-count" 2>/dev/null || echo 0) + 1 ))
echo "${count}" > "${FAKE_STATE}/curl-count"
if (( count > ${FAKE_OUTAGE_AFTER:-1000000} )); then
  printf '000'
  exit 28
fi
printf '200'
'''


FAKE_OPENSSL = r'''#!/bin/bash
count=$(cat "${FAKE_STATE}/curl-count" 2>/dev/null || echo 0)
if [[ "$*" == *MLKEM* && -n "${FAKE_OPENSSL_NO_PQC:-}" ]]; then
  echo "Error with command: \"-groups SecP384r1MLKEM1024\"" >&2
  exit 1
fi
if (( count > ${FAKE_OUTAGE_AFTER:-1000000} )); then
  echo "40C7:error:8000006E:system library:BIO_connect:Connection timed out:connect:errno=110 ${FAKE_PUBLIC_IP}" >&2
  exit 1
fi
echo "subject=CN = ${FAKE_HOST}"
echo "New, TLSv1.3, Cipher is TLS_AES_256_GCM_SHA384"
'''


FAKE_SLEEP = '''#!/bin/bash
echo "$*" >> "${FAKE_STATE}/sleep-calls"
exec /bin/sleep "${FAKE_SLEEP_SECONDS:-0}"
'''


FAKE_OC_HEALTHY = r'''#!/usr/bin/env python3
import json
import os
import sys

args = sys.argv[1:]
host = os.environ["FAKE_HOST"]
what = " ".join(a for a in args if not a.startswith("-") and a not in ("get", "json"))
if os.environ.get("FAKE_OC_OUTAGE"):
    sys.stderr.write(f"Unable to connect to the server: dial tcp {os.environ['FAKE_PUBLIC_IP']}:6443: i/o timeout https://{host}\n")
    sys.exit(1)
if what == "clusteroperator kube-apiserver":
    out = {"status": {"conditions": [{"type": "Available", "status": "True", "message": f"https://{host}:6443"},
                                     {"type": "Progressing", "status": "False"},
                                     {"type": "Degraded", "status": "False", "message": "10.0.0.5 ok"}]}}
elif what == "kubeapiserver cluster":
    out = {"status": {"latestAvailableRevision": 7, "nodeStatuses": [
        {"nodeName": "master-0.fixture", "currentRevision": 7}, {"nodeName": "m1", "currentRevision": 7},
        {"nodeName": "m2", "currentRevision": 6, "targetRevision": 7}]}}
elif what == "featuregate cluster":
    out = {"spec": {}}
elif what == "apiserver cluster":
    out = {"spec": {"tlsSecurityProfile": {"type": "Custom", "custom": {"minTLSVersion": "VersionTLS13",
                    "groups": ["SecP384r1MLKEM1024", "Fixture-" + host]}}, "tlsAdherence": "StrictAllComponents"}}
elif what == "nodes":
    ready = [{"type": "Ready", "status": "True"}]
    out = {"items": [{"metadata": {"name": host, "labels": {"node-role.kubernetes.io/master": ""}},
                      "status": {"conditions": ready}} for _ in range(3)] +
           [{"metadata": {"name": "w", "labels": {}}, "status": {"conditions": [{"type": "Ready", "status": "False"}]}}]}
elif what == "clusteroperators":
    out = {"items": [{"status": {"conditions": [{"type": "Available", "status": "True"}]}}] * 30}
else:
    sys.exit(3)
print(json.dumps(out))
'''
