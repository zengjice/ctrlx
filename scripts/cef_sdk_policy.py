#!/usr/bin/env python3
"""Playback-verified CEF SDK allowlist and framework fingerprint checks."""
import argparse
import hashlib
import os
from pathlib import Path
import re
import struct
import sys
import uuid


PINNED_CEF_VERSION = "152.0.8+g1ce985c+chromium-152.0.7977.134"
PINNED_CEF_COMMIT = "1ce985cb23056548b9cc51483bbef4faf68b1cd3"

# Allowlist of CEF frameworks verified by CtrlxPackage/AgentBrowser/tests/media_playback.py
# (VP9, H.264 MP4, H.264+AAC MP4, fragmented H.264/AAC MSE) plus extension CORS checks.
# Add a new entry only after rebuilding with proprietary_codecs=true ffmpeg_branding="Chrome"
# and passing isolated playback acceptance.
VERIFIED_CODEC_FRAMEWORKS = (
    {
        "version": PINNED_CEF_VERSION,
        "commit": PINNED_CEF_COMMIT,
        "uuid": "4C4C4444-5555-3144-A11A-CBA62EA5EFA9",
        "sha256": "38e0805ed9c7890e76db1a21b3ca27df065a1eed5d4ed91c0ccc47ba7aac246f",
        "label": "ctrlx_h264_minimal",
    },
)

REQUIRED_SDK_ENTRIES = (
    "include/cef_version.h",
    "cmake/FindCEF.cmake",
    "libcef_dll/CMakeLists.txt",
    "Release/Chromium Embedded Framework.framework/Chromium Embedded Framework",
    "LICENSE.txt",
    "CREDITS.html",
)

MH_MAGIC = 0xFEEDFACE
MH_MAGIC_64 = 0xFEEDFACF
FAT_MAGIC = 0xCAFEBABE
FAT_MAGIC_64 = 0xCAFEBABF
LC_UUID = 0x1B


