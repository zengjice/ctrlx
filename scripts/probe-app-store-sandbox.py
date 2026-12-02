#!/usr/bin/env python3
"""Compare an isolated ad-hoc signed App Sandbox process with an unsandboxed control.

This probes current external-tmux integration, not App Store acceptance or all Host features.
It never connects to the user's tmux socket or reads their configuration.
"""
import argparse
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import uuid


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    root = Path(__file__).resolve().parent.parent
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    tmux = shutil.which("tmux")
    if not tmux:
        parser.error("tmux must already be installed")
    fixture = output / "ungranted.txt"
    fixture.write_text("CtrlX-owned sandbox fixture\n")
    report = {}
    for sandbox in (False, True):
        name = "sandbox" if sandbox else "control"
        bundle_id = f"com.gravtice.ctrlx.store-probe.{uuid.uuid4().hex}"
        app = output / f"{name}.app"
        contents = app / "Contents"
        executable = contents / "MacOS" / "Probe"
        executable.parent.mkdir(parents=True)
        (contents / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": bundle_id, "CFBundleExecutable": "Probe",
            "CFBundlePackageType": "APPL", "CFBundleName": "CtrlX Store Probe", "LSUIElement": True,
            "CFBundleVersion": "1", "CFBundleShortVersionString": "1.0",
        }))
        subprocess.run(["xcrun", "swiftc", str(root / "scripts/fixtures/app-store-sandbox-probe.swift"),
                        "-module-cache-path", str(output / "module-cache"), "-o", str(executable)], check=True)
        sign = ["codesign", "--force", "--sign", "-", "--options", "runtime"]
        if sandbox:
            entitlements = output / "sandbox.entitlements"
            entitlements.write_bytes(plistlib.dumps({"com.apple.security.app-sandbox": True,
                                                     "com.apple.security.network.client": True,
                                                     "com.apple.security.network.server": True,
                                                     "com.apple.security.files.user-selected.read-write": True}))
            sign += ["--entitlements", str(entitlements)]
        subprocess.run(sign + [str(app)], check=True)
        subprocess.run(["codesign", "--verify", "--strict", str(app)], check=True)
        subprocess.run(["open", "-W", "-n", "-g", str(app), "--args", str(fixture), tmux], check=True, timeout=30)
        home = Path.home() / "Library/Containers" / bundle_id / "Data" if sandbox else Path.home()
        result = home / "Library/Caches/CtrlXStoreProbe" / bundle_id / "result.json"
        if not result.is_file():
            raise RuntimeError(f"Probe produced no result: {result}")
        signed = subprocess.run(["codesign", "--display", "--entitlements", "-", "--xml", str(app)], capture_output=True, check=True)
        actual_entitlements = plistlib.loads(signed.stdout) if signed.stdout.strip() else {}
        results = json.loads(result.read_text())
        report[name] = {"bundleID": bundle_id, "sandbox": sandbox, "entitlements": actual_entitlements, "results": results}
        if any(r["label"] == "private-tmux-cleanup" and not r["succeeded"] for r in results):
            raise RuntimeError("Owned tmux server did not stop; preserve the artifact for cleanup")
        if not sandbox and not all(r["succeeded"] for r in results):
            raise RuntimeError(f"Unsandboxed control failed: {results}")
        if sandbox and (actual_entitlements.get("com.apple.security.app-sandbox") is not True or results[0]["succeeded"]):
            raise RuntimeError("Sandbox enforcement could not be confirmed")
        shutil.rmtree(result.parent)
    (output / "report.json").write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n")
    print(json.dumps(report, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        print(f"Probe failed: {error}", file=sys.stderr)
        sys.exit(1)
