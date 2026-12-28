#!/bin/bash
# Xcode macOS-only build phase. Packaging builds the pinned embedded runtime first.
set -euo pipefail
AB_SOURCE="${SRCROOT}/.build-local/agent-browser/Embedded"
AB_DEST="${TARGET_BUILD_DIR}/${CONTENTS_FOLDER_PATH}"
if [[ ! -d "$AB_SOURCE" ]]; then
  if [[ -e "$AB_DEST/Frameworks/libCtrlXAgentBrowser.dylib" ]]; then
    echo 'error: Stale Agent Browser in build output; rebuild the runtime first.' >&2
    exit 1
  fi
  echo 'warning: Agent Browser not built. Run bash scripts/build-agent-browser.sh to enable embedded Chromium tabs.'
  exit 0
fi
if [[ "${ACTION:-}" == install ]]; then
  if [[ "${CTRLX_MAC_DISTRIBUTION:-}" != developer-id ]]; then
    echo 'error: Agent Browser archives require the Developer ID release workflow (scripts/release.sh).' >&2
    exit 1
  fi
  AB_EMBED_FLAGS=(--distribution developer-id)
  if [[ "${CTRLX_CEF_ALLOW_MINIMAL_CODECS:-}" == 1 ]]; then
    AB_EMBED_FLAGS+=(--allow-minimal)
  fi
  python3 "${SRCROOT}/scripts/cef_sdk_policy.py" verify-framework --framework "$AB_SOURCE" "${AB_EMBED_FLAGS[@]}"
  python3 "${SRCROOT}/scripts/macos_signing.py" verify "$AB_SOURCE" --team "${DEVELOPMENT_TEAM:?Missing archive team}"
else
  AB_EMBED_FLAGS=(--distribution local)
  if [[ "${CTRLX_CEF_ALLOW_MINIMAL_CODECS:-}" == 1 ]]; then
    AB_EMBED_FLAGS+=(--allow-minimal)
  fi
  python3 "${SRCROOT}/scripts/cef_sdk_policy.py" verify-framework --framework "$AB_SOURCE" "${AB_EMBED_FLAGS[@]}"
fi
for ab_component in "$AB_SOURCE"/Frameworks/*; do
  codesign --verify --deep --strict "$ab_component"
done
mkdir -p "$AB_DEST/Frameworks" "$AB_DEST/Resources"
ditto "$AB_SOURCE/Frameworks" "$AB_DEST/Frameworks"
ditto "$AB_SOURCE/Resources" "$AB_DEST/Resources"
# Recoverably remove the obsolete companion from incremental build output;
# otherwise the packaged app would still contain the old launchable UI.
AB_OLD="$AB_DEST/Helpers/CtrlX Agent Browser.app"
if [[ -d "$AB_OLD" ]]; then
  AB_RETIRED="$(mktemp -d "${SRCROOT}/.build-local/retired-browser.XXXXXX")"
  mv "$AB_OLD" "$AB_RETIRED/"
fi
