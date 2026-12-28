#!/bin/bash
# Builds the embedded runtime and sandboxed helpers; never installs or starts CtrlX.
set -euo pipefail
AB_REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT_DIR="$AB_REPO/scripts"
source "$SCRIPT_DIR/common.sh"
with_worktree_lock "$@"
AB_BUILD="$AB_REPO/.build-local/agent-browser"
AB_CACHE="$AB_REPO/.build-local/cef-browser-probe"
AB_VERSION='152.0.8+g1ce985c+chromium-152.0.7977.134'
AB_COMMIT='1ce985cb23056548b9cc51483bbef4faf68b1cd3'
AB_ARCHIVE="cef_binary_${AB_VERSION}_macosarm64_minimal.tar.bz2"
AB_SHA='3bb9859cb8d3ea60b542023cdd75d10c037fbe21fd544dc6ccb790ad22d1759e'
AB_SDK="$AB_CACHE/sdk/${AB_ARCHIVE%.tar.bz2}"
AB_OUTPUT="$AB_BUILD/Embedded"
[[ "$(uname -m)" == arm64 ]] || { echo 'Agent Browser currently requires Apple Silicon.' >&2; exit 1; }
command -v cmake >/dev/null || { echo 'CMake is required.' >&2; exit 1; }

AB_DISTRIBUTION="local"
if [[ "${CTRLX_MAC_DISTRIBUTION:-}" == developer-id ]]; then
  AB_DISTRIBUTION="developer-id"
fi
AB_POLICY_FLAGS=(--distribution "$AB_DISTRIBUTION")
if [[ "${CTRLX_CEF_ALLOW_MINIMAL_CODECS:-}" == 1 ]]; then
  AB_POLICY_FLAGS+=(--allow-minimal)
fi

AB_SDK_RESOLVED="$(python3 "$SCRIPT_DIR/cef_sdk_policy.py" resolve-sdk \
  --repo "$AB_REPO" \
  --sdk-env "${CTRLX_CEF_SDK_ROOT:-}" \
  "${AB_POLICY_FLAGS[@]}")"
if [[ -n "$AB_SDK_RESOLVED" ]]; then
  AB_SDK="$AB_SDK_RESOLVED"
else
  mkdir -p "$AB_CACHE/downloads" "$AB_CACHE/sdk"
  if [[ ! -f "$AB_CACHE/downloads/$AB_ARCHIVE" ]]; then
    curl --fail --location --retry 2 --connect-timeout 15 --max-time 600 \
      -o "$AB_CACHE/downloads/$AB_ARCHIVE.part" "https://cef-builds.spotifycdn.com/${AB_ARCHIVE//+/%2B}"
    [[ "$(shasum -a 256 "$AB_CACHE/downloads/$AB_ARCHIVE.part" | awk '{print $1}')" == "$AB_SHA" ]] || exit 1
    mv "$AB_CACHE/downloads/$AB_ARCHIVE.part" "$AB_CACHE/downloads/$AB_ARCHIVE"
  fi
  [[ "$(shasum -a 256 "$AB_CACHE/downloads/$AB_ARCHIVE" | awk '{print $1}')" == "$AB_SHA" ]] || { echo 'CEF checksum mismatch.' >&2; exit 1; }
  if [[ ! -f "$AB_SDK/include/cef_version.h" ]]; then
    tar -xjf "$AB_CACHE/downloads/$AB_ARCHIVE" -C "$AB_CACHE/sdk"
  fi
fi
AB_SDK_UUID="$(python3 "$SCRIPT_DIR/cef_sdk_policy.py" verify-sdk \
  --sdk "$AB_SDK" \
  --print-uuid \
  "${AB_POLICY_FLAGS[@]}")"

