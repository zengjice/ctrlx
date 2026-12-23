"""Developer ID signing and verification for CtrlX and its embedded native code."""
import argparse
import base64
import datetime
import fnmatch
import hashlib
import os
from pathlib import Path
import plistlib
import re
import subprocess


ROOT = Path(__file__).resolve().parent.parent
MACHO = {b'\xfe\xed\xfa\xce', b'\xce\xfa\xed\xfe', b'\xfe\xed\xfa\xcf',
         b'\xcf\xfa\xed\xfe', b'\xca\xfe\xba\xbe', b'\xbe\xba\xfe\xca',
         b'\xca\xfe\xba\xbf', b'\xbf\xba\xfe\xca'}
JIT_HELPERS = {'CtrlX Agent Browser Helper (Renderer).app', 'CtrlX Agent Browser Helper (GPU).app'}
VAULT_BUNDLE = 'CtrlXVault.app'
VAULT_BUNDLE_ID = 'com.gravtice.ctrlx.vault'
ENGINE_SHA256 = '2e61287259053ea964d39e77002c6a34af0e589e55ccff25e659efae7e892e0d'
ENGINE_IDENTIFIER = 'com.ctrlx.agent-browser-engine.' + ENGINE_SHA256


def is_engine(path):
    return path.name == 'agent-browser' and path.parent.name == 'AgentBrowserEngine'


def is_vault_bundle(path):
    return path.name == VAULT_BUNDLE and path.parent.name == 'Helpers'


def run(*args):
    result = subprocess.run(list(map(str, args)), capture_output=True)
    if result.returncode:
        raise RuntimeError(result.stderr.decode(errors='replace').strip() or f'{args[0]} failed ({result.returncode})')
    return result


def is_macho(path):
    with path.open('rb') as stream:
        return stream.read(4) in MACHO


def read_provisioning_profile(path):
    raw = Path(path).read_bytes()
    if raw.lstrip().startswith(b'<?xml') or raw.startswith(b'bplist00'):
        return plistlib.loads(raw)
    # Extract CMS-signed plist via Apple security tool (or XML slice fallback in offline tests).
    try:
        decoded = run('/usr/bin/security', 'cms', '-D', '-i', path).stdout
        return plistlib.loads(decoded)
    except Exception:
        start = raw.find(b'<?xml')
        end = raw.rfind(b'</plist>')
        if start != -1 and end != -1:
            return plistlib.loads(raw[start:end + len(b'</plist>')])
        raise


def decode_pem_certificates(pem_text):
    """Extract DER certificate byte payloads from PEM text."""
    certs = []
    for match in re.finditer(
        r'-----BEGIN CERTIFICATE-----\s*(.*?)\s*-----END CERTIFICATE-----',
        pem_text,
        re.DOTALL,
    ):
        body = re.sub(r'\s+', '', match.group(1))
        if body:
            certs.append(base64.b64decode(body))
    return certs


def resolve_signing_certificates(identity):
    """Resolve DER certificate(s) for a codesign identity from the login/system keychains."""
    if not identity or identity == '-':
        return []
    # Support either SHA-1 hex thumbprints or common-name prefixes.
    is_sha1 = bool(re.fullmatch(r'[0-9A-Fa-f]{40}', identity.strip()))
    args = ['/usr/bin/security', 'find-certificate', '-a', '-p']
    if not is_sha1:
        args += ['-c', identity]
    result = subprocess.run(args, capture_output=True)
    if result.returncode != 0:
        return []
    ders = decode_pem_certificates(result.stdout.decode(errors='replace'))
    if is_sha1:
        target = identity.strip().lower()
        ders = [d for d in ders if hashlib.sha1(d).hexdigest().lower() == target]
    return ders


