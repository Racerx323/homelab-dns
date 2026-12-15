"""Offline production transaction, HA gate and approval contracts; no host contact."""
import base64
import copy
import hashlib
import fcntl
import importlib.util
import ipaddress
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
import traceback
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]


def load(name, file):
    spec = importlib.util.spec_from_file_location(name, ROOT/'scripts'/file)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


m = load('records', 'apply-host-records.py')
v = load('verify', 'verify-host-records.py')
d = load('dispatch', 'dispatch-host-records.py')
ACTIVE = {u: {'ActiveState': 'active', 'SubState': 'running', 'MainPID': '123', 'Result': 'success'} for u in m.SERVICES}
CHECK = {'argv': ['/usr/bin/dig', '@127.0.0.1', '-p', '5335', 'ntp1.local.theama.co.', 'A'],
         'expected': {'rcode': 'NOERROR', 'answers': [['ntp1.local.theama.co.', 'A', '10.1.0.51']]}}


def checks():
    return [copy.deepcopy(CHECK), dict(copy.deepcopy(CHECK), argv=['/usr/bin/dig', '@::1', '-p', '5335', 'ntp1.local.theama.co.', 'A'])]


class SrvChecks(unittest.TestCase):
    def test_requires_both_exact_srv_targets(self):
        name = '_ntp._udp.local.theama.co.'
        targets = ['0 50 123 ntp.local.theama.co.', '0 50 123 ntp1.local.theama.co.']
        check = {'argv': ['/usr/bin/dig', '@::1', '-p', '5335', name, 'SRV'],
                 'expected': {'rcode': 'NOERROR', 'answers': [[name, 'SRV', t] for t in targets]}}
        header = ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1'
        for records in (targets[::-1], targets[:1], [targets[0], targets[1].replace('123', '124')]):
            response = '\n'.join([header, *(f'{name} 180 IN SRV {t}' for t in records)])
            with self.subTest(records=records), patch.object(m, 'command', return_value=response):
                if records == targets[::-1]:
                    m.check_dns(check, {'::1'})
                else:
                    with self.assertRaisesRegex(RuntimeError, 'dns_answer_or_rcode_mismatch'):
                        m.check_dns(check, {'::1'})


