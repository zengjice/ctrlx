#!/usr/bin/env python3
"""Record preparation archives and export a local Store IPA. Never upload or install."""
import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import zipfile

import ios_profiles
from local_build import app_info, validate_path, worktree_lock


ROOT = Path(__file__).resolve().parent.parent
BUNDLES = {'app': '', 'extension': 'PlugIns/CtrlxNotificationExtension.appex',
           'share': 'PlugIns/CtrlxShareExtension.appex'}
ENTITLEMENTS = {'app': ('CTRLX_IOS_APP_ENTITLEMENTS', 'Config/Ctrlx.entitlements'),
                'extension': ('CTRLX_IOS_NOTIFICATION_EXTENSION_ENTITLEMENTS', 'CtrlxNotificationExtension/CtrlxNotificationExtension.entitlements'),
                'share': ('CTRLX_IOS_SHARE_EXTENSION_ENTITLEMENTS', 'CtrlxShareExtension/CtrlxShareExtension.entitlements')}


def digest_files(root, files):
    digest = hashlib.sha256()
    for path in sorted(files):
        digest.update(str(path.relative_to(root)).encode() + b'\0')
        digest.update(hashlib.sha256(path.read_bytes()).digest())
    return digest.hexdigest()


def source_fingerprint(root):
    folders = ['Ctrlx', 'CtrlxNotificationExtension', 'CtrlxShareExtension']
    folders += ['CtrlxPackage/Sources/' + name for name in (
        'CtrlxCore', 'CtrlxCommon', 'CtrlxFeature', 'CtrlxEncryption', 'CtrlxNetworking', 'CtrlxEmoji', 'CtrlxShare')]
    folders += ['Ctrlx.xcworkspace/xcshareddata', 'Ctrlx.xcodeproj/xcshareddata', 'Config']
    files = {p for folder in folders for p in (root / folder).rglob('*') if p.is_file() and p.name != '.DS_Store'}
    files.update(root / name for name in ('CtrlxPackage/Package.swift', 'CtrlxPackage/Package.resolved',
                 'Ctrlx.xcodeproj/project.pbxproj', 'Ctrlx.xcworkspace/contents.xcworkspacedata',
                 'scripts/check-app-privacy.py', 'scripts/prepare-app-store-ios.sh', 'scripts/ios_store.py',
                 'scripts/ios_signing.py', 'scripts/ios_profiles.py', 'scripts/export-options-ios.plist') if (root / name).is_file())
    return digest_files(root, files)


def privacy_check(app, root, prepare=False):
    spec = importlib.util.spec_from_file_location('app_privacy', root / 'scripts/check-app-privacy.py')
    privacy = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(privacy)
    if prepare:
        privacy.prepare_swift_crypto(app)
    privacy.verify(app, root)


def record_archive(root, archive, fingerprint):
    if source_fingerprint(root) != fingerprint:
        raise ValueError('iOS source or build configuration changed during archive; rebuild before exporting.')
    app = archive / 'Products/Applications/CtrlX.app'
    privacy_check(app, root, prepare=True)
    info = app_info(app, 'ios')
    revision = subprocess.check_output(['git', '-C', str(root), 'rev-parse', 'HEAD'], text=True).strip()
    if info.get('CtrlXSourceRevision') != revision:
        raise ValueError('Archived source revision does not match this checkout; rebuild it.')
    report = {
        'kind': 'unsigned-ios-store-preparation',
        'sourceRevision': revision,
        'sourceHasUncommittedChanges': bool(subprocess.check_output(['git', '-C', str(root), 'status', '--porcelain'])),
        'sourceFingerprint': fingerprint,
        'appSHA256': digest_files(app, (p for p in app.rglob('*') if p.is_file())),
        'bundleID': info['CFBundleIdentifier'], 'version': info['CFBundleShortVersionString'],
        'build': info['CFBundleVersion'], 'distributionReady': False,
        'remainingGates': ['AGPL/Apple distribution review', 'Store signing and export',
                           'App Store metadata and review environment', 'Physical device acceptance'],
    }
    (archive / 'CtrlX-store-preparation.json').write_text(json.dumps(report, indent=2) + '\n')
    return report


