#!/bin/bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
CONFIG_FILE="$PROJECT_ROOT/Config/Shared-Base.xcconfig"
LOCAL_MAC_CONFIG="$PROJECT_ROOT/Config/Local-macOS.xcconfig"

# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

SAVE_SPACE=false
APP_ONLY=false
LOCAL_BUILD_ARGUMENTS=("$@")
while [ "$#" -gt 0 ]; do
    case "$1" in
        --app-only)
            APP_ONLY=true
            shift
            ;;
        --save-space)
            SAVE_SPACE=true
            shift
            ;;
        --help|-h)
            printf '%s\n' 'Usage: package-local-macos.sh [--app-only] [--save-space]' \
                '--app-only: build and verify the signed App without producing a DMG.' \
                '--save-space: after success, remove compilation caches; keep App, DMG and downloads. Next build is slower.'
            exit 0
            ;;
        *) log_error "Unknown argument: $1" ;;
    esac
done

assert_git_worktree
# Bash 3.2 treats an empty array as unset under nounset.
with_worktree_lock ${LOCAL_BUILD_ARGUMENTS[@]+"${LOCAL_BUILD_ARGUMENTS[@]}"}
[ -f "$LOCAL_MAC_CONFIG" ] \
    || log_error 'Missing Config/Local-macOS.xcconfig. Copy Config/Local-macOS.xcconfig.example and configure your personal team.'

VERSION="$(get_version)"
BUILD_STAMP="$(get_build_stamp)"
SOURCE_REVISION="$(get_source_revision)"
LOCAL_BUILD_ROOT="$PROJECT_ROOT/.build-local"
DERIVED_DATA="$LOCAL_BUILD_ROOT/DerivedData/macOS"
SOURCE_PACKAGES="$LOCAL_BUILD_ROOT/SourcePackages"
DIST_DIR="$PROJECT_ROOT/dist"
DMG_PATH="$DIST_DIR/CtrlX-$VERSION.dmg"
APP_PATH="$DERIVED_DATA/Build/Products/Release/CtrlX.app"
DEVELOPMENT_TEAM="$(read_xcconfig_value "$LOCAL_MAC_CONFIG" CTRLX_MAC_DEVELOPMENT_TEAM)"
[ -n "$DEVELOPMENT_TEAM" ] || log_error 'CTRLX_MAC_DEVELOPMENT_TEAM is empty.'
VAULT_DEV_PROFILE="$(read_xcconfig_value "$LOCAL_MAC_CONFIG" CTRLX_VAULT_DEV_PROVISIONING_PROFILE 2>/dev/null || true)"
SIGNING_IDENTITY="$(find_apple_development_identity "$DEVELOPMENT_TEAM")"

[ -n "$SIGNING_IDENTITY" ] \
    || log_error "No Apple Development signing identity is available for team $DEVELOPMENT_TEAM."

check_build_space "$PROJECT_ROOT"
if [ "$SAVE_SPACE" = true ]; then
    log_warning 'Space-saving mode: compilation caches are removed only after success. App and downloads are kept; the next build is slower.'
fi
mkdir -p "$DERIVED_DATA" "$SOURCE_PACKAGES" "$DIST_DIR"
PACKAGE_ROOT=""

cleanup_macos_workspace() {
    [ -z "$PACKAGE_ROOT" ] || /bin/rm -rf -- "$PACKAGE_ROOT"
}
trap cleanup_macos_workspace EXIT

invalidate_local_app macos Release
export CTRLX_MAC_DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM"
if [ -n "$VAULT_DEV_PROFILE" ]; then
    export CTRLX_VAULT_PROVISIONING_PROFILE="$VAULT_DEV_PROFILE"
fi
CTRLX_AGENT_BROWSER_SIGN_IDENTITY="$SIGNING_IDENTITY" bash "$SCRIPT_DIR/build-agent-browser.sh"
CTRLX_DEVICE_INSTALLER_SIGN_IDENTITY="$SIGNING_IDENTITY" bash "$SCRIPT_DIR/build-device-installer.sh"
CTRLX_FEISHU_SIGN_IDENTITY="$SIGNING_IDENTITY" bash "$SCRIPT_DIR/build-feishu-channel.sh"

log_info "Building CtrlX $VERSION from $PROJECT_ROOT"
run_queued_build --label "package-local-macos" -- /usr/bin/xcodebuild \
    -workspace "$PROJECT_ROOT/Ctrlx.xcworkspace" \
    -scheme CtrlxServer \
    -configuration Release \
    -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath "$DERIVED_DATA" \
    -clonedSourcePackagesDirPath "$SOURCE_PACKAGES" \
    -disablePackageRepositoryCache \
    -onlyUsePackageVersionsFromResolvedFile \
    -skipMacroValidation \
    -skipPackagePluginValidation \
    ENABLE_CODE_COVERAGE=NO \
    COMPILER_INDEX_STORE_ENABLE=NO \
    INDEX_ENABLE_DATA_STORE=NO \
    CTRLX_BUILD_STAMP="$BUILD_STAMP" \
    CTRLX_SOURCE_REVISION="$SOURCE_REVISION" \
    CODE_SIGN_STYLE=Manual \
    CODE_SIGN_IDENTITY="$SIGNING_IDENTITY" \
    OTHER_CODE_SIGN_FLAGS=--timestamp=none \
    build

record_local_app macos Release
if [ "$APP_ONLY" = true ]; then
    prune_local_artifacts "" macOS "$SAVE_SPACE"
    log_success "App: $APP_PATH"
    exit 0
fi

PACKAGE_ROOT="$(/usr/bin/mktemp -d "$LOCAL_BUILD_ROOT/package-macos.XXXXXX")"
STAGED_DMG="$PACKAGE_ROOT/$(basename "$DMG_PATH")"
mkdir -p "$PACKAGE_ROOT/root"
/usr/bin/ditto "$APP_PATH" "$PACKAGE_ROOT/root/CtrlX.app"
/bin/ln -s /Applications "$PACKAGE_ROOT/root/Applications"

/usr/bin/hdiutil create \
    -volname CtrlX \
    -srcfolder "$PACKAGE_ROOT/root" \
    -format UDZO \
    -ov \
    "$STAGED_DMG"
/usr/bin/hdiutil verify "$STAGED_DMG" >/dev/null
write_artifact_metadata "$STAGED_DMG"
publish_local_package "$STAGED_DMG" "$DMG_PATH"
prune_local_artifacts "$DMG_PATH" macOS "$SAVE_SPACE"

log_success "DMG: $DMG_PATH"
log_success "Build: $VERSION ($(get_build_number)) · $BUILD_STAMP · $SOURCE_REVISION"
