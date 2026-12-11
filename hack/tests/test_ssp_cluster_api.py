#!/usr/bin/env python3
"""Run the Prow scripts with fixture API/oc commands. No cluster access."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

# These are local tests of the real shell scripts, not Prow runtime scripts.
# All identities, URLs and credentials below are deliberately fake fixture data.
ROOT = Path(__file__).resolve().parents[2]
STEPS = ROOT / 'ci-operator/step-registry/kubevirt/ssp/cluster'
VERSION = '4.19.12'
RELEASE = 'example.test/release@sha256:' + 'a' * 64
CLUSTER_ID = '00000000-0000-0000-0000-000000000001'

# Model the three HTTP replies used by the client: initial status, rebuild
# acknowledgement and subsequent status. Unexpected arguments fail the test.
SHIM = r'''#!/usr/bin/env python3
import json, os, pathlib, sys
p = pathlib.Path(os.environ['FIXTURE'])
a = sys.argv[1:]
scenario = os.environ.get('SCENARIO', '')
with (p/'calls').open('a') as f:
    f.write(json.dumps([pathlib.Path(sys.argv[0]).name, *a]) + '\n')
def value(flag): return a[a.index(flag)+1]
def emit(obj): print(json.dumps(obj))
version = '4.19.12'
release = 'example.test/release@sha256:' + 'a'*64
cid = '00000000-0000-0000-0000-000000000001'
route_host = 'custom-monitoring.apps.private.example.test'
if pathlib.Path(sys.argv[0]).name == 'curl':
    if '/api/v1/query?' in a[-1]:
        assert a[-1] == f'https://{route_host}/api/v1/query?query=vector%281%29'
        assert value('--resolve') == f'{route_host}:443:192.0.2.10'
        assert a[0] == '-q' and value('--proto') == '=https' and value('--noproxy') == '*'
        assert not {'--location', '--insecure', '-k'}.intersection(a)
        assert pathlib.Path(value('--cacert')).read_text().strip() == 'FIXTURE-INGRESS-CA'
        header = value('--header')
        assert header.startswith('@') and 'PROMETHEUS-SECRET' not in ' '.join(a)
        assert pathlib.Path(header[1:]).read_text() == 'Authorization: Bearer PROMETHEUS-SECRET\n'
        if scenario == 'route-tls': sys.exit(60)
        response = {'status':'success','data':{'resultType':'vector','result':[{'value':[0,'1']}]}}
        pathlib.Path(value('--output')).write_text('<html>Login</html>' if scenario == 'login-page' else json.dumps(response))
        print('403' if scenario == 'route-denied' else '200', end='')
        sys.exit(0)
    method = value('--request')
    assert value('--proto') == '=https' and '--tlsv1.2' in a
    assert a[0] == '-q' and not {'--location','--retry'}.intersection(a)
    assert '--insecure' in a and '--cacert' not in a
    headers = [a[i+1] for i, arg in enumerate(a) if arg in ('--header', '-H')]
    if a[-1] == 'https://192.0.2.10:8000/kubeconfig':
        assert method == 'GET' and headers == ['Accept: text/plain']
        if os.environ['CLUSTER_API_ACTION'] == 'rebuild':
            assert (p/'posted').exists() and (p/'observed').exists()
        (p/'downloaded').touch()
        pathlib.Path(value('--output')).write_bytes(b'' if scenario == 'empty-config' else (p/'kubeconfig').read_bytes())
        print('404' if scenario == 'missing-config' else '200', end='')
        sys.exit(0)
    assert headers == ['Accept: application/json']
    assert all('TEST-SECRET' not in arg for arg in a)
    assert not any(arg.startswith('--data') for arg in a)
    old = '2026-11-20T15:15:58+00:00'
    new = '2026-12-02T15:15:58+00:00'
    code = '200'
    if method == 'POST':
        assert a[-1] == 'https://192.0.2.10:8000/rebuild'
        (p/'posted').touch()
        if scenario == 'lost-response': sys.exit(28)
        body, code = {'state':'STARTED'}, '202'
        if scenario == 'conflict': body, code = {'state':'RUNNING'}, '409'
    else:
        assert method == 'GET' and a[-1] == 'https://192.0.2.10:8000/status'
        state, start, phase = 'READY', old, 'complete'
        if (p/'posted').exists():
            if not (p/'observed').exists():
                state, start, phase = 'REBUILDING', new, 'finalize'
                if scenario == 'defer': state, start, phase = 'DEFER', '', ''
                (p/'observed').touch()
            else:
                state, start, phase = 'READY', new, 'complete'
            if scenario == 'stale': state, start, phase = 'READY', old, 'complete'
            if scenario == 'early-ready' and state == 'READY' and not (p/'finalizing').exists():
                phase = 'finalize'
                (p/'finalizing').touch()
            if scenario == 'invalid-phase' and state == 'READY': phase = 'bootstrap'
            if scenario == 'changed' and state == 'READY': start = '2026-12-03T00:00:00+00:00'
            if scenario == 'failed': state = 'ERROR'
            if scenario == 'aborted': state = 'ABORTED'
            if scenario == 'handoff-race' and (p/'downloaded').exists(): start = '2026-12-03T00:00:00+00:00'
        elif scenario == 'first': state, start, phase = 'NONE', '', ''
        elif scenario == 'busy': state, phase = 'REBUILDING', 'bootstrap'
        elif scenario == 'needs-recovery': state = 'ERROR'
        elif scenario == 'dns-error':
            print('PRIVATE-ERROR', file=sys.stderr)
            sys.exit(6)
        elif scenario == 'unavailable': code = '503'
        elif scenario == 'unauthorized': code = '401'
        elif scenario == 'redirect': code = '302'
        elif scenario == 'transient' and not (p/'retried').exists():
            (p/'retried').touch()
            code = '503'
        body = dict(state=state, phase=phase, startedTimestamp=start, latestTimestamp=start)
    pathlib.Path(value('--output')).write_text(json.dumps(body))
    print(code, end='')
else:
    if a[:2] == ['config','view']:
        path = next(v.split('=',1)[1] for v in a if v.startswith('--kubeconfig='))
        print(pathlib.Path(path).read_text())
    elif a[:2] == ['config','set-cluster']:
        path = pathlib.Path(os.environ['KUBECONFIG'])
        assert f'--kubeconfig={path}' in a and path != p/'shared/kubeconfig'
        config = json.loads(path.read_text())
        entry = config['clusters'][0]
        assert a[-2:] == ['--', entry['name']]
        for field in ('server', 'tls-server-name'):
            entry['cluster'][field] = next(v.split('=', 1)[1] for v in a if v.startswith(f'--{field}='))
        path.write_text(json.dumps(config))
        if scenario == 'config-write-failure':
            print('PRIVATE-ERROR', file=sys.stderr)
            sys.exit(1)
    elif 'clusterversion' in a:
        if os.environ.get('CLUSTER_API_VERIFY_MODE') in ('api', 'connectivity'):
            cluster = json.loads(pathlib.Path(os.environ['KUBECONFIG']).read_text())['clusters'][0]['cluster']
            assert cluster['server'].startswith('https://192.0.2.10:')
            assert '192.0.2.10' in os.environ['NO_PROXY'].split(',')
            assert cluster['tls-server-name']
        else:
            assert pathlib.Path(os.environ['KUBECONFIG']) == p/'shared/kubeconfig'
        if scenario == 'unreachable':
            print('lookup private-cluster.example.test: no such host', file=sys.stderr)
            sys.exit(1)
        emit({'spec':{'clusterID':'wrong' if scenario=='wrong-cluster' else cid},'status':{'desired':{'version':version,'image':release},'history':[{'state':'Completed'}],'conditions':[{'type':k,'status':v} for k,v in [('Available','True'),('Progressing','False'),('Failing','False')]]}})
    elif 'route' in a:
        assert value('-n') == 'openshift-monitoring' and value('route') == 'prometheus-k8s'
        assert value('-o') == 'jsonpath={.status.ingress[0].host}'
        print('' if scenario == 'no-ingress' else route_host)
    elif 'configmap' in a:
        assert value('-n') == 'openshift-config-managed' and value('configmap') == 'default-ingress-cert'
        assert value('-o') == r'jsonpath={.data.ca-bundle\.crt}'
        print('FIXTURE-INGRESS-CA')
    elif 'token' in a:
        assert value('-n') == 'openshift-monitoring' and value('create') == 'token'
        assert value('token') == 'prometheus-k8s' and '--duration=10m' in a
        print('PROMETHEUS-SECRET')
    elif 'nodes' in a:
        emit({'items':[{'metadata':{'labels':{'node-role.kubernetes.io/master' if n<3 else 'node-role.kubernetes.io/worker':''}},'status':{'nodeInfo':{'architecture':'amd64' if scenario=='wrong-arch' else 's390x'},'conditions':[{'type':'Ready','status':'True'}]}} for n in range(5)]})
    elif 'clusteroperators' in a:
        emit({'items':[{'status':{'conditions':[{'type':k,'status':v} for k,v in [('Available','True'),('Progressing','False'),('Degraded','True' if scenario=='degraded' else 'False')]]}}]})
    else: sys.exit(99)
'''


# Each test gets an isolated directory and fake curl/oc executables. Putting
# them first on PATH intercepts network/cluster commands while bash and jq run
# normally. SCENARIO tells the fake commands which response or failure to return.
class ProvisioningTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        for name in ('bin', 'shared', 'artifacts'):
            (self.root/name).mkdir()
        (self.root/'internal_ip').write_text('192.0.2.10\n')
        for name in ('curl', 'oc'):
            p = self.root/'bin'/name
            p.write_text(SHIM)
            p.chmod(0o755)
        config = {'apiVersion':'v1','kind':'Config','current-context':'test',
                  'clusters':[{'name':'cluster','cluster':{'server':'https://private-cluster.example.test:6443','certificate-authority-data':'Y2E='}}],
                  'contexts':[{'name':'test','context':{'cluster':'cluster','user':'user'}}],
                  'users':[{'name':'user','user':{'token':'KUBECONFIG-SECRET'}}]}
        (self.root/'kubeconfig').write_text(json.dumps(config))
        self.env = dict(os.environ, PATH=str(self.root/'bin')+os.pathsep+os.environ['PATH'], FIXTURE=str(self.root),
                        SHARED_DIR=str(self.root/'shared'), ARTIFACT_DIR=str(self.root/'artifacts'),
                        CLUSTER_PROFILE_DIR=str(self.root),
                        CLUSTER_TYPE='libvirt-s390x-vpn-virt', PROW_JOB_ID='test-job-1',
                        CLUSTER_API_ACTION='rebuild', CLUSTER_API_POLL_SECONDS='1',
                        CLUSTER_API_TIMEOUT_SECONDS='9000', CLUSTER_API_VERIFY_SECONDS='10')

    # Run the real provision/verify script and check its console output and public
    # artifacts for leaked fixture secrets. Private shared files are checked separately.
    def run_step(self, name, **env):
        result = subprocess.run(['bash', str(STEPS/name/f'kubevirt-ssp-cluster-{name}-commands.sh')],
                                env=dict(self.env, **env), capture_output=True, text=True, timeout=20)
        public = result.stdout+result.stderr+''.join(p.read_text() for p in (self.root/'artifacts').iterdir())
        for secret in ('192.0.2.10', 'TEST-SECRET', 'KUBECONFIG-SECRET', 'PROMETHEUS-SECRET', 'custom-monitoring.apps.private.example.test', 'PRIVATE-ERROR', 'private-api.example.test', 'private-cluster.example.test'):
            self.assertNotIn(secret, public)
        return result

    def calls(self):
        p = self.root/'calls'
        return [json.loads(line) for line in p.read_text().splitlines()] if p.exists() else []

    def post_count(self):
        return sum('POST' in call for call in self.calls())

    def test_read_only_rehearsal_without_token(self):
        result = self.run_step('provision', CLUSTER_API_ACTION='status')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Sending GET /status (attempt 1)", result.stdout)
        self.assertIn("GET /status returned HTTP 200", result.stdout)
        self.assertIn("state=READY phase=complete startedTimestamp=2026-11-20T15:15:58+00:00", result.stdout)
        self.assertEqual(len(self.calls()), 1)
        self.assertEqual(self.post_count(), 0)

    def test_status_failure_diagnostics(self):
        for scenario, diagnostic in [('dns-error', 'curl exit 6 (host DNS lookup failed)'),
                                     ('unavailable', 'HTTP 503 (expected 200)')]:
            with self.subTest(scenario=scenario):
                result = self.run_step('provision', CLUSTER_API_ACTION='status', SCENARIO=scenario)
                self.assertNotEqual(result.returncode, 0)
                for attempt in (1, 2, 3):
                    self.assertIn(f'GET /status attempt {attempt}: {diagnostic}', result.stderr)

    def test_disabled_target_and_wrong_profile_never_call_api(self):
        self.assertNotEqual(self.run_step('provision', CLUSTER_API_ACTION='disabled').returncode, 0)
        self.assertNotEqual(self.run_step('provision', CLUSTER_TYPE='other').returncode, 0)
        self.assertEqual(self.calls(), [])

    def test_rebuild_requires_a_valid_profile_ip(self):
        ip_file = self.root/'internal_ip'
        ip_file.unlink()
        self.assertNotEqual(self.run_step('provision').returncode, 0)
        for address in ('', '192.0.2.256', '192.0.2.010', 'private-api.example.test'):
            with self.subTest(address=address):
                ip_file.write_text(address)
                self.assertNotEqual(self.run_step('provision').returncode, 0)
        self.assertEqual(self.calls(), [])

    def test_existing_cluster_handoff_only_reads(self):
        result = self.run_step('provision', CLUSTER_API_ACTION='reuse')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([call[-1].rsplit('/', 1)[-1] for call in self.calls()], ['status', 'kubeconfig', 'status'])
        self.assertEqual(self.post_count(), 0)
        self.assertEqual((self.root/'shared/kubeconfig').read_bytes(), (self.root/'kubeconfig').read_bytes())

    def test_reuse_hands_off_verified_kubeconfig_to_functests(self):
        self.assertEqual(self.run_step('provision', CLUSTER_API_ACTION='reuse').returncode, 0)
        expected = json.loads((self.root/'kubeconfig').read_text())
        cluster = expected['clusters'][0]['cluster']
        cluster.update(server='https://192.0.2.10:6443', **{'tls-server-name':'private-cluster.example.test'})
        saved = self.root/'shared/kubeconfig'
        for _ in range(2):
            result = self.run_step('verify', CLUSTER_API_VERIFY_MODE='api')
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(json.loads(saved.read_text()), expected)
            self.assertEqual(saved.stat().st_mode & 0o777, 0o600)
        self.assertFalse(any('route' in call for call in self.calls()))
        self.assertEqual(self.post_count(), 0)

    def test_failed_config_update_keeps_original_kubeconfig(self):
        self.prepare_verification_handoff()
        result = self.run_step('verify', CLUSTER_API_VERIFY_MODE='api', SCENARIO='config-write-failure')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Could not update the VPN kubeconfig', result.stderr)
        self.assertEqual((self.root/'shared/kubeconfig').read_bytes(), (self.root/'kubeconfig').read_bytes())
        self.assertFalse(any('clusterversion' in call for call in self.calls()))

    def test_verify_preserves_explicit_tls_name_port_and_api_path(self):
        self.prepare_verification_handoff()
        saved = self.root/'shared/kubeconfig'
        config = json.loads(saved.read_text())
        cluster = config['clusters'][0]['cluster']
        cluster.update(server='https://private-cluster.example.test:8443/prefix',
                       **{'tls-server-name':'alternate.example.test'})
        saved.write_text(json.dumps(config))
        result = self.run_step('verify', CLUSTER_API_VERIFY_MODE='connectivity')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('Prometheus Route connection verified', result.stdout)
        cluster['server'] = 'https://192.0.2.10:8443/prefix'
        self.assertEqual(json.loads(saved.read_text()), config)

    def test_verify_rejects_bad_lease_before_cluster_access(self):
        self.prepare_verification_handoff()
        (self.root/'internal_ip').write_text('192.0.2.256')
        result = self.run_step('verify', CLUSTER_API_VERIFY_MODE='api')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Invalid IPv4 address', result.stderr)
        self.assertFalse(any('clusterversion' in call for call in self.calls()))

    def test_route_failures_do_not_report_success(self):
        self.prepare_verification_handoff()
        for scenario, message in [('no-ingress', 'no ingress hostname'), ('route-tls', 'curl exit 60'),
                                  ('route-denied', 'HTTP 403'), ('login-page', 'unexpected query result')]:
            with self.subTest(scenario=scenario):
                result = self.run_step('verify', CLUSTER_API_VERIFY_MODE='connectivity', SCENARIO=scenario)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)
                self.assertEqual((self.root/'shared/kubeconfig').read_bytes(), (self.root/'kubeconfig').read_bytes())
                summary = json.loads((self.root/'artifacts/cluster-verification.json').read_text())
                self.assertEqual(summary['outcome'], 'failed')

    def test_installer_lifecycle(self):
        for scenario in ('normal', 'first', 'transient', 'early-ready', 'defer'):
            with self.subTest(scenario=scenario):
                self.setUp()
                result = self.run_step('provision', SCENARIO=scenario)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(self.post_count(), 1)
                self.assertEqual(json.loads((self.root/'artifacts/provisioning-summary.json').read_text())['outcome'], 'installer_complete')
                saved = self.root/'shared/kubeconfig'
                self.assertEqual(saved.read_bytes(), (self.root/'kubeconfig').read_bytes())
                self.assertEqual(saved.stat().st_mode & 0o777, 0o600)
                verify = self.run_step('verify', CLUSTER_API_VERIFY_MODE='connectivity')
                self.assertEqual(verify.returncode, 0, verify.stderr)
                self.assertIn('Cluster API connection verified', verify.stdout)

    def test_failures_do_not_rebuild_twice(self):
        for scenario, posts in [('unauthorized',0), ('redirect',0), ('busy',0), ('needs-recovery',0),
                                ('missing-config',1), ('empty-config',1), ('handoff-race',1), ('aborted',1), ('conflict',1), ('lost-response',1), ('stale',1), ('failed',1),
                                ('changed',1), ('invalid-phase',1)]:
            with self.subTest(scenario=scenario):
                self.setUp()
                result = self.run_step('provision', SCENARIO=scenario)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(self.post_count(), posts)
                self.assertFalse((self.root/'shared/kubeconfig').exists())

    def prepare_verification_handoff(self):
        # Full verification also consumes independently supplied identity metadata.
        (self.root/'shared/kubeconfig').write_bytes((self.root/'kubeconfig').read_bytes())
        expected = dict(cluster_id=CLUSTER_ID, openshift_version=VERSION, release_image=RELEASE)
        (self.root/'shared/cluster-api-expected.json').write_text(json.dumps(expected))

    def test_connection_check_fails_if_api_unreachable(self):
        (self.root/'shared/kubeconfig').write_bytes((self.root/'kubeconfig').read_bytes())
        result = self.run_step('verify', CLUSTER_API_VERIFY_MODE='connectivity', SCENARIO='unreachable')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Cluster API DNS lookup failed', result.stderr)

    def test_embedded_client_certificate_is_accepted_without_token(self):
        # Certificate authentication is an alternative to a token, not an extra
        # requirement. Keep that distinction when splitting validation rules.
        path = self.root/'kubeconfig'
        config = json.loads(path.read_text())
        config['users'][0]['user'] = {
            'client-certificate-data': 'Y2VydA==', 'client-key-data': 'a2V5',
        }
        path.write_text(json.dumps(config))
        self.prepare_verification_handoff()
        self.assertEqual(self.run_step('verify').returncode, 0)

    def test_kubeconfig_rejections_explain_the_failed_rule(self):
        # Each case starts with a valid kubeconfig and breaks one rule. The
        # explanation must be specific, without exposing the rejected value.
        cases = [
            ('cluster', 'server', 'http://private-cluster.example.test', 'endpoint must use HTTPS'),
            ('cluster', 'certificate-authority-data', '', 'must embed CA data'),
            ('user', 'token', '', 'needs a token or embedded client certificate'),
        ]
        for field in ('certificate-authority', 'proxy-url'):
            cases.append(('cluster', field, 'PRIVATE-ERROR', 'must not use ' + field))
        for field in ('exec', 'auth-provider', 'tokenFile', 'client-certificate', 'client-key'):
            cases.append(('user', field, 'PRIVATE-ERROR', 'must not use ' + field))
        for section, field, value, message in cases:
            with self.subTest(section=section, field=field):
                self.setUp()
                path = self.root/'kubeconfig'
                config = json.loads(path.read_text())
                target = config['clusters'][0]['cluster'] if section == 'cluster' else config['users'][0]['user']
                target[field] = value
                path.write_text(json.dumps(config))
                self.prepare_verification_handoff()
                result = self.run_step('verify')
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)
                self.assertFalse(any('clusterversion' in call for call in self.calls()))

    def test_wrong_cluster_and_unhealthy_nodes_or_operators_fail(self):
        self.prepare_verification_handoff()
        cases = [('wrong-cluster', 'different cluster identity'),
                 ('wrong-arch', 'Some nodes are not s390x'),
                 ('degraded', 'Some cluster operators are degraded')]
        for scenario, message in cases:
            with self.subTest(scenario=scenario):
                result = self.run_step('verify', SCENARIO=scenario)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)


if __name__ == '__main__':
    unittest.main()