def resolve_vault_entitlements(
    profile,
    requested,
    bundle_id=VAULT_BUNDLE_ID,
    team=None,
    now=None,
    signing_cert_der=None,
):
    """Resolve CtrlXVault.entitlements against a macOS provisioning profile.

    Validates profile expiration, DeveloperCertificates (and optional signing
    certificate match), team/app-ID bindings, and expands `$(AppIdentifierPrefix)` /
    `$(TeamIdentifierPrefix)` to concrete values without copying wildcard claims.
    """
    expiration = profile.get('ExpirationDate')
    if not isinstance(expiration, datetime.datetime):
        raise ValueError('CtrlXVault provisioning profile is missing ExpirationDate.')
    now_utc = now or datetime.datetime.now(datetime.timezone.utc)
    if now_utc.tzinfo is None:
        now_utc = now_utc.replace(tzinfo=datetime.timezone.utc)
    exp_utc = (
        expiration.replace(tzinfo=datetime.timezone.utc)
        if expiration.tzinfo is None
        else expiration.astimezone(datetime.timezone.utc)
    )
    if exp_utc <= now_utc:
        raise ValueError(f'CtrlXVault provisioning profile expired on {exp_utc.isoformat()}.')

    raw_certs = profile.get('DeveloperCertificates') or []
    profile_certs = [bytes(c) for c in raw_certs if isinstance(c, (bytes, bytearray)) and len(c) > 0]
    if not profile_certs:
        raise ValueError('CtrlXVault provisioning profile contains no DeveloperCertificates.')
    if signing_cert_der is not None:
        allowed_digests = {hashlib.sha256(cert).hexdigest() for cert in profile_certs}
        candidates = (
            list(signing_cert_der)
            if isinstance(signing_cert_der, (list, tuple, set))
            else [signing_cert_der]
        )
        candidate_digests = {hashlib.sha256(bytes(cert)).hexdigest() for cert in candidates if cert}
        if not (allowed_digests & candidate_digests):
            raise ValueError('CtrlXVault provisioning profile does not authorize the selected signing certificate.')

    profile_teams = profile.get('TeamIdentifier') or []
    if team and profile_teams != [team]:
        raise ValueError('CtrlXVault provisioning profile belongs to another team.')
    resolved_team = team or (profile_teams[0] if profile_teams else '')
    if not resolved_team:
        raise ValueError('CtrlXVault provisioning profile is missing TeamIdentifier.')
    prefixes = profile.get('ApplicationIdentifierPrefix') or []
    if not prefixes:
        raise ValueError('CtrlXVault provisioning profile is missing ApplicationIdentifierPrefix.')
    prefix = prefixes[0] + '.'
    granted = profile.get('Entitlements') or {}

    granted_app_id = granted.get('com.apple.application-identifier') or granted.get('application-identifier')
    expected_app_id = prefix + bundle_id
    if granted_app_id != expected_app_id:
        raise ValueError(
            f'CtrlXVault provisioning profile app identifier ({granted_app_id}) does not match {expected_app_id}.'
        )

    def expand(value):
        if isinstance(value, str):
            value = value.replace('$(AppIdentifierPrefix)', prefix)
            value = value.replace('$(TeamIdentifierPrefix)', resolved_team + '.')
            if '$(' in value or '*' in value:
                raise ValueError('CtrlXVault entitlement must be concrete: ' + value)
        elif isinstance(value, list):
            value = [expand(item) for item in value]
        return value

    def authorized(claim, allowance):
        if isinstance(claim, list):
            return isinstance(allowance, list) and all(
                any(authorized(item, candidate) for candidate in allowance) for item in claim
            )
        if isinstance(claim, str) and isinstance(allowance, str):
            return fnmatch.fnmatchcase(claim, allowance)
        return claim == allowance

    result = {key: expand(value) for key, value in requested.items()}
    # Hardened Runtime security invariants: never allow debugging or dyld injection.
    for forbidden in (
        'com.apple.security.get-task-allow',
        'get-task-allow',
        'com.apple.security.cs.allow-dyld-environment-variables',
        'com.apple.security.cs.disable-library-validation',
    ):
        if result.get(forbidden):
            raise ValueError('Forbidden entitlement on CtrlXVault: ' + forbidden)

    for key, value in result.items():
        if key == 'com.apple.security.network.client':
            continue
        allowance = granted.get(key)
        if key == 'com.apple.application-identifier' and allowance is None:
            allowance = granted.get('application-identifier')
        if allowance is None or not authorized(value, allowance):
            raise ValueError('CtrlXVault provisioning profile does not authorize entitlement: ' + key)
    return result


