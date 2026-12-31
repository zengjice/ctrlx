#!/bin/bash

# Unit Test Script for Ctrlx
# Runs unit tests in CtrlxPackage via swiftbuild (full suite or targeted single/multi-target mode)

set -eo pipefail

# =====================================================
# CONFIGURATION
# =====================================================
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_PATH="$SCRIPT_DIR/$(basename "${BASH_SOURCE[0]}")"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
PACKAGE_DIR="$PROJECT_ROOT/CtrlxPackage"
SAVE_SPACE=false
SKIP_BUILD=false
TARGETS=()
LOCAL_BUILD_ARGUMENTS=("$@")

# =====================================================
# HELPERS
# =====================================================
print_usage() {
    echo "Usage: $0 [--target <TestTarget>]... [--skip-build] [--save-space] [-- SWIFT_TEST_ARGS...]"
    echo ""
    echo "Runs unit tests with swiftbuild and indexing disabled."
    echo "After success, removes obsolete backend caches and indexes."
    echo "  --target <TestTarget>  Build and run only the specified test target(s) (repeatable)."
    echo "  --skip-build           Reuse existing compiled test products without rebuilding."
    echo "  --save-space           Also remove test compilation caches after success; keeps products and downloads."
    echo ""
    echo "Any arguments after -- are passed through to swift test (or mapped to swiftpm-testing-helper in --target mode)."
    echo ""
    echo "Examples:"
    echo "  $0                                                           Run all tests"
    echo "  $0 -- --filter SuiteName                                     Build all targets, filter at runtime"
    echo "  $0 --target CtrlxNetworkingTests -- --filter WireTests       Build & run only CtrlxNetworkingTests"
    echo "  $0 --target CtrlxCommonTests --skip-build -- --filter Suite  Reuse built CtrlxCommonTests bundle"
}

add_target() {
    local target="$1"
    if [[ -z "$target" || ! "$target" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
        echo "Invalid --target value: '$target'" >&2
        exit 1
    fi
    local existing
    for existing in "${TARGETS[@]}"; do
        if [ "$existing" = "$target" ]; then
            return 0
        fi
    done
    TARGETS+=("$target")
}

require_non_empty_value() {
    local flag="$1"
    local value="$2"
    if [ -z "$value" ]; then
        echo "Missing value for $flag" >&2
        exit 1
    fi
}

require_helper_equals_value() {
    local flag="$1"
    local value="$2"
    require_non_empty_value "$flag" "$value"
    if [[ "$value" == --* ]]; then
        echo "Invalid value for $flag: '$value' (values starting with '--' can be interpreted as helper control options)" >&2
        exit 1
    fi
}

require_separate_value() {
    local flag="$1"
    local value="$2"
    if [ -z "$value" ] || [[ "$value" == -* ]]; then
        echo "Missing value for $flag (use $flag=<value> if the value starts with a single '-')" >&2
        exit 1
    fi
}

validate_declared_test_targets() {
    local manifest="$PACKAGE_DIR/Package.swift"
    [ -f "$manifest" ] || return 0
    python3 - "$manifest" "${TARGETS[@]}" <<'PY'
import re
import sys
from pathlib import Path

manifest = Path(sys.argv[1]).read_text(encoding="utf-8")
requested = sys.argv[2:]
declared = re.findall(r'\.testTarget\s*\(\s*name\s*:\s*"([^"]+)"', manifest)
if not declared:
    sys.exit(0)
declared_set = set(declared)
unknown = [t for t in requested if t not in declared_set]
if unknown:
    print(
        f"Unknown test target(s): {', '.join(unknown)}. "
        f"Declared test targets: {', '.join(sorted(declared_set))}",
        file=sys.stderr,
    )
    sys.exit(1)
PY
}

# =====================================================
# PARSE ARGUMENTS
# =====================================================
while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)
            print_usage
            exit 0
            ;;
        --save-space)
            SAVE_SPACE=true
            shift
            ;;
        --skip-build)
            SKIP_BUILD=true
            shift
            ;;
        --target)
            if [[ $# -lt 2 ]]; then
                echo "Missing value for --target" >&2
                exit 1
            fi
            require_separate_value "--target" "$2"
            add_target "$2"
            shift 2
            ;;
        --target=*)
            add_target "${1#--target=}"
            shift
            ;;
        --)
            shift
            break
            ;;
        *)
            echo "Unknown option: $1 (use -- to pass args to swift test)" >&2
            exit 1
            ;;
    esac
