#!/usr/bin/env bash
set -Eeuo pipefail
echo "mounted jira-email: $(cat /var/run/bugwatcher/jira-email)"
echo "mounted jira-account-id: $(cat /var/run/bugwatcher/jira-account-id)"
echo "token length: $(tr -d '\n' < /var/run/bugwatcher/jira-token | wc -c)"
