"""Execute both Viewer request preflights without network or Keychain access."""

from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from scripts.tests.test_ios_resource_selection import block

ROOT = Path(__file__).resolve().parents[2]
SOURCES = ROOT / 'CtrlxPackage/Sources'


@unittest.skipUnless(sys.platform == 'darwin', 'requires the Swift toolchain')
class ReviewInvitationTransportTests(unittest.TestCase):
    def test_both_viewers_check_transport_before_sending(self):
        methods = []
        for path in ('CtrlxFeature/Views/PairingView.swift',
                     'CtrlxServerFeature/Views/RemoteHostsSettingsView.swift'):
            method = block((SOURCES / path).read_text(), 'private func completePairing(')
            # Stop exactly at the real request boundary, retaining all production preflight code.
            prefix = method.split('let (data, response) = try await URLSession.shared.data(for: request)', 1)
            self.assertEqual(len(prefix), 2)
            methods.append(prefix[0].replace('private func', 'func', 1)
                           .replace(' -> PairingResponse', '') + 'sentRequests += 1\n}')
        helper = block((SOURCES / 'CtrlxCommon/Services/RelayAccessClient.swift').read_text(),
                       'public static func requireSecureTransport(')
        declarations = '\n'.join((SOURCES / path).read_text() for path in (
            'CtrlxNetworking/Models/ReviewInvitation.swift', 'CtrlxCommon/Utilities/String+URL.swift'))
        fixture = (ROOT / 'scripts/tests/fixtures/review_invitation_transport.swift').read_text()
        fixture = fixture.replace('// PRODUCTION_METHODS', '\n'.join(methods))
        fixture = fixture.replace('// PRODUCTION_TRANSPORT', helper)
        with tempfile.TemporaryDirectory(prefix='ctrlx-pairing-transport-') as directory:
            build = Path(directory)
            source = build / 'probe.swift'
            source.write_text(declarations + '\n' + fixture)
            executable = build / 'probe'
            result = subprocess.run(
                ['xcrun', 'swiftc', '-parse-as-library', '-swift-version', '6',
                 '-module-cache-path', str(build / 'ModuleCache'), str(source), '-o', str(executable)],
                capture_output=True, text=True, timeout=90)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            result = subprocess.run([str(executable)], capture_output=True, text=True, timeout=15)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn('PASS: 14 Viewer transport scenarios', result.stdout)


if __name__ == '__main__':
    unittest.main()
