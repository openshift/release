import copy
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

import yaml

SPEC = importlib.util.spec_from_file_location(
    'private_multi_jobs', Path(__file__).with_name('generate.py')
)
generator = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(generator)


ROOT = Path(__file__).resolve().parents[3]


class PrivateMultiJobsTest(unittest.TestCase):
    def test_selected_422_jobs_match_private_controller_references(self):
        config = yaml.safe_load(
            Path(__file__).with_name('config.yaml').read_text(encoding='utf-8')
        )
        outputs = generator.generate(ROOT, config)
        output = [job for shard in outputs.values() for job in shard['periodics']]
        self.assertEqual(len(output), 3)
        controller = json.loads(
            (
                ROOT
                / 'core-services/release-controller/_releases/priv/release-ocp-4.22-multi.json'
            ).read_text(encoding='utf-8')
        )
        expected = {
            controller['verify'][name]['prowJob']['name']
            for name in (
                'e2e-aws-ovn-multi-a-a',
                'e2e-aws-ovn-multi-x-x',
                'hypershift-e2e-aks-multi-x-ax',
            )
        }
        self.assertEqual({job['name'] for job in output}, expected)
        for job in output:
            self.assertEqual(job['labels']['job-release'], '4.22')
            self.assertTrue(job['hidden'])
            self.assertEqual(
                job['prowjob_defaults'], {'tenant_id': 'deck-internal'}
            )
            decoration = job['decoration_config']
            self.assertEqual(
                decoration['gcs_configuration']['bucket'], 'origin-ci-private'
            )
            self.assertEqual(
                decoration['gcs_credentials_secret'], 'gce-sa-credentials-gcs-private'
            )
            self.assertEqual(job['cron'], '@yearly')
            self.assertNotIn('interval', job)
            self.assertEqual(
                job['labels']['ci-operator.openshift.io/release-controller'], 'true'
            )
            self.assertEqual(
                job['labels']['pj-rehearse.openshift.io/can-be-rehearsed'], 'false'
            )

    def test_copy_preserves_test_and_source_without_mutating_public_job(self):
        source = {
            'name': 'public-test',
            'interval': '168h',
            'minimum_interval': '1h',
            'labels': {'job-release': '4.22'},
            'decoration_config': {'skip_cloning': True},
            'extra_refs': [
                {'org': 'openshift', 'repo': 'multiarch', 'base_ref': 'main'}
            ],
            'spec': {'containers': [{'args': ['--target=arm64-test']}]},
        }
        before = copy.deepcopy(source)
        job = generator.private_job(source)
        self.assertEqual(source, before)
        self.assertEqual(job['spec'], source['spec'])
        self.assertEqual(job['extra_refs'], source['extra_refs'])
        self.assertTrue(job['decoration_config']['skip_cloning'])
        self.assertNotIn('minimum_interval', job)

    def test_missing_or_duplicate_source_job_fails(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            config = {
                'jobs': [
                    {
                        'source': 'jobs.yaml',
                        'output': 'private.yaml',
                        'names': ['selected'],
                    }
                ]
            }
            for jobs in ([], [{'name': 'selected'}, {'name': 'selected'}]):
                (repo / 'jobs.yaml').write_text(
                    yaml.safe_dump({'periodics': jobs}), encoding='utf-8'
                )
                with self.assertRaisesRegex(ValueError, 'exactly one source job'):
                    generator.generate(repo, config)


if __name__ == '__main__':
    unittest.main()
