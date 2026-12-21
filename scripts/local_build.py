"""Internal helpers shared by local build, packaging, installation and cleanup."""
import argparse
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import zipfile


LOCK_ENV = "CTRLX_BUILD_LOCK_FD"
RELEASE_LOCK_REASON = "CtrlX persistent release worktree"
IDENTITY_KEYS = ("CFBundleIdentifier", "CFBundleShortVersionString", "CFBundleVersion",
                 "CtrlXBuildStamp", "CtrlXSourceRevision")


def git_worktrees(root):
    """Read Git's registry without visiting other checkouts or parsing quoted paths."""
    data = subprocess.check_output(["git", "-C", root, "worktree", "list", "--porcelain", "-z"], text=True)
    entries = {}
    for record in data.rstrip("\0").split("\0\0"):
        fields = {}
        for field in record.split("\0"):
            key, _, value = field.partition(" ")
            fields[key] = value
        entries[Path(fields["worktree"])] = fields
    return entries


_STORAGE_POLICIES = {}


def _storage_device(volume, identity):
    if not volume.is_absolute() or volume.is_symlink() or not os.path.ismount(volume):
        raise ValueError(f"Build storage volume is not mounted: {volume}")
    info = plistlib.loads(subprocess.check_output(
        ["/usr/sbin/diskutil", "info", "-plist", str(volume)], timeout=10,
    ))
    if info.get("VolumeUUID") != identity:
        raise ValueError(f"Build storage volume identity changed: {volume}")
    return volume.stat().st_dev


def _storage_policy(root):
    marker = root / ".build-local/storage-migration.json"
    if not os.path.lexists(marker):
        return None
    if marker.is_symlink() or not marker.is_file() or (root / ".build-local").is_symlink():
        raise ValueError("Build storage registration must be a local regular file")
    with marker.open("rb") as stream:
        status = os.fstat(stream.fileno())
        if status.st_uid != os.getuid() or status.st_mode & 0o077:
            raise ValueError("Build storage registration must be private and owned by the current user")
        signature = (status.st_dev, status.st_ino, status.st_mtime_ns, status.st_size)
        cached = _STORAGE_POLICIES.get(root)
        if cached and cached[0] == signature:
            policy = cached[1]
            volume = Path(policy["volume"])
            if not os.path.ismount(volume) or volume.is_symlink():
                raise ValueError(f"Build storage volume is not mounted: {volume}")
            if volume.stat().st_dev == cached[2]:
                return policy
        policy = json.load(stream)
    if (policy.get("schema") != 1 or policy.get("worktree") != str(root)
            or not isinstance(policy.get("bridges"), list)):
        raise ValueError("Build storage registration belongs to another worktree or schema")
    volume = Path(policy["volume"])
    storage = Path(policy["storageRoot"])
    if (not storage.is_absolute() or ".." in storage.parts or volume not in storage.parents
            or any(parent.is_symlink() for parent in (storage, *storage.parents))):
        raise ValueError("Build storage root must be a real directory on the registered volume")
    policy["bridges"] = frozenset(policy["bridges"])
    device = _storage_device(volume, policy["volumeUUID"])
    _STORAGE_POLICIES[root] = (signature, policy, device)
    return policy


def storage_path(root, path):
    """Validate normal paths; resolve only explicitly registered migration bridges."""
    relative = path.relative_to(root)
    if not relative.parts or ".." in relative.parts:
        raise ValueError(f"Not a worktree-local target: {path}")
    for count in range(1, len(relative.parts) + 1):
        parent = root.joinpath(*relative.parts[:count])
        if not parent.is_symlink():
            continue
        policy = _storage_policy(root)
        if policy is None or str(parent.relative_to(root)) not in policy["bridges"]:
            raise ValueError(f"Refusing a symlink target: {parent}")
        target = Path(policy["storageRoot"]) / parent.relative_to("/")
        if os.readlink(parent) != str(target):
            raise ValueError(f"Build storage bridge changed: {parent}")
        resolved = target.joinpath(*relative.parts[count:])
        if any(item.is_symlink() for item in (resolved, *resolved.parents)):
            raise ValueError(f"Refusing a symlink inside build storage: {resolved}")
        return resolved
    return path


