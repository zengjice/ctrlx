"""Exercise the iOS room's deferred content boundary in an isolated SwiftUI host."""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


@unittest.skipUnless(sys.platform == 'darwin', 'requires SwiftUI/AppKit')
class IOSLayoutContentTests(unittest.TestCase):
    def test_deferred_construction_preserves_state_and_lifecycle(self):
        source = (ROOT / 'CtrlxPackage/Sources/CtrlxFeature/Views/WindowLayoutView.swift').read_text()
        start = source.index('private struct WindowLayoutContent<')
        opening = source.index('{', start)
        depth, end = 1, opening + 1
        while depth:
            depth += (source[end] == '{') - (source[end] == '}')
            end += 1
        fixture = (ROOT / 'scripts/tests/fixtures/ios_layout_content.swift').read_text()
        fixture = fixture.replace('// PRODUCTION_CONTENT', source[start:end])
        with tempfile.TemporaryDirectory(prefix='ctrlx-ios-layout-content-') as directory:
            build = Path(directory)
            swift, executable = build / 'Fixture.swift', build / 'probe'
            swift.write_text(fixture)
            result = subprocess.run([
                'xcrun', 'swiftc', '-parse-as-library', '-swift-version', '6', '-O',
                '-module-cache-path', str(build / 'ModuleCache'), str(swift), '-o', str(executable),
            ], capture_output=True, text=True, timeout=90)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            subprocess.run(['codesign', '--force', '--sign', '-', str(executable)], check=True, capture_output=True)
            result = subprocess.run([str(executable)], capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn('PASS: construction depth 1; state and task identity survive foreground updates', result.stdout)


if __name__ == '__main__':
    unittest.main()
