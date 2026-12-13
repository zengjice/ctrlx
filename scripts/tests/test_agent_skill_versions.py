import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest


spec = importlib.util.spec_from_file_location("skill_versions", Path(__file__).resolve().parents[1] / "check-agent-skill-versions.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class SkillVersions(unittest.TestCase):
    def test_changed_payload_requires_versions_but_not_independent_hooks(self):
        with tempfile.TemporaryDirectory(prefix="ctrlx-skill-version-") as temporary:
            root = Path(temporary)
            def git(*args):
                subprocess.run(["git", "-C", str(root), *args], check=True, capture_output=True)
            git("init")
            for name in module.PACKAGES:
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(json.dumps({"version": "1.0.0"}))
            skill = root / "plugin/ctrlx/skills/example/SKILL.md"
            skill.parent.mkdir(parents=True)
            skill.write_text("Original skill")
            git("add", ".")
            git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-m", "fixture")
            self.assertEqual(module.check(root, "HEAD"), [])
            skill.write_text("Changed behavior")
            self.assertEqual(len(module.check(root, "HEAD")), len(module.PACKAGES))
            for name in module.PACKAGES:
                (root / name).write_text(json.dumps({"version": "1.0.1"}))
            self.assertEqual(module.check(root, "HEAD"), [])
            (root / module.PACKAGES[0]).write_text(json.dumps({"version": "0.9.9"}))
            self.assertEqual(len(module.check(root, "HEAD")), 1)


if __name__ == "__main__":
    unittest.main()