def validate_path(root, path):
    storage_path(root, path)


def is_storage_bridge(root, path):
    if not path.is_symlink():
        return False
    policy = _storage_policy(root)
    return (policy is not None and str(path.relative_to(root)) in policy["bridges"]
            and storage_path(root, path) != path)


def remove_build_path(root, path):
    target = storage_path(root, path)
    if target == path and path.is_dir():
        policy = _storage_policy(root)
        if policy:
            prefix = str(path.relative_to(root)) + "/"
            for relative in policy["bridges"]:
                bridge = root / relative
                if relative.startswith(prefix) and bridge.is_symlink():
                    external = storage_path(root, bridge)
                    if external.is_dir():
                        shutil.rmtree(external)
                    elif external.exists():
                        external.unlink()
    if target.is_dir():
        mode = target.stat().st_mode & 0o777
        shutil.rmtree(target)
        if path.is_symlink():
            target.mkdir(mode=mode)
    elif target.exists():
        target.unlink()


def inherited_lock(root):
    value = os.environ.get(LOCK_ENV)
    if value is None:
        return None
    path = root / ".build-local/operation.lock"
    validate_path(root, path)
    try:
        descriptor = int(value)
        opened, expected = os.fstat(descriptor), path.stat()
        if (opened.st_dev, opened.st_ino) != (expected.st_dev, expected.st_ino):
            raise ValueError("Inherited build lock belongs to another worktree.")
        fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return descriptor
    except OSError as error:
        raise ValueError("Invalid inherited build lock.") from error


@contextlib.contextmanager
def worktree_lock(root):
    borrowed = inherited_lock(root)
    if borrowed is not None:
        yield borrowed  # The outer operation owns the lock; never unlock it here.
        return
    path = root / ".build-local/operation.lock"
    validate_path(root, path)
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a+") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise ValueError(f"Another build, install or cleanup is running in {root}") from error
        yield lock.fileno()


def run_child(command, descriptor, defer_cleanup=False, **kwargs):
    environment = dict(os.environ, **{LOCK_ENV: str(descriptor)})
    if defer_cleanup:
        environment["CTRLX_DEFER_BUILD_CLEANUP"] = "1"
    return subprocess.run([str(arg) for arg in command], env=environment,
                          pass_fds=(descriptor,), check=True, **kwargs)


def app_path(root, platform, configuration):
    if platform not in ("macos", "ios") or configuration not in ("Release", "Debug"):
        raise ValueError("Unsupported App platform/configuration.")
    if platform == "macos" and configuration != "Release":
        raise ValueError("Local Mac packaging supports Release only.")
    folder = "macOS" if platform == "macos" else "iOS"
    product = "Release" if platform == "macos" else f"{configuration}-iphoneos"
    return root / f".build-local/DerivedData/{folder}/Build/Products/{product}/CtrlX.app"


def app_info(app, platform):
    with (app / ("Contents/Info.plist" if platform == "macos" else "Info.plist")).open("rb") as source:
        return plistlib.load(source)


def verify_app(app, platform, expected=None):
    if app.is_symlink() or not app.is_dir():
        raise ValueError(f"Expected a real App directory: {app}")
    info = app_info(app, platform)
    if (info.get("CFBundleExecutable") != "CtrlX"
            or info.get("DTPlatformName") != ("macosx" if platform == "macos" else "iphoneos")):
        raise ValueError(f"Not a CtrlX {platform} build: {app}")
    for key in IDENTITY_KEYS:
        if not isinstance(info.get(key), str) or not info[key]:
            raise ValueError(f"Missing build identity {key}: {app}")
        if expected is not None and info[key] != expected[key]:
            raise ValueError(f"App build identity mismatch ({key}): {app}")
    if platform == "ios":
        extension = app / "PlugIns/CtrlxNotificationExtension.appex"
        if not (app / "embedded.mobileprovision").is_file() or not (extension / "embedded.mobileprovision").is_file():
            raise ValueError("Missing signed app/notification extension profiles; build the device App first.")
        for extension in (app / "PlugIns").glob("*.appex"):
            if extension.is_symlink() or not (extension / "embedded.mobileprovision").is_file():
                raise ValueError(f"Missing signed extension profile: {extension.name}")
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)], check=True)
    return info