browser_digest() {
  python3 - "$AB_REPO" "$AB_OUTPUT" "$AB_SDK" "$@" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

repo, output, sdk = map(Path, sys.argv[1:4])
copy_inputs = sys.argv[4] == "sdk"
if copy_inputs:
    binary, binary_sha = Path(sys.argv[5]), sys.argv[6]
    tools = []
    inputs = [binary.parent, sdk / "LICENSE.txt", sdk / "CREDITS.html"]
else:
    tools = [subprocess.check_output(cmd, text=True) for cmd in (
        ["cmake", "--version"], ["xcrun", "clang", "--version"], ["xcrun", "--sdk", "macosx", "--show-sdk-build-version"])]
    inputs = [repo / "scripts" / name for name in ("build-agent-browser.sh", "cef_sdk_policy.py", "prepare-agent-browser-engine.sh", "macos_signing.py")]
    inputs += [repo / "CtrlxPackage/AgentBrowser", repo / "CtrlxPackage/Sources/CtrlxBrowserBridge/include",
               sdk / "include", sdk / "libcef_dll", sdk / "cmake", output]

entries = []
def add(path):
    # CMake copies SDK link targets. The signed output keeps its versioned symlinks.
    if not copy_inputs and path.is_symlink():
        value = ["link", os.readlink(path)]
    elif path.is_dir():
        if copy_inputs:
            entries.append((str(path), ["directory", path.stat().st_mode]))
        for child in sorted(path.iterdir()):
            add(child)
        return
    elif copy_inputs and path == binary:
        value = [path.stat().st_mode, binary_sha]
    elif path.is_file():
        digest = hashlib.sha256()
        with path.open("rb") as source:
            for block in iter(lambda: source.read(1024 * 1024), b""):
                digest.update(block)
        value = [path.stat().st_mode, digest.hexdigest()]
    else:
        return
    entries.append((str(path), value))

for path in inputs:
    add(path)
print(hashlib.sha256(json.dumps([sys.argv[4:], tools, entries]).encode()).hexdigest())
PY
}

# CMake copies the framework and notices only when browser_runtime links.
# Invalidate the native build before considering a signed cache hit.
AB_SDK_FRAMEWORK="$AB_SDK/Release/Chromium Embedded Framework.framework/Chromium Embedded Framework"
AB_SDK_FRAMEWORK_SHA="$(shasum -a 256 "$AB_SDK_FRAMEWORK" | awk '{print $1}')"
AB_SDK_DIGEST="$(browser_digest sdk "$AB_SDK_FRAMEWORK" "$AB_SDK_FRAMEWORK_SHA")"
AB_SDK_STAMP="$AB_BUILD/.cef-sdk-framework.sha256"
if [[ -d "$AB_BUILD" ]]; then
  python3 - "$AB_REPO" "$AB_BUILD" "$AB_SDK_DIGEST" <<'PY_STORAGE'
from pathlib import Path
import sys
root, build = map(Path, sys.argv[1:3])
sys.path.insert(0, str(root / "scripts"))
from local_build import remove_build_path, validate_path, worktree_lock
with worktree_lock(root):
    validate_path(root, build)
    stamp = build / ".cef-sdk-framework.sha256"
    if not stamp.is_file() or stamp.read_text().strip() != sys.argv[3]:
        remove_build_path(root, build)
PY_STORAGE
fi
AB_IDENTITY="${CTRLX_AGENT_BROWSER_SIGN_IDENTITY:-${EXPANDED_CODE_SIGN_IDENTITY:-}}"
if [[ -z "$AB_IDENTITY" ]]; then
  AB_IDENTITY="$(security find-identity -v -p codesigning | awk '/"Apple Development:/{print $2; exit}')"
fi
[[ -n "$AB_IDENTITY" ]] || { echo 'No signing identity for Agent Browser.' >&2; exit 1; }

# Make interprets helper names ending in "(GPU)" etc. as archive members
# and relinks them each time. Verify identical signed builds before running it.
AB_SIGNED_STAMP="$AB_BUILD/.developer-id.sha256"
browser_release_digest() {
  browser_digest release "$AB_IDENTITY" "$CTRLX_MAC_DEVELOPMENT_TEAM" "$AB_SDK_DIGEST"
}