class Files(unittest.TestCase):
    def test_atomic_install_and_directory_fsync(self):
        with tempfile.TemporaryDirectory() as folder:
            p = Path(folder)/'live.conf'; p.write_bytes(b'old')
            old = p.open('rb')
            with patch.object(m, 'sync_directory', wraps=m.sync_directory) as sync:
                m.install(p, b'new', os.getuid(), os.getgid(), 0o640)
                sync.assert_called_once_with(p.parent)
            self.assertEqual(old.read(), b'old'); old.close()
            self.assertEqual(p.read_bytes(), b'new'); self.assertEqual(p.stat().st_mode & 0o777, 0o640)
            self.assertEqual(list(p.parent.iterdir()), [p])

    def test_failed_replace_preserves_original(self):
        with tempfile.TemporaryDirectory() as folder:
            p = Path(folder)/'live'; p.write_bytes(b'old')
            with patch.object(m.os, 'replace', side_effect=OSError('replace failed')):
                with self.assertRaises(OSError): m.install(p, b'new', os.getuid(), os.getgid(), 0o600)
            self.assertEqual(p.read_bytes(), b'old'); self.assertEqual(list(p.parent.iterdir()), [p])

    def test_post_rename_fsync_failure_is_not_success(self):
        with tempfile.TemporaryDirectory() as folder:
            p = Path(folder)/'live'; p.write_bytes(b'old')
            with patch.object(m, 'sync_directory', side_effect=OSError('directory fsync failed')):
                with self.assertRaises(OSError): m.install(p, b'new', os.getuid(), os.getgid(), 0o600)
            self.assertEqual(p.read_bytes(), b'new')

    def test_large_executable_streamed_without_raising_config_limit(self):
        with tempfile.TemporaryDirectory() as folder:
            p = Path(folder)/'pihole-FTL'
            with p.open('wb') as stream:
                stream.truncate(20475288)
            p.chmod(0o755)
            with p.open('rb') as stream:
                digest = hashlib.file_digest(stream, 'sha256').hexdigest()
            record = dict(path=str(p), size=p.stat().st_size, sha256=digest)
            m.verify_executable(record)
            with self.assertRaisesRegex(RuntimeError, 'unsafe_file'):
                m.verify_file(p, digest)
            for size in (None, True, 0, m.EXECUTABLE_LIMIT + 1):
                with self.assertRaisesRegex(RuntimeError, 'size_policy'):
                    m.verify_executable(dict(record, size=size))
            with self.assertRaisesRegex(RuntimeError, 'size expected=20475287 observed=20475288') as error:
                m.verify_executable(dict(record, size=record['size']-1))
            detail = v.snapshot_failure('secondary', 'command-exit', 1,
                stderr=('private context\nRuntimeError: '+str(error.exception)+'\n').encode())
            self.assertIn('pihole-FTL size expected=20475287 observed=20475288', str(detail))
            self.assertNotIn('private context', str(detail))
            self.assertNotIn(folder, str(detail))
            with p.open('r+b') as stream:
                stream.seek(-1, 2)
                stream.write(b'x')
            with self.assertRaisesRegex(RuntimeError, 'checksum'):
                m.verify_executable(record)

    def test_executable_path_replacement_and_link_rejected(self):
        with tempfile.TemporaryDirectory() as folder:
            p = Path(folder)/'dig'
            other = Path(folder)/'other'
            for f in (p, other):
                f.write_bytes(b'file')
                f.chmod(0o755)
            record = dict(path=str(p), size=4, sha256=m.sha(b'file'))
            with patch.object(Path, 'lstat', return_value=other.lstat()):
                with self.assertRaisesRegex(RuntimeError, 'identity'):
                    m.verify_executable(record)
            p.unlink()
            p.symlink_to(other)
            with self.assertRaisesRegex(RuntimeError, 'io'):
                m.verify_executable(record)
            other.chmod(0o644)
            with self.assertRaisesRegex(RuntimeError, 'type_or_mode'):
                m.verify_executable(dict(record, path=str(other)))

    def test_symlink_and_hash_drift_rejected(self):
        with tempfile.TemporaryDirectory() as folder:
            p = Path(folder)/'live'; p.write_bytes(b'old'); link = Path(folder)/'link'; link.symlink_to(p)
            for path, digest in [(p, '0'*64), (link, m.sha(b'old'))]:
                with self.assertRaises(RuntimeError): m.verify_file(path, digest)

    def test_last_moment_destination_drift_preserved_before_rename(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder)/'zone.conf'; path.write_bytes(b'foreign'); path.chmod(0o644)
            expected = {'sha256': m.sha(b'old'), 'uid': os.getuid(), 'gid': os.getgid(), 'mode': 0o644}
            with self.assertRaisesRegex(RuntimeError, 'file_drift'):
                m.install(path, b'new', os.getuid(), os.getgid(), 0o644, expected=expected)
            self.assertEqual(path.read_bytes(), b'foreign')
            self.assertEqual(list(path.parent.iterdir()), [path])

    def test_exclusive_backup_file_rejects_replay(self):
        with tempfile.TemporaryDirectory() as folder:
            p = Path(folder)/'backup'; m.durable_file(p, b'old')
            with self.assertRaises(FileExistsError): m.durable_file(p, b'new')
            self.assertEqual(p.read_bytes(), b'old')

    def test_backup_corruption_stops_before_restoration(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder); backup = root/'backup'; backup.mkdir(mode=0o700)
            (backup/'original.conf').write_bytes(b'corrupted'); dest = root/'live'; dest.write_bytes(b'new')
            with patch.object(m, 'backup_check'), patch.object(m, 'command') as cmd:
                with self.assertRaises(RuntimeError): m.restore({}, dest, backup, {'sha256': m.sha(b'old')}, m.sha(b'new'))
                cmd.assert_not_called()
            self.assertEqual(dest.read_bytes(), b'new')

    def test_live_lock_blocks_overlapping_mutation(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder); lock = root/'.zone-deployment.lock'
            with lock.open('w') as held:
                fcntl.flock(held, fcntl.LOCK_EX)
                payload = {'operation': {'policy': m.POLICY, 'target_path': str(root/'zone.conf')}, 'phase': 'apply'}
                with patch.object(m.os, 'geteuid', return_value=0), patch.object(m, 'transaction') as tx:
                    with self.assertRaises(BlockingIOError): m.main(payload)
                    tx.assert_not_called()


