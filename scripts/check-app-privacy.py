#!/usr/bin/env python3
"""Prepare and verify an iOS build's reviewed privacy resources.

This checks packaging, not the legal applicability of declarations or App Store acceptance.
"""
import argparse
import json
from pathlib import Path
import plistlib
import sys


MANIFESTS = {
    "": "Ctrlx/PrivacyInfo.xcprivacy",
    "PlugIns/CtrlxShareExtension.appex": "CtrlxShareExtension/PrivacyInfo.xcprivacy",
    "PlugIns/CtrlxNotificationExtension.appex": "CtrlxNotificationExtension/PrivacyInfo.xcprivacy",
}


def prepare_swift_crypto(app):
    # swift-crypto 4.5.1 ships an empty API array; Apple TN3181 requires omitting it.
    # Only adjust the generated resource before signing, never dependency checkouts.
    expected = {
        "NSPrivacyTracking": False,
        "NSPrivacyTrackingDomains": [],
        "NSPrivacyAccessedAPITypes": [],
        "NSPrivacyCollectedDataTypes": [],
    }
    for manifest in app.rglob("swift-crypto_Crypto.bundle/PrivacyInfo.xcprivacy"):
        data = plistlib.loads(manifest.read_bytes())
        if data.get("NSPrivacyAccessedAPITypes") != []:
            continue
        if data != expected:
            raise ValueError(f"swift-crypto privacy declarations changed; review before preparing: {manifest}")
        del data["NSPrivacyAccessedAPITypes"]
        manifest.write_bytes(plistlib.dumps(data))
        print(f"Prepared swift-crypto privacy manifest: {manifest}")


def verify(app, root):
    for bundle, source in MANIFESTS.items():
        actual = app / bundle / "PrivacyInfo.xcprivacy"
        if not actual.is_file():
            raise ValueError(f"Missing privacy manifest: {actual}")
        if plistlib.loads(actual.read_bytes()) != plistlib.loads((root / source).read_bytes()):
            raise ValueError(f"Privacy manifest differs from reviewed source: {actual}")
    policies = list(app.glob("*CtrlxCommon*.bundle/PrivacyPolicy.json"))
    if len(policies) != 1:
        raise ValueError(f"Expected one bundled privacy policy in {app}; found {len(policies)}")
    source = root / "CtrlxPackage/Sources/CtrlxCommon/Resources/PrivacyPolicy.json"
    if json.loads(policies[0].read_text()) != json.loads(source.read_text()):
        raise ValueError("Bundled privacy policy differs from the reviewed website/app text")
    for manifest in app.rglob("PrivacyInfo.xcprivacy"):
        if plistlib.loads(manifest.read_bytes()).get("NSPrivacyAccessedAPITypes") == []:
            raise ValueError(f"Empty required-reason API array in bundled manifest: {manifest}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", required=True, type=Path)
    parser.add_argument("--prepare", action="store_true", help="Remove the known swift-crypto empty API key before signing")
    args = parser.parse_args()
    try:
        if args.prepare:
            prepare_swift_crypto(args.app)
        verify(args.app, Path(__file__).resolve().parent.parent)
    except (OSError, ValueError, plistlib.InvalidFileException) as error:
        print(f"Privacy resource verification failed: {error}", file=sys.stderr)
        return 1
    print("Privacy manifests and shared policy match reviewed sources.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
