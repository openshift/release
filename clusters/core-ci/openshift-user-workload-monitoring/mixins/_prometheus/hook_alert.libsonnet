{
  prometheusAlerts+:: {
    groups+: [
      {
        name: 'abnormal webhook behaviors',
        rules: [
          {
            alert: 'no-webhook-calls',
            // utc time
            expr: |||
              (sum(increase(prow_webhook_counter{job=~"hook-apps|ship-hook", clusterName="core-ci", namespace="ci"}[1m])) == 0 or absent(prow_webhook_counter{job=~"hook-apps|ship-hook", clusterName="core-ci", namespace="ci"}))
              and ( (day_of_week() > 0) and (day_of_week() < 6) and (hour() >= 7) )
            |||,
            'for': '5m',
            'keep_firing_for': '15m',
            labels: {
              severity: 'critical',
            },
            annotations: {
              ops_color: 'orange',
              ops_category: 'ci_platform',
              message: 'There have been no webhook calls on working hours for 5 minutes',
            },
          },
        ],
      },
    ],
  },
}