done

PASSTHROUGH_ARGS=("$@")
for argument in "${PASSTHROUGH_ARGS[@]}"; do
    case "$argument" in
        --build-system|--build-system=*|--scratch-path|--scratch-path=*|--package-path|--package-path=*|--enable-index-store|--auto-index-store)
            echo "Option $argument is managed by this script; use swift test directly for custom builds." >&2
            exit 1
            ;;
    esac
done

# Validate --target mode options before acquiring the worktree lock or starting builds.
BUILD_ARGS=()
FILTER_ARGS=()
PARALLEL_MODE=true
PARALLEL_EXPLICIT=false
LIST_TESTS=false
HAS_TEST_FILTER=false
JOBS_VALUE=""
REPETITIONS=""
REPEAT_UNTIL=""
XUNIT_OUTPUT=""
ATTACHMENTS_PATH=""
DEV_DIR=""

if [ "${#TARGETS[@]}" -gt 0 ]; then
    if [ "${_CTRLX_UNIT_TESTS_TARGET_PHASE:-}" != "1" ]; then
        validate_declared_test_targets
    fi

    idx=0
    while [ "$idx" -lt "${#PASSTHROUGH_ARGS[@]}" ]; do
        arg="${PASSTHROUGH_ARGS[$idx]}"
        next_idx=$((idx + 1))
        case "$arg" in
            --skip-build)
                SKIP_BUILD=true
                idx=$next_idx
                ;;
            -j|--jobs)
                if [ "$next_idx" -ge "${#PASSTHROUGH_ARGS[@]}" ]; then
                    echo "Missing value for $arg" >&2
                    exit 1
                fi
                require_separate_value "$arg" "${PASSTHROUGH_ARGS[$next_idx]}"
                JOBS_VALUE="${PASSTHROUGH_ARGS[$next_idx]}"
                BUILD_ARGS+=("$arg" "$JOBS_VALUE")
                idx=$((idx + 2))
                ;;
            --jobs=*)
                JOBS_VALUE="${arg#--jobs=}"
                require_non_empty_value "--jobs" "$JOBS_VALUE"
                BUILD_ARGS+=("$arg")
                idx=$next_idx
                ;;
            --skip-update|--force-resolved-versions|--disable-automatic-resolution|--only-use-versions-from-resolved-file|--disable-sandbox)
                BUILD_ARGS+=("$arg")
                idx=$next_idx
                ;;
            --filter|--skip)
                if [ "$next_idx" -ge "${#PASSTHROUGH_ARGS[@]}" ]; then
                    echo "Missing value for $arg" >&2
                    exit 1
                fi
                require_separate_value "$arg" "${PASSTHROUGH_ARGS[$next_idx]}"
                FILTER_ARGS+=("$arg" "${PASSTHROUGH_ARGS[$next_idx]}")
                HAS_TEST_FILTER=true
                idx=$((idx + 2))
                ;;
            --filter=*)
                require_helper_equals_value "--filter" "${arg#--filter=}"
                FILTER_ARGS+=("--filter" "${arg#--filter=}")
                HAS_TEST_FILTER=true
                idx=$next_idx
                ;;
            --skip=*)
                require_helper_equals_value "--skip" "${arg#--skip=}"
                FILTER_ARGS+=("--skip" "${arg#--skip=}")
                HAS_TEST_FILTER=true
                idx=$next_idx
                ;;
            --parallel)
                PARALLEL_MODE=true
                PARALLEL_EXPLICIT=true
                idx=$next_idx
                ;;
            --no-parallel)
                PARALLEL_MODE=false
                PARALLEL_EXPLICIT=true
                idx=$next_idx
                ;;
            -l|--list-tests)
                LIST_TESTS=true
                idx=$next_idx
                ;;
            --maximum-repetitions|--repetitions)
                if [ "$next_idx" -ge "${#PASSTHROUGH_ARGS[@]}" ]; then
                    echo "Missing value for $arg" >&2
                    exit 1
                fi
                require_separate_value "$arg" "${PASSTHROUGH_ARGS[$next_idx]}"
                REPETITIONS="${PASSTHROUGH_ARGS[$next_idx]}"
                idx=$((idx + 2))
                ;;
            --maximum-repetitions=*)
                require_non_empty_value "--maximum-repetitions" "${arg#--maximum-repetitions=}"
                REPETITIONS="${arg#--maximum-repetitions=}"
                idx=$next_idx
                ;;
            --repetitions=*)
                require_non_empty_value "--repetitions" "${arg#--repetitions=}"
                REPETITIONS="${arg#--repetitions=}"
                idx=$next_idx
                ;;
            --repeat-until)
                if [ "$next_idx" -ge "${#PASSTHROUGH_ARGS[@]}" ]; then
                    echo "Missing value for $arg" >&2
                    exit 1
                fi
                require_separate_value "$arg" "${PASSTHROUGH_ARGS[$next_idx]}"
                REPEAT_UNTIL="${PASSTHROUGH_ARGS[$next_idx]}"
                idx=$((idx + 2))
                ;;
            --repeat-until=*)
                require_non_empty_value "--repeat-until" "${arg#--repeat-until=}"
                REPEAT_UNTIL="${arg#--repeat-until=}"
                idx=$next_idx
                ;;
            --xunit-output)
                if [ "$next_idx" -ge "${#PASSTHROUGH_ARGS[@]}" ]; then
                    echo "Missing value for $arg" >&2
                    exit 1
                fi
                require_separate_value "$arg" "${PASSTHROUGH_ARGS[$next_idx]}"
                XUNIT_OUTPUT="${PASSTHROUGH_ARGS[$next_idx]}"
                idx=$((idx + 2))
                ;;
            --xunit-output=*)
                require_helper_equals_value "--xunit-output" "${arg#--xunit-output=}"
                XUNIT_OUTPUT="${arg#--xunit-output=}"
                idx=$next_idx
                ;;
            --attachments-path)
                if [ "$next_idx" -ge "${#PASSTHROUGH_ARGS[@]}" ]; then
                    echo "Missing value for $arg" >&2
                    exit 1
                fi
                require_separate_value "$arg" "${PASSTHROUGH_ARGS[$next_idx]}"
                ATTACHMENTS_PATH="${PASSTHROUGH_ARGS[$next_idx]}"
                idx=$((idx + 2))
                ;;
            --attachments-path=*)
                require_helper_equals_value "--attachments-path" "${arg#--attachments-path=}"
                ATTACHMENTS_PATH="${arg#--attachments-path=}"
                idx=$next_idx
                ;;
            --num-workers|--num-workers=*)
                echo "Option $arg is not supported in --target mode (swiftpm-testing-helper does not honor --num-workers); use --no-parallel or omit --target." >&2
                exit 1
                ;;
            *)
                echo "Option '$arg' is not supported in --target mode; omit --target to run full 'swift test'." >&2
                exit 1
                ;;
        esac
    done

    if [ -n "$JOBS_VALUE" ] && [[ ! "$JOBS_VALUE" =~ ^[1-9][0-9]*$ ]]; then
        echo "Invalid --jobs value: '$JOBS_VALUE' (must be a positive integer)" >&2
        exit 1
    fi
    if [ -n "$REPETITIONS" ] && [[ ! "$REPETITIONS" =~ ^[1-9][0-9]*$ ]]; then
        echo "Invalid repetition count: '$REPETITIONS' (must be a positive integer)" >&2
        exit 1
    fi
    if [ -n "$REPEAT_UNTIL" ]; then
        if [ "$REPEAT_UNTIL" != "pass" ] && [ "$REPEAT_UNTIL" != "fail" ]; then
            echo "Invalid --repeat-until value: '$REPEAT_UNTIL' (expected 'pass' or 'fail')" >&2
            exit 1
        fi
        if [ -z "$REPETITIONS" ]; then
            echo "Option --repeat-until requires --maximum-repetitions <N> (or --repetitions <N>) in --target mode." >&2
            exit 1
        fi
    fi
    if [ "${#TARGETS[@]}" -gt 1 ] && [ -n "$XUNIT_OUTPUT" ]; then
        echo "Option --xunit-output cannot be combined with multiple --target values; run one target per XML file or omit --target." >&2
        exit 1
    fi
    if [ "$LIST_TESTS" = true ]; then
        if [ "$HAS_TEST_FILTER" = true ]; then
            echo "Option --list-tests cannot be combined with --filter or --skip in --target mode (swiftpm-testing-helper always lists every test in a target); filter stdout or omit --target." >&2
            exit 1
        fi
        if [ -n "$XUNIT_OUTPUT" ] || [ -n "$ATTACHMENTS_PATH" ] || [ -n "$REPETITIONS" ] || [ -n "$REPEAT_UNTIL" ] || [ "$PARALLEL_EXPLICIT" = true ]; then
            echo "Option --list-tests cannot be combined with --xunit-output, --attachments-path, --maximum-repetitions, --repeat-until, --parallel, or --no-parallel." >&2
            exit 1
        fi
    fi
