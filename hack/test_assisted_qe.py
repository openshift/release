#!/usr/bin/env python3
"""Offline checks for the Assisted QE launcher contract."""
from pathlib import Path
import re
import subprocess
import unittest

import yaml

REPO = Path(__file__).resolve().parents[1]
ROOT = REPO / 'ci-operator/step-registry/assisted/qe'
CONFIG = (REPO / 'ci-operator/config/openshift/assisted-test-infra'
          / 'openshift-assisted-test-infra-master__qe.yaml')
PHASES = ('cleanup', 'setup', 'regression', 'ui', 'gather', 'release')


def definition(phase):
    return yaml.safe_load((ROOT / phase / f'assisted-qe-{phase}-ref.yaml').read_text())['ref']


def launcher(phase):
    return ROOT / phase / definition(phase)['commands']


class LauncherContractTests(unittest.TestCase):
    def test_shell_syntax(self):
        for phase in PHASES:
            with self.subTest(phase=phase):
                subprocess.run(['bash', '-n', str(launcher(phase))], check=True)

    def test_workflow_step_order_and_ui_override(self):
        workflow = ROOT / 'regression/assisted-qe-regression-workflow.yaml'
        shared = yaml.safe_load(workflow.read_text())['workflow']
        self.assertEqual(shared['steps'], {
            'pre': [{'ref': 'assisted-qe-cleanup'}, {'ref': 'assisted-qe-setup'}],
            'test': [{'ref': 'assisted-qe-regression'}],
            'post': [{'ref': 'assisted-qe-gather'}, {'ref': 'assisted-qe-release'}],
        })
        jobs = {job['as']: job for job in yaml.safe_load(CONFIG.read_text())['tests']}
        api = jobs['saas-api-sanity']
        ui = jobs['saas-ui-sno-e2e']
        for job in (api, ui):
            self.assertEqual(job['steps']['workflow'], shared['as'])
            self.assertEqual(job['steps']['leases'], api['steps']['leases'])
            self.assertEqual(job['max_concurrency'], 1)
        self.assertEqual(ui['steps']['test'], [{'ref': 'assisted-qe-ui'}])
        ui_env = ui['steps']['env']
        self.assertEqual(ui_env['QE_FLOW'], 'ui-sno')
        self.assertRegex(ui_env['ASSISTED_TEST_INFRA_REF'], r'^[a-f0-9]{40}$')

    def test_workload_parameters_are_declared_by_the_setup_step(self):
        settings = {param['name']: param['default'] for param in definition('setup')['env']}
        jobs = {job['as']: job['steps']['env'] for job in yaml.safe_load(CONFIG.read_text())['tests']}
        for params in jobs.values():
            self.assertLessEqual(params.keys(), settings.keys())
            self.assertEqual((params['OCP_MAJOR_VERSION'], params['OCP_MINOR_VERSION']), ('5', '0'))
        self.assertEqual(jobs['saas-api-sanity']['ASSISTED_TEST_INFRA_MARKER'], 'sanity')
        self.assertEqual(jobs['saas-ui-sno-e2e']['ASSISTED_MINIMAL_ISO'], 'true')
        self.assertEqual(settings['ASSISTED_MINIMAL_ISO'], 'false')

    def test_generated_periodics_match_profiles(self):
        jobs_file = (REPO / 'ci-operator/jobs/openshift/assisted-test-infra'
                     / 'openshift-assisted-test-infra-master-periodics.yaml')
        jobs = {job['name']: job for job in yaml.safe_load(jobs_file.read_text())['periodics']}
        for profile in ('saas-api-sanity', 'saas-ui-sno-e2e'):
            with self.subTest(profile=profile):
                job = jobs[f'periodic-ci-openshift-assisted-test-infra-master-qe-{profile}']
                self.assertEqual(job['job_queue_name'], 'assisted-qe')
                self.assertEqual(job['max_concurrency'], 1)
                self.assertIn(f'--target={profile}', job['spec']['containers'][0]['args'])

    def test_host_checkout_is_pinned_once_and_verified_for_each_phase(self):
        pins = [setting['default'] for phase in PHASES for setting in definition(phase).get('env', [])
                if setting['name'] == 'ASSISTED_QE_CI_REF']
        self.assertEqual(len(pins), 1)
        self.assertRegex(pins[0], re.compile(r'^[a-f0-9]{40}$'))
        cleanup = launcher('cleanup').read_text()
        self.assertIn('StrictHostKeyChecking=no', cleanup)
        self.assertIn('UserKnownHostsFile=/dev/null', cleanup)
        self.assertIn('rev-parse HEAD', cleanup)
        self.assertIn('ci.cleanup.cleanup', cleanup)
        self.assertIn('--stage-token-stdin', cleanup)
        for phase in PHASES[1:]:
            with self.subTest(phase=phase):
                source = launcher(phase).read_text()
                self.assertIn('source "${SHARED_DIR}/qe-ssh.sh"', source)
                self.assertIn('qe_check_pin', source)
                self.assertNotIn('git clone', source)

    def test_stage_credentials_are_available_only_to_ui(self):
        stage_fields = {'ocm_username', 'ocm_password'}
        for phase in PHASES:
            fields = {cred['field'] for cred in definition(phase)['credentials']}
            self.assertIn('ssh_private_key', fields)
            self.assertNotIn('ssh_known_hosts', fields)
            self.assertNotIn('ui_lab_config', fields)
            expected = stage_fields if phase == 'ui' else set()
            self.assertEqual(fields & stage_fields, expected)

    def test_result_publish_and_release_use_host_entry_points(self):
        gather = launcher('gather').read_text()
        self.assertIn('ci/junit.py', gather)
        self.assertIn('status=1', gather)
        self.assertIn('results-status.txt', gather)
        self.assertIn('ci/gather/datahub.py', gather)
        self.assertIn('python3 -m ci.release.release', launcher('release').read_text())
        for phase in PHASES:
            self.assertNotIn('datahub-url.txt', launcher(phase).read_text())


if __name__ == '__main__':
    unittest.main()
