#!/usr/bin/env python3
"""Generate private release-controller variants of selected multi-arch jobs."""

import argparse
import copy
from pathlib import Path

import yaml


def private_job(source):
    job = copy.deepcopy(source)
    job['name'] += '-priv'
    job['hidden'] = True
    job['prowjob_defaults'] = {'tenant_id': 'deck-internal'}
    # Match prowgen's release_controller setting: only the release controller
    # normally launches these jobs, rather than the public job's regular cadence.
    job.pop('interval', None)
    job.pop('minimum_interval', None)
    job['cron'] = '@yearly'
    job['labels'].update(
        {
            'ci.openshift.io/generator': 'private-multi-jobs',
            'ci-operator.openshift.io/release-controller': 'true',
            'pj-rehearse.openshift.io/can-be-rehearsed': 'false',
        }
    )
    decoration = job.setdefault('decoration_config', {})
    decoration['gcs_configuration'] = {
        'bucket': 'origin-ci-private',
        'job_url_prefix': 'https://deck-internal.ci.openshift.org/view/',
        'mediaTypes': {'log': 'text/plain'},
    }
    decoration['gcs_credentials_secret'] = 'gce-sa-credentials-gcs-private'
    return job


def generate(repo, config):
    outputs = {}
    for entry in config['jobs']:
        source = yaml.safe_load((repo / entry['source']).read_text(encoding='utf-8'))
        jobs = []
        for name in entry['names']:
            matches = [job for job in source['periodics'] if job['name'] == name]
            if len(matches) != 1:
                raise ValueError(f'Expected exactly one source job named {name}')
            jobs.append(private_job(matches[0]))
        outputs[entry['output']] = {
            'periodics': sorted(jobs, key=lambda job: job['name'])
        }
    return outputs


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('release_repo', type=Path)
    args = parser.parse_args()
    config = yaml.safe_load(
        Path(__file__).with_name('config.yaml').read_text(encoding='utf-8')
    )
    for path, output in generate(args.release_repo, config).items():
        (args.release_repo / path).write_text(
            yaml.safe_dump(output, sort_keys=True), encoding='utf-8'
        )


if __name__ == '__main__':
    main()
