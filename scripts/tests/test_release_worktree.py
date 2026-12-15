"""Exercise registration, switching, and cleanup in disposable Git repositories."""
import fcntl
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parents[1]


class ReleaseWorktreeTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="ctrlx release ")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.release = self.root / ".worktrees/release"
        self.git("init", "-q", "-b", "main")
        (self.root / ".gitignore").write_text("/.worktrees/\n.build-local/\ndist/\n.env.local\n__pycache__/\n")
        (self.root / "scripts").mkdir()
        for name in ("local_build.py", "clean-build.py", "release-worktree.py"):
            shutil.copy2(SCRIPTS / name, self.root / "scripts" / name)
        self.commit("first")
        self.git("tag", "v1")
        self.commit("second")

    def git(self, *args, root=None):
        return subprocess.check_output(["git", "-C", root or self.root, "-c", "user.name=Test",
                                        "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false",
                                        *args], text=True, stderr=subprocess.PIPE).strip()

    def commit(self, value, root=None):
        (root or self.root).joinpath("version").write_text(value)
        self.git("add", ".", root=root)
        self.git("commit", "-qm", value, root=root)

    def invoke(self, *args, root=None, success=True, script="release-worktree.py"):
        result = subprocess.run([sys.executable, (root or self.root) / "scripts" / script, *args],
                                text=True, capture_output=True, timeout=10)
        self.assertEqual(result.returncode == 0, success, result)
        return result.stdout.strip() if success else result.stderr

    def test_persistent_checkout_keeps_cache_across_revisions_and_idle_cleanup(self):
        draft = self.root / "version"
        draft.write_text("uncommitted")
        self.assertEqual(self.invoke("--prepare", "v1"), str(self.release))
        retained = []
        for relative in ("DerivedData/macOS/CompilationCache.noindex/entry", "DerivedData/iOS/ModuleCache.noindex/entry",
                         "DerivedData/macOS/Build/Intermediates.noindex/entry", "SourcePackages/checkouts/code",
                         "agent-browser/Embedded/helper", "device-installer/build.json"):
            path = self.release / ".build-local" / relative
            path.parent.mkdir(parents=True)
            path.write_text("cached")
            retained.append(path)
        other = self.release / ".build-local/DerivedData/E2E/ModuleCache.noindex"
        other.mkdir(parents=True)
        self.assertEqual(self.invoke("--prepare", "main", root=self.release), str(self.release))
        self.assertEqual((self.release / "version").read_text(), "second")
        self.assertEqual(draft.read_text(), "uncommitted")
        for args in (["idle"], ["idle", "--yes"]):
            log = self.invoke(*args, root=self.release, script="clean-build.py")
            self.assertIn("Keeping persistent", log)
            self.assertNotIn("CompilationCache.noindex", log)
        self.assertFalse(other.exists())
        self.assertTrue(all(p.read_text() == "cached" for p in retained))

    def test_adoption_requires_explicit_clean_detached_checkout_and_keeps_its_path(self):
        old = self.root / ".worktrees/release-1"
        self.git("worktree", "add", "--detach", old, "v1")
        self.invoke("--adopt", "../primary", success=False)
        note = old / "note"
        note.touch()
        self.invoke("--adopt", old.name, success=False)
        note.unlink()
        self.assertEqual(self.invoke("--adopt", old.name), str(old))
        self.assertEqual(self.invoke("--path"), str(old))
        self.assertEqual(self.invoke("--prepare", "main"), str(old))
        self.assertFalse(self.release.exists())
        self.assertIn("locked CtrlX persistent release", self.git("worktree", "list", "--porcelain"))
        self.invoke("--adopt", "release-2", success=False)

    def test_never_takes_over_an_existing_worktree_or_branch(self):
        self.git("worktree", "add", "-b", "other", self.release)
        self.invoke("--prepare", "v1", success=False)
        self.invoke("--adopt", "release", success=False)
        self.assertEqual(self.git("branch", "--show-current", root=self.release), "other")
        self.assertFalse((self.release / ".build-local").exists())

    def test_refuses_busy_dirty_and_unreferenced_release(self):
        self.invoke("--prepare", "v1")
        for relative in (".build-local/operation.lock", "dist/qcloud-release/1.0.0/publish.lock"):
            path = self.release / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            with path.open("a") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                self.invoke("--prepare", "main", success=False)
                self.assertEqual((self.release / "version").read_text(), "first")
        (self.release / "version").write_text("draft")
        self.invoke("--prepare", "main", success=False)
        self.assertEqual((self.release / "version").read_text(), "draft")
        self.commit("unpublished", root=self.release)
        self.invoke("--prepare", "main", success=False)
        self.assertEqual((self.release / "version").read_text(), "unpublished")

    def test_switch_keeps_ignored_local_configuration(self):
        self.invoke("--prepare", "v1")
        config = self.release / ".env.local"
        config.write_text("local")
        (self.root / ".env.local").write_text("incoming")
        self.git("add", "-f", ".env.local")
        self.commit("incoming config")
        self.invoke("--prepare", "main", success=False)
        self.assertEqual(config.read_text(), "local")


if __name__ == "__main__":
    unittest.main()
