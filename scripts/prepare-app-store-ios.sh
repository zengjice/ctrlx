#!/bin/bash
# Produce an unsigned, local-only archive for resource review. Upload remains gated.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"
if [ "${1:-}" = --help ] || [ "${1:-}" = -h ]; then
    printf '%s\n' 'Usage: prepare-app-store-ios.sh' \
        'Builds a local unsigned Release archive and verifies privacy resources.' \
        'Does not sign, export, upload, install or bypass scripts/testflight.sh.' \
        'CTRLX_IOS_STORE_ARCHIVE_PATH optionally selects a new archive path.'
    exit 0
fi
[ "$#" -eq 0 ] || log_error 'This preparation command takes no arguments; use --help.'
assert_git_worktree
with_worktree_lock "$@"
check_build_space "$PROJECT_ROOT"
ARCHIVE_PATH="${CTRLX_IOS_STORE_ARCHIVE_PATH:-$PROJECT_ROOT/.build-local/DerivedData/iOS-AppStore/Archives/CtrlX-$(date -u +%Y%m%d-%H%M%S).xcarchive}"
[ ! -e "$ARCHIVE_PATH" ] || log_error "Archive already exists; choose another CTRLX_IOS_STORE_ARCHIVE_PATH: $ARCHIVE_PATH"
mkdir -p "$(dirname "$ARCHIVE_PATH")"
SOURCE_FINGERPRINT="$(python3 "$SCRIPT_DIR/ios_store.py" fingerprint)"
SOURCE_REVISION="$(get_source_revision)"
BUILD_STAMP="$(get_build_stamp)"
run_queued_build --label "prepare-app-store-ios" -- /usr/bin/xcodebuild \
    -workspace "$PROJECT_ROOT/Ctrlx.xcworkspace" \
    -scheme Ctrlx -configuration Release \
    -destination 'generic/platform=iOS' \
    -derivedDataPath "$PROJECT_ROOT/.build-local/DerivedData/iOS" \
    -archivePath "$ARCHIVE_PATH" \
    COMPILER_INDEX_STORE_ENABLE=NO INDEX_ENABLE_DATA_STORE=NO \
    CTRLX_SOURCE_REVISION="$SOURCE_REVISION" CTRLX_BUILD_STAMP="$BUILD_STAMP" \
    -onlyUsePackageVersionsFromResolvedFile \
    -skipMacroValidation CODE_SIGNING_ALLOWED=NO archive
APP_PATH="$ARCHIVE_PATH/Products/Applications/CtrlX.app"
python3 "$SCRIPT_DIR/ios_store.py" record --archive "$ARCHIVE_PATH" --source-fingerprint "$SOURCE_FINGERPRINT"
log_success "Unsigned preparation archive: $ARCHIVE_PATH"
log_warning 'Not an installable or approved distribution. TestFlight/App Store upload remains blocked.'
