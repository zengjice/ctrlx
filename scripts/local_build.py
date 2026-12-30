"""Internal helpers shared by local build, packaging, installation and cleanup."""
import argparse
import contextlib
import ctypes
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
import threading
import time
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


class _ProcBsdInfo(ctypes.Structure):
    _fields_ = [
        ("pbi_flags", ctypes.c_uint32),
        ("pbi_status", ctypes.c_uint32),
        ("pbi_xstatus", ctypes.c_uint32),
        ("pbi_pid", ctypes.c_uint32),
        ("pbi_ppid", ctypes.c_uint32),
        ("pbi_uid", ctypes.c_uint32),
        ("pbi_gid", ctypes.c_uint32),
        ("pbi_ruid", ctypes.c_uint32),
        ("pbi_rgid", ctypes.c_uint32),
        ("pbi_svuid", ctypes.c_uint32),
        ("pbi_svgid", ctypes.c_uint32),
        ("rfu_1", ctypes.c_uint32),
        ("pbi_comm", ctypes.c_char * 16),
        ("pbi_name", ctypes.c_char * 32),
        ("pbi_nfiles", ctypes.c_uint32),
        ("pbi_pgid", ctypes.c_uint32),
        ("pbi_pjobc", ctypes.c_uint32),
        ("e_tdev", ctypes.c_uint32),
        ("e_tpgid", ctypes.c_uint32),
        ("pbi_nice", ctypes.c_int32),
        ("pbi_start_tvsec", ctypes.c_uint64),
        ("pbi_start_tvusec", ctypes.c_uint64),
    ]


_LIBPROC = None
_PROC_PIDTBSDINFO = 3
_SZOMB = 5


def _get_libproc():
    global _LIBPROC
    if _LIBPROC is None and sys.platform == "darwin":
        try:
            lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
            lib.proc_listchildpids.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_int]
            lib.proc_listchildpids.restype = ctypes.c_int
            lib.proc_pidinfo.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_uint64, ctypes.c_void_p, ctypes.c_int]
            lib.proc_pidinfo.restype = ctypes.c_int
            _LIBPROC = lib
        except OSError:
            _LIBPROC = False
    return _LIBPROC or None


_SHELL_COMMS = frozenset((b"sh", b"bash", b"zsh", b"dash", b"ksh"))


def _inspect_owned_proc(pid, uid):
    lib = _get_libproc()
    if lib is None or pid <= 1:
        return None
    info = _ProcBsdInfo()
    size = ctypes.sizeof(info)
    if lib.proc_pidinfo(pid, _PROC_PIDTBSDINFO, 0, ctypes.byref(info), size) != size:
        return None
    if info.pbi_uid != uid or info.pbi_start_tvsec == 0 or info.pbi_status == _SZOMB:
        return None
    comm = bytes(info.pbi_comm).split(b"\x00", 1)[0]
    return (int(info.pbi_ppid), (int(pid), int(info.pbi_start_tvsec), int(info.pbi_start_tvusec)), comm)


def _is_same_proc_alive(identity, uid):
    inspected = _inspect_owned_proc(identity[0], uid)
    return inspected is not None and inspected[1] == identity


def _list_child_pids(ppid):
    lib = _get_libproc()
    if lib is None:
        return []
    est = lib.proc_listchildpids(ppid, None, 0)
    capacity = max(est + 16, 64)
    buf = (ctypes.c_int32 * capacity)()
    count = lib.proc_listchildpids(ppid, buf, ctypes.sizeof(buf))
    if count <= 0:
        return []
    return [int(buf[i]) for i in range(min(count, capacity)) if int(buf[i]) > 1]