def bundle_executable(bundle):
    framework = bundle.suffix == '.framework'
    info = bundle / ('Resources/Info.plist' if framework else 'Contents/Info.plist')
    if not info.is_file():
        return None
    name = plistlib.loads(info.read_bytes()).get('CFBundleExecutable')
    if not name or Path(name).name != name:
        return None
    executable = bundle / name if framework else bundle / 'Contents/MacOS' / name
    return executable.resolve() if executable.is_file() and is_macho(executable) else None


def signing_plan(root, team=None, identity=None, signing_cert_der=None, require_vault_profile=False):
    if root.is_symlink() or not root.is_dir():
        raise ValueError('Expected a real staged code directory.')
    files, bundles = [], {}
    for directory, names, filenames in os.walk(root, followlinks=False):
        path = Path(directory)
        if path.suffix in {'.app', '.framework', '.xpc', '.bundle'}:
            executable = bundle_executable(path)
            if executable:
                executable.relative_to(root.resolve())
                bundles[path] = executable
        for name in sorted(filenames):
            file = path / name
            if not file.is_symlink() and is_macho(file):
                files.append(file)
    primary = set(bundles.values())
    plan = [(file, 'executable' in run('/usr/bin/file', '-b', file).stdout.decode(), {})
            for file in sorted(files) if file.resolve() not in primary]
    resolved_signing_certs = signing_cert_der
    found_vault_bundle = False
    for bundle in sorted(bundles, key=lambda p: (-len(p.parts), str(p))):
        entitlements = {}
        if bundle == root and bundle.suffix == '.app':
            entitlements = plistlib.loads((ROOT / 'Config/CtrlxServer.entitlements').read_bytes())
        elif bundle.name in JIT_HELPERS:
            entitlements = {'com.apple.security.cs.allow-jit': True}
        elif is_vault_bundle(bundle):
            found_vault_bundle = True
            profile_file = bundle / 'Contents/embedded.provisionprofile'
            if profile_file.is_file():
                profile = read_provisioning_profile(profile_file)
                requested = plistlib.loads((ROOT / 'Config/CtrlXVault.entitlements').read_bytes())
                if resolved_signing_certs is None and identity and identity != '-':
                    resolved_signing_certs = resolve_signing_certificates(identity)
                    if not resolved_signing_certs:
                        raise ValueError(
                            f'Could not resolve signing certificate in Keychain for identity: {identity}'
                        )
                entitlements = resolve_vault_entitlements(
                    profile,
                    requested,
                    bundle_id=VAULT_BUNDLE_ID,
                    team=team,
                    signing_cert_der=resolved_signing_certs,
                )
                if require_vault_profile and not entitlements.get('keychain-access-groups'):
                    raise ValueError(
                        'Formal Developer ID release requires CtrlXVault keychain-access-groups entitlements.'
                    )
            elif require_vault_profile:
                raise ValueError(
                    'Formal Developer ID release requires CtrlXVault.app/Contents/embedded.provisionprofile.'
                )
            else:
                entitlements = {}
        plan.append((bundle, bundle.suffix != '.framework', entitlements))
    if require_vault_profile and not found_vault_bundle:
        raise ValueError('Formal Developer ID release requires embedded CtrlXVault.app helper.')
    if not plan:
        raise ValueError('No native code found to sign or verify.')
    return plan


