"""Exercise archive provenance and local export orchestration without Apple services."""
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
import ios_store as store


class IOSStoreTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        subprocess.run(['git', 'init', '-q', str(self.root)], check=True)
        subprocess.run(['git', '-C', str(self.root), '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
                        'commit', '-q', '--allow-empty', '-m', 'fixture'], check=True)
        revision = subprocess.check_output(['git', '-C', str(self.root), 'rev-parse', 'HEAD'], text=True).strip()
        (self.root / 'scripts').mkdir()
        for name in ('ios_store.py', 'check-app-privacy.py', 'export-options-ios.plist'):
            shutil.copy2(ROOT / 'scripts' / name, self.root / 'scripts' / name)
        self.policy = 'CtrlxPackage/Sources/CtrlxCommon/Resources/PrivacyPolicy.json'
        (self.root / self.policy).parent.mkdir(parents=True)
        shutil.copy2(ROOT / self.policy, self.root / self.policy)
        self.archive = self.root / '.build-local/test.xcarchive'
        self.app = self.archive / 'Products/Applications/CtrlX.app'
        for role, path in store.BUNDLES.items():
            bundle = self.app / path
            bundle.mkdir(parents=True, exist_ok=True)
            bundle_id = 'com.example.ctrlx' + ('.' + role if role != 'app' else '')
            info = {'CFBundleIdentifier': bundle_id, 'CFBundleShortVersionString': '1.0',
                    'CFBundleVersion': '1', 'CtrlXSourceRevision': revision}
            (bundle / 'Info.plist').write_bytes(plistlib.dumps(info))
        self.bundles = {role: store.app_info(self.app / path, 'ios')['CFBundleIdentifier'] for role, path in store.BUNDLES.items()}
        source_manifests = {'': 'Ctrlx', store.BUNDLES['extension']: 'CtrlxNotificationExtension', store.BUNDLES['share']: 'CtrlxShareExtension'}
        for bundle, source in source_manifests.items():
            target = self.root / source / 'PrivacyInfo.xcprivacy'
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / source / 'PrivacyInfo.xcprivacy', target)
            shutil.copy2(target, self.app / bundle / 'PrivacyInfo.xcprivacy')
        target = self.app / 'CtrlxPackage_CtrlxCommon.bundle/PrivacyPolicy.json'
        target.parent.mkdir()
        shutil.copy2(self.root / self.policy, target)
        (self.app / 'CtrlX').write_bytes(b'fixture executable')
        info = {'ApplicationProperties': {'ApplicationPath': 'Applications/CtrlX.app', 'CFBundleIdentifier': self.bundles['app']}}
        (self.archive / 'Info.plist').write_bytes(plistlib.dumps(info))
        self.selected = {role: (None, None, {'UUID': role}, {'beta-reports-active': True, 'get-task-allow': False}) for role in self.bundles}
        store.record_archive(self.root, self.archive, store.source_fingerprint(self.root))

    def test_record_rejects_source_changes_during_build(self):
        fingerprint = store.source_fingerprint(self.root)
        (self.root / self.policy).write_text('{}')
        with self.assertRaisesRegex(ValueError, 'changed during archive'):
            store.record_archive(self.root, self.archive, fingerprint)

    def test_stale_source_or_modified_app_cannot_be_exported(self):
        store.load_archive(self.root, self.archive)
        (self.app / 'CtrlX').write_bytes(b'other executable')
        with self.assertRaisesRegex(ValueError, 'App changed'):
            store.load_archive(self.root, self.archive)
        (self.root / self.policy).write_text('{}')
        with self.assertRaisesRegex(ValueError, 'matching current-source'):
            store.load_archive(self.root, self.archive)

    def test_failed_profile_preflight_creates_no_export(self):
        output = self.root / '.build-local/export'
        with patch.object(store, 'signing_inputs', side_effect=ValueError('Missing Store profiles')):
            with self.assertRaisesRegex(ValueError, 'Missing Store profiles'):
                store.export_archive(self.root, self.archive, output)
        self.assertFalse(output.exists())

    def test_preflight_is_read_only_and_upload_destination_is_rejected(self):
        output = self.root / '.build-local/export'
        with patch.object(store, 'signing_inputs', return_value=('TEAM', self.bundles, self.selected, 'IDENTITY')):
            result = store.export_archive(self.root, self.archive, output, preflight=True)
        self.assertTrue(result['readyForLocalExport'])
        self.assertFalse(output.exists())
        template = self.root / 'scripts/export-options-ios.plist'
        data = plistlib.loads(template.read_bytes()); data['destination'] = 'upload'
        template.write_bytes(plistlib.dumps(data))
        with self.assertRaisesRegex(ValueError, 'only permits a local'):
            store.export_options(self.root, 'TEAM', self.bundles, self.selected, 'IDENTITY')

    def test_overlapping_export_is_rejected_before_creating_or_copying(self):
        original = (self.archive / 'Info.plist').read_bytes()
        outputs = [self.archive / 'export', self.archive]
        alias = self.archive.with_name(self.archive.name.upper())
        if alias.exists():
            outputs.append(alias / 'export')
        for output in outputs:
            with self.subTest(output=output), \
                    patch.object(store, 'signing_inputs', return_value=('TEAM', self.bundles, self.selected, 'IDENTITY')), \
                    patch.object(store.shutil, 'copytree') as copy:
                with self.assertRaisesRegex(ValueError, 'outside its source archive'):
                    store.export_archive(self.root, self.archive, output)
                copy.assert_not_called()
                self.assertFalse((self.archive / 'export').exists())
                self.assertEqual((self.archive / 'Info.plist').read_bytes(), original)

    def test_local_export_preserves_original_and_verifies_staged_and_exported_apps(self):
        selected = {}
        for role, item in self.selected.items():
            profile = self.root / (role + '.mobileprovision'); profile.write_bytes(b'fixture profile')
            selected[role] = (None, profile, item[2], item[3])
        original = (self.archive / 'Info.plist').read_bytes()
        output = self.root / '.build-local/export'
        commands = []

        def run(command, **kwargs):
            commands.append(command)
            if command[0] == 'xcodebuild':
                self.assertNotIn('-allowProvisioningUpdates', command)
                package = output / 'package'; package.mkdir()
                staged = output / 'CtrlX.xcarchive/Products/Applications/CtrlX.app'
                with zipfile.ZipFile(package / 'CtrlX.ipa', 'w') as ipa:
                    for file in staged.rglob('*'):
                        if file.is_file():
                            ipa.write(file, 'Payload/CtrlX.app/' + str(file.relative_to(staged)))

        with patch.object(store, 'signing_inputs', return_value=('TEAM', self.bundles, selected, 'IDENTITY')), \
                patch.object(store.subprocess, 'run', side_effect=run), patch.object(store, 'verify_signed') as verify:
            result = store.export_archive(self.root, self.archive, output)
        self.assertEqual(verify.call_count, 2)
        self.assertEqual((self.archive / 'Info.plist').read_bytes(), original)
        self.assertFalse((self.app / 'embedded.mobileprovision').exists())
        self.assertFalse(result['uploaded'] or result['distributionReady'])
        options = plistlib.loads((output / 'ExportOptions.plist').read_bytes())
        self.assertEqual(options['destination'], 'export')
        self.assertEqual(set(options['provisioningProfiles']), set(self.bundles.values()))
        self.assertEqual(commands[-1][0:2], ['xcodebuild', '-exportArchive'])


if __name__ == '__main__':
    unittest.main()