def app_record_path(root, platform, configuration):
    app = app_path(root, platform, configuration)
    record = Path(str(app) + ".build.json")
    validate_path(root, app)
    validate_path(root, record)
    return record


def invalidate_app(root, platform, configuration):
    app_record_path(root, platform, configuration).unlink(missing_ok=True)


def record_app(root, platform, configuration, stamp, revision):
    app = app_path(root, platform, configuration)
    record = app_record_path(root, platform, configuration)
    info = verify_app(app, platform)
    if info["CtrlXBuildStamp"] != stamp or info["CtrlXSourceRevision"] != revision:
        raise ValueError("Signed App does not match this build's stamp/revision.")
    data = {"schema": 1, "worktree": str(root), "platform": platform, "configuration": configuration,
            "identity": {key: info[key] for key in IDENTITY_KEYS}}
    with tempfile.TemporaryDirectory(prefix=".app-record.", dir=record.parent) as temporary:
        staged = Path(temporary) / record.name
        staged.write_text(json.dumps(data, indent=2) + "\n")
        os.replace(staged, record)


def built_app(root, platform, configuration):
    record = app_record_path(root, platform, configuration)
    if not record.is_file():
        raise ValueError("No completed App build record. Run again without --skip-build.")
    data = json.loads(record.read_text())
    expected = {"schema": 1, "worktree": str(root), "platform": platform, "configuration": configuration}
    if not isinstance(data, dict) or any(data.get(key) != value for key, value in expected.items()):
        raise ValueError("App build record has a different worktree/platform/configuration.")
    identity = data.get("identity", {})
    if not isinstance(identity, dict) or set(identity) != set(IDENTITY_KEYS):
        raise ValueError("Invalid App build identity record.")
    app = app_path(root, platform, configuration)
    return app, verify_app(app, platform, identity)


def publish_package(root, staged, artifact):
    """Validate before replacing; retain/restore the old package and all sidecars."""
    if (artifact.parent != root / "dist"
            or not re.fullmatch(r"CtrlX-\d+\.\d+\.\d+(?:-Debug)?(?:\.dmg|(?:-AdHoc)?\.ipa)", artifact.name)):
        raise ValueError("Expected a versioned CtrlX package in this worktree's dist directory.")
    if staged.name != artifact.name or staged == artifact:
        raise ValueError("Package must be staged separately with the final file name.")
    pairs = [(Path(str(staged) + suffix), Path(str(artifact) + suffix))
             for suffix in ("", ".sha256", ".manifest.json")]
    for source, target in pairs:
        validate_path(root, source)
        validate_path(root, target)
        if not source.is_file() or (target.exists() and not target.is_file()):
            raise ValueError(f"Expected regular package files: {source}, {target}")
    manifest = json.loads(pairs[2][0].read_text())
    digest = hashlib.sha256()
    with staged.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
    if (not isinstance(manifest, dict) or manifest.get("artifact") != artifact.name or manifest.get("sha256") != digest.hexdigest()
            or pairs[1][0].read_text().split()[:1] != [digest.hexdigest()]):
        raise ValueError("Staged package integrity metadata does not match.")
    if artifact.suffix == ".ipa":
        with zipfile.ZipFile(staged) as archive:
            if archive.testzip() is not None:
                raise ValueError("Staged IPA failed its CRC check.")
    storage_path(root, artifact.parent).mkdir(exist_ok=True)
    if any(storage_path(root, target) != target or storage_path(root, source) != source
           or source.stat().st_dev != target.parent.stat().st_dev for source, target in pairs):
        return publish_storage_package(root, pairs)
    backup = Path(tempfile.mkdtemp(prefix=".package-replace.", dir=artifact.parent))
    replaced = []
    keep_backup = False
    try:
        for _, target in pairs:
            if target.exists():
                os.link(target, backup / target.name)
        try:
            for source, target in pairs:
                os.replace(source, target)
                replaced.append(target)
        except BaseException:
            try:
                for target in reversed(replaced):
                    previous = backup / target.name
                    if previous.exists():
                        os.replace(previous, target)
                    else:
                        target.unlink()
            except OSError as error:
                keep_backup = True
                raise RuntimeError(f"Package rollback failed; old files retained at {backup}") from error
            raise
    finally:
        if not keep_backup:
            shutil.rmtree(backup)


