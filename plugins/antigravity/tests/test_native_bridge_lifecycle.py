"""Failure-path checks use only disposable fake CLIs and private process groups."""
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import unittest


class NativeBridgeLifecycleTests(unittest.TestCase):
    def check_failure(self, scenario):
        with tempfile.TemporaryDirectory(prefix='ctrlx-agy-version-failure-') as directory:
            root = Path(directory)
            fake = root / 'agy'
            body = {'unsupported': "printf '1.7.0\\n'", 'nonzero': 'exit 17',
                    'missing': 'exit 99', 'timeout': 'exec /bin/sleep 30'}[scenario]
            fake.write_text('#!/bin/sh\n' + body + '\n')
            fake.chmod(0o700)
            command = str(root / 'missing') if scenario == 'missing' else str(fake)
            tests = Path(__file__).resolve().parent
            env = dict(PATH=str(root) + ':/usr/bin:/bin', HOME=str(root),
                       XDG_CONFIG_HOME=str(root / '.config'), PYTHONPATH=str(tests),
                       CTRLX_ANTIGRAVITY_NATIVE_TESTS='1', AGY_CLI_DISABLE_AUTO_UPDATE='1')
            code = '''
import sys, unittest
import test_native_bridge as bridge
bridge.AGY = sys.argv[1]
suite = unittest.TestSuite([bridge.NativeAntigravityTests('test_native_install_execute_resume_and_failure')])
result = unittest.TextTestRunner().run(suite)
raise SystemExit(0 if result.wasSuccessful() else 1)
'''
            process = subprocess.Popen([sys.executable, '-c', code, command], env=env,
                                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                       start_new_session=True)
            try:
                try:
                    output, _ = process.communicate(timeout=8 if scenario == 'timeout' else 5)
                except subprocess.TimeoutExpired:
                    self.fail(f'{scenario}: native version failure left the test process running')
            finally:
                if process.poll() is None:
                    os.killpg(process.pid, signal.SIGKILL)
                    process.communicate()
            self.assertEqual(process.returncode, 1, output.decode(errors='replace'))
            expected = {'unsupported': b'1.7.0', 'nonzero': b'CalledProcessError',
                        'missing': b'FileNotFoundError', 'timeout': b'TimeoutExpired'}[scenario]
            self.assertIn(expected, output)
            self.assertNotIn(b'skipped=', output)

    def test_unsupported_version_exits_after_failure(self):
        self.check_failure('unsupported')

    def test_nonzero_version_probe_exits_after_failure(self):
        self.check_failure('nonzero')

    def test_missing_executable_exits_after_failure(self):
        self.check_failure('missing')

    def test_version_probe_has_a_deadline(self):
        self.check_failure('timeout')


if __name__ == '__main__':
    unittest.main()