def sha256_file(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def _parse_macho_slice_uuids(stream, offset):
    stream.seek(offset)
    header = stream.read(32)
    if len(header) < 28:
        return []
    magic = struct.unpack_from("<I", header, 0)[0]
    if magic == MH_MAGIC_64:
        if len(header) < 32:
            return []
        ncmds, sizeofcmds = struct.unpack_from("<II", header, 16)
        cmd_offset = offset + 32
    elif magic == MH_MAGIC:
        ncmds, sizeofcmds = struct.unpack_from("<II", header, 16)
        cmd_offset = offset + 28
    else:
        return []
    if sizeofcmds > 16 * 1024 * 1024:
        return []
    stream.seek(cmd_offset)
    commands = stream.read(sizeofcmds)
    uuids = []
    pos = 0
    for _ in range(ncmds):
        if pos + 8 > len(commands):
            break
        cmd, cmdsize = struct.unpack_from("<II", commands, pos)
        if cmdsize < 8 or pos + cmdsize > len(commands):
            break
        if cmd == LC_UUID and cmdsize >= 24:
            uuids.append(str(uuid.UUID(bytes=commands[pos + 8:pos + 24])).upper())
        pos += cmdsize
    return uuids


def extract_macho_uuids(path):
    """Extract Mach-O LC_UUID values from a thin or fat binary without external tools."""
    with Path(path).open("rb") as stream:
        prefix = stream.read(8)
        if len(prefix) < 8:
            return []
        magic_be = struct.unpack_from(">I", prefix, 0)[0]
        if magic_be in (FAT_MAGIC, FAT_MAGIC_64):
            nfat = struct.unpack_from(">I", prefix, 4)[0]
            if nfat > 32:
                return []
            entry_size = 20 if magic_be == FAT_MAGIC else 32
            table = stream.read(nfat * entry_size)
            uuids = []
            for index in range(nfat):
                base = index * entry_size
                if base + entry_size > len(table):
                    break
                if magic_be == FAT_MAGIC:
                    slice_offset = struct.unpack_from(">I", table, base + 8)[0]
                else:
                    slice_offset = struct.unpack_from(">Q", table, base + 8)[0]
                uuids.extend(_parse_macho_slice_uuids(stream, slice_offset))
            return uuids
        return _parse_macho_slice_uuids(stream, 0)


def read_xcconfig_value(path, key):
    config = Path(path)
    if not config.is_file():
        return ""
    value = ""
    pattern = re.compile(rf"^\s*{re.escape(key)}\s*=\s*(.*)$")
    for raw_line in config.read_text(encoding="utf-8", errors="replace").splitlines():
        match = pattern.match(raw_line)
        if not match:
            continue
        candidate = re.sub(r"\s*//.*$", "", match.group(1)).strip()
        if len(candidate) >= 2 and candidate[0] == candidate[-1] and candidate[0] in ("'", '"'):
            candidate = candidate[1:-1].strip()
        value = candidate
    return value


def locate_framework_binary(path):
    target = Path(path)
    candidates = (
        target,
        target / "Versions/A/Chromium Embedded Framework",
        target / "Chromium Embedded Framework",
        target / "Frameworks/Chromium Embedded Framework.framework/Versions/A/Chromium Embedded Framework",
        target / "Frameworks/Chromium Embedded Framework.framework/Chromium Embedded Framework",
        target / "Contents/Frameworks/Chromium Embedded Framework.framework/Versions/A/Chromium Embedded Framework",
        target / "Contents/Frameworks/Chromium Embedded Framework.framework/Chromium Embedded Framework",
        target / "Release/Chromium Embedded Framework.framework/Chromium Embedded Framework",
    )
    for candidate in candidates:
        if candidate.is_file():
            return candidate
    raise ValueError(f"Chromium Embedded Framework binary not found under: {target}")


def read_sdk_pins(sdk_root):
    header = Path(sdk_root) / "include/cef_version.h"
    text = header.read_text(encoding="utf-8", errors="replace")
    version_match = re.search(r'^#define\s+CEF_VERSION\s+"([^"]+)"', text, re.MULTILINE)
    commit_match = re.search(r'^#define\s+CEF_COMMIT_HASH\s+"([^"]+)"', text, re.MULTILINE)
    return (
        version_match.group(1) if version_match else "",
        commit_match.group(1) if commit_match else "",
    )


def _reject_minimal_override_for_release(distribution, allow_minimal):
    if distribution == "developer-id" and allow_minimal:
        raise ValueError(
            "CTRLX_CEF_ALLOW_MINIMAL_CODECS=1 is not permitted for formal Developer ID releases. "
            "Configure CTRLX_CEF_SDK_ROOT with a playback-verified H.264/AAC CEF SDK."
        )


def _allowed_uuids():
    return {entry["uuid"].upper(): entry for entry in VERIFIED_CODEC_FRAMEWORKS}


def verify_sdk(sdk_path, distribution="local", allow_minimal=False):
    _reject_minimal_override_for_release(distribution, allow_minimal)
    sdk = Path(sdk_path)
    if not sdk.is_dir():
        raise ValueError(f"CEF_SDK_ROOT is not a directory: {sdk}")
    sdk = sdk.resolve()
    for required in REQUIRED_SDK_ENTRIES:
        if not (sdk / required).exists():
            raise ValueError(f"CEF SDK is missing {required}: {sdk}")
    version, commit = read_sdk_pins(sdk)
    if version != PINNED_CEF_VERSION:
        raise ValueError(f"CEF SDK version mismatch: expected {PINNED_CEF_VERSION}, found {version}")
    if commit != PINNED_CEF_COMMIT:
        raise ValueError(f"CEF SDK commit mismatch: expected {PINNED_CEF_COMMIT}, found {commit}")
    binary = sdk / "Release/Chromium Embedded Framework.framework/Chromium Embedded Framework"
    framework_sha = sha256_file(binary)
    uuids = extract_macho_uuids(binary)
    framework_uuid = uuids[0] if uuids else ""
    matched = next(
        (
            entry for entry in VERIFIED_CODEC_FRAMEWORKS
            if entry["version"] == version
            and entry["commit"] == commit
            and entry["sha256"].lower() == framework_sha.lower()
            and entry["uuid"].upper() in uuids
        ),
        None,
    )
    if matched is None:
        detail = (
            f"CEF SDK framework is not in the playback-verified H.264/AAC allowlist "
            f"(sdk={sdk}, uuid={framework_uuid or 'none'}, sha256={framework_sha}). "
            f"Point CTRLX_CEF_SDK_ROOT at a media_playback.py-verified H.264/AAC CEF SDK"
        )
        if distribution == "developer-id":
            raise ValueError(detail + ".")
        if not allow_minimal:
            raise ValueError(
                detail + ", or set CTRLX_CEF_ALLOW_MINIMAL_CODECS=1 for a degraded local build."
            )
        print(f"WARNING: {detail}; continuing because CTRLX_CEF_ALLOW_MINIMAL_CODECS=1.", file=sys.stderr)
    return {
        "sdk": str(sdk),
        "version": version,
        "commit": commit,
        "sha256": framework_sha,
        "uuid": framework_uuid,
        "verified": matched is not None,
    }


def verify_framework(framework_path, expected_uuid="", distribution="local", allow_minimal=False):
    _reject_minimal_override_for_release(distribution, allow_minimal)
    binary = locate_framework_binary(framework_path)
    uuids = extract_macho_uuids(binary)
    framework_uuid = uuids[0] if uuids else ""
    if expected_uuid:
        expected = expected_uuid.strip().upper()
        if expected not in uuids:
            raise ValueError(
                f"Embedded CEF framework UUID mismatch at {binary}: "
                f"expected {expected}, found {framework_uuid or 'none'}."
            )
    allowed = _allowed_uuids()
    matched = next((allowed[item] for item in uuids if item in allowed), None)
    if matched is None:
        detail = (
            f"Embedded CEF framework at {binary} is not in the playback-verified H.264/AAC allowlist "
            f"(uuid={framework_uuid or 'none'})"
        )
        if distribution == "developer-id":
            raise ValueError(detail + ". Formal releases require a playback-verified H.264/AAC CEF SDK.")
        if not allow_minimal:
            raise ValueError(
                detail + ". Rebuild with a verified H.264/AAC CEF SDK or set CTRLX_CEF_ALLOW_MINIMAL_CODECS=1 for a degraded local build."
            )
        print(f"WARNING: {detail}; continuing because CTRLX_CEF_ALLOW_MINIMAL_CODECS=1.", file=sys.stderr)
    return {
        "binary": str(binary),
        "uuid": framework_uuid,
        "verified": matched is not None,
    }


def resolve_sdk(repo_root, sdk_env="", distribution="local", allow_minimal=False):
    _reject_minimal_override_for_release(distribution, allow_minimal)
    sdk_override = (sdk_env or "").strip()
    if not sdk_override:
        sdk_override = read_xcconfig_value(Path(repo_root) / "Config/Local-macOS.xcconfig", "CTRLX_CEF_SDK_ROOT")
    if not sdk_override:
        if distribution == "developer-id":
            raise ValueError(
                "Formal releases require CTRLX_CEF_SDK_ROOT pointing to a playback-verified H.264/AAC CEF SDK "
                "(set in the release environment or Config/Local-macOS.xcconfig)."
            )
        if not allow_minimal:
            raise ValueError(
                "Missing CTRLX_CEF_SDK_ROOT. Configure CTRLX_CEF_SDK_ROOT in Config/Local-macOS.xcconfig "
                "with a playback-verified H.264/AAC CEF SDK, or set CTRLX_CEF_ALLOW_MINIMAL_CODECS=1 "
                "for a degraded local build using Spotify's minimal CEF SDK."
            )
        print(
            "WARNING: CTRLX_CEF_SDK_ROOT is unset; falling back to Spotify minimal CEF SDK "
            "(no H.264/AAC proprietary codecs) because CTRLX_CEF_ALLOW_MINIMAL_CODECS=1.",
            file=sys.stderr,
        )
        return None
    return verify_sdk(sdk_override, distribution=distribution, allow_minimal=allow_minimal)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)

    for name in ("resolve-sdk", "verify-sdk", "verify-framework"):
        sub = subparsers.add_parser(name)
        sub.add_argument("--distribution", choices=("local", "developer-id"), default="local")
        sub.add_argument("--allow-minimal", action="store_true")
        if name == "resolve-sdk":
            sub.add_argument("--repo", required=True)
            sub.add_argument("--sdk-env", default="")
        elif name == "verify-sdk":
            sub.add_argument("--sdk", required=True)
            sub.add_argument("--print-uuid", action="store_true")
        else:
            sub.add_argument("--framework", required=True)
            sub.add_argument("--expected-uuid", default="")
            sub.add_argument("--print-uuid", action="store_true")

    args = parser.parse_args()
    try:
        if args.command == "resolve-sdk":
            result = resolve_sdk(
                args.repo,
                sdk_env=args.sdk_env,
                distribution=args.distribution,
                allow_minimal=args.allow_minimal,
            )
            if result is not None:
                print(result["sdk"])
        elif args.command == "verify-sdk":
            result = verify_sdk(
                args.sdk,
                distribution=args.distribution,
                allow_minimal=args.allow_minimal,
            )
            if args.print_uuid:
                print(result["uuid"])
        else:
            result = verify_framework(
                args.framework,
                expected_uuid=args.expected_uuid,
                distribution=args.distribution,
                allow_minimal=args.allow_minimal,
            )
            if args.print_uuid:
                print(result["uuid"])
    except (OSError, ValueError) as error:
        print(f"ERROR: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
