#!/usr/bin/env bash
set -Eeuo pipefail
JIRA_ACCOUNT_ID="$(</var/run/bugwatcher/jira-account-id)"
JIRA_EMAIL="$(</var/run/bugwatcher/jira-email)"
JIRA_TOKEN="$(</var/run/bugwatcher/jira-token)"
python3 - <<'PYCHECK'
import json
import base64
import urllib.request
from urllib.error import HTTPError

base = 'https://redhat.atlassian.net/rest/api/3'
email = open('/var/run/bugwatcher/jira-email').read().strip()
token = open('/var/run/bugwatcher/jira-token').read().strip()
auth = base64.b64encode(f"{email}:{token}".encode()).decode()

def call(path):
    req = urllib.request.Request(base + path, headers={
        'Authorization': 'Basic ' + auth,
        'Accept': 'application/json',
    })
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return r.getcode(), r.read().decode()
    except HTTPError as e:
        return e.code, e.read().decode()

for path in ('/myself', '/mypermissions?issueKey=OCPBUGS-153245&permissions=BROWSE_PROJECTS,ASSIGN_ISSUES'):
    code, body = call(path)
    print('HTTP', code, path.split('?', 1)[0])
    try:
        data = json.loads(body)
    except json.JSONDecodeError:
        print('non-JSON response, first 200 chars:', body[:200])
        continue
    if path == '/myself':
        print(json.dumps({k: data.get(k) for k in ('accountId', 'displayName', 'emailAddress', 'active')}))
    else:
        print(json.dumps({k: v.get('havePermission') for k, v in data.get('permissions', {}).items()}))
PYCHECK
