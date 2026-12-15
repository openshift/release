# Prow hub on core-ci (staged)

Staged from `clusters/app.ci/prow` for DPTP-4267 Option 2 (hub on core-ci; CRT/registry stay on app.ci).

Safety for merge-before-cutover:
- Hub writers and plugins are set to **replicas: 0** so app.ci keeps traffic.
- Existing core-ci pieces were **not** overwritten: boskos, horologium, public gcsweb,
  `job-configs-efs.yaml`, `prow-jobs-sparse-checkout_cm.yaml`, `gangway-tokens/`.
- Hub Ingress hosts only `prow` / `hook` / `deck-internal` (no vault/slack/bugs stay hosts).
- `dispatcher-dashboard` / `efs-viewer` included at 0 without app.ci apps hosts.
- config-updater maps for deck extensions / jira / retester / publicize also target core-ci.
- Do not flip `prow-common` DNS or scale writers up until the cutover window.
