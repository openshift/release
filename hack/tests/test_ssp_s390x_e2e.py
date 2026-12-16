#!/usr/bin/env python3
"""Exercise the image gate and test sequencing without a cluster or registry."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
STEPS = ROOT / 'ci-operator/step-registry/kubevirt/ssp'
# Fake external commands used by the shell scripts. They record call order and
# return canned image, storage and readiness data. SCENARIO injects failures;
# no registry access, deployment or real SSP test execution happens here.
SHIM = r'''#!/usr/bin/env python3
import json, os, pathlib, sys
p=pathlib.Path(os.environ['FIXTURE'])
a=sys.argv[1:]
name=pathlib.Path(sys.argv[0]).name
with (p/'calls').open('a') as f: f.write(json.dumps([name,*a])+'\n')
scenario=os.environ.get('SCENARIO','')
if name=='oc':
    if a[:2]==['image','info']:
        arch='amd64' if scenario=='wrong-arch' else 's390x'
        image={'config':{'architecture':arch,'os':'linux'},'digest':'sha256:'+'a'*64,'listDigest':'sha256:'+'b'*64}
        print(json.dumps([image,image] if scenario=='multiple-members' else [image] if scenario=='array-member' else image))
    elif 'storageclasses' in a:
        if scenario=='storage-read-error': sys.exit(6)
        default={'metadata':{'annotations':{'storageclass.kubernetes.io/is-default-class':'true'}},'provisioner':'fixture.dynamic'}
        items=[default]
        if scenario in ('no-storage','hpp-failure','late-default','missing-default'):
            items=[]
            if scenario=='late-default' and (p/'csi-ready').exists(): items=[default]
            if (p/'storageclass').exists() and scenario!='missing-default': items=[default]
        if scenario=='two-defaults': items=[default, default]
        if scenario=='static-default': default['provisioner']='kubernetes.io/no-provisioner'
        print(json.dumps({'items':items}))
    elif a[:2]==['patch','--local']:
        source=a[a.index('-f')+1]
        if source.endswith('/webhook.yaml'):
            for kind in ('Issuer','Certificate','Service','ValidatingWebhookConfiguration'):
                print(json.dumps({'kind':kind,'metadata':{'name':'webhook'}}))
        else:
            assert source.endswith('/hostpathprovisioner_cr.yaml')
            selector=json.loads(a[a.index('-p')+1])['spec']['workload']['nodeSelector']
            assert selector=={'node-role.kubernetes.io/worker':''}
            print('kind: HostPathProvisioner')
    elif a[:2]==['annotate','--local']:
        assert a[a.index('-f')+1].endswith('/storageclass-wffc-csi.yaml')
        assert 'storageclass.kubernetes.io/is-default-class=true' in a
        print('kind: StorageClass')
    elif a==['create','-f','-']:
        assert (p/'csi-ready').exists() and sys.stdin.read().strip()=='kind: StorageClass'
        (p/'storageclass').touch()
    elif 'rollout' in a and 'daemonset/hostpath-provisioner-csi' in a:
        if scenario=='hpp-failure': sys.exit(5)
        (p/'csi-ready').touch()
    elif 'wait' in a and 'kv/kubevirt' in a:
        if scenario=='kubevirt-unavailable': sys.exit(8)
    elif 'get' in a and 'crd' in a:
        assert 'cdis.cdi.kubevirt.io' in a and '--ignore-not-found' in a
        if scenario=='crd-read-error': sys.exit(8)
        if (p/'operator').exists(): print('customresourcedefinition.apiextensions.k8s.io/cdis.cdi.kubevirt.io')
    elif 'get' in a and 'cdis.cdi.kubevirt.io' in a:
        assert (p/'operator').exists()
        if scenario=='cdi-read-error': sys.exit(8)
        if (p/'cdi').exists(): print('cdi.cdi.kubevirt.io/cdi')
    elif 'get' in a and 'cdi-operator' in a:
        if (p/'operator').exists(): print('deployment.apps/cdi-operator')
    elif 'create' in a:
        assert a==['create','namespace','cdi','--dry-run=client','-o','yaml']
        print('namespace: cdi')
    elif 'apply' in a:
        assert '--server-side' in a
        if a[-1]=='-':
            manifest=sys.stdin.read().strip()
            if manifest.startswith('{'):
                assert 'serving-cert-secret-name' in manifest and 'inject-cabundle' in manifest
                assert 'Issuer' not in manifest and 'Certificate' not in manifest
            else:
                assert manifest in ('namespace: cdi','kind: HostPathProvisioner')
        elif a[-1].endswith(('/namespace.yaml','/operator.yaml')):
            assert 'hostpath-provisioner-operator/releases/download/v0.27.1/' in a[-1]
        elif a[-1].endswith('/cdi-operator.yaml'):
            (p/'operator').touch()
        elif a[-1].endswith('/cdi-cr.yaml'):
            assert (p/'operator').exists()
            (p/'cdi').touch()
        else: sys.exit(10)
    elif 'wait' in a and a[-1].endswith('/cdi'):
        assert (p/'cdi').exists()
        if scenario=='cdi-unavailable': sys.exit(8)
    elif 'rollout' in a and scenario=='rollout-failure': sys.exit(5)
    else: print(json.dumps({'status':{'observedVersion':'v1','observedKubeVirtVersion':'v2'}}))
elif name=='make' and a==['functest']:
    assert pathlib.Path(os.environ['KUBECONFIG']) == p/'shared/kubeconfig'
    assert '192.0.2.10' in os.environ['NO_PROXY'].split(',')
    assert 'registry.test' in os.environ['no_proxy'].split(',')
    if scenario=='test-failure': sys.exit(7)
elif name=='deploy-kubevirt-and-cdi.sh' and scenario=='dependency-failure': sys.exit(9)
'''

# Each test creates a tiny fake SSP checkout and private/public CI directories.
# Fake oc/make are first on PATH; the scripts under test still run with real bash/jq.
class Tests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root=Path(self.tmp.name)
        for directory in ['bin','shared','artifacts','automation/common','hack']:
            (self.root/directory).mkdir(parents=True)
        for name in ['bin/oc','bin/make','automation/common/deploy-kubevirt-and-cdi.sh','hack/install-network-policy.sh']:
            p=self.root/name;p.write_text(SHIM);p.chmod(0o755)
        (self.root/'automation/common/versions.sh').write_text('CDI_VERSION=v1.2.3\n')
        (self.root/'internal_ip').write_text('192.0.2.10\n')
        (self.root/'shared/kubeconfig').write_text('fixture')
        self.env=dict(os.environ,FIXTURE=str(self.root),CLUSTER_PROFILE_DIR=str(self.root),NO_PROXY='registry.test',SHARED_DIR=str(self.root/'shared'),ARTIFACT_DIR=str(self.root/'artifacts'),PATH=str(self.root/'bin')+os.pathsep+os.environ['PATH'],CI_OPERATOR_IMG='registry.test:5000/job/operator:latest',CI_VALIDATOR_IMG='registry.test:5000/job/validator@sha256:'+'b'*64)
        self.env['CLUSTER_API_ACTION']='rebuild'
    # Helpers launch the real shell steps. e2e() first creates the image handoff,
    # matching the prerequisite that the full job has before reaching its test step.
    def run_step(self,step,scenario=''):
        return subprocess.run(['bash',str(STEPS/step)],cwd=self.root,env=dict(self.env,SCENARIO=scenario),capture_output=True,text=True)
    def gate(self,scenario=''):
        return self.run_step('images/check/kubevirt-ssp-images-check-commands.sh',scenario)
    def e2e(self,scenario=''):
        self.assertEqual(self.gate().returncode,0)
        return self.run_step('e2e/kubevirt-ssp-e2e-commands.sh',scenario)
    def calls(self): return [json.loads(s) for s in (self.root/'calls').read_text().splitlines()]
    # Image cases check digest pinning, accepted JSON shapes and architecture rejection.
    def test_pin_preserves_registry_port_for_tag_and_digest(self):
        self.assertEqual(self.gate().returncode,0)
        data=json.loads((self.root/'shared/ssp-images.json').read_text())
        self.assertEqual(data['operator'],'registry.test:5000/job/operator@sha256:'+'a'*64)
        self.assertEqual(data['validator'],'registry.test:5000/job/validator@sha256:'+'a'*64)
    def test_single_array_member(self):
        self.assertEqual(self.gate('array-member').returncode,0)
    def test_ambiguous_members_rejected(self):
        self.assertNotEqual(self.gate('multiple-members').returncode,0)
        self.assertFalse((self.root/'shared/ssp-images.json').exists())
    def test_wrong_architecture_does_not_publish_images(self):
        self.assertNotEqual(self.gate('wrong-arch').returncode,0)
        self.assertFalse((self.root/'shared/ssp-images.json').exists())
    # Test-flow cases check ordering and that failures stop later actions while
    # preserving the failed command exit status in the public result artifact.
    def test_successful_setup_before_tests(self):
        result=self.e2e();self.assertEqual(result.returncode,0,result.stderr)
        calls=self.calls()
        self.assertFalse(any('apply' in c or 'create' in c or 'patch' in c for c in calls))
        dep=next(i for i,c in enumerate(calls) if c[0]=='deploy-kubevirt-and-cdi.sh')
        self.assertLess(dep,calls.index(['make','deploy']))
        self.assertLess(calls.index(['make','deploy']),calls.index(['make','functest']))
        self.assertEqual(json.loads((self.root/'artifacts/ssp-result.json').read_text()),{'phase':'complete','exit_code':0})
    def test_reuse_installs_cdi_once_before_functests(self):
        self.env['CLUSTER_API_ACTION']='reuse'
        result=self.e2e()
        self.assertEqual(result.returncode,0,result.stderr)
        calls=self.calls()
        release='https://github.com/kubevirt/containerized-data-importer/releases/download/v1.2.3'
        self.assertEqual([c[-1] for c in calls if 'apply' in c],
                         ['-',release+'/cdi-operator.yaml',release+'/cdi-cr.yaml'])
        self.assertFalse(any(c[0]=='deploy-kubevirt-and-cdi.sh' or 'patch' in c for c in calls))
        self.assertEqual([c[-1] for c in calls if 'wait' in c or 'apply' in c or c[0]=='make'],
                         ['kv/kubevirt','-',release+'/cdi-operator.yaml','crd/cdis.cdi.kubevirt.io',
                          release+'/cdi-cr.yaml','cdi/cdi','deploy','functest'])

        # The same cluster now has CDI. Even looking up new releases is unnecessary.
        (self.root/'automation/common/versions.sh').unlink()
        result=self.e2e()
        self.assertEqual(result.returncode,0,result.stderr)
        repeat=self.calls()[len(calls):]
        self.assertFalse(any(c[0]=='deploy-kubevirt-and-cdi.sh' or 'apply' in c or 'patch' in c for c in repeat))
        self.assertEqual([c[-1] for c in repeat if 'wait' in c or c[0]=='make'],
                         ['kv/kubevirt','cdi.cdi.kubevirt.io/cdi','deploy','functest'])

    def test_reuse_resumes_an_incomplete_cdi_install(self):
        self.env['CLUSTER_API_ACTION']='reuse'
        (self.root/'operator').touch()
        result=self.e2e()
        self.assertEqual(result.returncode,0,result.stderr)
        self.assertEqual([c[-1].split('/')[-1] for c in self.calls() if 'apply' in c],['cdi-cr.yaml'])
        self.assertIn(['make','functest'],self.calls())

    def test_reuse_stops_on_lookup_or_readiness_errors(self):
        self.env['CLUSTER_API_ACTION']='reuse'
        (self.root/'operator').touch()
        (self.root/'cdi').touch()
        for scenario in ['kubevirt-unavailable','crd-read-error','cdi-read-error','cdi-unavailable']:
            with self.subTest(scenario=scenario):
                self.assertEqual(self.e2e(scenario).returncode,8)
                self.assertFalse(any('apply' in c or 'patch' in c or c[0] in ('make','deploy-kubevirt-and-cdi.sh')
                                     for c in self.calls()))
                self.assertEqual(json.loads((self.root/'artifacts/ssp-result.json').read_text()),
                                 {'phase':'dependencies','exit_code':8})

    def test_rebuild_installs_hpp_before_dependencies(self):
        result = self.e2e('no-storage')
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.calls()
        self.assertIn(['oc', 'create', '-f', '-'], calls)
        self.assertLess(calls.index(['oc', 'create', '-f', '-']), calls.index(['deploy-kubevirt-and-cdi.sh']))
        self.assertIn(['make', 'functest'], calls)

    def test_default_supplied_during_hpp_rollout_is_preserved(self):
        result = self.e2e('late-default')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.root/'csi-ready').exists())
        self.assertFalse((self.root/'storageclass').exists())

    def test_bad_storage_or_reuse_does_not_install_hpp(self):
        for scenario in ('storage-read-error', 'static-default', 'two-defaults', 'no-storage'):
            with self.subTest(scenario=scenario):
                self.env['CLUSTER_API_ACTION'] = 'reuse' if scenario=='no-storage' else 'rebuild'
                self.assertNotEqual(self.e2e(scenario).returncode, 0)
                self.assertFalse(any('apply' in c or 'create' in c or 'patch' in c for c in self.calls()))
                self.assertFalse(any(c[0]=='deploy-kubevirt-and-cdi.sh' for c in self.calls()))

    def test_hpp_must_be_ready_and_default(self):
        for scenario in ('hpp-failure', 'missing-default'):
            with self.subTest(scenario=scenario):
                result = self.e2e(scenario)
                self.assertEqual(result.returncode, 5 if scenario=='hpp-failure' else 1, result.stderr)
                self.assertFalse(any(c[0]=='deploy-kubevirt-and-cdi.sh' for c in self.calls()))
                self.assertEqual(json.loads((self.root/'artifacts/ssp-result.json').read_text())['phase'], 'storage')

    def test_dependency_failure_stops_deploy(self):
        self.assertEqual(self.e2e('dependency-failure').returncode,9)
        self.assertNotIn(['make','deploy'],self.calls())
    def test_rollout_failure_stops_tests(self):
        self.assertEqual(self.e2e('rollout-failure').returncode,5)
        self.assertNotIn(['make','functest'],self.calls())
    def test_test_failure_retains_status(self):
        self.assertEqual(self.e2e('test-failure').returncode,7)
        self.assertEqual(json.loads((self.root/'artifacts/ssp-result.json').read_text()),{'phase':'functest','exit_code':7})

if __name__=='__main__': unittest.main()