def load_archive(root, archive):
    validate_path(root, archive)
    report = json.loads((archive / 'CtrlX-store-preparation.json').read_text())
    if report.get('kind') != 'unsigned-ios-store-preparation' or report.get('sourceFingerprint') != source_fingerprint(root):
        raise ValueError('Archive has no matching current-source record; run prepare-app-store-ios.sh again.')
    app = archive / 'Products/Applications/CtrlX.app'
    if report.get('appSHA256') != digest_files(app, (p for p in app.rglob('*') if p.is_file())):
        raise ValueError('Archived App changed after resource verification; rebuild it.')
    info = app_info(app, 'ios')
    if any(report.get(key) != info.get(field) for key, field in (
            ('bundleID', 'CFBundleIdentifier'), ('version', 'CFBundleShortVersionString'),
            ('build', 'CFBundleVersion'), ('sourceRevision', 'CtrlXSourceRevision'))):
        raise ValueError('Archive identity differs from its preparation record.')
    properties = plistlib.loads((archive / 'Info.plist').read_bytes())['ApplicationProperties']
    if properties.get('ApplicationPath') != 'Applications/CtrlX.app' or properties.get('CFBundleIdentifier') != info['CFBundleIdentifier']:
        raise ValueError('Expected a CtrlX iOS application archive.')
    privacy_check(app, root)
    return app, report


def local_config(root):
    values = {}
    for line in (root / 'Config/Local.xcconfig').read_text().splitlines():
        line = line.split('//', 1)[0].strip()
        if '=' in line:
            key, value = line.split('=', 1)
            values[key.strip()] = value.strip()
    return values


def signing_inputs(root, app, team=None):
    config = local_config(root)
    team = team or config.get('CTRLX_IOS_DEVELOPMENT_TEAM')
    if not team:
        raise ValueError('Configure CTRLX_IOS_DEVELOPMENT_TEAM in ignored Config/Local.xcconfig.')
    bundles = {role: app_info(app / path, 'ios')['CFBundleIdentifier'] for role, path in BUNDLES.items()}
    requested = {role: plistlib.loads((root / config.get(key, default)).read_bytes())
                 for role, (key, default) in ENTITLEMENTS.items()}
    directories = [Path.home() / 'Library/Developer/Xcode/UserData/Provisioning Profiles',
                   Path.home() / 'Library/MobileDevice/Provisioning Profiles']
    identities = subprocess.check_output(['security', 'find-identity', '-v', '-p', 'codesigning'], text=True)
    selected, identity = ios_profiles.select_profiles(ios_profiles.installed_profiles(directories), identities,
                        team, bundles, requested, 'app-store-connect')
    return team, bundles, selected, identity


def export_options(root, team, bundles, selected, identity):
    options = plistlib.loads((root / 'scripts/export-options-ios.plist').read_bytes())
    if options.get('destination') != 'export' or options.get('method') != 'app-store-connect':
        raise ValueError('Store preparation only permits a local app-store-connect export.')
    options.update({'signingStyle': 'manual', 'teamID': team, 'signingCertificate': identity,
                    'manageAppVersionAndBuildNumber': False,
                    'provisioningProfiles': {bundles[role]: item[2]['UUID'] for role, item in selected.items()}})
    return options


def verify_signed(app, bundles, selected):
    for role, path in BUNDLES.items():
        bundle = app / path
        if app_info(bundle, 'ios')['CFBundleIdentifier'] != bundles[role]:
            raise ValueError('Export changed bundle identity: ' + role)
        subprocess.run(['codesign', '--verify', '--strict', str(bundle)], check=True)
        data = subprocess.check_output(['codesign', '-d', '--entitlements', ':-', str(bundle)], stderr=subprocess.PIPE)
        if plistlib.loads(data) != selected[role][3]:
            raise ValueError('Exported entitlements differ from reviewed Store claims: ' + role)
        profile = plistlib.loads(subprocess.check_output(['security', 'cms', '-D', '-i', str(bundle / 'embedded.mobileprovision')]))
        if profile.get('UUID') != selected[role][2]['UUID']:
            raise ValueError('Exported provisioning profile differs from selected Store profile: ' + role)
    subprocess.run(['codesign', '--verify', '--deep', '--strict', str(app)], check=True)


