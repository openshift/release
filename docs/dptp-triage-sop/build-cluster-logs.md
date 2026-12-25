# Build cluster logs

Build cluster service logs are forwarded by the per-cluster
`ClusterLogForwarder` under `clusters/build-clusters/<cluster>/cluster-log-forwarder/`
(Splunk and/or CloudWatch). That replaced the old Observatorium promtail DaemonSets
on build01/build02/build04, which were removed after the `dptp` Observatorium push
path started returning 404 and flooded `#alerts-testplatform-build-farms` with
`promtail-dropping-data`.

Historical Observatorium queries may still work in
[Observatorium Grafana](https://grafana-loki.ci.openshift.org/explore?orgId=1&left=%5B%22now-1h%22,%22now%22,%22Observatorium%22,%7B%7D%5D)
(use a private window and Loki SSO credentials; the default SSO login will not work):

```
{cluster_name="build01"}|unpack|app="openshift-controller-manager"
```

Because of performance reasons, we can not create indexes for all labels our logs have. Instead, there is a very limited
set of labels that are allowlisted for indexing and the remaining ones are made part of the log itself. The first part of
the query above filters using an index, then the log is unpacked which allows to access the labels that were not allowlisted
which allows us to filter by them in the last part.
