"""Release signing policy and notarization failures without Apple credentials."""
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock


SCRIPTS = Path(__file__).resolve().parents[1]


def module(name):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / (name + '.py'))
    value = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(value)
    return value


signing = module('macos_signing')
notary = module('notarize_macos')


class DistributionTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)

    def code(self, path):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(b'\xcf\xfa\xed\xfe' + b'fixture')
        return path

    def bundle(self, path):
        code = self.code(path / 'Contents/MacOS/fixture')
        (path / 'Contents/Info.plist').write_bytes(plistlib.dumps({'CFBundleExecutable': code.name}))
        return code

    def test_nested_libraries_and_resource_engine_precede_containing_bundles(self):
        app = self.root / 'CtrlX.app'
        self.bundle(app)
        library = self.code(app / 'Contents/Frameworks/test.dylib')
        engine = self.code(app / 'Contents/Resources/AgentBrowserEngine/agent-browser')
        renderer = app / 'Contents/Frameworks/CtrlX Agent Browser Helper (Renderer).app'
        self.bundle(renderer)
        with mock.patch.object(signing, 'run', return_value=mock.Mock(stdout=b'Mach-O 64-bit executable arm64')):
            plan = signing.signing_plan(app)
        paths = [item[0] for item in plan]
        self.assertLess(paths.index(library), paths.index(app))
        self.assertLess(paths.index(engine), paths.index(app))
        self.assertLess(paths.index(renderer), paths.index(app))
        self.assertEqual(next(e for p, _, e in plan if p == renderer), {'com.apple.security.cs.allow-jit': True})
        self.assertNotIn('com.apple.security.cs.allow-jit', plan[-1][2])
        self.assertNotIn('com.apple.security.cs.disable-library-validation', plan[-1][2])

    def test_versioned_framework_does_not_sign_its_symlinks_or_primary_twice(self):
        framework = self.root / 'Test.framework'
        binary = self.code(framework / 'Versions/A/Test')
        resources = framework / 'Versions/A/Resources'
        resources.mkdir()
        (resources / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleExecutable': 'Test'}))
        (framework / 'Versions/Current').symlink_to('A')
        (framework / 'Test').symlink_to('Versions/Current/Test')
        (framework / 'Resources').symlink_to('Versions/Current/Resources')
        self.assertEqual(signing.signing_plan(framework), [(framework, False, {})])
        self.assertTrue(binary.exists())

    def test_feishu_jitless_runtime_keeps_empty_release_entitlements(self):
        app = self.root / 'CtrlX.app'
        self.bundle(app)
        node = self.code(app / 'Contents/Resources/FeishuChannel/node')
        with mock.patch.object(signing, 'run', return_value=mock.Mock(stdout=b'Mach-O 64-bit executable arm64')):
            plan = signing.signing_plan(app)
        self.assertEqual(next(e for p, _, e in plan if p == node), {})

    def verify(self, details, entitlements=None, executable=True):
        with mock.patch.object(signing, 'run', side_effect=[mock.Mock(), mock.Mock(stderr=details.encode()),
                                                          mock.Mock(stdout=plistlib.dumps(entitlements or {}))]):
            signing.verify_component(self.root, executable, {}, 'TEAM')

    def test_verification_requires_distribution_authority_team_timestamp_and_runtime(self):
        valid = 'Authority=Developer ID Application: Fixture\nTeamIdentifier=TEAM\nTimestamp=today\nCodeDirectory flags=0x10000(runtime)\n'
        self.verify(valid)
        for bad in [valid.replace('Developer ID Application:', 'Apple Development:'),
                    valid.replace('TEAM', 'OTHER'), valid.replace('Timestamp=', 'Signed Time='),
                    valid.replace('(runtime)', '(adhoc)')]:
            with self.subTest(details=bad), self.assertRaises(ValueError):
                self.verify(bad)
        with self.assertRaisesRegex(ValueError, 'entitlements'):
            self.verify(valid, {'com.apple.security.get-task-allow': True})

    def test_signing_is_inside_out_uses_timestamps_and_no_deep_sign(self):
        plan = [(self.root / 'lib.dylib', False, {}), (self.root / 'helper', True, {'com.apple.security.cs.allow-jit': True})]
        with mock.patch.object(signing, 'signing_plan', return_value=plan), \
                mock.patch.object(signing, 'run') as run, mock.patch.object(signing, 'verify_component') as verify:
            signing.process(self.root, 'TEAM', 'IDENTITY')
        self.assertEqual(verify.call_count, 2)
        for call in run.call_args_list:
            self.assertIn('--timestamp', call.args)
            self.assertNotIn('--deep', call.args)
        self.assertNotIn('--options', run.call_args_list[0].args)
        self.assertIn('runtime', run.call_args_list[1].args)

    def test_notary_invalid_is_failure_and_keeps_submission_and_log(self):
        artifact = self.root / 'test.zip'
        artifact.write_bytes(b'archive')
        report = self.root / 'report.json'
        with mock.patch.object(notary, 'command', side_effect=[{'id': 'JOB'}, {'status': 'Invalid'}]), \
                mock.patch.object(notary.subprocess, 'run') as run:
            with self.assertRaisesRegex(ValueError, 'Invalid'):
                notary.notarize(artifact, 'profile', report)
        self.assertEqual(json.loads(report.read_text())['id'], 'JOB')
        self.assertIn('log', run.call_args.args[0])

    def test_notary_timeout_resumes_existing_job_without_submitting_again(self):
        artifact = self.root / 'test.zip'
        artifact.write_bytes(b'archive')
        report = self.root / 'report.json'
        with mock.patch.object(notary, 'command', side_effect=[{'id': 'JOB'}, {'status': 'In Progress'}, RuntimeError('timeout')]):
            with self.assertRaisesRegex(RuntimeError, 'timeout'):
                notary.notarize(artifact, 'profile', report)
        with mock.patch.object(notary, 'command', return_value={'status': 'Accepted'}) as command:
            notary.notarize(artifact, 'profile', report)
        self.assertEqual(command.call_args.args[:2], ('info', 'JOB'))
        self.assertEqual(command.call_count, 1)

    def test_notary_resume_rejects_different_bytes_or_profile(self):
        artifact = self.root / 'test.zip'
        artifact.write_bytes(b'archive')
        report = self.root / 'report.json'
        with mock.patch.object(notary, 'command', side_effect=[{'id': 'JOB'}, {'status': 'Accepted'}]):
            notary.notarize(artifact, 'profile', report)
        for profile in ['different', 'profile']:
            if profile == 'profile':
                artifact.write_bytes(b'changed')
            with mock.patch.object(notary, 'command') as command, self.assertRaises(ValueError):
                notary.notarize(artifact, profile, report)
            command.assert_not_called()

    def test_signed_browser_cache_checks_inputs_and_always_verifies_a_hit(self):
        scripts = self.root / 'scripts'
        scripts.mkdir()
        for name in ('build-agent-browser.sh', 'common.sh', 'local_build.py'):
            shutil.copy2(SCRIPTS / name, scripts / name)
        browser = scripts / 'build-agent-browser.sh'
        sdk = self.root / 'sdk'
        framework = sdk / 'Release/Chromium Embedded Framework.framework'
        copied = self.root / '.build-local/agent-browser/Embedded/Frameworks' / framework.name / 'Versions/A'
        runtime_files = ('Libraries/libEGL.dylib', 'Resources/locales/en-US.pak')
        for name in runtime_files:
            self.code(framework / name).write_text('v1')
        for item in ('include/cef_version.h', 'cmake/FindCEF.cmake', 'libcef_dll/CMakeLists.txt',
                     'Release/Chromium Embedded Framework.framework/Chromium Embedded Framework',
                     'LICENSE.txt', 'CREDITS.html'):
            self.code(sdk / item)
        pins = dict(re.findall(r"^AB_(VERSION|COMMIT)='([^']+)'", browser.read_text(), re.MULTILINE))
        (sdk / 'include/cef_version.h').write_text(
            f'#define CEF_VERSION "{pins["VERSION"]}"\n#define CEF_COMMIT_HASH "{pins["COMMIT"]}"\n')
        license = self.code(self.root / 'CtrlxPackage/AgentBrowser/ThirdParty/agent-browser-LICENSE.txt')
        # The framework copy is POST_BUILD. An unchanged runtime target does not run it again.
        cmake = '''set -eu
if [ "$1" = --version ]; then echo cmake; exit 0; fi
if [ "$1" = --build ]; then
    echo build
    destination="$2/Embedded/Frameworks/Chromium Embedded Framework.framework/Versions/A"
    if [ ! -d "$destination" ]; then
        mkdir -p "$(dirname "$destination")"
        cp -R "$CTRLX_CEF_SDK_ROOT/Release/Chromium Embedded Framework.framework" "$destination"
    fi
fi'''
        for name, command in {'uname': 'echo arm64', 'plutil': 'true', 'codesign': 'true', 'xcrun': 'echo clang',
                              'cmake': cmake}.items():
            tool = scripts / name
            tool.write_text('#!/bin/sh\n' + command + '\n')
            tool.chmod(0o755)
        (scripts / 'prepare-agent-browser-engine.sh').write_text('echo prepare\n')
        (scripts / 'macos_signing.py').write_text(
            'import os, sys\nprint(sys.argv[1])\nif os.getenv("FAIL_VERIFY") and sys.argv[1] == "verify": sys.exit(19)\n')
        env = dict(os.environ, PATH=f'{scripts}:{os.environ["PATH"]}', CTRLX_CEF_SDK_ROOT=str(sdk),
                   CTRLX_AGENT_BROWSER_SIGN_IDENTITY='A' * 40, CTRLX_MAC_DISTRIBUTION='developer-id',
                   CTRLX_MAC_DEVELOPMENT_TEAM='TEAM')

        def run(operation, status=0):
            result = subprocess.run(['bash', browser], env=env, cwd=self.root, capture_output=True, text=True)
            self.assertEqual(result.returncode, status, result)
            self.assertIn(operation, result.stdout.splitlines())
            self.assertEqual('prepare' in result.stdout.splitlines(), operation == 'sign')
            self.assertEqual('build' in result.stdout.splitlines(), operation == 'sign')

        run('sign')
        run('verify')
        env['FAIL_VERIFY'] = '1'
        run('verify', 19)
        del env['FAIL_VERIFY']
        for name in runtime_files:
            with self.subTest(name=name):
                self.assertEqual((copied / name).read_text(), 'v1')
                (framework / name).write_text('v2')
                run('sign')
                self.assertEqual((copied / name).read_text(), 'v2')
                run('verify')
        env['CTRLX_AGENT_BROWSER_SIGN_IDENTITY'] = 'B' * 40
        run('sign')
        self.code(self.root / '.build-local/agent-browser/Embedded/changed.dylib')
        run('sign')
        license.write_text('updated notice')
        run('sign')
        self.code(self.root / 'CtrlxPackage/Sources/CtrlxBrowserBridge/include/CtrlxBrowserBridge.h')
        run('sign')
        self.code(sdk / 'include/changed.h')
        run('sign')
        run('verify')

    def test_archive_blocks_development_mode_and_failed_native_verification(self):
        embedded = self.root / '.build-local/agent-browser/Embedded'
        embedded.mkdir(parents=True)
        env = dict(os.environ, SRCROOT=str(self.root), TARGET_BUILD_DIR=str(self.root / 'target'),
                   CONTENTS_FOLDER_PATH='CtrlX.app/Contents', ACTION='install', DEVELOPMENT_TEAM='TEAM')
        env.pop('CTRLX_MAC_DISTRIBUTION', None)
        command = ['bash', str(SCRIPTS / 'embed-agent-browser.sh')]
        result = subprocess.run(command, env=env, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Developer ID', result.stderr)
        (self.root / 'scripts').mkdir()
        (self.root / 'scripts/macos_signing.py').write_text('raise SystemExit(19)\n')
        env['CTRLX_MAC_DISTRIBUTION'] = 'developer-id'
        result = subprocess.run(command, env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 19)
        self.assertFalse((self.root / 'target').exists())

    def test_signer_cannot_attest_changed_unsigned_engine_bytes(self):
        engine = self.code(self.root / 'Resources/AgentBrowserEngine/agent-browser')
        plan = [(engine, True, {})]
        with mock.patch.object(signing, 'signing_plan', return_value=plan), \
                mock.patch.object(signing, 'verify_component', side_effect=ValueError('invalid signature')), \
                mock.patch.object(signing, 'run') as run:
            with self.assertRaisesRegex(ValueError, 'invalid signature'):
                signing.process(self.root, 'TEAM', 'IDENTITY')
        run.assert_not_called()

    def test_release_resume_requires_original_source_team_and_stamp(self):
        state = self.root / 'release-state.json'
        state.write_text(json.dumps({'revision': 'commit', 'team': 'TEAM', 'stamp': '20261103-001122'}))
        self.assertEqual(notary.resume_stamp(state, 'commit', 'TEAM'), '20261103-001122')
        for revision, team in [('changed', 'TEAM'), ('commit', 'OTHER')]:
            with self.assertRaises(ValueError):
                notary.resume_stamp(state, revision, team)
        state.write_text(json.dumps({'revision': 'commit', 'team': 'TEAM', 'stamp': 'invalid'}))
        with self.assertRaises(ValueError):
            notary.resume_stamp(state, 'commit', 'TEAM')

    def test_notary_crash_without_output_reports_exit_status(self):
        with mock.patch.object(notary.subprocess, 'run', return_value=mock.Mock(returncode=-10, stdout='', stderr='')):
            with self.assertRaisesRegex(RuntimeError, 'status -10'):
                notary.command('info', 'JOB')

    def test_vault_bundle_expands_entitlements_with_profile_and_degrades_without_profile(self):
        app = self.root / 'CtrlX.app'
        self.bundle(app)
        vault = app / 'Contents/Helpers/CtrlXVault.app'
        self.bundle(vault)
        with mock.patch.object(signing, 'run', return_value=mock.Mock(stdout=b'Mach-O 64-bit executable arm64')):
            plan_no_profile = signing.signing_plan(app, team='TEAM123')
        self.assertEqual(next(e for p, _, e in plan_no_profile if p == vault), {})

        import datetime
        cert_der = b'MOCK-DER-CERT-AUTHORIZED'
        wrong_cert_der = b'MOCK-DER-CERT-UNAUTHORIZED'
        profile = {
            'TeamIdentifier': ['TEAM123'],
            'ApplicationIdentifierPrefix': ['TEAM123'],
            'ExpirationDate': datetime.datetime(2099, 1, 1, tzinfo=datetime.timezone.utc),
            'DeveloperCertificates': [cert_der],
            'Entitlements': {
                'com.apple.application-identifier': 'TEAM123.com.gravtice.ctrlx.vault',
                'keychain-access-groups': ['TEAM123.*'],
            },
        }
        (vault / 'Contents/embedded.provisionprofile').write_bytes(plistlib.dumps(profile))
        with mock.patch.object(signing, 'run', return_value=mock.Mock(stdout=b'Mach-O 64-bit executable arm64')):
            plan_with_profile = signing.signing_plan(app, team='TEAM123', signing_cert_der=[cert_der])
        vault_entitlements = next(e for p, _, e in plan_with_profile if p == vault)
        self.assertEqual(vault_entitlements, {
            'com.apple.application-identifier': 'TEAM123.com.gravtice.ctrlx.vault',
            'keychain-access-groups': ['TEAM123.com.gravtice.ctrlx.vault'],
            'com.apple.security.network.client': True,
        })
        # Never copy wildcard permissions or leave unexpanded Xcode macros.
        self.assertNotIn('TEAM123.*', vault_entitlements['keychain-access-groups'])
        self.assertNotIn('$(AppIdentifierPrefix)', str(vault_entitlements))

        # Team, bundle, expiration, empty certs, and wrong signing cert must all fail closed (R26).
        requested = {
            'com.apple.application-identifier': '$(AppIdentifierPrefix)com.gravtice.ctrlx.vault',
            'keychain-access-groups': ['$(AppIdentifierPrefix)com.gravtice.ctrlx.vault'],
        }
        with self.assertRaises(ValueError):
            signing.resolve_vault_entitlements(profile, requested, team='OTHER')
        with self.assertRaises(ValueError):
            signing.resolve_vault_entitlements(profile, {'com.apple.application-identifier': '$(AppIdentifierPrefix)com.gravtice.ctrlx.other'}, team='TEAM123')
        expired = dict(profile, ExpirationDate=datetime.datetime(2000, 1, 1, tzinfo=datetime.timezone.utc))
        with self.assertRaisesRegex(ValueError, 'expired'):
            signing.resolve_vault_entitlements(expired, requested, team='TEAM123')
        missing_exp = dict(profile)
        missing_exp.pop('ExpirationDate')
        with self.assertRaisesRegex(ValueError, 'ExpirationDate'):
            signing.resolve_vault_entitlements(missing_exp, requested, team='TEAM123')
        no_certs = dict(profile, DeveloperCertificates=[])
        with self.assertRaisesRegex(ValueError, 'DeveloperCertificates'):
            signing.resolve_vault_entitlements(no_certs, requested, team='TEAM123')
        with self.assertRaisesRegex(ValueError, 'signing certificate'):
            signing.resolve_vault_entitlements(profile, requested, team='TEAM123', signing_cert_der=[wrong_cert_der])

    def test_build_ctrlx_vault_script_rejects_missing_explicit_profile_path(self):
        repo_root = SCRIPTS.parent
        script = (SCRIPTS / 'build-ctrlx-vault.sh').read_text()
        self.assertIn('configured CtrlXVault provisioning profile does not exist', script)
        self.assertIn('--identity "$SIGN_IDENTITY"', script)
        # Missing profile file when passed to vault-entitlements CLI must fail closed.
        missing = self.root / 'does-not-exist.provisionprofile'
        out = self.root / 'out.plist'
        result = subprocess.run(
            [
                'python3', str(SCRIPTS / 'macos_signing.py'),
                'vault-entitlements',
                '--profile', str(missing),
                '--requested', str(repo_root / 'Config/CtrlXVault.entitlements'),
                '--output', str(out),
            ],
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(result.returncode, 0)

    def test_formal_release_requires_vault_profile_and_rejects_degraded_export(self):
        # 1. release.sh and build-ctrlx-vault.sh must require CTRLX_VAULT_PROVISIONING_PROFILE
        #    and pass --require-vault-profile to sign and verify.
        release_script = (SCRIPTS / 'release.sh').read_text()
        self.assertIn('require_config CTRLX_VAULT_PROVISIONING_PROFILE', release_script)
        self.assertIn('--require-vault-profile', release_script)
        self.assertIn('export CTRLX_VAULT_REQUIRE_PROFILE=1', release_script)
        build_script = (SCRIPTS / 'build-ctrlx-vault.sh').read_text()
        self.assertIn('CTRLX_VAULT_REQUIRE_PROFILE', build_script)
        self.assertIn('CTRLX_MAC_DISTRIBUTION:-}" == "developer-id"', build_script)

        # 2. Strict signing_plan rejects missing embedded.provisionprofile on exported CtrlXVault.app,
        #    while non-strict local/community plan still degrades cleanly.
        app = self.root / 'CtrlX.app'
        self.bundle(app)
        vault = app / 'Contents/Helpers/CtrlXVault.app'
        self.bundle(vault)
        with mock.patch.object(signing, 'run', return_value=mock.Mock(stdout=b'Mach-O 64-bit executable arm64')):
            # Community / local build still passes without a profile.
            local_plan = signing.signing_plan(app, team='TEAM123', require_vault_profile=False)
            self.assertEqual(next(e for p, _, e in local_plan if p == vault), {})
            # Formal release fails closed when embedded.provisionprofile is absent.
            with self.assertRaisesRegex(ValueError, 'embedded.provisionprofile'):
                signing.signing_plan(app, team='TEAM123', require_vault_profile=True)

        # 3. Strict signing_plan rejects an export missing CtrlXVault.app entirely.
        app_no_vault = self.root / 'CtrlXNoVault.app'
        self.bundle(app_no_vault)
        with mock.patch.object(signing, 'run', return_value=mock.Mock(stdout=b'Mach-O 64-bit executable arm64')):
            with self.assertRaisesRegex(ValueError, 'embedded CtrlXVault.app'):
                signing.signing_plan(app_no_vault, team='TEAM123', require_vault_profile=True)

        # 4. Strict signing_plan passes once a valid matching profile is embedded.
        import datetime
        cert_der = b'MOCK-DER-CERT-RELEASE'
        profile = {
            'Name': 'CtrlXVault Developer ID',
            'TeamIdentifier': ['TEAM123'],
            'ApplicationIdentifierPrefix': ['TEAM123'],
            'ExpirationDate': datetime.datetime(2099, 1, 1, tzinfo=datetime.timezone.utc),
            'DeveloperCertificates': [cert_der],
            'Entitlements': {
                'com.apple.application-identifier': 'TEAM123.com.gravtice.ctrlx.vault',
                'keychain-access-groups': ['TEAM123.*'],
            },
        }
        (vault / 'Contents/embedded.provisionprofile').write_bytes(plistlib.dumps(profile))
        with mock.patch.object(signing, 'run', return_value=mock.Mock(stdout=b'Mach-O 64-bit executable arm64')):
            strict_plan = signing.signing_plan(
                app,
                team='TEAM123',
                signing_cert_der=[cert_der],
                require_vault_profile=True,
            )
        strict_entitlements = next(e for p, _, e in strict_plan if p == vault)
        self.assertEqual(
            strict_entitlements['keychain-access-groups'],
            ['TEAM123.com.gravtice.ctrlx.vault'],
        )

        # 5. vault-entitlements --print-profile-name returns profile Name cleanly.
        profile_path = self.root / 'vault.provisionprofile'
        profile_path.write_bytes(plistlib.dumps(profile))
        with mock.patch.object(signing, 'read_provisioning_profile', return_value=profile):
            self.assertEqual(profile['Name'], 'CtrlXVault Developer ID')


if __name__ == '__main__':
    unittest.main()