def export_archive(root, archive, output, team=None, preflight=False):
    app, report = load_archive(root, archive)
    team, bundles, selected, identity = signing_inputs(root, app, team)
    options = export_options(root, team, bundles, selected, identity)
    if preflight:
        return {'readyForLocalExport': True, 'bundles': bundles, 'distributionReady': False}
    validate_path(root, output)
    if not output.is_relative_to(root / '.build-local'):
        raise ValueError('Keep Store exports and provisioning material under this worktree .build-local directory.')
    if any(parent.exists() and parent.samefile(archive) for parent in (output, *output.parents)):
        raise ValueError('Store export directory must be outside its source archive.')
    output.mkdir(parents=True, exist_ok=False)
    staged = output / 'CtrlX.xcarchive'
    shutil.copytree(archive, staged, symlinks=True)
    staged_app = staged / 'Products/Applications/CtrlX.app'
    for dylib in staged_app.rglob('*.dylib'):
        subprocess.run(['codesign', '--force', '--sign', identity, '--timestamp=none', str(dylib)], check=True)
    for bundle in sorted(staged_app.rglob('*.framework'), key=lambda p: len(p.parts), reverse=True):
        subprocess.run(['codesign', '--force', '--sign', identity, '--timestamp=none', str(bundle)], check=True)
    for role in ('extension', 'share', 'app'):
        bundle = staged_app / BUNDLES[role]
        shutil.copy2(selected[role][1], bundle / 'embedded.mobileprovision')
        claims = output / (role + '-entitlements.plist')
        claims.write_bytes(plistlib.dumps(selected[role][3]))
        subprocess.run(['codesign', '--force', '--sign', identity, '--entitlements', str(claims),
                        '--timestamp=none', str(bundle)], check=True)
    verify_signed(staged_app, bundles, selected)
    archive_info = plistlib.loads((staged / 'Info.plist').read_bytes())
    archive_info['ApplicationProperties'].update({'SigningIdentity': identity, 'Team': team})
    (staged / 'Info.plist').write_bytes(plistlib.dumps(archive_info))
    plist = output / 'ExportOptions.plist'
    plist.write_bytes(plistlib.dumps(options))
    subprocess.run(['xcodebuild', '-exportArchive', '-archivePath', str(staged),
                    '-exportPath', str(output / 'package'), '-exportOptionsPlist', str(plist)], check=True)
    ipas = list((output / 'package').glob('*.ipa'))
    if len(ipas) != 1:
        raise ValueError('Expected exactly one exported Store IPA.')
    with tempfile.TemporaryDirectory(prefix='verify-', dir=output) as directory:
        with zipfile.ZipFile(ipas[0]) as package:
            package.extractall(directory)
        exported = Path(directory) / 'Payload/CtrlX.app'
        verify_signed(exported, bundles, selected)
        privacy_check(exported, root)
        info = app_info(exported, 'ios')
        if any(report[key] != info[field] for key, field in (
                ('version', 'CFBundleShortVersionString'), ('build', 'CFBundleVersion'))):
            raise ValueError('Export changed the version or build number.')
    result = {'kind': 'local-ios-store-export', 'sourceRevision': report['sourceRevision'],
              'sourceFingerprint': report['sourceFingerprint'], 'sourceHasUncommittedChanges': report['sourceHasUncommittedChanges'],
              'ipa': str(ipas[0]), 'sha256': hashlib.sha256(ipas[0].read_bytes()).hexdigest(),
              'distributionReady': False, 'uploaded': False,
              'remainingGates': ['License review', 'App Review classification and regional declarations',
                                 'Store metadata and review access', 'Physical device acceptance']}
    (output / 'store-export.json').write_text(json.dumps(result, indent=2) + '\n')
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    commands.add_parser('fingerprint')
    record = commands.add_parser('record')
    record.add_argument('--archive', type=Path, required=True)
    record.add_argument('--source-fingerprint', required=True)
    export = commands.add_parser('export')
    export.add_argument('--archive', type=Path, required=True)
    export.add_argument('--output', type=Path)
    export.add_argument('--team')
    export.add_argument('--preflight-only', action='store_true')
    args = parser.parse_args()
    try:
        if args.command == 'fingerprint':
            print(source_fingerprint(ROOT))
            return
        if args.command == 'record':
            record_archive(ROOT, args.archive.absolute(), args.source_fingerprint)
            return
        if not args.preflight_only and args.output is None:
            parser.error('export requires --output or --preflight-only')
        with worktree_lock(ROOT):
            result = export_archive(ROOT, args.archive.absolute(), args.output.absolute() if args.output else None,
                                    args.team, args.preflight_only)
        print(json.dumps(result, indent=2))
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        parser.exit(1, 'Store preparation failed: ' + str(error) + '\n')


if __name__ == '__main__':
    main()
