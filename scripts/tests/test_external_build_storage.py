"""Migration paths, cross-volume publication and cleanup using disposable fixtures."""
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock
import contextlib

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
import local_build as build

SPEC = importlib.util.spec_from_file_location("external_clean_build", SCRIPTS / "clean-build.py")
cleaner = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(cleaner)


class ExternalBuildStorageTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="ctrlx-external-storage-")
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name).resolve()
        self.root = self.directory / "source with spaces"
        self.root.mkdir()
        self.volume = self.directory / "volume"
        self.volume.mkdir()
        self.storage = self.volume / "Host"
        self.storage.mkdir()
        self.bridges = []
        self.marker = self.root / ".build-local/storage-migration.json"
        build._STORAGE_POLICIES.clear()
        self.addCleanup(build._STORAGE_POLICIES.clear)
        self.device = mock.patch.object(build, "_storage_device", return_value=self.volume.stat().st_dev)
        self.device.start()
        self.addCleanup(self.device.stop)
        mounted = mock.patch.object(build.os.path, "ismount", side_effect=lambda p: Path(p) == self.volume)
        mounted.start()
        self.addCleanup(mounted.stop)

    def register(self):
        self.marker.parent.mkdir(parents=True, exist_ok=True)
        self.marker.write_text(json.dumps({
            "schema": 1, "worktree": str(self.root), "volume": str(self.volume),
            "volumeUUID": "test-volume", "storageRoot": str(self.storage), "bridges": self.bridges,
        }))
        self.marker.chmod(0o600)

    def bridge(self, relative, contents=None):
        path = self.root / relative
        target = self.storage / path.relative_to("/")
        path.parent.mkdir(parents=True, exist_ok=True)
        target.parent.mkdir(parents=True, exist_ok=True)
        if contents is None:
            target.mkdir()
        else:
            target.write_bytes(contents)
        path.symlink_to(target)
        self.bridges.append(relative)
        self.register()
        return path, target

    def package(self):
        stage = self.root / ".build-local/staged/CtrlX-3.1.47.dmg"
        stage.parent.mkdir(parents=True)
        stage.write_bytes(b"new package")
        digest = hashlib.sha256(stage.read_bytes()).hexdigest()
        Path(str(stage) + ".sha256").write_text(digest)
        Path(str(stage) + ".manifest.json").write_text(json.dumps({"artifact": stage.name, "sha256": digest}))
        artifact, target = self.bridge("dist/" + stage.name, b"old package")
        for suffix in (".sha256", ".manifest.json"):
            Path(str(artifact) + suffix).write_text("old metadata")
        return stage, artifact, target

    def clean(self, paths):
        with contextlib.redirect_stdout(io.StringIO()):
            cleaner.clean(self.root, paths, True)

    def test_normal_paths_and_parent_escape(self):
        path = self.root / "plain/cache"
        self.assertEqual(build.storage_path(self.root, path), path)
        with self.assertRaises(ValueError):
            build.validate_path(self.root, self.root / "../outside")

    def test_registered_derived_data_supports_build_records_and_writes(self):
        path, target = self.bridge(".build-local/DerivedData")
        record = build.app_record_path(self.root, "macos", "Release")
        self.assertEqual(build.storage_path(self.root, record), target / record.relative_to(path))
        (path / "probe").write_text("on external storage")
        self.assertEqual((target / "probe").read_text(), "on external storage")

    def test_unknown_symlink_remains_rejected(self):
        path = self.root / "unknown"
        path.symlink_to(self.volume)
        with self.assertRaisesRegex(ValueError, "symlink"):
            build.validate_path(self.root, path / "child")

    def test_changed_bridge_and_nested_symlink_are_rejected(self):
        path, target = self.bridge(".build-local/DerivedData")
        (target / "escape").symlink_to(self.root)
        with self.assertRaisesRegex(ValueError, "inside build storage"):
            build.validate_path(self.root, path / "escape/sentinel")
        path.unlink()
        path.symlink_to(self.volume)
        with self.assertRaisesRegex(ValueError, "bridge changed"):
            build.validate_path(self.root, path / "child")

    def test_foreign_registration_and_public_permissions_are_rejected(self):
        path, _ = self.bridge(".build-local/DerivedData")
        policy = json.loads(self.marker.read_text())
        policy["worktree"] = str(self.directory)
        self.marker.write_text(json.dumps(policy))
        with self.assertRaisesRegex(ValueError, "another worktree"):
            build.validate_path(self.root, path / "child")
        self.register()
        self.marker.chmod(0o644)
        with self.assertRaisesRegex(ValueError, "private"):
            build.validate_path(self.root, path / "child")

    def test_unmounted_cached_volume_is_rejected(self):
        path, _ = self.bridge(".build-local/DerivedData")
        build.validate_path(self.root, path / "child")
        with mock.patch.object(build.os.path, "ismount", return_value=False):
            with self.assertRaisesRegex(ValueError, "not mounted"):
                build.validate_path(self.root, path / "child")

    def test_volume_uuid_mismatch_is_rejected(self):
        self.device.stop()
        import plistlib
        with mock.patch.object(build.subprocess, "check_output", return_value=plistlib.dumps({"VolumeUUID": "wrong"})):
            with self.assertRaisesRegex(ValueError, "identity changed"):
                build._storage_device(self.volume, "expected")

    def test_cleaning_a_bridge_frees_data_and_keeps_future_writes_external(self):
        path, target = self.bridge(".build-local/DerivedData")
        (target / "compiled.o").write_text("compiled")
        self.clean([path])
        self.assertTrue(path.is_symlink())
        self.assertEqual(list(target.iterdir()), [])
        (path / "next.o").write_text("next")
        self.assertTrue((target / "next.o").is_file())

    def test_cleaning_parent_reclaims_registered_children(self):
        path, target = self.bridge(".build-local/diagnostics/completed/CtrlX.app")
        (target / "executable").write_text("binary")
        self.clean([path.parent])
        self.assertFalse(target.exists())
        self.assertFalse(path.parent.exists())

    def test_publication_keeps_migrated_payload_external_and_updates_sidecars(self):
        stage, artifact, target = self.package()
        build.publish_package(self.root, stage, artifact)
        self.assertTrue(artifact.is_symlink())
        self.assertEqual(target.read_bytes(), b"new package")
        self.assertFalse(stage.exists())
        self.assertEqual(Path(str(artifact) + ".sha256").read_text(), hashlib.sha256(b"new package").hexdigest())
        self.assertFalse(list(self.directory.rglob(".package-replace.*")))

    def test_mixed_volume_publication_rolls_back_every_destination(self):
        stage, artifact, target = self.package()
        replace = os.replace
        calls = 0
        def fail_once(source, destination):
            nonlocal calls
            calls += 1
            if calls == 2:
                raise OSError("injected sidecar failure")
            return replace(source, destination)
        with mock.patch.object(build.os, "replace", side_effect=fail_once):
            with self.assertRaisesRegex(OSError, "injected"):
                build.publish_package(self.root, stage, artifact)
        self.assertEqual(target.read_bytes(), b"old package")
        self.assertEqual(Path(str(artifact) + ".sha256").read_text(), "old metadata")
        self.assertTrue(stage.exists())
        self.assertFalse(list(self.directory.rglob(".package-replace.*")))

    def test_pruning_includes_registered_package_files(self):
        for number in (1, 2, 3):
            name = f"dist/CtrlX-3.1.{number}.dmg"
            path, target = self.bridge(name, b"package")
            os.utime(target, (number, number))
            for suffix in (".sha256", ".manifest.json"):
                Path(str(path) + suffix).write_text("metadata")
        current = self.root / "dist/CtrlX-3.1.3.dmg"
        targets = cleaner.artifact_targets(self.root, current)
        old = self.root / "dist/CtrlX-3.1.1.dmg"
        self.assertIn(old, targets)
        self.clean(targets)
        self.assertFalse(old.exists())
        self.assertTrue(current.exists())

    def native_invalidation(self, path, digest):
        script = (SCRIPTS / "build-agent-browser.sh").read_text()
        if "PY_STORAGE" not in script:
            self.skipTest("This worktree does not invalidate the native cache this way")
        code = script.split("<<'PY_STORAGE'", 1)[1].split("\nPY_STORAGE", 1)[0]
        with mock.patch.object(sys, "argv", ["fixture", str(self.root), str(path), digest]):
            exec(compile(code, "native-cache-invalidation-fixture", "exec"), {})

    def test_native_sdk_invalidation_preserves_bridge_and_matching_cache(self):
        path, target = self.bridge(".build-local/agent-browser")
        (target / ".cef-sdk-framework.sha256").write_text("current\n")
        (target / "compiled.o").write_text("compiled")
        self.native_invalidation(path, "current")
        self.assertTrue((target / "compiled.o").exists())
        self.native_invalidation(path, "changed")
        self.assertTrue(path.is_symlink())
        self.assertEqual(list(target.iterdir()), [])

    def test_native_sdk_invalidation_rejects_unregistered_link(self):
        path = self.root / ".build-local/agent-browser"
        path.parent.mkdir()
        path.symlink_to(self.volume)
        sentinel = self.volume / "keep"
        sentinel.write_text("preserve")
        with self.assertRaisesRegex(ValueError, "symlink"):
            self.native_invalidation(path, "changed")
        self.assertEqual(sentinel.read_text(), "preserve")


if __name__ == "__main__":
    unittest.main()