class Health(unittest.TestCase):
    def test_local_accepts_both_or_no_vips_after_failover(self):
        for owned in ([], sorted(m.VIPS)):
            with patch.object(m, 'sample', return_value={'services': ACTIVE, 'vips': owned}), patch.object(m, 'event'):
                self.assertEqual(m.health({})['vips'], owned)

    def test_paired_gate_accepts_either_owner(self):
        rows = [{'hostname': 'a', 'services': ACTIVE, 'dns_passed': True, 'vips': sorted(m.VIPS)},
                {'hostname': 'b', 'services': ACTIVE, 'dns_passed': True, 'vips': []}]
        self.assertEqual(m.cluster_gate(rows), 'a')
        rows[0]['vips'], rows[1]['vips'] = rows[1]['vips'], rows[0]['vips']
        self.assertEqual(m.cluster_gate(rows), 'b')

    def test_paired_gate_rejects_split_duplicate_lost_peer_and_bad_dns(self):
        base = [{'hostname': 'a', 'services': ACTIVE, 'dns_passed': True, 'vips': sorted(m.VIPS)},
                {'hostname': 'b', 'services': ACTIVE, 'dns_passed': True, 'vips': []}]
        for mode in ('split', 'duplicate', 'missing', 'failed', 'dns', 'same-host'):
            rows = copy.deepcopy(base)
            if mode == 'split': rows[0]['vips'] = ['10.1.0.55']; rows[1]['vips'] = ['fd36:5aa8:6971:1::55']
            if mode == 'duplicate': rows[1]['vips'] = sorted(m.VIPS)
            if mode == 'missing': rows[0]['vips'] = []
            if mode == 'failed': rows[1]['services']['unbound']['ActiveState'] = 'failed'
            if mode == 'dns': rows[1]['dns_passed'] = False
            if mode == 'same-host': rows[1]['hostname'] = 'a'
            with self.subTest(mode=mode), self.assertRaises(RuntimeError): m.cluster_gate(rows)

    def test_transient_activation_converges_two_samples(self):
        clock = [0]; transient = copy.deepcopy(ACTIVE); transient['unbound']['ActiveState'] = 'activating'
        rows = [{'services': transient, 'vips': []}, {'services': ACTIVE, 'vips': []}, {'services': ACTIVE, 'vips': []}]
        with patch.object(m, 'sample', side_effect=rows), patch.object(m, 'event'), patch.object(m.time, 'monotonic', side_effect=lambda: clock[0]), patch.object(m.time, 'sleep', side_effect=lambda n: clock.__setitem__(0, clock[0]+n)):
            m.health({}, settle=True)
        self.assertEqual(clock[0], 2)

    def test_health_does_not_accept_a_late_successful_sample(self):
        clock = [0]
        def delayed(deadline):
            clock[0] = deadline+1
            return {'services': ACTIVE, 'vips': []}
        with patch.object(m, 'sample', side_effect=delayed), patch.object(m.time, 'monotonic', side_effect=lambda: clock[0]):
            with self.assertRaisesRegex(RuntimeError, 'health_sample_deadline'): m.health({}, settle=True)

    def test_permanent_transition_is_bounded(self):
        clock = [0]; states = copy.deepcopy(ACTIVE); states['unbound']['ActiveState'] = 'activating'
        with patch.object(m, 'sample', return_value={'services': states, 'vips': []}), patch.object(m, 'event'), patch.object(m.time, 'monotonic', side_effect=lambda: clock[0]), patch.object(m.time, 'sleep', side_effect=lambda n: clock.__setitem__(0, clock[0]+n)):
            with self.assertRaisesRegex(RuntimeError, 'convergence_timeout'): m.health({}, settle=True)
        self.assertEqual(clock[0], 30)


class Restart(unittest.TestCase):
    def test_successful_command_without_new_service_invocation_rejected(self):
        for after in ('a'*32, '', '0'*32):
            with patch.object(m, 'command', side_effect=['a'*32, '', after]), patch.object(m, 'event'):
                with self.assertRaisesRegex(RuntimeError, 'new_service_invocation_required'):
                    m.verified_restart('pihole-FTL.service', ['/usr/local/bin/pihole','restartdns'], True)

    def test_full_restart_order_with_direct_dns_before_pihole(self):
        events = []
        def cmd(argv, **kwargs):
            if 'InvocationID' in argv:
                return format(len(events)+1, '032x')
            events.append(argv)
            return 'ActiveState=active\nSubState=running\nMainPID=123\nResult=success\n'
        node = {'before_checks': checks(), 'candidate_checks': checks()}
        with patch.object(m, 'command', side_effect=cmd), patch.object(m, 'check_dns', side_effect=lambda *args: events.append('dns')), patch.object(m, 'health'):
            m.restart_services(node)
        self.assertEqual(events[0], ['systemctl', 'restart', 'unbound.service'])
        self.assertEqual(events[-1], ['/usr/local/bin/pihole', 'restartdns'])
        self.assertEqual(events[2:-1], ['dns', 'dns'])
        self.assertNotIn('reload', json.dumps(events))

    def test_unbound_failure_or_bad_direct_answer_prevents_pihole_restart(self):
        for bad_state in (True, False):
            events = []
            def cmd(argv, **kwargs):
                if 'InvocationID' in argv:
                    return format(len(events)+1, '032x')
                events.append(argv)
                return 'ActiveState=failed\n' if bad_state else 'ActiveState=active\nSubState=running\nMainPID=123\nResult=success\n'
            with patch.object(m, 'command', side_effect=cmd), patch.object(m, 'check_dns', side_effect=RuntimeError('bad dns')):
                with self.assertRaises(RuntimeError): m.restart_services({'candidate_checks': checks()})
            self.assertNotIn(['/usr/local/bin/pihole', 'restartdns'], events)

    def test_dns_rcode_and_exact_answers_including_empty(self):
        with patch.object(m, 'command', return_value=';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1\nntp1.local.theama.co. 60 IN A 10.1.0.51\n'):
            m.check_dns(CHECK, {'127.0.0.1'})
        empty = dict(CHECK, expected={'rcode': 'NXDOMAIN', 'answers': []})
        with patch.object(m, 'command', return_value=';; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 1\n'):
            m.check_dns(empty, {'127.0.0.1'})
            with self.assertRaises(RuntimeError): m.check_dns(CHECK, {'127.0.0.1'})
        with patch.object(m, 'command', return_value=';; ->>HEADER<<- opcode: QUERY, status: SERVFAIL, id: 1\n'):
            with self.assertRaises(RuntimeError): m.check_dns(empty, {'127.0.0.1'})


