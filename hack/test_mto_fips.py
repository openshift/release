"""Regression checks for MTO's FIPS job and OLM/direct e2e failure propagation."""
from pathlib import Path
import subprocess
import tempfile
import unittest

import yaml


ROOT = Path(__file__).resolve().parents[1]
CONFIG = ROOT / 'ci-operator/config/openshift/multiarch-tuning-operator/openshift-multiarch-tuning-operator-main__ocp51.yaml'
WRAPPER = ROOT / 'ci-operator/step-registry/multiarch/tuning-operator/e2e/olm-kustomize/multiarch-tuning-operator-e2e-olm-kustomize-commands.sh'


class MTOFIPSTest(unittest.TestCase):
    def test_main_required_fips_job(self):
        self.check_required_fips_job(CONFIG)

    def test_v1x_required_fips_job(self):
        self.check_required_fips_job(CONFIG.with_name('openshift-multiarch-tuning-operator-v1.x__ocp51.yaml'))

    def check_required_fips_job(self, config_path):
        config = yaml.safe_load(config_path.read_text())
        jobs = {job['as']: job for job in config['tests']}
        self.assertIn('e2e-aws', jobs)
        self.assertIn('e2e-aws-fips', jobs)
        job = jobs['e2e-aws-fips']
        self.assertFalse(job.get('optional', False))
        self.assertTrue(job.get('always_run', True))
        self.assertNotIn('cron', job)
        self.assertNotIn('interval', job)
        # Runtime Dockerfile/RPM changes must not match the documentation-only skip rule.
        import re
        skip = job.get('skip_if_only_changed', '(?!)')
        for path in ('Dockerfile', 'runtime/rpms.in.yaml', 'runtime/rpms.lock.yaml'):
            self.assertIsNone(re.search(skip, path))
        steps = job['steps']
        self.assertEqual(steps['env']['FIPS_ENABLED'], 'true')
        self.assertEqual(config['releases']['multi-initial']['candidate']['version'], '5.1')
        old_config = yaml.safe_load(config_path.with_name(config_path.name.replace('__ocp51', '__ocp422')).read_text())
        self.assertNotIn('e2e-aws-fips', {test['as'] for test in old_config['tests']})
        fips_chain = yaml.safe_load((ROOT / 'ci-operator/step-registry/ipi/aws/pre/fips/ipi-aws-pre-fips-chain.yaml').read_text())
        # Defer the chain's final check until heterogeneous workers have joined.
        self.assertEqual(steps['pre'], fips_chain['chain']['steps'][:-1])
        self.assertEqual(steps['test'], [
            {'ref': 'ipi-install-heterogeneous'}, {'ref': 'fips-check'},
            {'ref': 'multiarch-tuning-operator-e2e-olm-kustomize'}])
        self.assertEqual(steps['dependencies']['OPERATOR_IMAGE'], 'pipeline:multiarch-tuning-operator')
        self.assertEqual(steps['workflow'], 'ipi-aws')
        operator_image = next(image for image in config['images']['items']
                              if image['to'] == 'multiarch-tuning-operator')
        self.assertNotIn('from', operator_image, 'must retain PR Dockerfile runtime base')

    def test_wrapper_propagates_failures(self):
        for olm, direct in ((0, 0), (1, 0), (0, 1)):
            with self.subTest(olm=olm, direct=direct), tempfile.TemporaryDirectory() as directory:
                script = Path(directory) / 'hack/deploy-and-e2e.sh'
                script.parent.mkdir()
                script.write_text(f'#!/bin/bash\nif [[ "$USE_OLM" == true ]]; then exit {olm}; else exit {direct}; fi\n')
                script.chmod(0o755)
                result = subprocess.run(['bash', str(WRAPPER)], cwd=directory)
                self.assertEqual(result.returncode, olm or direct)


if __name__ == '__main__':
    unittest.main()
