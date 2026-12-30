#!/bin/bash
# Build the standalone, statically linked CtrlXVault.app helper bundle.
# Community builds without a macOS provisioning profile still compile and sign
# cleanly (with empty entitlements, reporting missingProvisioningProfile at runtime).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="${1:-$ROOT/.build-local/ctrlx-vault}"
BUNDLE="$BUILD/CtrlXVault.app"
SCRATCH="$ROOT/.build-local/ctrlx-vault-swiftpm"
SIGN_IDENTITY="${CTRLX_VAULT_SIGN_IDENTITY:--}"
TEAM_ID="${CTRLX_MAC_DEVELOPMENT_TEAM:-}"
PROFILE_PATH="${CTRLX_VAULT_PROVISIONING_PROFILE:-${CTRLX_VAULT_DEV_PROVISIONING_PROFILE:-}}"
CONFIG="${CTRLX_VAULT_CONFIGURATION:-release}"

mkdir -p "$BUILD" "$SCRATCH"

python3 "$ROOT/scripts/local_build.py" queued-build \
  --project-root "$ROOT" \
  --cwd "$PWD" \
  --label "build-ctrlx-vault" -- \
swift build \
  --package-path "$ROOT/CtrlxPackage" \
  --scratch-path "$SCRATCH" \
  --configuration "$CONFIG" \
  --product CtrlxVault \
  --disable-index-store \
  -Xswiftc -target -Xswiftc "$(uname -m)-apple-macos15.0"

BIN_DIR="$(swift build \
  --package-path "$ROOT/CtrlxPackage" \
  --scratch-path "$SCRATCH" \
  --configuration "$CONFIG" \
  --product CtrlxVault \
  --show-bin-path)"
BUILT_BIN="$BIN_DIR/CtrlxVault"
[[ -x "$BUILT_BIN" ]] || { echo "error: CtrlxVault binary missing at $BUILT_BIN" >&2; exit 1; }

rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS"
cp "$BUILT_BIN" "$BUNDLE/Contents/MacOS/CtrlXVault"
chmod 0755 "$BUNDLE/Contents/MacOS/CtrlXVault"
cp "$ROOT/Config/CtrlXVault-Info.plist" "$BUNDLE/Contents/Info.plist"

ENTITLEMENTS_TMP="$(mktemp "${TMPDIR:-/tmp}/ctrlx-vault-entitlements.XXXXXX.plist")"
trap 'rm -f "$ENTITLEMENTS_TMP"' EXIT

if [[ -n "$PROFILE_PATH" ]]; then
  if [[ ! -f "$PROFILE_PATH" || ! -r "$PROFILE_PATH" ]]; then
    echo "error: configured CtrlXVault provisioning profile does not exist or is unreadable: $PROFILE_PATH" >&2
    exit 1
  fi
  if [[ "$SIGN_IDENTITY" == "-" ]]; then
    echo "error: CTRLX_VAULT_PROVISIONING_PROFILE is set but CTRLX_VAULT_SIGN_IDENTITY is ad-hoc ('-'). Provide a real signing identity." >&2
    exit 1
  fi
  cp "$PROFILE_PATH" "$BUNDLE/Contents/embedded.provisionprofile"
  python3 "$ROOT/scripts/macos_signing.py" vault-entitlements \
    --profile "$PROFILE_PATH" \
    --requested "$ROOT/Config/CtrlXVault.entitlements" \
    --bundle-id "com.gravtice.ctrlx.vault" \
    --team "$TEAM_ID" \
    --identity "$SIGN_IDENTITY" \
    --output "$ENTITLEMENTS_TMP"
  SIGN_ARGS=(--force --options runtime --sign "$SIGN_IDENTITY" --entitlements "$ENTITLEMENTS_TMP")
  if [[ "${CTRLX_MAC_DISTRIBUTION:-}" == "developer-id" ]]; then
    SIGN_ARGS+=(--timestamp)
  else
    SIGN_ARGS+=(--timestamp=none)
  fi
  codesign "${SIGN_ARGS[@]}" "$BUNDLE"
else
  if [[ "${CTRLX_VAULT_REQUIRE_PROFILE:-}" == "1" || "${CTRLX_MAC_DISTRIBUTION:-}" == "developer-id" ]]; then
    echo "error: formal Developer ID build requires CTRLX_VAULT_PROVISIONING_PROFILE (Tier-3 CtrlXVault cannot degrade silently)." >&2
    exit 1
  fi
  # Community / local build without a configured macOS provisioning profile:
  # sign cleanly without keychain-access-groups so compilation never blocks.
  SIGN_ARGS=(--force --options runtime --sign "$SIGN_IDENTITY")
  if [[ "$SIGN_IDENTITY" != "-" ]]; then
    SIGN_ARGS+=(--timestamp=none)
  fi
  codesign "${SIGN_ARGS[@]}" "$BUNDLE"
fi

codesign --verify --strict "$BUNDLE"
printf '%s\n' "$BUNDLE"
