import importlib.util
import json
import os
import re
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("feishu_runtime", Path(__file__).resolve().parents[1] / "feishu-runtime.py")
runtime = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runtime)


class FeishuRuntimeTests(unittest.TestCase):
    def test_embed_phase_has_a_unique_xcode_identity(self):
        project = (runtime.ROOT / "Ctrlx.xcodeproj/project.pbxproj").read_text()
        identity = re.search(r"(\w{24}) /\* Embed Feishu Channel \*/ = ", project).group(1)
        definitions = re.findall(r"^\s*(\w{24}) /\* .*? \*/ = ", project, re.MULTILINE)
        self.assertEqual(definitions.count(identity), 1)
        self.assertEqual(project.count(identity), 2)

    def test_modified_bundle_is_rejected_before_signing(self):
        with tempfile.TemporaryDirectory() as directory:
            build = Path(directory)
            (build / "channel.cjs").write_text("altered")
            (build / "build.json").write_text(json.dumps({"source": "source", "files": {"channel.cjs": "incorrect"}}))
            with patch.object(runtime, "BUILD", build), patch.object(runtime, "fingerprint", return_value="source"), patch.object(runtime.subprocess, "run") as run:
                with self.assertRaisesRegex(RuntimeError, "integrity mismatch"):
                    runtime.verify()
                run.assert_not_called()

    def test_modified_sources_require_a_rebuild(self):
        with tempfile.TemporaryDirectory() as directory:
            build = Path(directory)
            (build / "build.json").write_text(json.dumps({"source": "old", "files": {}}))
            with patch.object(runtime, "BUILD", build), patch.object(runtime, "fingerprint", return_value="new"):
                with self.assertRaisesRegex(RuntimeError, "sources changed"):
                    runtime.verify()

    def test_missing_runtime_blocks_archive_and_stale_incremental_output(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            environment = {"TARGET_BUILD_DIR": directory, "CONTENTS_FOLDER_PATH": "CtrlX.app/Contents", "ACTION": "install"}
            with patch.object(runtime, "BUILD", root / "missing"), patch.dict(os.environ, environment):
                with self.assertRaisesRegex(RuntimeError, "before archiving"):
                    runtime.embed()
                os.environ["ACTION"] = "build"
                (root / "CtrlX.app/Contents/Resources/FeishuChannel").mkdir(parents=True)
                with self.assertRaisesRegex(RuntimeError, "before archiving"):
                    runtime.embed()


if __name__ == "__main__":
    unittest.main()