fi

IN_TARGET_LEASE=false
if [ "${#TARGETS[@]}" -gt 0 ] && [ "$SKIP_BUILD" = false ] && [ "${_CTRLX_UNIT_TESTS_TARGET_PHASE:-}" = "1" ]; then
    IN_TARGET_LEASE=true
fi
unset _CTRLX_UNIT_TESTS_TARGET_PHASE

# Share the worktree lock with packaging, installs and destructive cleanup.
source "$SCRIPT_DIR/common.sh"
if [ "$IN_TARGET_LEASE" = false ]; then
    with_worktree_lock "${LOCAL_BUILD_ARGUMENTS[@]}"
fi

# =====================================================
# TERMINAL COLORS
# =====================================================
if [ -z "${NO_COLOR:-}" ] && [ -t 1 ]; then
    _BOLD=$'\033[1m'
    _RED=$'\033[31m'
    _GREEN=$'\033[32m'
    _CYAN=$'\033[36m'
    _RESET=$'\033[0m'
else
    _BOLD="" _RED="" _GREEN="" _CYAN="" _RESET=""
fi

# =====================================================
# RUN TESTS
# =====================================================
if [ "$IN_TARGET_LEASE" = false ]; then
    echo ""
    if [ "${#TARGETS[@]}" -gt 0 ]; then
        if [ "$LIST_TESTS" = true ]; then
            echo "${_CYAN}${_BOLD}>>> Listing unit tests for target(s): ${TARGETS[*]}${_RESET}"
        else
            echo "${_CYAN}${_BOLD}>>> Running unit tests for target(s): ${TARGETS[*]}${_RESET}"
        fi
    else
        echo "${_CYAN}${_BOLD}>>> Running unit tests${_RESET}"
    fi
    echo ""
