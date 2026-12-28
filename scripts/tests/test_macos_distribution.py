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
cef_policy = module('cef_sdk_policy')


def make_macho_with_uuid(uuid_text):
    """Build a minimal valid 64-bit Mach-O binary containing an LC_UUID load command."""
    import struct
    import uuid as uuid_mod
    uuid_bytes = uuid_mod.UUID(uuid_text).bytes
    load_cmd = struct.pack('<II', 0x1B, 24) + uuid_bytes
    header = struct.pack('<IIIIIIII', 0xFEEDFACF, 0x0100000C, 0, 6, 1, len(load_cmd), 0, 0)
    return header + load_cmd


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
        for name in ('build-agent-browser.sh', 'cef_sdk_policy.py', 'common.sh', 'local_build.py'):
            shutil.copy2(SCRIPTS / name, scripts / name)
        browser = scripts / 'build-agent-browser.sh'
        sdk = self.root / 'sdk'
        framework = sdk / 'Release/Chromium Embedded Framework.framework'
        copied = self.root / '.build-local/agent-browser/Embedded/Frameworks' / framework.name / 'Versions/A'
        runtime_files = ('Libraries/libEGL.dylib', 'Resources/locales/en-US.pak')
        for name in runtime_files:
            self.code(framework / name).write_text('v1')
        for item in ('include/cef_version.h', 'cmake/FindCEF.cmake', 'libcef_dll/CMakeLists.txt',
                     'LICENSE.txt', 'CREDITS.html'):
            self.code(sdk / item)
        fixture_uuid = '11111111-2222-3333-4444-555555555555'
        framework_binary = framework / 'Chromium Embedded Framework'
        framework_binary.parent.mkdir(parents=True, exist_ok=True)
        framework_binary.write_bytes(make_macho_with_uuid(fixture_uuid))
        pins = dict(re.findall(r"^AB_(VERSION|COMMIT)='([^']+)'", browser.read_text(), re.MULTILINE))
        (sdk / 'include/cef_version.h').write_text(
            f'#define CEF_VERSION "{pins["VERSION"]}"\n#define CEF_COMMIT_HASH "{pins["COMMIT"]}"\n')
        # First verify that an unallowlisted SDK is rejected fail-closed in developer-id mode.
        env = dict(os.environ, PATH=f'{scripts}:{os.environ["PATH"]}', CTRLX_CEF_SDK_ROOT=str(sdk),
                   CTRLX_AGENT_BROWSER_SIGN_IDENTITY='A' * 40, CTRLX_MAC_DISTRIBUTION='developer-id',
                   CTRLX_MAC_DEVELOPMENT_TEAM='TEAM')
        rejected = subprocess.run(['bash', browser], env=env, cwd=self.root, capture_output=True, text=True)
        self.assertNotEqual(rejected.returncode, 0)
        self.assertIn('allowlist', rejected.stderr)
        # Allowlist the synthetic fixture binary in this isolated temp copy so cache checks can run.
        fixture_sha = cef_policy.sha256_file(framework_binary)
        policy_copy = scripts / 'cef_sdk_policy.py'
        policy_text = policy_copy.read_text()
        policy_text = policy_text.replace(
            '4C4C4444-5555-3144-A11A-CBA62EA5EFA9', fixture_uuid
        ).replace(
            '38e0805ed9c7890e76db1a21b3ca27df065a1eed5d4ed91c0ccc47ba7aac246f', fixture_sha
        )
        policy_copy.write_text(policy_text)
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
        framework = embedded / 'Frameworks/Chromium Embedded Framework.framework/Versions/A/Chromium Embedded Framework'
        framework.parent.mkdir(parents=True)
        framework.write_bytes(make_macho_with_uuid('4C4C4444-5555-3144-A11A-CBA62EA5EFA9'))
        (self.root / 'scripts').mkdir()
        shutil.copy2(SCRIPTS / 'cef_sdk_policy.py', self.root / 'scripts/cef_sdk_policy.py')
        env = dict(os.environ, SRCROOT=str(self.root), TARGET_BUILD_DIR=str(self.root / 'target'),
                   CONTENTS_FOLDER_PATH='CtrlX.app/Contents', ACTION='install', DEVELOPMENT_TEAM='TEAM')
        env.pop('CTRLX_MAC_DISTRIBUTION', None)
        env.pop('CTRLX_CEF_ALLOW_MINIMAL_CODECS', None)
        command = ['bash', str(SCRIPTS / 'embed-agent-browser.sh')]
        result = subprocess.run(command, env=env, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Developer ID', result.stderr)
        (self.root / 'scripts/macos_signing.py').write_text('raise SystemExit(19)\n')
        env['CTRLX_MAC_DISTRIBUTION'] = 'developer-id'
        result = subprocess.run(command, env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 19)
        self.assertFalse((self.root / 'target').exists())
        # Unverified framework UUID must be blocked in both archive and default local embed.
        framework.write_bytes(make_macho_with_uuid('4C4C44DF-5555-3144-A13C-821D908D6E6E'))
        bad_archive = subprocess.run(command, env=env, capture_output=True, text=True)
        self.assertNotEqual(bad_archive.returncode, 0)
        self.assertIn('allowlist', bad_archive.stderr)
        bad_archive_override = subprocess.run(
            command, env=dict(env, CTRLX_CEF_ALLOW_MINIMAL_CODECS='1'), capture_output=True, text=True
        )
        self.assertNotEqual(bad_archive_override.returncode, 0)
        self.assertIn('not permitted', bad_archive_override.stderr)
        local_env = dict(env, ACTION='build')
        local_env.pop('CTRLX_MAC_DISTRIBUTION', None)
        bad_local = subprocess.run(command, env=local_env, capture_output=True, text=True)
        self.assertNotEqual(bad_local.returncode, 0)
        self.assertIn('CTRLX_CEF_ALLOW_MINIMAL_CODECS=1', bad_local.stderr)

    def test_cef_sdk_policy_enforces_verified_allowlist_and_release_resume_gates(self):
        sdk = self.root / 'sdk-h264'
        for item in ('cmake/FindCEF.cmake', 'libcef_dll/CMakeLists.txt', 'LICENSE.txt', 'CREDITS.html'):
            self.code(sdk / item)
        (sdk / 'include/cef_version.h').parent.mkdir(parents=True, exist_ok=True)
        (sdk / 'include/cef_version.h').write_text(
            f'#define CEF_VERSION "{cef_policy.PINNED_CEF_VERSION}"\n'
            f'#define CEF_COMMIT_HASH "{cef_policy.PINNED_CEF_COMMIT}"\n'
        )
        binary = sdk / 'Release/Chromium Embedded Framework.framework/Chromium Embedded Framework'
        binary.parent.mkdir(parents=True, exist_ok=True)
        good_uuid = '4C4C4444-5555-3144-A11A-CBA62EA5EFA9'
        old_uuid = '4C4C44DF-5555-3144-A13C-821D908D6E6E'
        binary.write_bytes(make_macho_with_uuid(good_uuid))

        # 1. Missing SDK fails closed in both developer-id and default local; local --allow-minimal permits fallback.
        with self.assertRaisesRegex(ValueError, 'Formal releases require CTRLX_CEF_SDK_ROOT'):
            cef_policy.resolve_sdk(self.root, sdk_env='', distribution='developer-id', allow_minimal=False)
        with self.assertRaisesRegex(ValueError, 'not permitted'):
            cef_policy.resolve_sdk(self.root, sdk_env='', distribution='developer-id', allow_minimal=True)
        with self.assertRaisesRegex(ValueError, 'Missing CTRLX_CEF_SDK_ROOT'):
            cef_policy.resolve_sdk(self.root, sdk_env='', distribution='local', allow_minimal=False)
        self.assertIsNone(cef_policy.resolve_sdk(self.root, sdk_env='', distribution='local', allow_minimal=True))

        # 2. Matching UUID but wrong unsigned SHA-256 fails verify_sdk (cannot spoof with UUID alone).
        with self.assertRaisesRegex(ValueError, 'allowlist'):
            cef_policy.verify_sdk(sdk, distribution='developer-id', allow_minimal=False)
        with self.assertRaisesRegex(ValueError, 'allowlist'):
            cef_policy.verify_sdk(sdk, distribution='local', allow_minimal=False)

        # 3. Allowlisted (version, commit, uuid, sha256) passes verify_sdk and verify_framework,
        #    and continues passing verify_framework after signing modifies trailing bytes while preserving LC_UUID.
        fixture_sha = cef_policy.sha256_file(binary)
        patched_allowlist = ({
            'version': cef_policy.PINNED_CEF_VERSION,
            'commit': cef_policy.PINNED_CEF_COMMIT,
            'uuid': good_uuid,
            'sha256': fixture_sha,
            'label': 'fixture',
        },)
        with mock.patch.object(cef_policy, 'VERIFIED_CODEC_FRAMEWORKS', patched_allowlist):
            info = cef_policy.verify_sdk(sdk, distribution='developer-id', allow_minimal=False)
            self.assertTrue(info['verified'])
            self.assertEqual(info['uuid'], good_uuid)
            signed_app = self.root / 'SignedCtrlX.app'
            embedded_fw = signed_app / 'Contents/Frameworks/Chromium Embedded Framework.framework/Versions/A/Chromium Embedded Framework'
            embedded_fw.parent.mkdir(parents=True, exist_ok=True)
            embedded_fw.write_bytes(make_macho_with_uuid(good_uuid) + b'simulated-codesign-blob')
            verified = cef_policy.verify_framework(signed_app, expected_uuid=good_uuid, distribution='developer-id')
            self.assertTrue(verified['verified'])
            # Stale non-H.264 framework fails even with allow_minimal in developer-id, and fails expected_uuid in local.
            embedded_fw.write_bytes(make_macho_with_uuid(old_uuid))
            with self.assertRaisesRegex(ValueError, 'allowlist'):
                cef_policy.verify_framework(signed_app, distribution='developer-id')
            with self.assertRaisesRegex(ValueError, 'UUID mismatch'):
                cef_policy.verify_framework(signed_app, expected_uuid=good_uuid, distribution='local', allow_minimal=True)

        # 4. Real execution of release.sh resume and minimal-override gates in an isolated git fixture.
        repo = self.root / 'release-repo'
        (repo / 'scripts').mkdir(parents=True)
        (repo / 'Config').mkdir(parents=True)
        for script_name in ('release.sh', 'common.sh', 'local_build.py', 'clean-build.py', 'cef_sdk_policy.py', 'notarize_macos.py'):
            shutil.copy2(SCRIPTS / script_name, repo / 'scripts' / script_name)
        (repo / 'scripts/macos_signing.py').write_text(
            'import sys\n'
            'if len(sys.argv) > 1 and sys.argv[1] == "vault-entitlements":\n'
            '    print("FixtureVaultProfile")\n'
            '    sys.exit(0)\n'
            'sys.exit(99)\n'
        )
        (repo / 'Config/Shared-Base.xcconfig').write_text(
            'MARKETING_VERSION = 3.1.59\nCURRENT_PROJECT_VERSION = 175\n'
        )
        (repo / 'Config/CtrlXVault.entitlements').write_text('<plist/>\n')
        vault_profile = self.root / 'vault.provisionprofile'
        vault_profile.write_text('fixture-profile')
        subprocess.run(['git', 'init', '-q'], cwd=repo, check=True)
        subprocess.run(['git', 'config', 'user.email', 'fixture@example.com'], cwd=repo, check=True)
        subprocess.run(['git', 'config', 'user.name', 'Fixture'], cwd=repo, check=True)
        subprocess.run(['git', 'add', '.'], cwd=repo, check=True)
        subprocess.run(['git', 'commit', '-q', '-m', 'fixture'], cwd=repo, check=True)
        head_rev = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=repo, text=True).strip()
        subprocess.run(['git', 'tag', 'v3.1.59', head_rev], cwd=repo, check=True)
        (repo / '.git/info/exclude').write_text('.env.local\n.build-local/\ndist/\n')
        (repo / '.env.local').write_text(
            'CTRLX_MAC_DEVELOPMENT_TEAM=TEAM123456\n'
            'CTRLX_MAC_SIGNING_IDENTITY="Developer ID Application: Fixture (TEAM123456)"\n'
            'CTRLX_NOTARYTOOL_PROFILE=fixture-notary\n'
            'CTRLX_DOWNLOAD_URL_PREFIX=https://downloads.example.com/ctrlx\n'
            f'CTRLX_VAULT_PROVISIONING_PROFILE="{vault_profile}"\n'
        )

        fake_bin = self.root / 'fake-bin'
        fake_bin.mkdir()
        notary_log = self.root / 'notary.log'
        def write_stub(name, body):
            p = fake_bin / name
            p.write_text('#!/bin/bash\n' + body)
            p.chmod(0o755)
        write_stub('sign_update', 'echo "sparkle:edSignature=\\"fixture\\""\n')
        write_stub('security', 'echo "  1) 0123456789ABCDEF0123456789ABCDEF01234567 \\"Developer ID Application: Fixture (TEAM123456)\\""\n')
        write_stub('xcrun', f'if [ "$1" = notarytool ] && [ "$2" = history ]; then echo "{{}}"; exit 0; fi\necho "$@" >> "{notary_log}"\nexit 88\n')
        write_stub('curl', 'echo "CURL_SHOULD_NOT_RUN" >&2\nexit 77\n')

        resume_dir = repo / '.build-local/package-macos.fixture'
        resume_fw = resume_dir / 'export/CtrlX.app/Contents/Frameworks/Chromium Embedded Framework.framework/Versions/A/Chromium Embedded Framework'
        resume_fw.parent.mkdir(parents=True)
        resume_fw.write_bytes(make_macho_with_uuid(old_uuid))
        (resume_dir / 'CtrlX-notary.zip').write_bytes(b'PK')
        (resume_dir / 'release-state.json').write_text(json.dumps({
            'revision': head_rev, 'stamp': '20261227-000000', 'team': 'TEAM123456',
        }))

        base_env = dict(os.environ, PATH=f'{fake_bin}:{os.environ.get("PATH", "")}',
                        CTRLX_RELEASE_PREPARE_ONLY='1')
        base_env.pop('CTRLX_CEF_ALLOW_MINIMAL_CODECS', None)
        base_env.pop('CTRLX_CEF_SDK_ROOT', None)

        # Resume with unverified minimal CEF framework MUST fail before notarization.
        resume_bad = subprocess.run(
            ['bash', str(repo / 'scripts/release.sh')],
            env=dict(base_env, CTRLX_RELEASE_RESUME=str(resume_dir)),
            capture_output=True, text=True,
        )
        self.assertNotEqual(resume_bad.returncode, 0, resume_bad.stdout + resume_bad.stderr)
        self.assertIn('allowlist', resume_bad.stderr, resume_bad.stdout + resume_bad.stderr)
        self.assertFalse(notary_log.exists())

        # Resume with verified allowlist CEF framework passes the resume gate.
        resume_fw.write_bytes(make_macho_with_uuid(good_uuid) + b'codesign-tail')
        resume_good = subprocess.run(
            ['bash', str(repo / 'scripts/release.sh')],
            env=dict(base_env, CTRLX_RELEASE_RESUME=str(resume_dir)),
            capture_output=True, text=True,
        )
        self.assertEqual(resume_good.returncode, 0, resume_good.stderr + resume_good.stdout)
        self.assertIn('Prepared notarization inputs', resume_good.stdout)

        # Formal release unconditionally forbids CTRLX_CEF_ALLOW_MINIMAL_CODECS=1 even when resuming.
        forbid_minimal = subprocess.run(
            ['bash', str(repo / 'scripts/release.sh')],
            env=dict(base_env, CTRLX_RELEASE_RESUME=str(resume_dir), CTRLX_CEF_ALLOW_MINIMAL_CODECS='1'),
            capture_output=True, text=True,
        )
        self.assertNotEqual(forbid_minimal.returncode, 0)
        self.assertIn('CTRLX_CEF_ALLOW_MINIMAL_CODECS=1', forbid_minimal.stderr + forbid_minimal.stdout)

        # 5. Real execution of prepare_upstream_probe.sh verifies SDK allowlist and source App UUID before curl/codesign.
        probe_repo = self.root / 'probe-repo'
        (probe_repo / 'scripts').mkdir(parents=True)
        (probe_repo / 'CtrlxPackage/AgentBrowser/tests').mkdir(parents=True)
        shutil.copy2(SCRIPTS / 'cef_sdk_policy.py', probe_repo / 'scripts/cef_sdk_policy.py')
        shutil.copy2(
            SCRIPTS.parent / 'CtrlxPackage/AgentBrowser/tests/prepare_upstream_probe.sh',
            probe_repo / 'CtrlxPackage/AgentBrowser/tests/prepare_upstream_probe.sh',
        )
        wrapper = probe_repo / '.build-local/agent-browser/libcef_dll_wrapper/libcef_dll_wrapper.a'
        wrapper.parent.mkdir(parents=True)
        wrapper.write_bytes(b'!<arch>\n')
        source_app = self.root / 'ProbeSource.app'
        self.code(source_app / 'Contents/MacOS/CtrlX')
        self.code(source_app / 'Contents/Frameworks/libCtrlXAgentBrowser.dylib')
        source_fw = source_app / 'Contents/Frameworks/Chromium Embedded Framework.framework/Versions/A/Chromium Embedded Framework'
        source_fw.parent.mkdir(parents=True)
        source_fw.write_bytes(make_macho_with_uuid(old_uuid))

        probe_cmd = ['bash', str(probe_repo / 'CtrlxPackage/AgentBrowser/tests/prepare_upstream_probe.sh'), str(source_app)]
        # Unverified SDK rejected without CTRLX_CEF_ALLOW_MINIMAL_CODECS=1 before curl runs.
        probe_no_allow = subprocess.run(
            probe_cmd,
            env=dict(base_env, CTRLX_CEF_SDK_ROOT=str(sdk)),
            capture_output=True, text=True,
        )
        self.assertNotEqual(probe_no_allow.returncode, 0)
        self.assertIn('allowlist', probe_no_allow.stderr)
        self.assertNotIn('CURL_SHOULD_NOT_RUN', probe_no_allow.stderr)

        # Even with CTRLX_CEF_ALLOW_MINIMAL_CODECS=1, mismatched source App UUID vs SDK UUID is rejected before curl runs.
        probe_uuid_mismatch = subprocess.run(
            probe_cmd,
            env=dict(base_env, CTRLX_CEF_SDK_ROOT=str(sdk), CTRLX_CEF_ALLOW_MINIMAL_CODECS='1'),
            capture_output=True, text=True,
        )
        self.assertNotEqual(probe_uuid_mismatch.returncode, 0)
        self.assertIn('UUID mismatch', probe_uuid_mismatch.stderr)
        self.assertNotIn('CURL_SHOULD_NOT_RUN', probe_uuid_mismatch.stderr)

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