def verify_component(path, executable, entitlements, team):
    run('/usr/bin/codesign', '--verify', '--strict', path)
    details = run('/usr/bin/codesign', '--display', '--verbose=4', path).stderr.decode()
    for required in ['Authority=Developer ID Application:', 'TeamIdentifier=' + team, 'Timestamp=']:
        if not any(line.startswith(required) for line in details.splitlines()):
            raise ValueError(f'{path}: missing {required}')
    if executable and not re.search(r'flags=.*\(.*\bruntime\b.*\)', details):
        raise ValueError(f'{path}: Hardened Runtime is missing.')
    if is_engine(path) and 'Identifier=' + ENGINE_IDENTIFIER not in details.splitlines():
        raise ValueError(f'{path}: pinned engine signing identifier is missing.')
    if is_vault_bundle(path) and 'Identifier=' + VAULT_BUNDLE_ID not in details.splitlines():
        raise ValueError(f'{path}: pinned CtrlXVault identifier is missing.')
    raw = run('/usr/bin/codesign', '--display', '--entitlements', ':-', path).stdout
    actual = plistlib.loads(raw) if raw.strip() else {}
    if actual != entitlements:
        raise ValueError(f'{path}: unexpected release entitlements: {sorted(actual)}')


def process(root, team, identity=None, require_vault_profile=False):
    import tempfile
    plan = signing_plan(
        root,
        team=team,
        identity=identity,
        require_vault_profile=require_vault_profile,
    )
    with tempfile.TemporaryDirectory(prefix='ctrlx-entitlements-') as directory:
        for index, (path, executable, entitlements) in enumerate(plan):
            if identity:
                command = ['/usr/bin/codesign', '--force', '--sign', identity, '--timestamp']
                if is_engine(path):
                    # Only attest verified upstream bytes or our intact prior signature.
                    if hashlib.sha256(path.read_bytes()).hexdigest() != ENGINE_SHA256:
                        verify_component(path, True, {}, team)
                    command += ['--identifier', ENGINE_IDENTIFIER]
                if executable:
                    command += ['--options', 'runtime']
                # An explicit empty dictionary also removes old debug entitlements.
                file = Path(directory) / f'{index}.plist'
                file.write_bytes(plistlib.dumps(entitlements))
                run(*command, '--entitlements', file, path)
            verify_component(path, executable, entitlements, team)
    if root.suffix == '.app':
        run('/usr/bin/codesign', '--verify', '--deep', '--strict', root)
    print(f'Verified {len(plan)} Developer ID components for team {team}.', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest='operation', required=True)

    for op in ('sign', 'verify'):
        sub = subparsers.add_parser(op)
        sub.add_argument('root', type=Path)
        sub.add_argument('--team', required=True)
        sub.add_argument('--identity')
        sub.add_argument('--require-vault-profile', action='store_true')

    ve = subparsers.add_parser('vault-entitlements')
    ve.add_argument('--profile', type=Path, required=True)
    ve.add_argument('--requested', type=Path, required=True)
    ve.add_argument('--bundle-id', default=VAULT_BUNDLE_ID)
    ve.add_argument('--team', default='')
    ve.add_argument('--identity', default='')
    ve.add_argument('--output', type=Path)
    ve.add_argument('--print-profile-name', action='store_true')

    args = parser.parse_args()
    if args.operation == 'vault-entitlements':
        if not args.profile.is_file():
            raise ValueError(f'CtrlXVault provisioning profile does not exist: {args.profile}')
        profile = read_provisioning_profile(args.profile)
        requested = plistlib.loads(args.requested.read_bytes())
        signing_certs = None
        if args.identity and args.identity != '-':
            signing_certs = resolve_signing_certificates(args.identity)
            if not signing_certs:
                raise ValueError(f'Could not resolve signing certificate in Keychain for identity: {args.identity}')
        resolved = resolve_vault_entitlements(
            profile,
            requested,
            bundle_id=args.bundle_id,
            team=args.team or None,
            signing_cert_der=signing_certs,
        )
        if args.output:
            args.output.write_bytes(plistlib.dumps(resolved))
        if args.print_profile_name:
            name = (profile.get('Name') or '').strip()
            if not name:
                raise ValueError(f'CtrlXVault provisioning profile is missing Name: {args.profile}')
            print(name)
        return

    if args.operation == 'sign' and not args.identity:
        parser.error('sign requires --identity')
    process(
        args.root.absolute(),
        args.team,
        args.identity if args.operation == 'sign' else None,
        require_vault_profile=args.require_vault_profile,
    )


if __name__ == '__main__':
    main()