class Transactions(unittest.TestCase):
    def run_transaction(self, failure=None, recovery_failure=False, interruption=False, boot_change=False, admission=False):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder); dest = root/'live.conf'; dest.write_bytes(b'old'); dest.chmod(0o644)
            backup = root/'backup'; before = {'sha256': m.sha(b'old'), 'uid': os.getuid(), 'gid': os.getgid(), 'mode': 0o644}
            node = {'hostname': 'fixture', 'boot_id': 'fixture-boot', 'backup_directory': str(backup), 'binaries': {},
                    'files': {str(dest): before, '/etc/unbound/unbound.conf': {'sha256': 'unused'}},
                    'expanded_sha256': m.sha(b'expanded'), 'before_checks': checks(), 'candidate_checks': checks()}
            op = {'policy': m.POLICY, 'boot_policy': m.BOOT_POLICY, 'target_path': str(dest), 'candidate_sha256': m.sha(b'new'), 'nodes': {'secondary': node}}
            payload = {'operation': op, 'node': 'secondary', 'phase': 'apply', 'candidate': base64.b64encode(b'new').decode(), 'expanded': base64.b64encode(b'expanded').decode()}
            verify = m.verify_file; original_read = Path.read_text; restarts = []; commands = []; states = []
            def read(path, *args, **kwargs):
                return ('new-boot' if boot_change else 'fixture-boot') if str(path) == '/proc/sys/kernel/random/boot_id' else original_read(path, *args, **kwargs)
            def cmd(argv, **kwargs):
                commands.append(argv)
                if argv == ['hostname']: return 'fixture'
                if argv[0] == 'journalctl': return '-- cursor: fixture\n'
                return ''
            def restart(node, restoring=False):
                restarts.append(restoring)
                if interruption and not restoring: raise KeyboardInterrupt()
                if failure and not restoring:
                    if failure == 'drift': dest.write_bytes(b'foreign')
                    raise RuntimeError(failure)
                if restoring and recovery_failure: raise RuntimeError('recovery failure')
            def state(path, value):
                # Offline user owns the fixture; native root run tests actual root metadata.
                m.install(path/'state.json', (json.dumps(value)+'\n').encode(), os.getuid(), os.getgid(), 0o600)
                states.append(value['phase'])
            with patch.object(m.os, 'geteuid', return_value=0), patch.object(Path, 'read_text', read), patch.object(Path, 'glob', return_value=[dest]), patch.object(m, 'verify_file', side_effect=lambda p, h: b'' if str(p) == '/etc/unbound/unbound.conf' else verify(p, h)), patch.object(m, 'command', side_effect=cmd), patch.object(m.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, b'', b'')), patch.object(m, 'health'), patch.object(m, 'backup_check'), patch.object(m, 'state_write', side_effect=state), patch.object(m, 'restart_services', side_effect=restart), patch.object(m, 'event'):
                if admission:
                    node['boot_id'] = None
                    payload.update(phase='inspect', expected_state='before')
                    with patch.object(m, 'inspect_node', side_effect=lambda admitted, *args: admitted['boot_id']):
                        self.assertEqual(m.transaction(payload), 'fixture-boot')
                    self.assertEqual(dest.read_bytes(), b'old'); self.assertFalse(backup.exists())
                    return
                if boot_change:
                    for phase in ('apply', 'rollback'):
                        payload['phase'] = phase
                        with self.assertRaisesRegex(RuntimeError, 'boot_identity_mismatch'):
                            m.transaction(payload)
                    self.assertEqual(dest.read_bytes(), b'old'); self.assertFalse(backup.exists())
                    self.assertEqual(restarts, [])
                    return
                if interruption:
                    with self.assertRaises(KeyboardInterrupt): m.transaction(payload)
                    self.assertEqual(dest.read_bytes(), b'new'); self.assertEqual(states[-1], 'installed')
                    payload['phase'] = 'rollback'; m.transaction(payload)
                elif failure:
                    with self.assertRaisesRegex(RuntimeError, 'rollback_unverified' if recovery_failure or failure == 'drift' else failure): m.transaction(payload)
                else:
                    m.transaction(payload)
                    self.assertEqual(dest.read_bytes(), b'new'); self.assertEqual(states[-1], 'applied_requires_cluster_dns_gate')
                    payload['phase'] = 'rollback'; m.transaction(payload)
            expected = b'foreign' if failure == 'drift' else b'old'
            self.assertEqual(dest.read_bytes(), expected); self.assertEqual((backup/'original.conf').read_bytes(), b'old')
            self.assertNotIn(['unbound-control', 'reload'], commands)
            return restarts, states

    def test_node_fresh_admission_observes_boot_without_writing(self): self.run_transaction(admission=True)
    def test_reboot_blocks_apply_and_recovery_before_writes(self): self.run_transaction(boot_change=True)
    def test_apply_then_explicit_rollback(self): self.assertEqual(self.run_transaction()[0], [False, True])
    def test_restart_failure_restores_and_restarts_both(self): self.assertEqual(self.run_transaction('restart failure')[0], [False, True])
    def test_foreign_destination_preserved_and_recovery_held(self): self.run_transaction('drift')
    def test_recovery_failure_not_accepted(self): self.run_transaction('restart failure', recovery_failure=True)
    def test_interruption_retains_backup_and_explicit_recovery(self): self.run_transaction(interruption=True)
    def test_old_policy_rejected_before_commands(self):
        with patch.object(m, 'command') as cmd:
            with self.assertRaisesRegex(RuntimeError, 'new_restart'): m.main({'operation': {}})
            cmd.assert_not_called()