def publish_storage_package(root, pairs):
    """Stage replacements beside their targets so publication also works across volumes."""
    prepared = []
    replaced = []
    keep_backups = False
    try:
        # Each transaction directory shares its destination filesystem, including mixed migrations.
        for source, target in pairs:
            source = storage_path(root, source)
            target = storage_path(root, target)
            backup = Path(tempfile.mkdtemp(prefix=".package-replace.", dir=target.parent))
            prepared.append((source, target, backup))
            candidate = backup / "next"
            shutil.copy2(source, candidate)
            def checksum(path):
                result = hashlib.sha256()
                with path.open("rb") as stream:
                    for block in iter(lambda: stream.read(1024 * 1024), b""):
                        result.update(block)
                return result.digest()
            if checksum(source) != checksum(candidate):
                raise ValueError("Staged package changed during cross-volume preparation")
            if target.exists():
                os.link(target, backup / "previous")
        try:
            for _, target, backup in prepared:
                os.replace(backup / "next", target)
                replaced.append((target, backup))
        except BaseException:
            try:
                for target, backup in reversed(replaced):
                    previous = backup / "previous"
                    if previous.exists():
                        os.replace(previous, target)
                    else:
                        target.unlink()
            except OSError as error:
                keep_backups = True
                retained = [str(backup) for _, _, backup in prepared]
                raise RuntimeError(f"Package rollback failed; old files retained at {retained}") from error
            raise
        for source, _, _ in prepared:
            source.unlink()
    finally:
        if not keep_backups:
            for _, _, backup in prepared:
                shutil.rmtree(backup)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_subparsers(dest="mode", required=True)
    modes.add_parser("lock-held")
    runner = modes.add_parser("run")
    runner.add_argument("--cleanup-ios-simulator", action="store_true",
                        help="After success, remove only standard iOS Simulator compilation caches; keep products and downloads")
    runner.add_argument("command", nargs=argparse.REMAINDER)
    for name in ("invalidate-app", "record-app"):
        command = modes.add_parser(name)
        command.add_argument("--platform", choices=("macos", "ios"), required=True)
        command.add_argument("--configuration", choices=("Release", "Debug"), default="Release")
        if name == "record-app":
            command.add_argument("--stamp", required=True)
            command.add_argument("--revision", required=True)
    publish = modes.add_parser("publish-package")
    publish.add_argument("--staged", type=Path, required=True)
    publish.add_argument("--artifact", type=Path, required=True)
    args = parser.parse_args()
    root = Path(__file__).resolve().parent.parent
    if args.mode == "lock-held":
        return 0 if inherited_lock(root) is not None else 1
    with worktree_lock(root) as descriptor:
        if args.mode == "run":
            command = args.command[1:] if args.command[:1] == ["--"] else args.command
            if not command:
                raise ValueError("Missing command after --")
            run_child(command, descriptor)
            if args.cleanup_ios_simulator:
                run_child([sys.executable, root / "scripts/clean-build.py", "ios-simulator", "--yes"], descriptor)
        elif args.mode == "invalidate-app":
            invalidate_app(root, args.platform, args.configuration)
        elif args.mode == "record-app":
            record_app(root, args.platform, args.configuration, args.stamp, args.revision)
        else:
            publish_package(root, args.staged.absolute(), args.artifact.absolute())
    return 0


if __name__ == "__main__":
    def interrupted(signum, frame):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, interrupted)
    try:
        sys.exit(main())
    except subprocess.CalledProcessError as error:
        sys.exit(error.returncode if error.returncode > 0 else 128 - error.returncode)
    except (OSError, ValueError, RuntimeError, zipfile.BadZipFile) as error:
        print(f"ERROR: {error}", file=sys.stderr)
        sys.exit(1)
    except KeyboardInterrupt:
        sys.exit(130)
