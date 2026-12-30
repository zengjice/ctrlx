"""Worktree locking and package transactions; never build or install a real App."""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import pty
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import termios
import threading
import time
import unittest
from unittest import mock
import zipfile

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
import local_build as build


class LocalBuildTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="ctrlx-build-policy-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        scripts = self.root / "scripts"
        scripts.mkdir()
        for name in ("local_build.py", "clean-build.py", "common.sh", "package-local-macos.sh", "package-local-ios.sh",
                     "build-agent-browser.sh", "prepare-agent-browser-engine.sh", "build-device-installer.sh"):
            shutil.copy2(SCRIPTS / name, scripts / name)
        subprocess.run(["git", "init", "-q", str(self.root)], check=True)
        self.helper = scripts / "local_build.py"
        self.cleaner = scripts / "clean-build.py"

    def invoke(self, *args, extra_env=None):
        env = dict(os.environ, CTRLX_BUILD_QUEUE="0")
        if extra_env:
            env.update(extra_env)
        return subprocess.run([str(arg) for arg in args], env=env, capture_output=True, text=True, timeout=10)

    def test_lock_blocks_both_packagers_and_destructive_cleanup_but_not_preview(self):
        cache = self.root / ".build-local/DerivedData/iOS/Build/Intermediates.noindex"
        cache.mkdir(parents=True)
        with build.worktree_lock(self.root):
            for mode in ("idle", "deep", "retained", "tests", "ios-simulator"):
                result = self.invoke(sys.executable, self.cleaner, mode, "--yes")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Another build", result.stderr)
                self.assertTrue(cache.exists())
            for platform in ("ios", "macos"):
                result = self.invoke("bash", self.root / f"scripts/package-local-{platform}.sh", "--app-only")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Another build", result.stderr)
            for name in ("build-agent-browser.sh", "prepare-agent-browser-engine.sh", "build-device-installer.sh"):
                result = self.invoke("bash", self.root / "scripts" / name)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Another build", result.stderr)
            preview = self.invoke(sys.executable, self.cleaner, "idle")
            self.assertEqual(preview.returncode, 0, preview.stderr)
            self.assertIn("Preview only", preview.stdout)
        self.assertEqual(self.invoke(sys.executable, self.cleaner, "idle", "--yes").returncode, 0)
        self.assertFalse(cache.exists())

    def test_nested_shell_borrows_lock_without_unlocking_parent(self):
        with build.worktree_lock(self.root) as descriptor:
            result = build.run_child(["bash", "-c", 'python3 "$1" lock-held && python3 "$2" retained --yes',
                                      "test", self.helper, self.cleaner], descriptor, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            blocked = self.invoke(sys.executable, self.helper, "run", "--", "true")
            self.assertNotEqual(blocked.returncode, 0)
        self.assertEqual(self.invoke(sys.executable, self.helper, "run", "--", "true").returncode, 0)

    def test_shell_wrapper_reexec_preserves_arguments_and_deferred_cleanup(self):
        wrapper = self.root / "scripts/fixture.sh"
        wrapper.write_text('''set -eu
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/common.sh"
with_worktree_lock "$@"
printf '%s\\n' "$@"
prune_local_artifacts "" iOS true
''')
        cache = self.root / ".build-local/DerivedData/iOS/Build/Intermediates.noindex"
        cache.mkdir(parents=True)
        with build.worktree_lock(self.root) as descriptor:
            result = build.run_child(["bash", wrapper, "argument with spaces"], descriptor,
                                     defer_cleanup=True, capture_output=True, text=True)
            self.assertEqual(result.stdout.strip(), "argument with spaces")
            self.assertTrue(cache.exists())
        result = self.invoke("bash", wrapper, "argument with spaces")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("argument with spaces", result.stdout)
        self.assertFalse(cache.exists())

    def test_managed_artifact_passes_borrowed_lock_to_nested_command(self):
        artifact = self.root / ".build-local/upstream-browser-proof.fixture"
        artifact.mkdir(parents=True)
        with build.worktree_lock(self.root) as descriptor:
            result = build.run_child([sys.executable, self.cleaner, "use-artifact", "--path", artifact,
                                      "--", sys.executable, self.helper, "lock-held"], descriptor,
                                     capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(json.loads((artifact / ".ctrlx-retained.json").read_text())["status"], "completed")

    def test_other_worktree_can_build_and_failed_child_releases_lock(self):
        other = self.root / "other"
        other.mkdir()
        with build.worktree_lock(other):
            result = self.invoke(sys.executable, self.helper, "run", "--", "bash", "-c", "exit 7")
            self.assertEqual(result.returncode, 7)
            with build.worktree_lock(self.root):
                pass

    def test_simulator_cleanup_follows_success_and_is_explicit(self):
        cache = self.root / ".build-local/DerivedData/iOS-Simulator/ModuleCache.noindex/module.pcm"
        product = self.root / ".build-local/DerivedData/iOS-Simulator/Build/Products/CtrlX.app/executable"
        preserved = [self.root / name for name in (
            ".build-local/DerivedData/macOS/CompilationCache.noindex/fixture",
            ".build-local/DerivedData/iOS/Build/Intermediates.noindex/object.o",
            ".build-local/SourcePackages/checkouts/dependency.swift",
        )]
        for path in preserved:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("preserved")
        command = '''import os, pathlib, subprocess, sys
subprocess.run([sys.executable, sys.argv[4], 'lock-held'], check=True,
               pass_fds=(int(os.environ['CTRLX_BUILD_LOCK_FD']),))
assert pathlib.Path(sys.argv[1]).is_file(), 'cleaned before command completed'
product = pathlib.Path(sys.argv[2])
product.parent.mkdir(parents=True, exist_ok=True)
product.write_text('built product')
sys.exit(int(sys.argv[3]))
'''
        for cleanup, status in ((True, 0), (True, 7), (False, 0)):
            with self.subTest(cleanup=cleanup, status=status):
                cache.parent.mkdir(parents=True, exist_ok=True)
                cache.write_text("compile cache")
                args = [sys.executable, self.helper, "run"]
                if cleanup:
                    args.append("--cleanup-ios-simulator")
                args += ["--", sys.executable, "-c", command, cache, product, status, self.helper]
                result = self.invoke(*args)
                self.assertEqual(result.returncode, status, result.stderr)
                self.assertEqual(cache.exists(), not (cleanup and status == 0))
                self.assertEqual(product.read_text(), "built product")
                self.assertTrue(all(path.read_text() == "preserved" for path in preserved))
                with build.worktree_lock(self.root):
                    pass

    def test_foreign_inherited_descriptor_is_rejected(self):
        (self.root / ".build-local").mkdir()
        (self.root / ".build-local/operation.lock").touch()
        foreign = self.root / "foreign.lock"
        with foreign.open("w") as opened, mock.patch.dict(os.environ, {build.LOCK_ENV: str(opened.fileno())}):
            with self.assertRaisesRegex(ValueError, "another worktree"):
                with build.worktree_lock(self.root):
                    self.fail("foreign lock accepted")

    def test_app_only_exits_before_creating_packages_and_cleans_only_on_success(self):
        for platform in ("ios", "macos"):
            source = (SCRIPTS / f"package-local-{platform}.sh").read_text()
            self.assertLess(source.index("invalidate_local_app"), source.index("/usr/bin/xcodebuild"))
            start = source.index("\nrecord_local_app")
            end = source.index('PACKAGE_ROOT="$(/usr/bin/mktemp', start)
            branch = source[start:end]
            for status in (0, 7):
                commands = '''set -eu
APP_ONLY=true
SAVE_SPACE=true
CONFIGURATION=Debug
APP_PATH=/fixture/CtrlX.app
record_local_app() { return "$1"; }
'''.replace('return "$1"', f"return {status}") + '''
prune_local_artifacts() { printf 'prune:%s:%s:%s\\n' "$@"; }
log_success() { :; }
''' + branch + '\necho unexpected-packaging\n'
                result = self.invoke("bash", "-c", commands)
                self.assertEqual(result.returncode, status, result.stderr)
                self.assertNotIn("unexpected-packaging", result.stdout)
                expected = f"prune::{('iOS' if platform == 'ios' else 'macOS')}:true\n" if status == 0 else ""
                self.assertEqual(result.stdout, expected)

    def package(self, suffix=".dmg", existing=True):
        target = self.root / f"dist/CtrlX-3.0.58{suffix}"
        stage = self.root / ".build-local/stage" / target.name
        stage.parent.mkdir(parents=True, exist_ok=True)
        target.parent.mkdir(exist_ok=True)
        if suffix.endswith(".ipa"):
            with zipfile.ZipFile(stage, "w") as archive:
                archive.writestr("Payload/CtrlX.app/test", "new package")
        else:
            stage.write_bytes(b"new package")
        digest = hashlib.sha256(stage.read_bytes()).hexdigest()
        Path(str(stage) + ".sha256").write_text(digest + "  " + target.name)
        Path(str(stage) + ".manifest.json").write_text(json.dumps({"artifact": target.name, "sha256": digest}))
        if existing:
            for extra in ("", ".sha256", ".manifest.json"):
                Path(str(target) + extra).write_bytes(b"old" + extra.encode())
        return stage, target

    def assert_old(self, target):
        for extra in ("", ".sha256", ".manifest.json"):
            self.assertEqual(Path(str(target) + extra).read_bytes(), b"old" + extra.encode())

    def test_package_replacement_publishes_all_three_files(self):
        for suffix in (".ipa", "-AdHoc.ipa", "-Debug-AdHoc.ipa"):
            with self.subTest(suffix=suffix):
                stage, target = self.package(suffix=suffix)
                expected = {extra: Path(str(stage) + extra).read_bytes() for extra in ("", ".sha256", ".manifest.json")}
                build.publish_package(self.root, stage, target)
                for extra, content in expected.items():
                    self.assertEqual(Path(str(target) + extra).read_bytes(), content)
                self.assertFalse(list(target.parent.glob(".package-replace.*")))

    def test_first_publication_creates_missing_dist_directory(self):
        for suffix in (".dmg", ".ipa"):
            with self.subTest(suffix=suffix):
                stage, target = self.package(suffix=suffix, existing=False)
                if target.parent.exists():
                    shutil.rmtree(target.parent)
                expected = {extra: Path(str(stage) + extra).read_bytes() for extra in ("", ".sha256", ".manifest.json")}
                build.publish_package(self.root, stage, target)
                self.assertTrue(target.parent.is_dir())
                for extra, content in expected.items():
                    self.assertEqual(Path(str(target) + extra).read_bytes(), content)
                self.assertFalse(list(target.parent.glob(".package-replace.*")))

    def test_bad_integrity_preserves_old_package(self):
        stage, target = self.package()
        stage.write_bytes(b"partial")
        with self.assertRaisesRegex(ValueError, "integrity"):
            build.publish_package(self.root, stage, target)
        self.assert_old(target)

    def test_invalid_ipa_preserves_old_package_even_with_matching_checksum(self):
        for suffix in (".ipa", "-AdHoc.ipa", "-Debug-AdHoc.ipa"):
            with self.subTest(suffix=suffix):
                stage, target = self.package(suffix=suffix)
                stage.write_bytes(b"not a zip")
                digest = hashlib.sha256(stage.read_bytes()).hexdigest()
                Path(str(stage) + ".sha256").write_text(digest)
                Path(str(stage) + ".manifest.json").write_text(json.dumps({"artifact": target.name, "sha256": digest}))
                with self.assertRaises(zipfile.BadZipFile):
                    build.publish_package(self.root, stage, target)
                self.assert_old(target)

    def test_failure_mid_publication_restores_old_package_and_sidecars(self):
        stage, target = self.package()
        replace = os.replace
        for failure_at in (1, 2):
            # Recreate files moved by the preceding failed attempt.
            for extra in ("", ".sha256", ".manifest.json"):
                if not Path(str(stage) + extra).exists():
                    Path(str(stage) + extra).write_bytes(b"new package")
            digest = hashlib.sha256(stage.read_bytes()).hexdigest()
            Path(str(stage) + ".sha256").write_text(digest)
            Path(str(stage) + ".manifest.json").write_text(json.dumps({"artifact": target.name, "sha256": digest}))
            calls = 0

            def fail_once(source, destination):
                nonlocal calls
                calls += 1
                if calls == failure_at + 1:
                    raise OSError("replace failed")
                return replace(source, destination)

            with mock.patch.object(build.os, "replace", side_effect=fail_once):
                with self.assertRaisesRegex(OSError, "replace failed"):
                    build.publish_package(self.root, stage, target)
            self.assert_old(target)
            self.assertFalse(list(target.parent.glob(".package-replace.*")))

    def test_failed_first_package_leaves_no_partial_published_files(self):
        stage, target = self.package(existing=False)
        replace = os.replace

        def fail_sidecar(source, destination):
            if str(source).endswith(".sha256"):
                raise OSError("failure")
            return replace(source, destination)

        with mock.patch.object(build.os, "replace", side_effect=fail_sidecar):
            with self.assertRaises(OSError):
                build.publish_package(self.root, stage, target)
        self.assertEqual(list(target.parent.iterdir()), [])

    def test_rollback_failure_retains_original_files_for_recovery(self):
        stage, target = self.package()
        replace = os.replace

        def fail_after_package(source, destination):
            if source == stage:
                return replace(source, destination)
            raise OSError("failure")

        with mock.patch.object(build.os, "replace", side_effect=fail_after_package):
            with self.assertRaisesRegex(RuntimeError, "old files retained"):
                build.publish_package(self.root, stage, target)
        backup, = target.parent.glob(".package-replace.*")
        self.assert_old(backup / target.name)

    def test_symlinked_package_is_rejected_without_modifying_target(self):
        stage, target = self.package()
        stage.unlink()
        stage.symlink_to(target)
        with self.assertRaisesRegex(ValueError, "symlink"):
            build.publish_package(self.root, stage, target)
        self.assert_old(target)

    def test_unified_queued_build_routing_fallback_nesting_and_lock_fd_preservation(self):
        fake_sock = self.root / "ctrlx.sock"
        fake_sock.write_text("sock")
        queue_log = self.root / "queue.jsonl"
        fake_cli = self.root / "fake-ctrlx"
        fake_cli.write_text(
            '''#!/usr/bin/env python3
import json, os, subprocess, sys
args = sys.argv[1:]
if args == ["build", "run", "--help"]:
    print("USAGE: ctrlx build run [--fallback-if-unavailable] -- <command...>")
    sys.exit(0)
sep = args.index("--")
lock_open = False
if "CTRLX_BUILD_LOCK_FD" in os.environ:
    try:
        os.fstat(int(os.environ["CTRLX_BUILD_LOCK_FD"]))
        lock_open = True
    except OSError:
        lock_open = False
with open(os.environ["CTRLX_TEST_QUEUE_LOG"], "a", encoding="utf-8") as f:
    f.write(json.dumps({"wrapper": args[:sep], "cmd": args[sep + 1:], "lock_open": lock_open}) + "\\n")
sys.exit(subprocess.run(args[sep + 1:]).returncode)
''',
            encoding="utf-8",
        )
        fake_cli.chmod(0o755)
        fake_xcodebuild = self.root / "xcodebuild"
        fake_xcodebuild.write_text("#!/bin/sh\nexit 0\n")
        fake_xcodebuild.chmod(0o755)

        base_env = {
            "CTRLX_BUILD_QUEUE": "1",
            "CTRLX_BUILD_CLI": str(fake_cli),
            "CTRLX_SOCKET": str(fake_sock),
            "CTRLX_TEST_QUEUE_LOG": str(queue_log),
            "CTRLX_BUILD_LEASE_ID": "",
            "XCODE_VERSION_ACTUAL": "",
        }

        # 1. `local_build.py run -- xcodebuild ... build` routes through build queue AND preserves lock FD.
        res = self.invoke(sys.executable, self.helper, "run", "--", str(fake_xcodebuild), "-scheme", "Ctrlx", "build", extra_env=base_env)
        self.assertEqual(res.returncode, 0, res.stderr)
        entries = [json.loads(line) for line in queue_log.read_text().splitlines() if line.strip()]
        self.assertEqual(len(entries), 1)
        self.assertTrue(entries[0]["lock_open"])
        self.assertIn("--fallback-if-unavailable", entries[0]["wrapper"])
        self.assertEqual(entries[0]["cmd"][-1], "build")

        # 2. Non-compiler and read-only/skip-build commands are NOT wrapped by `local_build.py run` or `queued_build_command` (P2-6).
        self.assertFalse(build.is_direct_compiler_command(["bash", "scripts/release.sh"]))
        self.assertFalse(build.is_direct_compiler_command(["xcodebuild", "-exportArchive", "-archivePath", "a"]))
        self.assertFalse(build.is_direct_compiler_command(["xcodebuild", "-showBuildSettings"]))
        self.assertFalse(build.is_direct_compiler_command(["swift", "test", "--skip-build"]))
        self.assertFalse(build.is_direct_compiler_command(["swift", "test", "--list-tests", "--skip-build"]))
        self.assertFalse(build.is_direct_compiler_command(["swift", "test", "-l", "--skip-build"]))
        self.assertFalse(build.is_direct_compiler_command(["swift", "test", "list", "--skip-build"]))
        self.assertFalse(build.is_direct_compiler_command(["swift", "build", "--show-bin-path"]))
        self.assertFalse(build.is_direct_compiler_command(["swiftc", "-version"]))
        self.assertFalse(build.is_direct_compiler_command(["swiftc", "--version"]))
        self.assertFalse(build.is_direct_compiler_command(["swiftc", "-print-target-info"]))
        self.assertFalse(build.is_direct_compiler_command(["swiftc", "-v"]))
        self.assertIsNone(build.queued_build_command(["swift", "test", "--skip-build"], self.root, env=base_env))
        self.assertIsNone(build.queued_build_command(["swift", "test", "--list-tests", "--skip-build"], self.root, env=base_env))
        self.assertIsNone(build.queued_build_command(["swift", "test", "list", "--skip-build"], self.root, env=base_env))
        self.assertIsNone(build.queued_build_command(["swift", "build", "--show-bin-path"], self.root, env=base_env))
        self.assertIsNone(build.queued_build_command(["swiftc", "-version"], self.root, env=base_env))

        # Listing tests WITHOUT `--skip-build` compiles the test target in SwiftPM -> all three forms MUST queue (P2-6).
        self.assertTrue(build.is_direct_compiler_command(["swift", "build"]))
        self.assertTrue(build.is_direct_compiler_command(["swift", "test"]))
        self.assertTrue(build.is_direct_compiler_command(["swift", "test", "-l"]))
        self.assertTrue(build.is_direct_compiler_command(["swift", "test", "--list-tests"]))
        self.assertTrue(build.is_direct_compiler_command(["swift", "test", "list"]))
        self.assertIsNotNone(build.queued_build_command(["swift", "test", "-l"], self.root, env=base_env))
        self.assertIsNotNone(build.queued_build_command(["swift", "test", "--list-tests"], self.root, env=base_env))
        self.assertIsNotNone(build.queued_build_command(["swift", "test", "list"], self.root, env=base_env))
        self.assertTrue(build.is_direct_compiler_command(["swift", "test", "--", "--skip-build"]))
        self.assertTrue(build.is_direct_compiler_command(["swiftc", "a.swift"]))
        self.assertTrue(build.is_direct_compiler_command(["swiftc", "-v", "a.swift"]))
        self.assertTrue(build.is_direct_compiler_command(["swiftc", "-Xcc", "-version", "a.swift"]))
        self.assertTrue(build.is_direct_compiler_command(["xcodebuild"]))
        self.assertTrue(build.is_direct_compiler_command(["/usr/bin/xcodebuild", "-scheme", "Ctrlx", "build"]))

        # Verify `local_build.py run -- <fake_swift> test --skip-build` runs directly without invoking fake_cli!
        fake_swift = self.root / "swift"
        fake_swift.write_text("#!/bin/sh\nexit 0\n")
        fake_swift.chmod(0o755)
        skip_res = self.invoke(sys.executable, self.helper, "run", "--", str(fake_swift), "test", "--skip-build", extra_env=base_env)
        self.assertEqual(skip_res.returncode, 0, skip_res.stderr)
        entries_after_skip = [json.loads(line) for line in queue_log.read_text().splitlines() if line.strip()]
        self.assertEqual(len(entries_after_skip), 1)

        # 3. Pre-launch bypasses: CTRLX_BUILD_QUEUE=0, CTRLX_BUILD_LEASE_ID (nested), XCODE_VERSION_ACTUAL,
        #    missing socket, missing CLI, and legacy CLI without `--fallback-if-unavailable`.
        self.assertIsNone(build.queued_build_command(["swift", "build"], self.root, env={**base_env, "CTRLX_BUILD_QUEUE": "0"}))
        self.assertIsNone(build.queued_build_command(["swift", "build"], self.root, env={**base_env, "CTRLX_BUILD_LEASE_ID": "existing"}))
        self.assertIsNone(build.queued_build_command(["swift", "build"], self.root, env={**base_env, "XCODE_VERSION_ACTUAL": "1600"}))
        self.assertIsNone(build.queued_build_command(["swift", "build"], self.root, env={**base_env, "CTRLX_SOCKET": str(self.root / "missing.sock")}))
        self.assertIsNone(build.queued_build_command(["swift", "build"], self.root, env={**base_env, "CTRLX_BUILD_CLI": str(self.root / "missing-cli")}))

        old_cli = self.root / "old-ctrlx"
        old_cli.write_text("#!/bin/sh\nprintf 'old help without fallback flag\\n'\n")
        old_cli.chmod(0o755)
        self.assertIsNone(build.queued_build_command(["swift", "build"], self.root, env={**base_env, "CTRLX_BUILD_CLI": str(old_cli)}))

        # 4. Script static contracts: embed-ctrlx-vault.sh opts out; release.sh wraps archive only (not exportArchive/notarize).
        self.assertIn("CTRLX_BUILD_QUEUE=0", (SCRIPTS / "embed-ctrlx-vault.sh").read_text())
        release_src = (SCRIPTS / "release.sh").read_text()
        self.assertIn('run_queued_build --label "release archive" -- xcodebuild archive', release_src)
        self.assertNotIn("run_queued_build --label", release_src[release_src.index("xcodebuild -exportArchive"):])

    def test_wrapper_forwards_sigterm_and_pg_sigint_and_waits_for_cli_cleanup(self):
        fake_sock = self.root / "ctrlx.sock"
        fake_sock.write_text("sock")
        fake_cli = self.root / "fake-signal-ctrlx"
        fake_cli.write_text(
            '''#!/usr/bin/env python3
import os, signal, subprocess, sys, time
args = sys.argv[1:]
if args == ["build", "run", "--help"]:
    print("USAGE: ctrlx build run [--fallback-if-unavailable] -- <command...>")
    sys.exit(0)
ready_file = os.environ["TEST_READY_FILE"]
cleaned_file = os.environ["TEST_CLEANED_FILE"]
child_pid_file = os.environ["TEST_CHILD_PID_FILE"]
child = subprocess.Popen(["/bin/sleep", "30"])
with open(child_pid_file, "w") as f:
    f.write(str(child.pid))
caught = []
def on_sig(signum, frame):
    caught.append(signum)
signal.signal(signal.SIGTERM, on_sig)
signal.signal(signal.SIGINT, on_sig)
with open(ready_file, "w") as f:
    f.write("ready")
deadline = time.monotonic() + 5.0
while not caught and time.monotonic() < deadline:
    time.sleep(0.02)
time.sleep(0.15)
child.terminate()
child.wait(timeout=2)
sig = caught[0] if caught else 0
with open(cleaned_file, "w") as f:
    f.write(f"cleaned:{sig}")
sys.exit(128 + sig if sig else 0)
''',
            encoding="utf-8",
        )
        fake_cli.chmod(0o755)

        def run_signal_case(name, wrapper_args, sig, use_killpg, expected_rc):
            ready = self.root / f"{name}.ready"
            cleaned = self.root / f"{name}.cleaned"
            child_pid_file = self.root / f"{name}.child.pid"
            env = dict(
                os.environ,
                CTRLX_BUILD_QUEUE="1",
                CTRLX_BUILD_CLI=str(fake_cli),
                CTRLX_SOCKET=str(fake_sock),
                CTRLX_BUILD_LEASE_ID="",
                XCODE_VERSION_ACTUAL="",
                TEST_READY_FILE=str(ready),
                TEST_CLEANED_FILE=str(cleaned),
                TEST_CHILD_PID_FILE=str(child_pid_file),
            )
            proc = subprocess.Popen(
                [sys.executable, str(self.helper), *wrapper_args],
                env=env,
                start_new_session=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            try:
                wait_until = time.monotonic() + 5.0
                while not ready.exists() and time.monotonic() < wait_until:
                    time.sleep(0.02)
                self.assertTrue(ready.exists(), f"{name}: fake CLI did not start")
                if use_killpg:
                    os.killpg(proc.pid, sig)
                else:
                    proc.send_signal(sig)
                _, stderr = proc.communicate(timeout=5)
                self.assertEqual(proc.returncode, expected_rc, stderr)
                self.assertTrue(cleaned.exists(), f"{name}: wrapper exited before CLI finished cleanup")
                self.assertEqual(cleaned.read_text(), f"cleaned:{int(sig)}")
                child_pid = int(child_pid_file.read_text().strip())
                with self.assertRaises(ProcessLookupError):
                    os.kill(child_pid, 0)
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()

        # 1. Direct SIGTERM to `queued-build` -> forwards SIGTERM, waits for cleanup, exits 143.
        run_signal_case("queued-sigterm", ["queued-build", "--", "swift", "build"], signal.SIGTERM, False, 143)
        # 2. Process-group SIGINT to `queued-build` -> waits for cleanup without SIGKILLing CLI, exits 130.
        run_signal_case("queued-pg-sigint", ["queued-build", "--", "swift", "build"], signal.SIGINT, True, 130)
        # 3. Direct SIGTERM to `local_build.py run` (`run_child` sibling path) -> forwards SIGTERM, waits for cleanup, exits 143.
        run_signal_case("run-child-sigterm", ["run", "--", str(fake_cli), "build", "run", "--", "true"], signal.SIGTERM, False, 143)

        # 4. P2-5: Full `with_worktree_lock` chain (`outer local_build.py run -> bash -> inner queued-build -> fake CLI`)
        #    MUST forward SIGTERM to the entire subtree and wait for inner CLI cleanup before outer exits!
        chain_script = self.root / "scripts/signal-chain.sh"
        chain_script.write_text(
            '''#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
source "$SCRIPT_DIR/common.sh"
with_worktree_lock "$@"
run_queued_build --label "chain test" -- swift build
''',
            encoding="utf-8",
        )
        chain_script.chmod(0o755)
        chain_ready = self.root / "chain.ready"
        chain_cleaned = self.root / "chain.cleaned"
        chain_child_pid = self.root / "chain.child.pid"
        chain_env = dict(
            os.environ,
            CTRLX_BUILD_QUEUE="1",
            CTRLX_BUILD_CLI=str(fake_cli),
            CTRLX_SOCKET=str(fake_sock),
            CTRLX_BUILD_LEASE_ID="",
            XCODE_VERSION_ACTUAL="",
            TEST_READY_FILE=str(chain_ready),
            TEST_CLEANED_FILE=str(chain_cleaned),
            TEST_CHILD_PID_FILE=str(chain_child_pid),
        )
        chain_proc = subprocess.Popen(
            ["bash", str(chain_script)],
            env=chain_env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            wait_until = time.monotonic() + 5.0
            while not chain_ready.exists() and time.monotonic() < wait_until:
                time.sleep(0.02)
            self.assertTrue(chain_ready.exists(), "chain: fake CLI did not start")
            # Send SIGTERM ONLY to the outermost process (which exec'd `local_build.py run -- bash ...`).
            chain_proc.send_signal(signal.SIGTERM)
            _, stderr = chain_proc.communicate(timeout=5)
            self.assertEqual(chain_proc.returncode, 143, stderr)
            self.assertTrue(chain_cleaned.exists(), "outer with_worktree_lock exited before inner CLI finished cleanup")
            self.assertEqual(chain_cleaned.read_text(), f"cleaned:{int(signal.SIGTERM)}")
            child_pid = int(chain_child_pid.read_text().strip())
            with self.assertRaises(ProcessLookupError):
                os.kill(child_pid, 0)
        finally:
            if chain_proc.poll() is None:
                chain_proc.kill()
                chain_proc.wait()

        # 5. P2-5 (Round 3): Full `with_worktree_lock` chain (`outer local_build.py -> bash -> inner queued-build ->
        #    forwarding CLI -> build child that resets SIGTERM to SIG_DFL on first signal and runs 250ms cleanup`).
        #    Verify BOTH non-TTY and PTY modes deliver SIGTERM ONLY ONCE to the build child so cleanup completes!
        reset_child = self.root / "reset-sigterm-child.py"
        reset_child.write_text(
            '''#!/usr/bin/env python3
import os, signal, sys, time
ready_file, done_file = sys.argv[1], sys.argv[2]
caught = []
def on_term(signum, frame):
    # Reset immediately to SIG_DFL: a duplicate SIGTERM will kill us before 250ms cleanup completes!
    signal.signal(signal.SIGTERM, signal.SIG_DFL)
    caught.append(signum)
signal.signal(signal.SIGTERM, on_term)
with open(ready_file, "w") as f:
    f.write("ready")
deadline = time.monotonic() + 5.0
while not caught and time.monotonic() < deadline:
    time.sleep(0.01)
time.sleep(0.25)
with open(done_file, "w") as f:
    f.write(f"cleanup-ok:{len(caught)}")
sys.exit(143)
''',
            encoding="utf-8",
        )
        reset_child.chmod(0o755)

        forwarding_cli = self.root / "forwarding-ctrlx"
        forwarding_cli.write_text(
            '''#!/usr/bin/env python3
import os, signal, subprocess, sys
args = sys.argv[1:]
if args == ["build", "run", "--help"]:
    print("USAGE: ctrlx build run [--fallback-if-unavailable] -- <command...>")
    sys.exit(0)
sep = args.index("--")
cmd = args[sep + 1:]
proc = subprocess.Popen(cmd, preexec_fn=os.setpgrp)
forwarded = False
def on_sig(signum, frame):
    global forwarded
    if not forwarded:
        forwarded = True
        try:
            os.killpg(proc.pid, signum)
        except ProcessLookupError:
            pass
signal.signal(signal.SIGTERM, on_sig)
signal.signal(signal.SIGINT, on_sig)
rc = proc.wait()
sys.exit(rc if rc >= 0 else 128 - rc)
''',
            encoding="utf-8",
        )
        forwarding_cli.chmod(0o755)

        reset_chain_script = self.root / "scripts/reset-signal-chain.sh"
        reset_chain_script.write_text(
            '''#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
source "$SCRIPT_DIR/common.sh"
with_worktree_lock "$@"
run_queued_build --label "reset chain" -- "$1" "$2" "$3"
''',
            encoding="utf-8",
        )
        reset_chain_script.chmod(0o755)

        for mode in ("non-tty", "pty"):
            with self.subTest(mode=mode):
                ready_f = self.root / f"reset-{mode}.ready"
                done_f = self.root / f"reset-{mode}.done"
                env = dict(
                    os.environ,
                    CTRLX_BUILD_QUEUE="1",
                    CTRLX_BUILD_CLI=str(forwarding_cli),
                    CTRLX_SOCKET=str(fake_sock),
                    CTRLX_BUILD_LEASE_ID="",
                    XCODE_VERSION_ACTUAL="",
                )
                if mode == "pty":
                    master, slave = pty.openpty()
                    stop_drain = threading.Event()
                    def drain():
                        while not stop_drain.is_set():
                            r, _, _ = select.select([master], [], [], 0.05)
                            if r:
                                try:
                                    if not os.read(master, 4096):
                                        break
                                except OSError:
                                    break
                    t_drain = threading.Thread(target=drain, daemon=True)
                    t_drain.start()
                    def attach_ctty():
                        os.setsid()
                        fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
                    p = subprocess.Popen(
                        ["bash", str(reset_chain_script), str(reset_child), str(ready_f), str(done_f)],
                        env=env,
                        stdin=slave, stdout=slave, stderr=slave,
                        preexec_fn=attach_ctty,
                    )
                    os.close(slave)
                    try:
                        wait_until = time.monotonic() + 5.0
                        while not ready_f.exists() and time.monotonic() < wait_until:
                            time.sleep(0.02)
                        self.assertTrue(ready_f.exists(), f"{mode}: child did not start")
                        time.sleep(0.05)
                        p.send_signal(signal.SIGTERM)
                        p.wait(timeout=5)
                    finally:
                        stop_drain.set()
                        t_drain.join(timeout=2)
                        os.close(master)
                    self.assertEqual(p.returncode, 143)
                else:
                    p = subprocess.Popen(
                        ["bash", str(reset_chain_script), str(reset_child), str(ready_f), str(done_f)],
                        env=env,
                        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                        text=True,
                    )
                    try:
                        wait_until = time.monotonic() + 5.0
                        while not ready_f.exists() and time.monotonic() < wait_until:
                            time.sleep(0.02)
                        self.assertTrue(ready_f.exists(), f"{mode}: child did not start")
                        time.sleep(0.05)
                        p.send_signal(signal.SIGTERM)
                        _, stderr = p.communicate(timeout=5)
                        self.assertEqual(p.returncode, 143, stderr)
                    finally:
                        if p.poll() is None:
                            p.kill()
                            p.wait()
                self.assertTrue(done_f.exists(), f"{mode}: duplicate SIGTERM interrupted 250ms cleanup!")
                self.assertEqual(done_f.read_text(), "cleanup-ok:1")


if __name__ == "__main__":
    unittest.main()