class Controller(unittest.TestCase):
    def snapshot_case(self, run):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root/'node.py').write_bytes((ROOT/'scripts/apply-host-records.py').read_bytes())
            op = {'policy': m.POLICY, 'target_path': '/zone', 'candidate_sha256': 'new',
                  'nodes': {'secondary': {'hostname': 'never-a-production-host',
                      'boot_id': 'boot', 'backup_directory': '/not-used',
                      'files': {'/zone': {'sha256': 'old'}},
                      'ssh': 'pi@192.0.2.53', 'host_key_alias': 'fixture'}}}
            with patch.object(v.subprocess, 'run', side_effect=run):
                return v.snapshot(root, op, 'secondary', 'before')

    def test_snapshot_reports_safe_exit_and_hint(self):
        for code, stderr, hint in [
                (255, b'Permission denied (publickey).', 'ssh-authentication'),
                (255, b'Host key verification failed.', 'ssh-host-key'),
                (1, b'sudo: a password is required', 'sudo-password-required'),
                (1, b'RuntimeError: boot_identity_mismatch', 'boot_identity_mismatch'),
                (1, b'RuntimeError: file_drift: /private/SECRET', 'file_drift'),
                (1, b'RuntimeError: SECRET', 'unknown')]:
            with self.subTest(code=code, hint=hint):
                row = subprocess.CompletedProcess([], code, b'SECRET', b'SECRET\n'+stderr)
                with self.assertRaises(RuntimeError) as caught:
                    self.snapshot_case(lambda *a, **k: row)
                text = str(caught.exception); detail = json.loads(text.split(': ', 1)[1])
                self.assertEqual(detail['observed_exit'], code)
                self.assertEqual(detail['hint'], hint)
                self.assertEqual(detail['node'], 'secondary')
                self.assertEqual(detail['stdout_bytes'], 6)
                self.assertEqual(detail['stderr_bytes'], len(row.stderr))
                self.assertNotIn('SECRET', text)
                self.assertLess(len(text), 512)

    def test_snapshot_bounds_launch_timeout_and_bad_results(self):
        cases = [
            (subprocess.TimeoutExpired(['ssh', 'SECRET'], 1, b'SECRET', b'SECRET'), 'timeout'),
            (OSError(2, 'SECRET'), 'launch'),
            (subprocess.CompletedProcess([], 0, b'x'*1048577, b''), 'output-limit'),
            (subprocess.CompletedProcess([], 1, b'', b'x'*65537), 'output-limit'),
        ]
        cases.extend((subprocess.CompletedProcess([], 0, raw, b''), 'invalid-result')
                     for raw in (b'', b'SECRET', b'[]', b'null', b'"SECRET"', b'\xff'))
        for result, kind in cases:
            with self.subTest(kind=kind):
                def run(*args, **kwargs):
                    if isinstance(result, Exception):
                        raise result
                    return result
                with self.assertRaises(RuntimeError) as caught:
                    self.snapshot_case(run)
                detail = json.loads(str(caught.exception).split(': ', 1)[1])
                self.assertEqual(detail['kind'], kind)
                self.assertNotIn('SECRET', ''.join(traceback.format_exception(caught.exception)))

    def test_actual_snapshot_wire_classifies_native_python_rejection(self):
        # Execute the actual streamed node source locally; no SSH or DNS call.
        native_run = subprocess.run
        def local_python(argv, **kwargs):
            self.assertIn('StrictHostKeyChecking=yes', argv)
            self.assertIn('BatchMode=yes', argv)
            return native_run([sys.executable, '-I', '-B', '-'], **kwargs)
        with self.assertRaises(RuntimeError) as caught:
            self.snapshot_case(local_python)
        detail = json.loads(str(caught.exception).split(': ', 1)[1])
        self.assertEqual(detail['observed_exit'], 1)
        self.assertEqual(detail['hint'], 'identity_mismatch')

    def test_snapshot_accepts_valid_result_with_preceding_events(self):
        capture = {'hostname': 'never-a-production-host', 'boot_id': 'boot', 'zone_sha256': 'old'}
        row = subprocess.CompletedProcess([], 0, b'event\n'+json.dumps(capture).encode(), b'')
        self.assertEqual(self.snapshot_case(lambda *a, **k: row), capture)

    def test_paired_timeout_retains_safe_snapshot_diagnostics(self):
        clock = [0]; contacted = []
        op = {'nodes': {'secondary': {}, 'primary': {}}}
        def fetch(root, operation, label, desired, timeout):
            contacted.append(label)
            raise v.snapshot_failure(label, 'command-exit', 255, b'SECRET',
                                     b'Permission denied (publickey). SECRET')
        with patch.object(v.time, 'monotonic', side_effect=lambda: clock[0]), patch.object(v.time, 'sleep', side_effect=lambda n: clock.__setitem__(0, clock[0]+n)):
            with self.assertRaises(RuntimeError) as caught:
                v.paired_gate(Path('.'), op, m, {'secondary': 'before', 'primary': 'before'}, fetch)
        text = str(caught.exception)
        self.assertIn('ssh-authentication', text)
        self.assertIn('255', text)
        self.assertNotIn('SECRET', text)
        self.assertLessEqual(len(text), 4030)
        self.assertEqual(set(contacted), {'secondary'})
        self.assertEqual(clock[0], 180)

    def test_owner_change_converges_and_uses_serving_nodes_state(self):
        clock = [0]; count = [0]; checked = []
        op = {'nodes': {'secondary': {'hostname': 's'}, 'primary': {'hostname': 'p'}},
              'vip_before_checks': ['old'], 'vip_candidate_checks': ['new']}
        def fetch(root, operation, label, desired, timeout):
            count[0] += 1
            owner = 'p' if count[0] <= 2 else 's'
            return {'hostname': 's' if label == 'secondary' else 'p', 'services': ACTIVE, 'dns_passed': True,
                    'vips': sorted(m.VIPS) if (label == 'secondary') == (owner == 's') else []}
        with patch.object(v.time, 'monotonic', side_effect=lambda: clock[0]), patch.object(v.time, 'sleep', side_effect=lambda n: clock.__setitem__(0, clock[0]+n)), patch.object(m, 'check_dns', side_effect=lambda c, *a, **k: checked.append(c)):
            result = v.paired_gate(Path('.'), op, m, {'secondary': 'candidate', 'primary': 'before'}, fetch)
        self.assertEqual(result['owner'], 's'); self.assertEqual(checked, ['old', 'new', 'new'])

    def test_dispatch_requires_fresh_gate_and_consumes_once(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)/'bundle'; root.mkdir()
            op = {'policy': m.POLICY, 'prepared_epoch': int(time.time())-1, 'expires_epoch': int(time.time())+86400,
                  'operation_id': 'test-operation', 'boot_policy': m.BOOT_POLICY,
                  'nodes': {'secondary': {'ssh': 'pi@192.0.2.53', 'host_key_alias': 'fixture'}}}
            content = {'node.py': b'# fixture', 'dispatch.py': b'# fixture', 'verify.py': (ROOT/'scripts/verify-host-records.py').read_bytes(), 'operation.json': json.dumps(op).encode(),
                       'known_hosts': b'fixture', 'candidate.conf': b'new', 'secondary-candidate-expanded.conf': b'expanded'}
            for name, raw in content.items(): (root/name).write_bytes(raw)
            index = ''.join(hashlib.sha256(raw).hexdigest()+'  '+name+'\n' for name, raw in content.items()).encode()
            (root/'SHA256SUMS').write_bytes(index); digest = hashlib.sha256(index).hexdigest()
            with patch.object(d.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0)) as run:
                with self.assertRaises(FileNotFoundError): d.main(root, digest, 'secondary', 'apply')
                with self.assertRaises(FileNotFoundError): d.main(root, digest, 'secondary', 'rollback')
                run.assert_not_called()
                gate = root.parent/'gate-before.json'; gate.write_text(json.dumps({'accepted': True, 'sha256': digest, 'phase': 'before', 'operation_id': 'test-operation', 'boot_ids': {'secondary': '11111111-1111-1111-1111-111111111111'}, 'recorded_epoch': time.time()-121})); gate.chmod(0o600)
                with self.assertRaisesRegex(RuntimeError, 'fresh_paired_gate'): d.main(root, digest, 'secondary', 'apply')
                gate.write_text(json.dumps({'accepted': True, 'sha256': digest, 'phase': 'before', 'operation_id': 'test-operation', 'boot_ids': {'secondary': '11111111-1111-1111-1111-111111111111'}, 'recorded_epoch': time.time()}))
                self.assertEqual(d.main(root, digest, 'secondary', 'apply'), 0)
                with self.assertRaises(FileExistsError): d.main(root, digest, 'secondary', 'apply')
                self.assertEqual(run.call_count, 1)
                self.assertIn(b'11111111-1111-1111-1111-111111111111', run.call_args.kwargs['input'])
                argv = run.call_args.args[0]
                self.assertIn('StrictHostKeyChecking=yes', argv); self.assertIn('HostKeyAlias=fixture', argv)

    def test_permanent_cluster_split_times_out_without_acceptance(self):
        clock = [0]
        op = {'nodes': {'secondary': {'hostname': 's'}, 'primary': {'hostname': 'p'}}}
        def fetch(root, operation, label, desired, timeout):
            return {'hostname': label, 'services': ACTIVE, 'dns_passed': True, 'vips': sorted(m.VIPS)}
        with patch.object(v.time, 'monotonic', side_effect=lambda: clock[0]), patch.object(v.time, 'sleep', side_effect=lambda n: clock.__setitem__(0, clock[0]+n)):
            with self.assertRaisesRegex(RuntimeError, 'cluster_convergence_timeout'):
                v.paired_gate(Path('.'), op, m, {'secondary': 'before', 'primary': 'before'}, fetch)
        self.assertEqual(clock[0], 180)

    def test_snapshot_rejects_wrong_authenticated_result_identity(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder); (root/'node.py').write_bytes(b'# fixture')
            op = {'target_path': '/zone', 'candidate_sha256': 'new', 'nodes': {'secondary': {
                'hostname': 'expected', 'boot_id': 'boot', 'files': {'/zone': {'sha256': 'old'}},
                'ssh': 'pi@192.0.2.53', 'host_key_alias': 'fixture'}}}
            row = subprocess.CompletedProcess([], 0, json.dumps({'hostname': 'wrong', 'boot_id': 'boot', 'zone_sha256': 'old'}).encode(), b'')
            with patch.object(v.subprocess, 'run', return_value=row):
                with self.assertRaisesRegex(RuntimeError, 'snapshot_identity'): v.snapshot(root, op, 'secondary', 'before')

    def test_admission_receipt_binds_operation_and_is_reused_for_resume(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)/'bundle'; root.mkdir()
            op = {'operation_id': 'op', 'nodes': {'secondary': {'boot_id': 'historical'}}}
            boot = '11111111-1111-1111-1111-111111111111'
            gate = {'accepted': True, 'phase': 'before', 'operation_id': 'op',
                    'sha256': 'digest', 'boot_ids': {'secondary': boot}}
            path = root.parent/'gate-before.json'; path.write_text(json.dumps(gate)); path.chmod(0o600)
            self.assertEqual(v.admitted_operation(root, op, 'digest')['nodes']['secondary']['boot_id'], boot)
            self.assertEqual(op['nodes']['secondary']['boot_id'], 'historical')
            for key, bad in [('accepted', False), ('operation_id', 'other'), ('sha256', 'other'), ('boot_ids', {})]:
                changed = dict(gate); changed[key] = bad; path.write_text(json.dumps(changed))
                with self.assertRaisesRegex(RuntimeError, 'bound_boot_admission'):
                    v.admitted_operation(root, op, 'digest')
            path.unlink(); path.symlink_to(root/'missing')
            with self.assertRaises(OSError): v.admitted_operation(root, op, 'digest')

    def test_new_boot_admitted_but_change_between_gate_samples_stops(self):
        for reboot in (False, True):
            clock = [0]; calls = []
            boot = '11111111-1111-1111-1111-111111111111'
            op = {'boot_policy': m.BOOT_POLICY,
                  'nodes': {'secondary': {'hostname': 's', 'boot_id': None}, 'primary': {'hostname': 'p', 'boot_id': None}},
                  'vip_before_checks': []}
            def fetch(root, operation, label, desired, timeout):
                calls.append(label)
                observed = '22222222-2222-2222-2222-222222222222' if reboot and len(calls) > 2 else boot
                return {'hostname': 's' if label == 'secondary' else 'p', 'boot_id': observed,
                        'services': ACTIVE, 'dns_passed': True, 'vips': sorted(m.VIPS) if label == 'primary' else []}
            with patch.object(v.time, 'monotonic', side_effect=lambda: clock[0]), patch.object(v.time, 'sleep', side_effect=lambda n: clock.__setitem__(0, clock[0]+n)):
                if reboot:
                    with self.assertRaisesRegex(RuntimeError, 'boot_identity_mismatch'):
                        v.paired_gate(Path('.'), op, m, {'secondary': 'before', 'primary': 'before'}, fetch)
                    self.assertEqual(len(calls), 3)
                else:
                    result = v.paired_gate(Path('.'), op, m, {'secondary': 'before', 'primary': 'before'}, fetch)
                    self.assertEqual(result['boot_ids'], {'secondary': boot, 'primary': boot})

    def test_incomplete_initial_admission_does_not_resample_boots(self):
        op = {'boot_policy': m.BOOT_POLICY, 'nodes': {'secondary': {'boot_id': None}, 'primary': {'boot_id': None}}}
        def fetch(*args, **kwargs):
            raise RuntimeError('service_failed')
        with patch.object(v.time, 'sleep') as sleep:
            with self.assertRaisesRegex(RuntimeError, 'service_failed'):
                v.paired_gate(Path('.'), op, m, {'secondary': 'before'}, fetch)
            sleep.assert_not_called()

    def test_remote_reboot_hint_stops_without_convergence_retry(self):
        def fetch(*args, **kwargs):
            raise v.snapshot_failure('secondary', 'command-exit', 1, stderr=b'RuntimeError: boot_identity_mismatch')
        with patch.object(v.time, 'sleep') as sleep:
            with self.assertRaisesRegex(RuntimeError, 'boot_identity_mismatch'):
                v.paired_gate(Path('.'), {'nodes': {}}, m, {'secondary': 'before'}, fetch)
            sleep.assert_not_called()

    def test_admission_snapshot_still_rejects_host_and_configuration_drift(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder); (root/'node.py').write_bytes(b'# fixture')
            op = {'boot_policy': m.BOOT_POLICY, 'target_path': '/zone', 'nodes': {'secondary': {
                'hostname': 'expected', 'boot_id': None, 'files': {'/zone': {'sha256': 'old'}},
                'ssh': 'pi@192.0.2.53', 'host_key_alias': 'fixture'}}}
            capture = {'hostname': 'expected', 'boot_id': '11111111-1111-1111-1111-111111111111', 'zone_sha256': 'old'}
            for key, value in [('hostname', 'wrong'), ('zone_sha256', 'changed')]:
                wrong = dict(capture); wrong[key] = value
                with patch.object(v.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, json.dumps(wrong).encode(), b'')):
                    with self.assertRaisesRegex(RuntimeError, 'snapshot_identity_or_state'):
                        v.snapshot(root, op, 'secondary', 'before')
            with patch.object(v.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, json.dumps(capture).encode(), b'')):
                self.assertEqual(v.snapshot(root, op, 'secondary', 'before'), capture)

    def test_initial_gate_persists_fresh_ids_and_later_gate_reuses_them(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)/'bundle'; root.mkdir()
            op = {'operation_id': 'op', 'boot_policy': m.BOOT_POLICY,
                  'nodes': {'secondary': {'boot_id': 'old-s'}, 'primary': {'boot_id': 'old-p'}}}
            boot = '11111111-1111-1111-1111-111111111111'
            def gate(root, admitted, module, states):
                expected = None if states['secondary'] == 'before' else boot
                self.assertTrue(all(n['boot_id'] == expected for n in admitted['nodes'].values()))
                return {'accepted': True, 'boot_ids': {label: boot for label in admitted['nodes']}}
            with patch.object(v, '__file__', str(root/'verify.py')), patch.object(v, 'load_inputs', side_effect=lambda *args: (copy.deepcopy(op), m)), patch.object(v, 'paired_gate', side_effect=gate):
                with patch.object(v.sys, 'argv', ['verify.py', 'digest', 'before']), patch('builtins.print'):
                    v.main()
                    with self.assertRaises(FileExistsError): v.main()
                saved = json.loads((root.parent/'gate-before.json').read_text())
                self.assertEqual(saved['operation_id'], 'op')
                self.assertEqual(saved['boot_ids']['secondary'], boot)
                with patch.object(v.sys, 'argv', ['verify.py', 'digest', 'secondary']), patch('builtins.print'):
                    v.main()
                self.assertEqual(json.loads((root.parent/'gate-secondary.json').read_text())['boot_ids'], saved['boot_ids'])

    def test_wrong_hash_rejected_before_target_contact(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder); (root/'SHA256SUMS').write_bytes(b'')
            with patch.object(d.subprocess, 'run') as run:
                with self.assertRaisesRegex(RuntimeError, 'authorization_hash'): d.main(root, '0'*64, 'primary', 'apply')
                run.assert_not_called()


class NtpCandidate(unittest.TestCase):
    def test_exact_forward_reverse_native_identity(self):
        text = (ROOT/'configs/pihole-local-zone.conf').read_text()
        records = re.findall(r'^\s*local-data:\s+"ntp1\.local\.theama\.co\. IN (A|AAAA) ([^"\s]+)"\s*$', text, re.M)
        self.assertCountEqual(records, [('A', '10.1.0.51'), ('AAAA', 'fd36:5aa8:6971:1::51')])
        self.assertIsNone(ipaddress.ip_address(dict(records)['AAAA']).ipv4_mapped)
        for address in ('10.1.0.51', 'fd36:5aa8:6971:1::51'):
            self.assertEqual(re.findall(r'^\s*local-data-ptr:\s+"'+re.escape(address)+r' ([^"\s]+)"\s*$', text, re.M), ['ntp1.local.theama.co.'])
        self.assertNotIn('ntp2.local.theama.co', text)


if __name__ == '__main__': unittest.main()
