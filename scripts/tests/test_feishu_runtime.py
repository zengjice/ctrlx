import importlib.util
import json
import os
import subprocess
import re
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("feishu_runtime", Path(__file__).resolve().parents[1] / "feishu-runtime.py")
runtime = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runtime)


class FeishuRuntimeTests(unittest.TestCase):
    def test_startup_probe_matches_host_jitless_launch_and_offline_eof(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(runtime.subprocess, "run") as run:
            root = Path(directory)
            runtime.verify_startup(root)
            arguments = run.call_args.args[0]
            self.assertEqual(arguments, [str(root / "node"), "--jitless", str(root / "channel.cjs")])
            self.assertEqual(run.call_args.kwargs["input"], b"")
            self.assertTrue(run.call_args.kwargs["check"])
            self.assertEqual(run.call_args.kwargs["timeout"], 15)
            self.assertEqual(set(run.call_args.kwargs["env"]), {"HOME", "LANG"})

    def test_valid_signature_and_hashes_do_not_hide_a_startup_failure(self):
        with tempfile.TemporaryDirectory() as directory:
            build = Path(directory)
            (build / "build.json").write_text(json.dumps({"source": "source", "files": {}}))
            failure = subprocess.CalledProcessError(1, "node", stderr=b"startup failure")
            with patch.object(runtime, "BUILD", build), patch.object(runtime, "fingerprint", return_value="source"), patch.object(runtime.subprocess, "run", side_effect=[None, failure]) as run:
                with self.assertRaises(subprocess.CalledProcessError):
                    runtime.verify()
                self.assertEqual(run.call_count, 2)
                self.assertIn("--jitless", run.call_args.args[0])

    def test_embed_checks_resigned_bytes_before_replacing_the_destination(self):
        for fails in [False, True]:
            with self.subTest(startup_fails=fails), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                build = root / "build"
                build.mkdir()
                for name in ["node", "channel.cjs", "Node-LICENSE", "ThirdPartyNotices.txt", "build.json"]:
                    (build / name).write_text("new " + name)
                destination = root / "CtrlX.app/Contents/Resources/FeishuChannel"
                destination.mkdir(parents=True)
                (destination / "node").write_text("previous node")
                environment = {"TARGET_BUILD_DIR": directory, "CONTENTS_FOLDER_PATH": "CtrlX.app/Contents", "ACTION": "build", "CODE_SIGNING_ALLOWED": "YES", "EXPANDED_CODE_SIGN_IDENTITY": "fixture"}

                def startup(stage):
                    self.assertEqual((stage / "node").read_text(), "new node")
                    self.assertIn("fixture", run.call_args.args[0])
                    if fails:
                        raise RuntimeError("startup failure")

                with patch.object(runtime, "BUILD", build), patch.dict(os.environ, environment), patch.object(runtime, "verify"), patch.object(runtime.subprocess, "run") as run, patch.object(runtime, "verify_startup", side_effect=startup) as probe:
                    if fails:
                        with self.assertRaisesRegex(RuntimeError, "startup failure"):
                            runtime.embed()
                    else:
                        runtime.embed()
                    probe.assert_called_once()
                self.assertEqual((destination / "node").read_text(), "previous node" if fails else "new node")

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