def _collect_descendants(tracked, root_identity, uid):
    if _get_libproc() is None:
        return
    queue = []
    if root_identity is not None and _is_same_proc_alive(root_identity, uid):
        queue.append(root_identity)
    for item in tracked:
        if _is_same_proc_alive(item, uid):
            queue.append(item)
    visited = {item[0] for item in queue}
    idx = 0
    while idx < len(queue):
        parent = queue[idx]
        idx += 1
        if not _is_same_proc_alive(parent, uid):
            continue
        for child_pid in _list_child_pids(parent[0]):
            if child_pid in visited:
                continue
            inspected = _inspect_owned_proc(child_pid, uid)
            if inspected is None or inspected[0] != parent[0]:
                continue
            child_id = inspected[1]
            if (child_id[1], child_id[2]) < (parent[1], parent[2]):
                continue
            visited.add(child_pid)
            tracked.add(child_id)
            queue.append(child_id)


def _collect_shell_boundary_targets(root_identity, uid):
    """Collect `root_identity` plus direct children across intermediate shell hops,
    stopping at the first non-shell child (e.g. inner `local_build.py` or `ctrlx`)
    so signals are forwarded cleanly layer-by-layer without double-signaling build children (P2-5).
    """
    if root_identity is None:
        return []
    inspected_root = _inspect_owned_proc(root_identity[0], uid)
    if inspected_root is None or inspected_root[1] != root_identity:
        return []
    targets = [root_identity]
    queue = [(root_identity, inspected_root[2])]
    visited = {root_identity[0]}
    idx = 0
    while idx < len(queue):
        parent, parent_comm = queue[idx]
        idx += 1
        if parent_comm not in _SHELL_COMMS:
            continue
        if not _is_same_proc_alive(parent, uid):
            continue
        for child_pid in _list_child_pids(parent[0]):
            if child_pid in visited:
                continue
            inspected = _inspect_owned_proc(child_pid, uid)
            if inspected is None or inspected[0] != parent[0]:
                continue
            child_id, child_comm = inspected[1], inspected[2]
            if (child_id[1], child_id[2]) < (parent[1], parent[2]):
                continue
            visited.add(child_pid)
            targets.append(child_id)
            if child_comm in _SHELL_COMMS:
                queue.append((child_id, child_comm))
    return targets