if [[ "${CTRLX_MAC_DISTRIBUTION:-}" == developer-id ]]; then
  : "${CTRLX_MAC_DEVELOPMENT_TEAM:?Missing distribution team}"
  if [[ -f "$AB_SIGNED_STAMP" ]]; then
    AB_DIGEST="$(browser_release_digest)"
    if [[ "$(<"$AB_SIGNED_STAMP")" == "$AB_DIGEST" ]]; then
      python3 "$SCRIPT_DIR/cef_sdk_policy.py" verify-framework \
        --framework "$AB_OUTPUT" \
        --expected-uuid "$AB_SDK_UUID" \
        --distribution developer-id
      python3 "$SCRIPT_DIR/macos_signing.py" verify "$AB_OUTPUT" --team "$CTRLX_MAC_DEVELOPMENT_TEAM"
      printf 'Verified cached Developer ID Agent Browser: %s\n' "$AB_OUTPUT"
      exit 0
    fi
  fi
fi
rm -f "$AB_SIGNED_STAMP" "$AB_SDK_STAMP"
printf 'CEF SDK: %s\nCEF framework UUID: %s\nCEF framework SHA-256: %s\n' "$AB_SDK" "$AB_SDK_UUID" "$AB_SDK_FRAMEWORK_SHA"

cmake -S "$AB_REPO/CtrlxPackage/AgentBrowser" -B "$AB_BUILD" -G 'Unix Makefiles' \
  -DCEF_ROOT="$AB_SDK" -DCMAKE_BUILD_TYPE=Release
cmake --build "$AB_BUILD" --parallel 4
AB_BUILT_FRAMEWORK="$AB_OUTPUT/Frameworks/Chromium Embedded Framework.framework/Versions/A/Chromium Embedded Framework"
AB_BUILT_FRAMEWORK_BUNDLE="$(dirname "$(dirname "$(dirname "$AB_BUILT_FRAMEWORK")")")"
# The upstream framework is linker-signed and fails strict bundle verification.
# A passing signature means this is the already-signed incremental output; a
# fresh or relinked copy must match the selected SDK's original binary.
if ! codesign --verify --deep --strict "$AB_BUILT_FRAMEWORK_BUNDLE" >/dev/null 2>&1; then
  [[ "$(shasum -a 256 "$AB_BUILT_FRAMEWORK" | awk '{print $1}')" == "$AB_SDK_FRAMEWORK_SHA" ]] || {
    echo 'Built Agent Browser framework does not match the selected CEF SDK.' >&2; exit 1;
  }
fi
python3 "$SCRIPT_DIR/cef_sdk_policy.py" verify-framework \
  --framework "$AB_BUILT_FRAMEWORK" \
  --expected-uuid "$AB_SDK_UUID" \
  "${AB_POLICY_FLAGS[@]}"
printf '%s\n' "$AB_SDK_DIGEST" > "$AB_SDK_STAMP"
for ab_plist in "$AB_OUTPUT"/Frameworks/*Helper*.app/Contents/Info.plist; do
  plutil -convert xml1 "$ab_plist"
done
bash "$AB_REPO/scripts/prepare-agent-browser-engine.sh"
if [[ "${CTRLX_MAC_DISTRIBUTION:-}" == developer-id ]]; then
  python3 "$SCRIPT_DIR/macos_signing.py" sign "$AB_OUTPUT" \
    --identity "$AB_IDENTITY" --team "$CTRLX_MAC_DEVELOPMENT_TEAM"
  browser_release_digest > "$AB_SIGNED_STAMP"
else
  for ab_component in "$AB_OUTPUT"/Frameworks/*; do
    codesign --force --deep --sign "$AB_IDENTITY" "$ab_component"
    codesign --verify --deep --strict "$ab_component"
  done
fi
printf 'Built: %s\n' "$AB_OUTPUT"