fi

cd "$PACKAGE_DIR"
# Override the deployment target used by swiftc when building the SPM
# test bundle. Without this, SPM links the test bundle with macOS 11.0 as its
# minimum deployment target (the swiftc default for the host), which produces
# linker warnings against swift-testing and XCTestSwiftSupport built for 14.0+.
HOST_ARCH="$(uname -m)"
EXIT_CODE=0

if [ "${#TARGETS[@]}" -gt 0 ]; then
    if [ -n "${CTRLX_SWIFT_TESTING_HELPER:-}" ]; then
        SWIFT_PM_HELPER="$CTRLX_SWIFT_TESTING_HELPER"
    else
        DEV_DIR="$(xcode-select -p)"
        SWIFT_PM_HELPER="$DEV_DIR/Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-testing-helper"
    fi
    if [ ! -x "$SWIFT_PM_HELPER" ]; then
        echo "Swift Testing helper not found or not executable: $SWIFT_PM_HELPER" >&2
        exit 1
    fi

    if [ "$SKIP_BUILD" = false ] && [ "$IN_TARGET_LEASE" = false ]; then
        # Hold one build-queue lease across both compilation and parallel test execution
        # so concurrent worktrees neither interleave mid-batch nor run tests against builds.
        export _CTRLX_UNIT_TESTS_TARGET_PHASE=1
        run_queued_build --label "unit-tests (${TARGETS[*]})" -- \
            bash "$SCRIPT_PATH" "${LOCAL_BUILD_ARGUMENTS[@]}" || EXIT_CODE=$?
        unset _CTRLX_UNIT_TESTS_TARGET_PHASE
    else
        if [ "$SKIP_BUILD" = true ]; then
            echo "NOTE: --skip-build reuses existing compiled test products without rebuilding current source."
            if [ "${#BUILD_ARGS[@]}" -gt 0 ]; then
                echo "NOTE: --skip-build skips building; build-only flags not applied: ${BUILD_ARGS[*]}"
            fi
        else
            TARGET_BUILD_ARGS=("${BUILD_ARGS[@]}")
            if [ -z "$JOBS_VALUE" ] && [[ "${CTRLX_BUILD_JOBS:-}" =~ ^[1-9][0-9]*$ ]]; then
                TARGET_BUILD_ARGS=(-j "$CTRLX_BUILD_JOBS" "${TARGET_BUILD_ARGS[@]}")
            fi
            for target in "${TARGETS[@]}"; do
                echo "${_CYAN}>>> Building target: $target${_RESET}"
                swift build --target "$target" --build-system swiftbuild --disable-index-store \
                    -Xswiftc -target -Xswiftc "${HOST_ARCH}-apple-macos15.0" \
                    "${TARGET_BUILD_ARGS[@]}" || EXIT_CODE=$?
                if [ "$EXIT_CODE" -ne 0 ]; then
                    break
                fi
            done
        fi

        PRODUCTS_DIR="$PACKAGE_DIR/.build/out/Products/Debug"
        if [ "$EXIT_CODE" -eq 0 ]; then
            for target in "${TARGETS[@]}"; do
                BUNDLE_BIN="$PRODUCTS_DIR/${target}.xctest/Contents/MacOS/${target}"
                if [ ! -x "$BUNDLE_BIN" ]; then
                    if [ "$SKIP_BUILD" = true ]; then
                        echo "Missing compiled test product for target '$target': $BUNDLE_BIN (re-run without --skip-build)." >&2
                    else
                        echo "Target '$target' did not produce an executable test bundle at: $BUNDLE_BIN" >&2
                    fi
                    EXIT_CODE=1
                    break
                fi
            done
        fi

        if [ "$EXIT_CODE" -eq 0 ]; then
            HELPER_ARGS=()
            if [ "$LIST_TESTS" = true ]; then
                HELPER_ARGS+=(--list-tests)
            else
                if [ "$PARALLEL_MODE" = false ]; then
                    HELPER_ARGS+=(--no-parallel)
                fi
                if [ "${#FILTER_ARGS[@]}" -gt 0 ]; then
                    HELPER_ARGS+=("${FILTER_ARGS[@]}")
                fi
                if [ -n "$REPETITIONS" ]; then
                    HELPER_ARGS+=(--repetitions "$REPETITIONS")
                fi
                if [ -n "$REPEAT_UNTIL" ]; then
                    HELPER_ARGS+=(--repeat-until "$REPEAT_UNTIL")
                fi
                if [ -n "$XUNIT_OUTPUT" ]; then
                    HELPER_ARGS+=(--xunit-output "$XUNIT_OUTPUT")
                fi
                if [ -n "$ATTACHMENTS_PATH" ]; then
                    HELPER_ARGS+=(--attachments-path "$ATTACHMENTS_PATH")
                fi
            fi

            if [ -z "$DEV_DIR" ]; then
                DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
            fi
            PLAT_DEV="${DEV_DIR:+$DEV_DIR/Platforms/MacOSX.platform/Developer}"
            RUN_DYLD_FRAMEWORK_PATH="$PRODUCTS_DIR"
            RUN_DYLD_LIBRARY_PATH="$PRODUCTS_DIR"
            if [ -n "$PLAT_DEV" ]; then
                RUN_DYLD_FRAMEWORK_PATH="$PLAT_DEV/Library/Frameworks:$RUN_DYLD_FRAMEWORK_PATH"
                RUN_DYLD_LIBRARY_PATH="$PLAT_DEV/usr/lib:$RUN_DYLD_LIBRARY_PATH"
            fi
            if [ -n "${DYLD_FRAMEWORK_PATH:-}" ]; then
                RUN_DYLD_FRAMEWORK_PATH="$RUN_DYLD_FRAMEWORK_PATH:$DYLD_FRAMEWORK_PATH"
            fi
            if [ -n "${DYLD_LIBRARY_PATH:-}" ]; then
                RUN_DYLD_LIBRARY_PATH="$RUN_DYLD_LIBRARY_PATH:$DYLD_LIBRARY_PATH"
            fi

            PASSED_TARGETS=()
            LISTED_TARGETS=()
            NO_MATCH_TARGETS=()
            FAILED_TARGETS=()
            FIRST_FAILURE_CODE=0

            for target in "${TARGETS[@]}"; do
                BUNDLE_BIN="$PRODUCTS_DIR/${target}.xctest/Contents/MacOS/${target}"
                if [ "$LIST_TESTS" = true ]; then
                    echo "${_CYAN}>>> Listing tests for target: $target${_RESET}"
                else
                    echo "${_CYAN}>>> Testing target: $target${_RESET}"
                fi
                TARGET_RC=0
                DYLD_FRAMEWORK_PATH="$RUN_DYLD_FRAMEWORK_PATH" \
                DYLD_LIBRARY_PATH="$RUN_DYLD_LIBRARY_PATH" \
                    "$SWIFT_PM_HELPER" --test-bundle-path "$BUNDLE_BIN" --testing-library swift-testing \
                    "${HELPER_ARGS[@]}" || TARGET_RC=$?

                if [ "$TARGET_RC" -eq 0 ]; then
                    if [ "$LIST_TESTS" = true ]; then
                        LISTED_TARGETS+=("$target")
                    else
                        PASSED_TARGETS+=("$target")
                    fi
                elif [ "$LIST_TESTS" = false ] && [ "$HAS_TEST_FILTER" = true ] && [ "$TARGET_RC" -eq 69 ]; then
                    NO_MATCH_TARGETS+=("$target")
                else
                    FAILED_TARGETS+=("${target}(exit ${TARGET_RC})")
                    if [ "$FIRST_FAILURE_CODE" -eq 0 ]; then
                        FIRST_FAILURE_CODE=$TARGET_RC
                    fi
                fi
            done

            if [ "${#TARGETS[@]}" -gt 1 ] || [ "${#NO_MATCH_TARGETS[@]}" -gt 0 ] || [ "${#FAILED_TARGETS[@]}" -gt 0 ]; then
                echo ""
                if [ "$LIST_TESTS" = true ]; then
                    echo "Target summary — listed: ${LISTED_TARGETS[*]:-none} | failed: ${FAILED_TARGETS[*]:-none}"
                else
                    echo "Target summary — passed: ${PASSED_TARGETS[*]:-none} | no-match: ${NO_MATCH_TARGETS[*]:-none} | failed: ${FAILED_TARGETS[*]:-none}"
                fi
            fi

            if [ "${#FAILED_TARGETS[@]}" -gt 0 ]; then
                EXIT_CODE=$FIRST_FAILURE_CODE
            elif [ "$LIST_TESTS" = false ] && [ "${#PASSED_TARGETS[@]}" -eq 0 ]; then
                echo "No tests matched across target(s): ${NO_MATCH_TARGETS[*]}" >&2
                EXIT_CODE=69
            fi
        fi

        if [ "$IN_TARGET_LEASE" = true ]; then
            exit $EXIT_CODE
        fi
    fi