def _run_forwarding_signals(command, *, env, pass_fds=(), cwd=None, isolate_pgrp=False, forward_through_shells=False, **kwargs):
    """Run a child command while forwarding SIGTERM/SIGINT layer-by-layer and waiting for cleanup (P2-5).

    - Non-TTY (`isolate_pgrp=True`): each wrapper layer isolates its direct child into a fresh
      process group so `os.killpg` targets ONLY this layer's immediate subprocess group (e.g.
      outer `run` signals `bash` + inner `queued-build`; inner `queued-build` signals `ctrlx`;
      `ctrlx` signals the build child ONCE). Every layer drains its pgrp before returning.
    - Interactive TTY (`isolate_pgrp=False`): never signals a shared foreground pgrp.
      `forward_through_shells=True` (`run_child`) forwards through shell hops up to the first
      non-shell child and stops; `forward_through_shells=False` (`run_queued_build`) signals
      ONLY its direct child `proc` so downstream handlers receive each signal at most once.
    """
    argv = [str(arg) for arg in command]
    if threading.current_thread() is not threading.main_thread() or kwargs:
        return subprocess.run(argv, cwd=cwd, env=env, pass_fds=pass_fds, check=True, **kwargs)

    proc = None
    root_identity = None
    uid = os.getuid()
    tracked_descendants = set()
    pending_signals = []
    forwarded_signals = []

    def deliver_signal(signum):
        forwarded_signals.append(signum)
        if isolate_pgrp:
            try:
                os.killpg(proc.pid, signum)
            except ProcessLookupError:
                pass
            return
        _collect_descendants(tracked_descendants, root_identity, uid)
        if forward_through_shells and root_identity is not None:
            targets = _collect_shell_boundary_targets(root_identity, uid)
            if targets:
                for target in targets:
                    if _is_same_proc_alive(target, uid):
                        try:
                            os.kill(target[0], signum)
                        except ProcessLookupError:
                            pass
                return
        if proc.poll() is None:
            try:
                proc.send_signal(signum)
            except ProcessLookupError:
                pass

    def forward(signum, frame):
        if proc is None:
            pending_signals.append(signum)
        else:
            deliver_signal(signum)

    popen_kwargs = dict(cwd=cwd, env=env, pass_fds=pass_fds)
    if isolate_pgrp:
        popen_kwargs["preexec_fn"] = os.setpgrp

    previous_term = signal.signal(signal.SIGTERM, forward)
    previous_int = signal.signal(signal.SIGINT, forward)
    previous_hup = signal.signal(signal.SIGHUP, forward)
    try:
        proc = subprocess.Popen(argv, **popen_kwargs)
        if not isolate_pgrp:
            inspected = _inspect_owned_proc(proc.pid, uid)
            root_identity = inspected[1] if inspected else None
        for signum in pending_signals:
            deliver_signal(signum)
        last_prune = time.monotonic()
        while True:
            try:
                if not isolate_pgrp:
                    returncode = proc.poll()
                    if returncode is not None:
                        break
                    _collect_descendants(tracked_descendants, root_identity, uid)
                    now = time.monotonic()
                    if now - last_prune >= 0.25:
                        tracked_descendants = {d for d in tracked_descendants if _is_same_proc_alive(d, uid)}
                        last_prune = now
                    time.sleep(0.02)
                else:
                    returncode = proc.wait()
                    break
            except InterruptedError:
                continue

        signal_terminated = (
            bool(forwarded_signals)
            or (returncode < 0 and -returncode in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP))
        )
        if signal_terminated:
            # Wait for inner `queued-build` / `ctrlx build run` descendants to finish
            # stopping compilation children and sending `build.release` before we exit.
            grace_deadline = time.monotonic() + 4.0
            hard_deadline = time.monotonic() + 10.0
            escalated = False
            while time.monotonic() < hard_deadline:
                if isolate_pgrp:
                    try:
                        os.killpg(proc.pid, 0)
                    except ProcessLookupError:
                        break
                    if not escalated and time.monotonic() >= grace_deadline:
                        escalated = True
                        try:
                            os.killpg(proc.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                else:
                    _collect_descendants(tracked_descendants, root_identity, uid)
                    alive = [d for d in tracked_descendants if _is_same_proc_alive(d, uid)]
                    if not alive:
                        break
                    if not escalated and time.monotonic() >= grace_deadline:
                        escalated = True
                        for desc in alive:
                            if _is_same_proc_alive(desc, uid):
                                try:
                                    os.kill(desc[0], signal.SIGKILL)
                                except ProcessLookupError:
                                    pass
                time.sleep(0.02)
    finally:
        signal.signal(signal.SIGTERM, previous_term)
        signal.signal(signal.SIGINT, previous_int)
        signal.signal(signal.SIGHUP, previous_hup)

    if returncode != 0:
        raise subprocess.CalledProcessError(returncode, argv)
    return subprocess.CompletedProcess(argv, returncode)


def _should_isolate_child_pgrp():
    try:
        return not sys.stdin.isatty()
    except OSError:
        return True


def run_child(command, descriptor, defer_cleanup=False, **kwargs):
    isolate = _should_isolate_child_pgrp()
    environment = dict(os.environ, **{LOCK_ENV: str(descriptor)})
    if defer_cleanup:
        environment["CTRLX_DEFER_BUILD_CLEANUP"] = "1"
    return _run_forwarding_signals(
        command,
        env=environment,
        pass_fds=(descriptor,),
        isolate_pgrp=isolate,
        forward_through_shells=True,
        **kwargs,
    )


_SWIFT_FORWARDED_OPTION_FLAGS = frozenset((
    "-Xswiftc", "-Xcc", "-Xcxx", "-Xlinker", "-Xmanifest", "-Xbuild-tools-swiftc",
))
_SWIFT_NON_COMPILE_FLAGS = frozenset((
    "-h", "--help", "-help", "--version", "-version", "--show-bin-path", "--skip-build",
))
_SWIFTC_FORWARDED_OPTION_FLAGS = frozenset((
    "-Xcc", "-Xlinker", "-Xfrontend", "-Xllvm", "-Xdriver",
))
_SWIFTC_NON_COMPILE_FLAGS = frozenset((
    "-h", "--help", "-help", "-version", "--version",
    "-print-target-info", "--print-target-info",
))
_XCODEBUILD_NON_COMPILE_FLAGS = frozenset((
    "-exportArchive", "-exportNotarizedApp", "-version", "-help",
    "-usage", "-license", "-showsdks", "-list", "-showBuildSettings",
    "-showdestinations", "-find-executable", "-find-library",
))


def _scan_flags_before_terminator(args, forwarded_flags):
    flags = []
    idx = 0
    while idx < len(args):
        arg = str(args[idx])
        if arg == "--":
            break
        if arg in forwarded_flags:
            idx += 2
            continue
        flags.append(arg)
        idx += 1
    return flags


def is_non_compiling_compiler_query(command):
    """Return True when `command` invokes swift/swiftc/xcodebuild solely for query or skip-build."""
    if not command:
        return False
    tool = Path(str(command[0])).name
    if tool == "swift":
        if len(command) < 2 or str(command[1]) not in ("build", "test"):
            return False
        flags = _scan_flags_before_terminator(command[2:], _SWIFT_FORWARDED_OPTION_FLAGS)
        return any(flag in _SWIFT_NON_COMPILE_FLAGS for flag in flags)
    if tool == "swiftc":
        flags = _scan_flags_before_terminator(command[1:], _SWIFTC_FORWARDED_OPTION_FLAGS)
        if not flags or flags == ["-v"]:
            return True
        return any(flag in _SWIFTC_NON_COMPILE_FLAGS for flag in flags)
    if tool == "xcodebuild":
        flags = _scan_flags_before_terminator(command[1:], ())
        return any(flag in _XCODEBUILD_NON_COMPILE_FLAGS for flag in flags)
    return False


def is_direct_compiler_command(command):
    """Return True only when `command` directly invokes a compiling Swift/Xcode command."""
    if not command:
        return False
    tool = Path(str(command[0])).name
    if tool == "swiftc":
        return not is_non_compiling_compiler_query(command)
    if tool == "swift":
        return len(command) >= 2 and str(command[1]) in ("build", "test") and not is_non_compiling_compiler_query(command)
    if tool == "xcodebuild":
        return not is_non_compiling_compiler_query(command)
    return False


def discover_build_cli(env=None):
    """Locate the `ctrlx` CLI executable; explicit CTRLX_BUILD_CLI takes strict precedence."""
    source = os.environ if env is None else env
    explicit = source.get("CTRLX_BUILD_CLI")
    if explicit is not None:
        explicit = explicit.strip()
        return explicit if explicit and os.access(explicit, os.X_OK) else None
    found = shutil.which("ctrlx", path=source.get("PATH"))
    if found and os.access(found, os.X_OK):
        return found
    bundled = "/Applications/CtrlX.app/Contents/MacOS/CtrlXCLI"
    return bundled if os.access(bundled, os.X_OK) else None


def resolve_ctrlx_socket_path(env=None):
    source = os.environ if env is None else env
    explicit = (source.get("CTRLX_SOCKET") or "").strip()
    if explicit:
        return explicit
    tmpdir = source.get("TMPDIR") or tempfile.gettempdir()
    return os.path.join(tmpdir, "ctrlx.sock")


def cli_supports_build_run_fallback(cli_path, env=None):
    """Verify before launch that `cli_path` supports `ctrlx build run --fallback-if-unavailable`."""
    try:
        result = subprocess.run(
            [str(cli_path), "build", "run", "--help"],
            env=os.environ if env is None else env,
            capture_output=True,
            text=True,
            timeout=5,
        )
    except (OSError, subprocess.SubprocessError):
        return False
    return result.returncode == 0 and "--fallback-if-unavailable" in result.stdout


def queued_build_command(command, project_root, cwd=None, label=None, env=None):
    """Return a `ctrlx build run --fallback-if-unavailable` wrapper command when the Host
    queue is enabled and reachable, or None to run `command` directly without queuing.

    Shared by both Shell scripts (`common.sh` -> `local_build.py queued-build`) and
    `local_build.py run` so CLI discovery, nesting, and fallback rules stay unified (P2-2).
    """
    source = os.environ if env is None else env
    if (source.get("CTRLX_BUILD_QUEUE") or "").strip().lower() in ("0", "false", "off", "no"):
        return None
    if (source.get("CTRLX_BUILD_LEASE_ID") or "").strip():
        return None
    if (source.get("XCODE_VERSION_ACTUAL") or "").strip():
        return None
    if is_non_compiling_compiler_query(command):
        return None
    cli_path = discover_build_cli(source)
    if not cli_path:
        return None
    socket_path = resolve_ctrlx_socket_path(source)
    if not os.path.exists(socket_path):
        return None
    if not cli_supports_build_run_fallback(cli_path, source):
        return None

    canonical_root = str(Path(project_root).resolve())
    canonical_cwd = str(Path(cwd).resolve()) if cwd else os.getcwd()
    wrapped = [
        str(cli_path), "build", "run",
        "--fallback-if-unavailable",
        "--cwd", canonical_cwd,
        "--workspace-key", canonical_root,
    ]
    if label:
        wrapped += ["--label", str(label)]
    wrapped.append("--")
    wrapped.extend(str(arg) for arg in command)
    return wrapped


def _inherited_pass_fds(descriptor=None, env=None):
    if descriptor is not None:
        return (descriptor,)
    source = os.environ if env is None else env
    raw = source.get(LOCK_ENV)
    if not raw:
        return ()
    try:
        fd = int(raw)
        if fd >= 0:
            os.fstat(fd)
            return (fd,)
    except (ValueError, OSError):
        return ()
    return ()


def run_queued_build(command, project_root, descriptor=None, cwd=None, label=None, defer_cleanup=False):
    """Run `command` via the unified CtrlX build-queue wrapper (preserving worktree lock FD)."""
    isolate = _should_isolate_child_pgrp()
    environment = dict(os.environ)
    if descriptor is not None:
        environment[LOCK_ENV] = str(descriptor)
    if defer_cleanup:
        environment["CTRLX_DEFER_BUILD_CLEANUP"] = "1"
    pass_fds = _inherited_pass_fds(descriptor=descriptor, env=environment)
    wrapped = queued_build_command(command, project_root, cwd=cwd, label=label, env=environment)
    target = wrapped if wrapped is not None else [str(arg) for arg in command]
    return _run_forwarding_signals(
        target,
        cwd=cwd,
        env=environment,
        pass_fds=pass_fds,
        isolate_pgrp=isolate,
        forward_through_shells=False,
    )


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
    queued = modes.add_parser("queued-build")
    queued.add_argument("--project-root", type=Path, default=None)
    queued.add_argument("--cwd", type=Path, default=None)
    queued.add_argument("--label", default=None)
    queued.add_argument("command", nargs=argparse.REMAINDER)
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
    if args.mode == "queued-build":
        command = args.command[1:] if args.command[:1] == ["--"] else args.command
        if not command:
            raise ValueError("Missing command after --")
        project_root = (args.project_root or root).resolve()
        cwd = str(args.cwd.resolve()) if args.cwd else os.getcwd()
        run_queued_build(command, project_root, cwd=cwd, label=args.label)
        return 0
    with worktree_lock(root) as descriptor:
        if args.mode == "run":
            command = args.command[1:] if args.command[:1] == ["--"] else args.command
            if not command:
                raise ValueError("Missing command after --")
            if is_direct_compiler_command(command):
                run_queued_build(command, root, descriptor=descriptor, cwd=os.getcwd())
            else:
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
    def terminated(signum, frame):
        raise SystemExit(128 + signum)

    signal.signal(signal.SIGTERM, terminated)
    try:
        sys.exit(main())
    except subprocess.CalledProcessError as error:
        sys.exit(error.returncode if error.returncode > 0 else 128 - error.returncode)
    except (OSError, ValueError, RuntimeError, zipfile.BadZipFile) as error:
        print(f"ERROR: {error}", file=sys.stderr)
        sys.exit(1)
    except KeyboardInterrupt:
        sys.exit(130)
