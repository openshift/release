#!/bin/bash
set -euo pipefail
set +x
[[ -f "${SHARED_DIR}/STS_ROTATION_READY" ]] || {
  echo "STS role rotation did not reach role B" >&2
  exit 1
}
export AWS_SHARED_CREDENTIALS_FILE="${CLUSTER_PROFILE_DIR}/.awscred"
export AWS_EC2_METADATA_DISABLED=true
python3 - <<'PYTHON'
import json
import os
import pathlib
import re
import time

import boto3
from botocore.config import Config
from botocore.exceptions import ClientError

shared_dir = pathlib.Path(os.environ['SHARED_DIR'])
state = json.loads((shared_dir / 'quay-sts-state.json').read_text())
run_id = state['run_id']
if not re.fullmatch(r'[a-f0-9]{16}', run_id):
    raise RuntimeError('Invalid run identity')
role_a = 'quay-sts-' + run_id
role_b = role_a + '-b'
if state['role'] != role_a or state['second_role'] != role_b:
    raise RuntimeError('Unexpected role names in state')

options = Config(connect_timeout=10, read_timeout=30,
                 retries={'mode': 'standard', 'max_attempts': 5})
session = boto3.Session(region_name=state['region'])
if session.client('sts', config=options).get_caller_identity()['Account'] != state['account']:
    raise RuntimeError('AWS identity differs from provisioning state')
iam = session.client('iam', config=options)

run_tag = {'Key': 'quay-sts-run', 'Value': state['run_id']}
for role_name in (role_a, role_b):
    role = iam.get_role(RoleName=role_name)['Role']
    if run_tag not in role.get('Tags', []):
        raise RuntimeError(f'Role ownership tag mismatch for {role_name}')

iam.delete_role_policy(RoleName=role_a, PolicyName='quay-sts-bucket')
for attempt in range(1, 11):
    try:
        iam.delete_role(RoleName=role_a)
        break
    except ClientError as error:
        if error.response['Error']['Code'] != 'DeleteConflict' or attempt == 10:
            raise
        time.sleep(attempt)

try:
    iam.get_role(RoleName=role_a)
except ClientError as error:
    if error.response['Error']['Code'] != 'NoSuchEntity':
        raise
else:
    raise RuntimeError(f'Role A still exists: {role_a}')

iam.get_role(RoleName=role_b)
(shared_dir / 'STS_ROLE_A_DELETED').write_text(role_a)
print('Deleted STS role A and verified role B remains')
PYTHON
