local config = import '../config.libsonnet';
local grafana = import 'grafonnet/grafana.libsonnet';
local dashboard = grafana.dashboard;
local graphPanel = grafana.graphPanel;
local prometheus = grafana.prometheus;
local statPanel = grafana.statPanel;
local template = grafana.template;

local dataSource = 'prometheus-k8s-on-hive';

local typeLabel = 'label_rosa_cluster_lease_type';
local envLabel = 'label_rosa_cluster_lease_env';
local regionLabel = 'label_rosa_cluster_lease_region';
local versionLabel = 'label_rosa_cluster_lease_version';
local statusLabel = 'label_rosa_cluster_lease_status';

local dashboardConfig = {
  uid: config._config.grafanaDashboardIDs['rosa-cluster-lease.json'],
};

local selector(status) = std.format(
  'kube_configmap_labels{namespace="rosa-cluster-lease", label_rosa_cluster_lease_managed="true", %s=~"%s", %s=~"$type", %s=~"$env", %s=~"$region", %s=~"$version"}',
  [statusLabel, status, typeLabel, envLabel, regionLabel, versionLabel]
);

// Collapse scrape replicas and exporter restarts before counting ConfigMaps.
local deduplicated(status) = std.format(
  'max by (configmap, %s, %s, %s, %s, %s) (%s)',
  [typeLabel, envLabel, regionLabel, versionLabel, statusLabel, selector(status)]
);

local rawCountCurrent(status) =
  'count(max by (configmap) (' + selector(status) + '))';

// Preserve an empty result when no managed leases match the filters, but show
// zero when managed leases exist and none have the requested status.
local countCurrent(status) =
  '((' + rawCountCurrent(status) + ') or (' +
  rawCountCurrent('.*') + ' * 0))';

local countByPool(status) = std.format(
  'count by (%s, %s) (%s)',
  [typeLabel, envLabel, deduplicated(status)]
);

local poolStates = [
  'available',
  'in-use',
  'provisioning',
  'maintenance',
  'error',
];

local inUseByPool = countByPool('in-use');
local usableByPool = countByPool('available|in-use');
local managedByPool = countByPool('.*');

local countByPoolAndState(status) = std.format(
  'count by (%s, %s, %s) (%s)',
  [typeLabel, envLabel, statusLabel, deduplicated(status)]
);

local zeroByPoolForState(status) = std.format(
  'label_replace((%s * 0), "%s", "%s", "%s", ".*")',
  [managedByPool, statusLabel, status, typeLabel]
);

local occupancyForState(status) =
  '((' + countByPoolAndState(status) + ') or (' +
  zeroByPoolForState(status) + '))';

local occupancyByPool =
  '(' + std.join(' or ', [occupancyForState(status) for status in poolStates]) + ')';

local zeroFilledInUseByPool =
  '((' + inUseByPool + ') or (' + usableByPool + ' * 0))';
local zeroFilledPeakInUseByPool =
  '((' + inUseByPool + ') or (' + managedByPool + ' * 0))';
local utilizationByPool =
  '100 * ' + zeroFilledInUseByPool + ' / ' + usableByPool;
local historicalPeakInUseByPool =
  'max_over_time((' + zeroFilledPeakInUseByPool + ')[$__range:30s])';
// Give the range-end sample a temporary label so `or` retains it alongside
// the historical result. The outer aggregation compares both and drops it.
local peakInUseByPool = std.format(
  'max by (%s, %s) ((%s) or label_replace((%s), "sample", "range-end", "%s", ".*"))',
  [typeLabel, envLabel, historicalPeakInUseByPool, zeroFilledPeakInUseByPool, typeLabel]
);

local filter(name, label, displayName) = template.new(
  name,
  dataSource,
  std.format(
    'label_values(kube_configmap_labels{namespace="rosa-cluster-lease", label_rosa_cluster_lease_managed="true"}, %s)',
    label
  ),
  label=displayName,
  allValues='.*',
  includeAll=true,
  multi=true,
  current='all',
  refresh='time'
);

local currentStat(title, description, status) = statPanel.new(
  title,
  description=description,
  datasource=dataSource,
  unit='short',
  reducerFunction='lastNotNull',
  graphMode='none',
  colorMode='value'
).addTarget(prometheus.target(
  countCurrent(status),
  instant=true
));

local legendConfig = {
  legend+: {
    sideWidth: 420,
  },
};

dashboard.new(
  'ROSA Cluster Lease Pool',
  time_from='now-1d',
  refresh='1m',
  schemaVersion=18
)
.addTemplate(filter('type', typeLabel, 'Cluster type'))
.addTemplate(filter('env', envLabel, 'OCM environment'))
.addTemplate(filter('region', regionLabel, 'Cloud region'))
.addTemplate(filter('version', versionLabel, 'OCP version'))
.addPanel(
  currentStat(
    'Managed clusters',
    'Total number of managed lease ConfigMaps matching the selected filters.',
    '.*'
  ),
  gridPos={ h: 6, w: 6, x: 0, y: 0 }
)
.addPanel(
  currentStat(
    'Available',
    'Clusters immediately available for checkout.',
    'available'
  ),
  gridPos={ h: 6, w: 6, x: 6, y: 0 }
)
.addPanel(
  currentStat(
    'In use',
    'Clusters currently checked out by jobs.',
    'in-use'
  ),
  gridPos={ h: 6, w: 6, x: 12, y: 0 }
)
.addPanel(
  currentStat(
    'Non-ready',
    'Clusters that are provisioning, under maintenance, or in an error state.',
    'provisioning|maintenance|error'
  ),
  gridPos={ h: 6, w: 6, x: 18, y: 0 }
)
.addPanel(
  (graphPanel.new(
    'Lease pool occupancy by state',
    description='Number of managed clusters in each state over the selected time range. Max values show peak occupancy.',
    datasource=dataSource,
    legend_alignAsTable=true,
    legend_rightSide=true,
    legend_values=true,
    legend_current=true,
    legend_max=true,
    legend_min=true,
    legend_sortDesc=true,
    min='0',
    stack=true
  ) + legendConfig).addTarget(prometheus.target(
    occupancyByPool,
    legendFormat='{{' + typeLabel + '}} / {{' + envLabel + '}} / {{' + statusLabel + '}}'
  )),
  gridPos={ h: 12, w: 24, x: 0, y: 6 }
)
.addPanel(
  (graphPanel.new(
    'Lease pool utilization',
    description='In-use clusters as a percentage of available plus in-use clusters. Provisioning, maintenance, and error states are excluded from usable capacity.',
    datasource=dataSource,
    legend_alignAsTable=true,
    legend_rightSide=true,
    legend_values=true,
    legend_current=true,
    legend_max=true,
    legend_min=true,
    legend_sortDesc=true,
    formatY1='percent',
    min='0',
    max='100'
  ) + legendConfig).addTarget(prometheus.target(
    utilizationByPool,
    legendFormat='{{' + typeLabel + '}} / {{' + envLabel + '}}'
  )),
  gridPos={ h: 12, w: 16, x: 0, y: 18 }
)
.addPanel(
  statPanel.new(
    'Peak in-use clusters',
    description='Maximum sampled concurrent in-use clusters during the selected dashboard time range, including the range-end value.',
    datasource=dataSource,
    unit='short',
    reducerFunction='lastNotNull',
    graphMode='none',
    colorMode='value'
  ).addTarget(prometheus.target(
    peakInUseByPool,
    legendFormat='{{' + typeLabel + '}} / {{' + envLabel + '}}',
    instant=true
  )),
  gridPos={ h: 12, w: 8, x: 16, y: 18 }
)
+ dashboardConfig
