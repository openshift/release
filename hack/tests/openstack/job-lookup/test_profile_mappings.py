#!/usr/bin/env python3
"""Check intended GSM mappings without accessing live GSM credentials."""
from pathlib import Path
import re

config = Path('core-services/ci-secret-bootstrap/gsm-config.yaml').read_text()
blocks = re.findall(r'(?ms)^  - dockerconfig:.*?(?=^  - dockerconfig:|\Z)', config)
profiles = re.findall(r'name: cluster-secrets-(openstack-[\w-]+)', config)
assert len(profiles) == 9, f'expected nine registered profiles, got {profiles}'
expected = {'username', 'password', 'url'}
for profile in profiles:
    block = next((b for b in blocks if f'name: cluster-secrets-{profile}\n' in b), None)
    assert block, f'missing cluster-secrets-{profile}'
    mapping = re.search(r'(?m)^    - collection: shiftstack-secrets\n      fields:\n((?:      - .*\n)+)      group: prow-job-lookup$', block)
    assert mapping, f'{profile}: missing shiftstack-secrets/prow-job-lookup mapping'
    fields = set(re.findall(r'^      - name: ([\w-]+)$', mapping.group(1), re.M))
    assert fields == expected, f'{profile}: expected {expected}, got {fields}'
for block in blocks:
    if 'name: cluster-secrets-openstack-' not in block:
        assert 'group: prow-job-lookup' not in block, 'non-OpenStack profile has lookup credentials'
import yaml

workflow_path = Path('ci-operator/step-registry/openshift/e2e/openstack/etcd-scaling/openshift-e2e-openstack-etcd-scaling-workflow.yaml')
workflow = yaml.safe_load(workflow_path.read_text())
post = workflow['workflow']['steps']['post']
assert not any(step.get('ref') == 'openstack-job-lookup' for step in post), 'obsolete post lookup still runs'
print('All nine OpenStack profile mappings are present; obsolete post lookup removed')