else
    SWIFT_TEST_ARGS=("${PASSTHROUGH_ARGS[@]}")
    HAS_PASSTHROUGH_SKIP_BUILD=false
    skip_next=false
    for arg in "${SWIFT_TEST_ARGS[@]}"; do
        if [ "$skip_next" = true ]; then
            skip_next=false
            continue
        fi
        case "$arg" in
            --filter|--skip|-s|--specifier|--xunit-output|--attachments-path|-j|--jobs|--num-workers|--maximum-repetitions|--repeat-until|--traits|--toolset|--swift-sdk|--cache-path|--config-path|--security-path|--netrc-file|--manifest-cache)
                skip_next=true
                ;;
            --skip-build)
                HAS_PASSTHROUGH_SKIP_BUILD=true
                SKIP_BUILD=true
                ;;
            -l|--list-tests|list)
                LIST_TESTS=true
                ;;
        esac
    done
    if [ "$SKIP_BUILD" = true ]; then
        echo "NOTE: --skip-build reuses existing compiled test products without rebuilding current source."
        if [ "$HAS_PASSTHROUGH_SKIP_BUILD" = false ]; then
            SWIFT_TEST_ARGS=(--skip-build "${SWIFT_TEST_ARGS[@]}")
        fi
    fi

    if [ "$SKIP_BUILD" = true ]; then
        swift test --parallel --build-system swiftbuild --disable-index-store \
            -Xswiftc -target -Xswiftc "${HOST_ARCH}-apple-macos15.0" \
            "${SWIFT_TEST_ARGS[@]}" || EXIT_CODE=$?
    else
        run_queued_build --label "unit-tests" -- \
            swift test --parallel --build-system swiftbuild --disable-index-store \
            -Xswiftc -target -Xswiftc "${HOST_ARCH}-apple-macos15.0" \
            "${SWIFT_TEST_ARGS[@]}" || EXIT_CODE=$?
    fi
fi

echo ""
if [ $EXIT_CODE -eq 0 ]; then
    if [ "$LIST_TESTS" = true ]; then
        echo "${_GREEN}${_BOLD}Unit test listing completed.${_RESET}"
    else
        echo "${_GREEN}${_BOLD}All unit tests passed.${_RESET}"
    fi
    CLEANUP_ARGS=(tests --yes)
    if [ "$SAVE_SPACE" = true ]; then
        CLEANUP_ARGS+=(--save-space)
    fi
    python3 "$SCRIPT_DIR/clean-build.py" "${CLEANUP_ARGS[@]}"
else
    if [ "$LIST_TESTS" = true ]; then
        echo "${_RED}${_BOLD}Unit test listing failed (exit code: $EXIT_CODE).${_RESET}"
    else
        echo "${_RED}${_BOLD}Unit tests failed (exit code: $EXIT_CODE).${_RESET}"
    fi
fi

exit $EXIT_CODE
