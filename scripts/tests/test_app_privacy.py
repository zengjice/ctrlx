import importlib.util
import json
from pathlib import Path
import plistlib
import shutil
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("app_privacy", ROOT / "scripts/check-app-privacy.py")
privacy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(privacy)


class AppPrivacyTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.app = Path(self.directory.name) / "CtrlX.app"
        for bundle, source in privacy.MANIFESTS.items():
            target = self.app / bundle / "PrivacyInfo.xcprivacy"
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / source, target)
        policy = self.app / "CtrlxPackage_CtrlxCommon.bundle/PrivacyPolicy.json"
        policy.parent.mkdir()
        shutil.copy2(ROOT / "CtrlxPackage/Sources/CtrlxCommon/Resources/PrivacyPolicy.json", policy)

    def test_complete_build(self):
        privacy.verify(self.app, ROOT)

    def test_empty_sdk_api_array_is_prepared_without_changing_declarations(self):
        data = {"NSPrivacyTracking": False, "NSPrivacyTrackingDomains": [],
                "NSPrivacyAccessedAPITypes": [], "NSPrivacyCollectedDataTypes": []}
        manifests = []
        for bundle in privacy.MANIFESTS:
            manifest = self.app / bundle / "swift-crypto_Crypto.bundle/PrivacyInfo.xcprivacy"
            manifest.parent.mkdir()
            manifest.write_bytes(plistlib.dumps(data))
            manifests.append(manifest)
        with self.assertRaisesRegex(ValueError, "Empty required-reason API array"):
            privacy.verify(self.app, ROOT)
        privacy.prepare_swift_crypto(self.app)
        privacy.verify(self.app, ROOT)
        expected = {k: v for k, v in data.items() if k != "NSPrivacyAccessedAPITypes"}
        for manifest in manifests:
            self.assertEqual(plistlib.loads(manifest.read_bytes()), expected)
        privacy.prepare_swift_crypto(self.app)
        privacy.verify(self.app, ROOT)

    def test_changed_sdk_declarations_require_review(self):
        manifest = self.app / "swift-crypto_Crypto.bundle/PrivacyInfo.xcprivacy"
        manifest.parent.mkdir()
        data = {"NSPrivacyAccessedAPITypes": [], "NSPrivacyTracking": True}
        manifest.write_bytes(plistlib.dumps(data))
        with self.assertRaisesRegex(ValueError, "declarations changed"):
            privacy.prepare_swift_crypto(self.app)
        self.assertEqual(plistlib.loads(manifest.read_bytes()), data)

    def test_missing_extension_manifest_is_rejected(self):
        (self.app / "PlugIns/CtrlxShareExtension.appex/PrivacyInfo.xcprivacy").unlink()
        with self.assertRaisesRegex(ValueError, "Missing privacy manifest"):
            privacy.verify(self.app, ROOT)

    def test_stale_declarations_are_rejected(self):
        manifest = self.app / "PrivacyInfo.xcprivacy"
        data = plistlib.loads(manifest.read_bytes())
        data["NSPrivacyCollectedDataTypes"] = []
        manifest.write_bytes(plistlib.dumps(data))
        with self.assertRaisesRegex(ValueError, "differs from reviewed source"):
            privacy.verify(self.app, ROOT)

    def test_policy_must_be_present_and_current(self):
        policy = self.app / "CtrlxPackage_CtrlxCommon.bundle/PrivacyPolicy.json"
        policy.write_text(json.dumps({"title": "Old policy"}))
        with self.assertRaisesRegex(ValueError, "differs from the reviewed"):
            privacy.verify(self.app, ROOT)
        policy.unlink()
        with self.assertRaisesRegex(ValueError, "Expected one bundled privacy policy"):
            privacy.verify(self.app, ROOT)
