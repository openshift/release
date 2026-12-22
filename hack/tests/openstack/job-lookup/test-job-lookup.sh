#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../../../.."
python3 - "$@" <<'PY'
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import time

root = Path.cwd()
paths = [root / p for p in (
    'ci-operator/step-registry/ipi/install/install/ipi-install-install-commands.sh',
    'ci-operator/step-registry/ipi/install/install/stableinitial/ipi-install-install-stableinitial-commands.sh',
    'ci-operator/step-registry/upi/install/openstack/upi-install-openstack-commands.sh',
)]


def functions(path):
    text = path.read_text()
    names = ('openstack_job_lookup_register', 'openstack_job_lookup_watch', 'start_openstack_job_lookup', 'stop_openstack_job_lookup')
    found = []
    for name in names:
        matches = re.findall(r'^function ' + name + r'\(\) \{\n.*?^\}', text, re.M | re.S)
        assert len(matches) == 1, f'{path}: expected exactly one {name}, got {len(matches)}'
        found.append(matches[0])
    return '\n'.join(found)


def run_case(path, metadata=None, responses=('201',), updates=None, stop_after=0.3, installer_status=0, real_trap=False, credentials=True, terminate=False):
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        profile = tmp / 'profile'
        profile.mkdir()
        if credentials:
            for name, value in [('username', 'private-user'), ('password', 'private-pass'),
                                ('url', 'https://private-url.example/lookup')]:
                (profile / ('prow-job-lookup-' + name)).write_text(value)
        install = tmp / 'install'
        install.mkdir()
        if metadata is not None:
            (install / 'metadata.json').write_text(metadata)
        mock = tmp / 'curl'
        mock.write_text('''#!/usr/bin/env python3
import json, os, sys, time
from pathlib import Path
args = sys.argv[1:]
record = Path(os.environ['RECORD'])
with record.open('a') as out:
    out.write(json.dumps(args) + '\\n')
responses = os.environ['RESPONSES'].split(',')
index = len(record.read_text().splitlines()) - 1
response = responses[min(index, len(responses) - 1)]
if response == 'stall':
    time.sleep(15)
elif response == 'error':
    sys.exit(7)
else:
    print(response, end='')
''')
        mock.chmod(0o755)
        env = dict(os.environ, PATH=f'{tmp}:{os.environ["PATH"]}', CLUSTER_PROFILE_DIR=str(profile),
                   PROW_JOB_ID='prow-123', JOB_NAME='job-abc', BUILD_ID='build-456',
                   JOB_SPEC='{"type":"presubmit"}', RECORD=str(tmp / 'requests'),
                   RESPONSES=','.join(responses))
        script = functions(path)
        shared = tmp / 'shared'
        shared.mkdir()
        (shared / 'install-config.yaml').write_text('publish: External\n')
        if real_trap:
            source = path.read_text()
            prep = re.search(r'^function prepare_next_steps\(\) \{\n.*?^\}', source, re.M | re.S)
            assert prep, f'{path}: missing real cleanup function'
            script += '\n' + prep.group()
            if path.name.startswith('ipi-'):
                status_fn = re.search(r'^function write_install_status\(\) \{\n.*?^\}', source, re.M | re.S)
                assert status_fn, f'{path}: missing status writer'
                script += '\n' + status_fn.group()
                trap_line = "trap 'prepare_next_steps' EXIT INT"
            else:
                trap_line = "trap 'prepare_next_steps' EXIT"
            assert trap_line in source, f'{path}: missing installer EXIT trap'
            if terminate:
                term_line = next((line for line in source.splitlines() if line.startswith('trap ') and line.endswith(' TERM')), None)
                assert term_line, f'{path}: missing TERM-only trap'
                script += '\n' + term_line
            # Stub unrelated artifact/lease work, but execute the actual installer
            # cleanup function, its status writer, and its installed EXIT trap.
            script += '''
lease__release() { :; }
populate_artifact_dir() { :; }
cp() { :; }
awk() { :; }
'''
            start_line = 'start_openstack_job_lookup "$dir"' if path.name.startswith('ipi-') else 'start_openstack_job_lookup "$PWD"'
            assert start_line in source, f'{path}: missing real watcher start'
            script += f'\ndir="$INSTALL_DIR"\n{trap_line}\n{start_line}\n'
        else:
            script += '''
dir="$INSTALL_DIR"
start_openstack_job_lookup "$dir"
trap 'status=$?; stop_openstack_job_lookup; exit "$status"' EXIT
'''
        if terminate:
            sleep_command = 'sleep "$STOP_AFTER" &\nwait $!' if path.name.startswith('ipi-') else 'sleep "$STOP_AFTER"'
            script += f'''
ret="$INSTALLER_STATUS"
{sleep_command}
printf 'continued' > "$SHARED_DIR/continued"
exit 0
'''
        else:
            script += '''
sleep "$STOP_AFTER"
ret="$INSTALLER_STATUS"
exit "$INSTALLER_STATUS"
'''
        env.update(INSTALL_DIR=str(install), STOP_AFTER=str(stop_after), INSTALLER_STATUS=str(installer_status),
                   SHARED_DIR=str(shared), ARTIFACT_DIR=str(tmp / 'artifacts'), CLUSTER_TYPE='openstack')
        start = time.monotonic()
        bash = '/opt/homebrew/bin/bash' if Path('/opt/homebrew/bin/bash').exists() else 'bash'
        process = subprocess.Popen([bash, '-c', script], env=env, cwd=install, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        if updates:
            for delay, content in updates:
                time.sleep(delay)
                (install / 'metadata.json').write_text(content)
        if terminate:
            time.sleep(0.2)
            process.send_signal(signal.SIGTERM)
        output, _ = process.communicate(timeout=19)
        elapsed = time.monotonic() - start
        if real_trap:
            status_file = shared / 'install-status.txt'
            expected_status = 143 if terminate else installer_status
            assert status_file.exists() and status_file.read_text().strip() == str(expected_status), f'{path}: real trap did not preserve installer status'
            if terminate:
                assert not (shared / 'continued').exists(), f'{path}: installer continued after TERM without watcher'
        requests = [json.loads(line) for line in (tmp / 'requests').read_text().splitlines()] if (tmp / 'requests').exists() else []
        for secret in ('private-user', 'private-pass', 'private-url.example', 'openshift_cluster_id'):
            assert secret not in output, f'{path}: leaked {secret}'
        return process.returncode, requests, output, elapsed


def check(condition, message):
    assert condition, message
    print('PASS:', message)


def behavior():
    path = paths[0]
    for value in (None, '{"infraID":', '{}', '{"infraID":""}', '{"infraID":12}', '{"infraID":null}', '{"infraID":"first"}\n{"infraID":"second"}'):
        _, requests, _, _ = run_case(path, value)
        check(not requests, f'no POST for invalid metadata {value!r}')
    # The first read must catch metadata present before monitoring begins.
    _, requests, _, _ = run_case(path, '{"infraID":"infra-abc"}')
    check(len(requests) == 1, 'metadata at startup registers once')
    _, unmapped_requests, _, _ = run_case(path, '{"infraID":"infra-abc"}', credentials=False)
    check(not unmapped_requests, 'missing profile mapping leaves watcher dormant')
    args = requests[0]
    check(args[args.index('--connect-timeout') + 1] == '5' and args[args.index('--max-time') + 1] == '15', 'curl request timeouts')
    body = json.loads(args[args.index('--data-binary') + 1])
    check(body == dict(openshift_cluster_id='infra-abc', prow_job_id='prow-123', job_name='job-abc', build_id='build-456', job_type='presubmit'), 'exact five-field payload')
    _, requests, _, _ = run_case(path, '{"infraID":', updates=[(0.2, '{"infraID":"rewritten"}')], stop_after=3)
    check(len(requests) == 1, 'rewritten partial JSON registers once')
    for status in ('400', '401', '409', '429', '503', 'error'):
        exit_status, requests, output, _ = run_case(path, '{"infraID":"infra-abc"}', (status,), stop_after=9)
        expected = 4 if status in ('429', '503', 'error') else 1
        check(exit_status == 0 and len(requests) == expected, f'HTTP {status}: {expected} attempts, installer unaffected')
        diagnostic = 'registration failed after 4 attempts' if expected == 4 else 'registration rejected'
        check(diagnostic in output, f'HTTP {status}: sanitized failure diagnostic')


def term():
    for path in paths:
        status, requests, _, _ = run_case(path, updates=[(0.1, '{"infraID":"on-term"}')], stop_after=3, installer_status=7, real_trap=True, terminate=True)
        check(status == 143 and len(requests) <= 1, f'{path.name}: TERM exits and does not leave installer running unmonitored')


def lifecycle():
    for path in paths:
        source = path.read_text()
        if path.name.startswith('ipi-'):
            check(source.index('start_openstack_job_lookup "$dir"\nfi') < source.index('create manifests &') and
                  source.index('stop_openstack_job_lookup\n  printf') < source.index('populate_artifact_dir\n\n  echo "Copying required artifacts'),
                  f'{path.name}: watcher starts before installer and stops in existing EXIT cleanup')
        else:
            check(source.index('trap \'exit 143\' TERM\nstart_openstack_job_lookup "$PWD"') < source.index('${SHELL} "$UPI_SCRIPT"') and
                  'local installer_status=$?\n\tstop_openstack_job_lookup' in source,
                  f'{path.name}: watcher starts before UPI installer and preserves trap status')
        status, requests, _, _ = run_case(path, updates=[(0.05, '{"infraID":"last-moment"}')], stop_after=0.4, installer_status=7, real_trap=True)
        check(status == 7 and len(requests) == 1, f'{path.name}: final EXIT check registers metadata written during poll sleep')
        if path == paths[0]:
            status, requests, output, elapsed = run_case(path, updates=[(0.05, '{"infraID":"last-moment"}')],
                                                         responses=('stall',), stop_after=0.4, installer_status=7, real_trap=True)
            check(status == 7 and len(requests) == 1 and elapsed < 20 and
                  'registration failed after 1 attempts' in output,
                  'final EXIT request is bounded to one 15s attempt without changing installer status')
        status, requests, _, _ = run_case(path, '{"infraID":"infra-abc"}', installer_status=7, real_trap=True)
        check(status == 7 and len(requests) == 1, f'{path.name}: failed installer still registers once')
        status, requests, _, _ = run_case(path, installer_status=7, real_trap=True)
        check(status == 7 and not requests, f'{path.name}: failed installer without metadata')
        status, requests, output, elapsed = run_case(path, '{"infraID":"infra-abc"}', ('stall',), installer_status=7, stop_after=1, real_trap=True)
        check(status == 7 and elapsed < 20 and len(requests) == 1, f'{path.name}: stalled request reaped in <20s')
        status, _, output, _ = run_case(path, '{"infraID":"infra-abc"}', ('401',), installer_status=0, real_trap=True)
        check(status == 0 and 'registration rejected' in output, f'{path.name}: lookup rejection is nonfatal')


try:
    suites = sys.argv[1:] or ['behavior', 'lifecycle']
    for suite in suites:
        {'behavior': behavior, 'lifecycle': lifecycle, 'term': term}[suite]()
except (AssertionError, KeyError, subprocess.TimeoutExpired) as error:
    print('FAIL:', error, file=sys.stderr)
    sys.exit(1)
PY
