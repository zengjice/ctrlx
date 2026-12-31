#!/usr/bin/env python3
"""Test runner/storage policy in disposable worktrees with fake Swift & testing-helper tools."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parent.parent


class UnitTestScriptTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="ctrlx-unit-script-")
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve() / "worktree with spaces"
        scripts = self.root / "scripts"
        scripts.mkdir(parents=True)
        for name in ("unit-tests.sh", "clean-build.py", "common.sh", "local_build.py"):
            shutil.copy2(SCRIPTS / name, scripts / name)
        subprocess.run(["git", "init", "-q", str(self.root)], check=True)
        pkg = self.root / "CtrlxPackage"
        pkg.mkdir()
        (pkg / "Package.swift").write_text(
            """// swift-tools-version: 6.1
let targets = [
    .target(name: "CtrlxCommon"),
    .testTarget(name: "CtrlxNetworkingTests", dependencies: []),
    .testTarget(
        name: "CtrlxCommonTests",
        dependencies: ["CtrlxCommon"]
    ),
    .testTarget(
        name: "StopFinalityEvaluations",
        dependencies: []
    ),
]
""",
            encoding="utf-8",
        )
        self.log = self.root / "swift-arguments.jsonl"
        self.helper_log = self.root / "helper-arguments.jsonl"
        tools = self.root / "test-tools"
        tools.mkdir()

        swift = tools / "swift"
        swift.write_text(
            '''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path

with open(os.environ["CTRLX_TEST_SWIFT_LOG"], "a", encoding="utf-8") as handle:
    handle.write(json.dumps({"cwd": os.getcwd(), "arguments": sys.argv[1:]}) + "\\n")

build = Path(".build")
build.mkdir(exist_ok=True)
(build / ".buildSystem_debug").write_text("swiftbuild")

status_map = json.loads(os.environ.get("CTRLX_TEST_BUILD_STATUS_MAP", "{}"))
args = sys.argv[1:]
if args and args[0] == "build" and "--target" in args:
    target = args[args.index("--target") + 1]
    rc = int(status_map.get(target, os.environ["CTRLX_TEST_SWIFT_STATUS"]))
    if rc == 0 and os.environ.get("CTRLX_TEST_SKIP_BUNDLE_CREATE") != "1":
        bundle_bin = build / "out" / "Products" / "Debug" / f"{target}.xctest" / "Contents" / "MacOS" / target
        bundle_bin.parent.mkdir(parents=True, exist_ok=True)
        bundle_bin.write_text("#!/bin/sh\\nexit 0\\n")
        bundle_bin.chmod(0o755)
    sys.exit(rc)

sys.exit(int(os.environ["CTRLX_TEST_SWIFT_STATUS"]))
''',
            encoding="utf-8",
        )
        swift.chmod(0o755)

        helper = tools / "swiftpm-testing-helper"
        helper.write_text(
            '''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path

args = sys.argv[1:]
bundle = args[args.index("--test-bundle-path") + 1] if "--test-bundle-path" in args else ""
target = Path(bundle).name if bundle else ""
with open(os.environ["CTRLX_TEST_HELPER_LOG"], "a", encoding="utf-8") as handle:
    handle.write(json.dumps({
        "cwd": os.getcwd(),
        "target": target,
        "arguments": args,
        "dyld_framework": os.environ.get("DYLD_FRAMEWORK_PATH", ""),
        "dyld_library": os.environ.get("DYLD_LIBRARY_PATH", ""),
        "lease_id": os.environ.get("CTRLX_BUILD_LEASE_ID", ""),
        "target_phase_env": os.environ.get("_CTRLX_UNIT_TESTS_TARGET_PHASE", ""),
    }) + "\\n")

status_map = json.loads(os.environ.get("CTRLX_TEST_HELPER_STATUS_MAP", "{}"))
rc = int(status_map.get(target, os.environ.get("CTRLX_TEST_HELPER_STATUS", "0")))
sys.exit(rc)
''',
            encoding="utf-8",
        )
        helper.chmod(0o755)

        self.environment = {
            **os.environ,
            "PATH": str(tools) + os.pathsep + os.environ["PATH"],
            "CTRLX_TEST_SWIFT_LOG": str(self.log),
            "CTRLX_TEST_SWIFT_STATUS": "0",
            "CTRLX_TEST_HELPER_LOG": str(self.helper_log),
            "CTRLX_TEST_HELPER_STATUS": "0",
            "CTRLX_SWIFT_TESTING_HELPER": str(helper),
            "CTRLX_BUILD_QUEUE": "0",
            "NO_COLOR": "1",
        }

    def file(self, name):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("fixture")
        return path

    def prebuild_bundle(self, target):
        build_dir = self.root / "CtrlxPackage/.build"
        build_dir.mkdir(parents=True, exist_ok=True)
        (build_dir / ".buildSystem_debug").write_text("swiftbuild")
        bundle_bin = (
            build_dir
            / "out/Products/Debug"
            / f"{target}.xctest/Contents/MacOS/{target}"
        )
        bundle_bin.parent.mkdir(parents=True, exist_ok=True)
        bundle_bin.write_text("#!/bin/sh\nexit 0\n")
        bundle_bin.chmod(0o755)
        return bundle_bin

    def read_jsonl(self, path):
        if not path.exists():
            return []
        return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]

    def run_script(self, *arguments, status=0, helper_status=0, build_status_map=None, helper_status_map=None, extra_env=None):
        env = {
            **self.environment,
            "CTRLX_TEST_SWIFT_STATUS": str(status),
            "CTRLX_TEST_HELPER_STATUS": str(helper_status),
            "CTRLX_TEST_BUILD_STATUS_MAP": json.dumps(build_status_map or {}),
            "CTRLX_TEST_HELPER_STATUS_MAP": json.dumps(helper_status_map or {}),
        }
        if extra_env:
            env.update(extra_env)
        return subprocess.run(
            ["bash", str(self.root / "scripts/unit-tests.sh"), *arguments],
            cwd=self.root.parent,
            env=env,
            text=True,
            capture_output=True,
        )

    def test_success_uses_fixed_backend_passes_filters_and_prunes_only_old_caches(self):
        native = self.file("CtrlxPackage/.build/arm64-apple-macosx/debug/object.o")
        index = self.file("CtrlxPackage/.build/out/v5/records/index")
        intermediate = self.file("CtrlxPackage/.build/out/Intermediates.noindex/object.o")
        dependency = self.file("CtrlxPackage/.build/checkouts/dependency.swift")
        result = self.run_script("--", "--filter", "SomeSuite", "--skip-update")
        self.assertEqual(result.returncode, 0, result.stderr)
        invocations = self.read_jsonl(self.log)
        self.assertEqual(len(invocations), 1)
        invocation = invocations[0]
        self.assertEqual(invocation["cwd"], str(self.root / "CtrlxPackage"))
        self.assertEqual(
            invocation["arguments"][:5],
            ["test", "--parallel", "--build-system", "swiftbuild", "--disable-index-store"],
        )
        self.assertEqual(invocation["arguments"][-3:], ["--filter", "SomeSuite", "--skip-update"])
        self.assertEqual(self.read_jsonl(self.helper_log), [])
        self.assertFalse(native.exists())
        self.assertFalse(index.exists())
        self.assertTrue(intermediate.exists())
        self.assertTrue(dependency.exists())

    def test_default_mode_skip_build_prints_reuse_notice_and_forwards_flag(self):
        result = self.run_script("--skip-build", "--", "--filter", "SomeSuite")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("--skip-build reuses existing compiled test products", result.stdout)
        invocation = self.read_jsonl(self.log)[0]
        self.assertIn("--skip-build", invocation["arguments"])
        self.assertEqual(invocation["arguments"].count("--skip-build"), 1)

    def test_build_queue_wraps_compile_steps_with_project_root_workspace_key_and_skips_skip_build(self):
        queue_log = self.root / "ctrlx-build-queue.jsonl"
        fake_sock = self.root / "fake-ctrlx.sock"
        fake_sock.write_text("sock")
        fake_cli = self.root / "test-tools/fake-ctrlx"
        fake_cli.write_text(
            '''#!/usr/bin/env python3
import json, os, subprocess, sys
args = sys.argv[1:]
if args == ["build", "run", "--help"]:
    print("USAGE: ctrlx build run [--fallback-if-unavailable] -- <command...>")
    sys.exit(0)
sep = args.index("--")
with open(os.environ["CTRLX_TEST_QUEUE_LOG"], "a", encoding="utf-8") as handle:
    handle.write(json.dumps({
        "wrapper_args": args[:sep],
        "command": args[sep + 1:],
        "lock_fd_open": os.environ.get("CTRLX_BUILD_LOCK_FD") is not None,
    }) + "\\n")
rc = subprocess.run(args[sep + 1:]).returncode
sys.exit(rc)
''',
            encoding="utf-8",
        )
        fake_cli.chmod(0o755)
        queue_env = {
            "CTRLX_BUILD_QUEUE": "1",
            "CTRLX_BUILD_CLI": str(fake_cli),
            "CTRLX_SOCKET": str(fake_sock),
            "CTRLX_TEST_QUEUE_LOG": str(queue_log),
        }
        for key in ("CTRLX_BUILD_LEASE_ID", "XCODE_VERSION_ACTUAL"):
            if key in self.environment:
                queue_env[key] = ""

        # 1. --target mode wraps build + test under ONE lease with workspace-key == project root (even though invoked from parent dir!).
        res_target = self.run_script("--target", "CtrlxNetworkingTests", extra_env=queue_env)
        self.assertEqual(res_target.returncode, 0, res_target.stderr)
        records = self.read_jsonl(queue_log)
        self.assertEqual(len(records), 1)
        self.assertTrue(records[0]["lock_fd_open"])
        self.assertIn("--fallback-if-unavailable", records[0]["wrapper_args"])
        ws_idx = records[0]["wrapper_args"].index("--workspace-key")
        self.assertEqual(records[0]["wrapper_args"][ws_idx + 1], str(self.root.resolve()))
        label_idx = records[0]["wrapper_args"].index("--label")
        self.assertEqual(records[0]["wrapper_args"][label_idx + 1], "unit-tests (CtrlxNetworkingTests)")
        self.assertEqual(records[0]["command"][:2], ["bash", str(self.root / "scripts/unit-tests.sh")])

        # 2. Default mode wraps `swift test` when not `--skip-build`.
        queue_log.unlink()
        res_default = self.run_script("--", "--filter", "SomeSuite", extra_env=queue_env)
        self.assertEqual(res_default.returncode, 0, res_default.stderr)
        records_default = self.read_jsonl(queue_log)
        self.assertEqual(len(records_default), 1)
        self.assertEqual(records_default[0]["command"][:2], ["swift", "test"])

        # 3. --skip-build MUST NOT invoke the build queue wrapper (single/multi --target and default mode).
        queue_log.unlink()
        res_skip = self.run_script("--skip-build", "--target", "CtrlxNetworkingTests", extra_env=queue_env)
        self.assertEqual(res_skip.returncode, 0, res_skip.stderr)
        self.assertEqual(self.read_jsonl(queue_log), [])
        self.prebuild_bundle("CtrlxCommonTests")
        res_skip_multi = self.run_script(
            "--skip-build",
            "--target", "CtrlxNetworkingTests",
            "--target", "CtrlxCommonTests",
            extra_env=queue_env,
        )
        self.assertEqual(res_skip_multi.returncode, 0, res_skip_multi.stderr)
        self.assertEqual(self.read_jsonl(queue_log), [])
        res_skip_default = self.run_script("--skip-build", "--", "--filter", "SomeSuite", extra_env=queue_env)
        self.assertEqual(res_skip_default.returncode, 0, res_skip_default.stderr)
        self.assertEqual(self.read_jsonl(queue_log), [])

    def test_target_mode_holds_single_lease_across_build_and_tests_and_respects_compiler_jobs(self):
        queue_log = self.root / "ctrlx-build-queue-multi.jsonl"
        fake_sock = self.root / "fake-ctrlx-multi.sock"
        fake_sock.write_text("sock")
        fake_cli = self.root / "test-tools/fake-ctrlx-multi"
        fake_cli.write_text(
            '''#!/usr/bin/env python3
import json, os, subprocess, sys
args = sys.argv[1:]
if args == ["build", "run", "--help"]:
    print("USAGE: ctrlx build run [--fallback-if-unavailable] -- <command...>")
    sys.exit(0)
sep = args.index("--")
env = dict(os.environ)
env["CTRLX_BUILD_LEASE_ID"] = "lease-multi-1"
env["CTRLX_BUILD_JOBS"] = "6"
with open(os.environ["CTRLX_TEST_QUEUE_LOG"], "a", encoding="utf-8") as handle:
    handle.write(json.dumps({
        "event": "acquire",
        "wrapper_args": args[:sep],
        "command": args[sep + 1:],
        "lock_fd_open": os.environ.get("CTRLX_BUILD_LOCK_FD") is not None,
    }) + "\\n")
rc = subprocess.run(args[sep + 1:], env=env).returncode
with open(os.environ["CTRLX_TEST_QUEUE_LOG"], "a", encoding="utf-8") as handle:
    handle.write(json.dumps({"event": "release", "rc": rc}) + "\\n")
sys.exit(rc)
''',
            encoding="utf-8",
        )
        fake_cli.chmod(0o755)
        queue_env = {
            "CTRLX_BUILD_QUEUE": "1",
            "CTRLX_BUILD_CLI": str(fake_cli),
            "CTRLX_SOCKET": str(fake_sock),
            "CTRLX_TEST_QUEUE_LOG": str(queue_log),
        }
        for key in ("CTRLX_BUILD_LEASE_ID", "CTRLX_BUILD_JOBS", "XCODE_VERSION_ACTUAL"):
            if key in self.environment:
                queue_env[key] = ""

        # 1. Multiple --target values acquire ONE lease covering BOTH builds and tests,
        #    forward CTRLX_BUILD_JOBS as -j 6, and do not duplicate outer banners.
        res = self.run_script(
            "--target", "CtrlxNetworkingTests",
            "--target", "CtrlxCommonTests",
            "--", "--skip-update",
            extra_env=queue_env,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        q_records = self.read_jsonl(queue_log)
        acquires = [r for r in q_records if r["event"] == "acquire"]
        releases = [r for r in q_records if r["event"] == "release"]
        self.assertEqual(len(acquires), 1)
        self.assertEqual(len(releases), 1)
        self.assertEqual(releases[0]["rc"], 0)
        self.assertTrue(acquires[0]["lock_fd_open"])
        label_idx = acquires[0]["wrapper_args"].index("--label")
        self.assertEqual(acquires[0]["wrapper_args"][label_idx + 1], "unit-tests (CtrlxNetworkingTests CtrlxCommonTests)")
        ws_idx = acquires[0]["wrapper_args"].index("--workspace-key")
        self.assertEqual(acquires[0]["wrapper_args"][ws_idx + 1], str(self.root.resolve()))

        swift_calls = self.read_jsonl(self.log)
        self.assertEqual(len(swift_calls), 2)
        for call, target in zip(swift_calls, ("CtrlxNetworkingTests", "CtrlxCommonTests")):
            self.assertEqual(
                call["arguments"][:6],
                ["build", "--target", target, "--build-system", "swiftbuild", "--disable-index-store"],
            )
            self.assertIn("-j", call["arguments"])
            j_idx = call["arguments"].index("-j")
            self.assertEqual(call["arguments"][j_idx + 1], "6")
            self.assertIn("--skip-update", call["arguments"])
        helper_calls = self.read_jsonl(self.helper_log)
        self.assertEqual([c["target"] for c in helper_calls], ["CtrlxNetworkingTests", "CtrlxCommonTests"])
        self.assertTrue(all(c["lease_id"] == "lease-multi-1" for c in helper_calls))
        self.assertTrue(all(c["target_phase_env"] == "" for c in helper_calls))
        self.assertEqual(res.stdout.count(">>> Running unit tests for target(s):"), 1)
        self.assertEqual(res.stdout.count("All unit tests passed."), 1)

        # 2. Single --target also holds the lease across both build and test and forwards CTRLX_BUILD_JOBS.
        queue_log.unlink()
        self.log.unlink()
        self.helper_log.unlink()
        res_single = self.run_script("--target", "CtrlxNetworkingTests", extra_env=queue_env)
        self.assertEqual(res_single.returncode, 0, res_single.stderr)
        self.assertEqual(len([r for r in self.read_jsonl(queue_log) if r["event"] == "acquire"]), 1)
        single_swift = self.read_jsonl(self.log)
        self.assertEqual(len(single_swift), 1)
        self.assertIn("-j", single_swift[0]["arguments"])
        self.assertEqual(single_swift[0]["arguments"][single_swift[0]["arguments"].index("-j") + 1], "6")
        single_helpers = self.read_jsonl(self.helper_log)
        self.assertEqual(len(single_helpers), 1)
        self.assertEqual(single_helpers[0]["lease_id"], "lease-multi-1")

        # 3. Explicit --jobs overrides CTRLX_BUILD_JOBS without adding a duplicate -j.
        queue_log.unlink()
        self.log.unlink()
        self.helper_log.unlink()
        res_explicit = self.run_script(
            "--target", "CtrlxNetworkingTests",
            "--target", "CtrlxCommonTests",
            "--", "--jobs", "2",
            extra_env=queue_env,
        )
        self.assertEqual(res_explicit.returncode, 0, res_explicit.stderr)
        self.assertEqual(len([r for r in self.read_jsonl(queue_log) if r["event"] == "acquire"]), 1)
        for call in self.read_jsonl(self.log):
            self.assertNotIn("-j", call["arguments"])
            j_idx = call["arguments"].index("--jobs")
            self.assertEqual(call["arguments"][j_idx + 1], "2")

        # 4. Build failure stops immediately inside the single lease and skips tests.
        queue_log.unlink()
        self.log.unlink()
        self.helper_log.unlink()
        native = self.file("CtrlxPackage/.build/arm64-apple-macosx/debug/object.o")
        res_fail = self.run_script(
            "--target", "CtrlxNetworkingTests",
            "--target", "CtrlxCommonTests",
            "--target", "StopFinalityEvaluations",
            build_status_map={"CtrlxNetworkingTests": 0, "CtrlxCommonTests": 4, "StopFinalityEvaluations": 0},
            extra_env=queue_env,
        )
        self.assertEqual(res_fail.returncode, 4, res_fail.stderr)
        q_fail = self.read_jsonl(queue_log)
        self.assertEqual(len([r for r in q_fail if r["event"] == "acquire"]), 1)
        self.assertEqual([r["rc"] for r in q_fail if r["event"] == "release"], [4])
        self.assertEqual(
            [c["arguments"][2] for c in self.read_jsonl(self.log)],
            ["CtrlxNetworkingTests", "CtrlxCommonTests"],
        )
        self.assertEqual(self.read_jsonl(self.helper_log), [])
        self.assertTrue(native.exists())

        # 5. Test failure propagates exit code through the single lease, skips cleanup, and prints banner once.
        queue_log.unlink(missing_ok=True)
        self.log.unlink(missing_ok=True)
        self.helper_log.unlink(missing_ok=True)
        native = self.file("CtrlxPackage/.build/arm64-apple-macosx/debug/object.o")
        res_test_fail = self.run_script(
            "--target", "CtrlxNetworkingTests",
            "--target", "CtrlxCommonTests",
            helper_status_map={"CtrlxNetworkingTests": 3, "CtrlxCommonTests": 0},
            extra_env=queue_env,
        )
        self.assertEqual(res_test_fail.returncode, 3, res_test_fail.stderr)
        q_test_fail = self.read_jsonl(queue_log)
        self.assertEqual(len([r for r in q_test_fail if r["event"] == "acquire"]), 1)
        self.assertEqual([r["rc"] for r in q_test_fail if r["event"] == "release"], [3])
        self.assertTrue(all(c["lease_id"] == "lease-multi-1" for c in self.read_jsonl(self.helper_log)))
        self.assertEqual(res_test_fail.stdout.count("Unit tests failed (exit code: 3)."), 1)
        self.assertTrue(native.exists())

    def test_save_space_only_cleans_after_tests_succeed(self):
        for status in (0, 7):
            with self.subTest(status=status):
                native = self.file("CtrlxPackage/.build/arm64-apple-macosx/debug/object.o")
                index = self.file("CtrlxPackage/.build/out/v5/records/index")
                intermediate = self.file("CtrlxPackage/.build/out/Intermediates.noindex/object.o")
                product = self.file("CtrlxPackage/.build/out/Products/Debug/test.xctest/executable")
                dependency = self.file("CtrlxPackage/.build/checkouts/dependency.swift")
                result = self.run_script("--save-space", "--", "--filter", "SomeSuite", status=status)
                self.assertEqual(result.returncode, status, result.stderr)
                self.assertEqual(native.exists(), status != 0)
                self.assertEqual(index.exists(), status != 0)
                self.assertEqual(intermediate.exists(), status != 0)
                self.assertTrue(product.exists())
                self.assertTrue(dependency.exists())
                self.assertIn("passed" if status == 0 else "failed", result.stdout)

    def test_managed_options_are_rejected_before_building_or_cleaning(self):
        native = self.file("CtrlxPackage/.build/arm64-apple-macosx/debug/object.o")
        for arguments in (
            ("--build-system", "native"), ("--build-system=native",),
            ("--enable-index-store",), ("--auto-index-store",),
            ("--scratch-path", "/outside"), ("--scratch-path=/outside",),
            ("--package-path", "/outside"), ("--package-path=/outside",),
        ):
            with self.subTest(arguments=arguments):
                result = self.run_script("--", *arguments)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("managed by this script", result.stderr)
                self.assertFalse(self.log.exists())
                self.assertTrue(native.exists())

    def test_failed_default_run_keeps_caches_and_reports_original_exit_code(self):
        native = self.file("CtrlxPackage/.build/arm64-apple-macosx/debug/object.o")
        index = self.file("CtrlxPackage/.build/out/v5/records/index")
        result = self.run_script(status=9)
        self.assertEqual(result.returncode, 9, result.stderr)
        self.assertIn("failed (exit code: 9)", result.stdout)
        self.assertTrue(native.exists())
        self.assertTrue(index.exists())

    def test_help_and_unknown_flags_do_not_build(self):
        help_result = self.run_script("--help")
        self.assertEqual(help_result.returncode, 0, help_result.stderr)
        self.assertIn("--target", help_result.stdout)
        self.assertIn("--skip-build", help_result.stdout)
        self.assertIn("--save-space", help_result.stdout)
        self.assertNotEqual(self.run_script("--unknown").returncode, 0)
        self.assertFalse(self.log.exists())

    def test_single_target_routes_build_and_helper_flags_and_supports_non_tests_suffix(self):
        native = self.file("CtrlxPackage/.build/arm64-apple-macosx/debug/object.o")
        index = self.file("CtrlxPackage/.build/out/v5/records/index")
        intermediate = self.file("CtrlxPackage/.build/out/Intermediates.noindex/object.o")
        result = self.run_script(
            "--target", "StopFinalityEvaluations",
            "--",
            "--jobs", "2",
            "--skip-update",
            "--no-parallel",
            "--filter", "EvalSuite",
            "--skip=SlowCase",
            "--maximum-repetitions", "3",
            "--repeat-until", "fail",
            "--xunit-output", "/tmp/single.xml",
            "--attachments-path", "/tmp/att",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        swift_calls = self.read_jsonl(self.log)
        self.assertEqual(len(swift_calls), 1)
        self.assertEqual(
            swift_calls[0]["arguments"][:6],
            ["build", "--target", "StopFinalityEvaluations", "--build-system", "swiftbuild", "--disable-index-store"],
        )
        self.assertEqual(swift_calls[0]["arguments"][-3:], ["--jobs", "2", "--skip-update"])

        helper_calls = self.read_jsonl(self.helper_log)
        self.assertEqual(len(helper_calls), 1)
        self.assertEqual(helper_calls[0]["target"], "StopFinalityEvaluations")
        hargs = helper_calls[0]["arguments"]
        self.assertIn("--testing-library", hargs)
        self.assertIn("swift-testing", hargs)
        self.assertIn("--no-parallel", hargs)
        self.assertIn("--filter", hargs)
        self.assertIn("EvalSuite", hargs)
        self.assertIn("--skip", hargs)
        self.assertIn("SlowCase", hargs)
        self.assertIn("--repetitions", hargs)
        self.assertIn("3", hargs)
        self.assertNotIn("--maximum-repetitions", hargs)
        self.assertIn("--repeat-until", hargs)
        self.assertIn("fail", hargs)
        self.assertIn("--xunit-output", hargs)
        self.assertIn("/tmp/single.xml", hargs)
        self.assertIn("--attachments-path", hargs)
        self.assertIn("/tmp/att", hargs)
        self.assertFalse(native.exists())
        self.assertFalse(index.exists())
        self.assertTrue(intermediate.exists())

    def test_target_validation_rejects_library_and_unknown_targets_before_build(self):
        for bad in ("CtrlxCommon", "NonExistentTests", "../bad", ""):
            with self.subTest(target=bad):
                result = self.run_script("--target", bad)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(self.read_jsonl(self.log), [])
                self.assertEqual(self.read_jsonl(self.helper_log), [])

    def test_target_skip_build_reuses_products_and_fails_cleanly_when_missing(self):
        native = self.file("CtrlxPackage/.build/arm64-apple-macosx/debug/object.o")
        missing = self.run_script("--target", "CtrlxNetworkingTests", "--skip-build", "--", "--filter", "Wire")
        self.assertNotEqual(missing.returncode, 0)
        self.assertIn("Missing compiled test product", missing.stderr)
        self.assertIn("without --skip-build", missing.stderr)
        self.assertEqual(self.read_jsonl(self.log), [])
        self.assertEqual(self.read_jsonl(self.helper_log), [])
        self.assertTrue(native.exists())

        self.prebuild_bundle("CtrlxNetworkingTests")
        ok = self.run_script("--target", "CtrlxNetworkingTests", "--skip-build", "--", "--filter", "Wire")
        self.assertEqual(ok.returncode, 0, ok.stderr)
        self.assertIn("--skip-build reuses existing compiled test products", ok.stdout)
        self.assertEqual(self.read_jsonl(self.log), [])
        self.assertEqual(len(self.read_jsonl(self.helper_log)), 1)
        self.assertFalse(native.exists())

    def test_target_mode_rejects_unsupported_and_conflicting_flags_before_build(self):
        cases = (
            (["--target", "--skip-build"], "Missing value for --target"),
            (["--target", "CtrlxNetworkingTests", "--target", "CtrlxCommonTests", "--", "--xunit-output", "/tmp/out.xml"], "--xunit-output cannot be combined"),
            (["--target", "CtrlxNetworkingTests", "--", "--num-workers", "4"], "--num-workers"),
            (["--target", "CtrlxNetworkingTests", "--", "--enable-code-coverage"], "not supported in --target mode"),
            (["--target", "CtrlxNetworkingTests", "--", "-s", "Suite.test"], "not supported in --target mode"),
            (["--target", "CtrlxNetworkingTests", "--", "-l", "--filter", "Wire"], "--list-tests cannot be combined"),
            (["--target", "CtrlxNetworkingTests", "--", "--list-tests", "--skip", "Slow"], "--list-tests cannot be combined"),
            (["--target", "CtrlxNetworkingTests", "--", "--list-tests", "--xunit-output", "/tmp/x.xml"], "--list-tests cannot be combined"),
            (["--target", "CtrlxNetworkingTests", "--", "--list-tests", "--attachments-path", "/tmp/att"], "--list-tests cannot be combined"),
            (["--target", "CtrlxNetworkingTests", "--", "--list-tests", "--no-parallel"], "--list-tests cannot be combined"),
            (["--target", "CtrlxNetworkingTests", "--", "--list-tests", "--parallel"], "--list-tests cannot be combined"),
            (["--target", "CtrlxNetworkingTests", "--", "--repeat-until", "fail"], "requires --maximum-repetitions"),
            (["--target", "CtrlxNetworkingTests", "--", "--maximum-repetitions", "0"], "positive integer"),
            (["--target", "CtrlxNetworkingTests", "--", "--maximum-repetitions", "2", "--repeat-until", "always"], "expected 'pass' or 'fail'"),
            (["--target", "CtrlxNetworkingTests", "--", "--jobs", "0"], "Invalid --jobs value"),
            (["--target", "CtrlxNetworkingTests", "--", "--filter", ""], "Missing value for --filter"),
            (["--target", "CtrlxNetworkingTests", "--", "--skip", "--enable-code-coverage"], "Missing value for --skip"),
            (["--target", "CtrlxNetworkingTests", "--", "--xunit-output", "--no-parallel"], "Missing value for --xunit-output"),
            (["--target", "CtrlxNetworkingTests", "--", "--skip", "--list-tests"], "Missing value for --skip"),
            (["--target", "CtrlxNetworkingTests", "--", "-j", "--filter", "Wire"], "Missing value for -j"),
            (["--target", "CtrlxNetworkingTests", "--", "--attachments-path", "--no-parallel"], "Missing value for --attachments-path"),
            (["--target", "CtrlxNetworkingTests", "--", "--filter=--list-tests", "--skip", ".*"], "Invalid value for --filter"),
            (["--target", "CtrlxNetworkingTests", "--", "--filter", "^__NoSuchSuite__$", "--skip=--list-tests"], "Invalid value for --skip"),
            (["--target", "CtrlxNetworkingTests", "--", "--xunit-output=--list-tests"], "Invalid value for --xunit-output"),
            (["--target", "CtrlxNetworkingTests", "--", "--attachments-path=--list-tests"], "Invalid value for --attachments-path"),
            (["--target", "CtrlxNetworkingTests", "--", "--filter=--no-parallel"], "Invalid value for --filter"),
        )
        for args, expected in cases:
            with self.subTest(args=args):
                result = self.run_script(*args)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(expected, result.stderr)
                self.assertEqual(self.read_jsonl(self.log), [])
                self.assertEqual(self.read_jsonl(self.helper_log), [])

    def test_equals_form_still_allows_leading_dash_filter_value(self):
        self.prebuild_bundle("CtrlxNetworkingTests")
        result = self.run_script("--target", "CtrlxNetworkingTests", "--skip-build", "--", "--filter=-dashSuite")
        self.assertEqual(result.returncode, 0, result.stderr)
        hargs = self.read_jsonl(self.helper_log)[0]["arguments"]
        self.assertIn("--filter", hargs)
        self.assertIn("-dashSuite", hargs)

    def test_target_mode_list_tests_maps_short_flag_and_does_not_claim_tests_passed(self):
        self.prebuild_bundle("CtrlxNetworkingTests")
        self.prebuild_bundle("CtrlxCommonTests")
        single = self.run_script("--target", "CtrlxNetworkingTests", "--skip-build", "--", "-l")
        self.assertEqual(single.returncode, 0, single.stderr)
        helper_calls = self.read_jsonl(self.helper_log)
        self.assertEqual(len(helper_calls), 1)
        self.assertIn("--list-tests", helper_calls[0]["arguments"])
        self.assertNotIn("-l", helper_calls[0]["arguments"])
        self.assertIn("Unit test listing completed.", single.stdout)
        self.assertNotIn("All unit tests passed.", single.stdout)

        self.helper_log.unlink(missing_ok=True)
        multi = self.run_script(
            "--target", "CtrlxNetworkingTests",
            "--target", "CtrlxCommonTests",
            "--skip-build", "--", "--list-tests",
        )
        self.assertEqual(multi.returncode, 0, multi.stderr)
        self.assertIn("Target summary — listed: CtrlxNetworkingTests CtrlxCommonTests | failed: none", multi.stdout)
        self.assertIn("Unit test listing completed.", multi.stdout)
        self.assertNotIn("All unit tests passed.", multi.stdout)
        self.assertNotIn("passed:", multi.stdout)

        default_list = self.run_script("--", "--list-tests")
        self.assertEqual(default_list.returncode, 0, default_list.stderr)
        self.assertIn("Unit test listing completed.", default_list.stdout)
        self.assertNotIn("All unit tests passed.", default_list.stdout)

        # Filtering for a suite named "list" in default mode still runs tests (not list subcommand).
        filter_list = self.run_script("--", "--filter", "list")
        self.assertEqual(filter_list.returncode, 0, filter_list.stderr)
        self.assertIn("All unit tests passed.", filter_list.stdout)
        self.assertNotIn("Unit test listing completed.", filter_list.stdout)

    def test_multi_target_outcomes_and_cache_preservation(self):
        # 1. Partial zero-match succeeds (target 1 passes, target 2 returns 69).
        native = self.file("CtrlxPackage/.build/arm64-apple-macosx/debug/object.o")
        partial = self.run_script(
            "--target", "CtrlxNetworkingTests",
            "--target", "CtrlxCommonTests",
            "--target", "CtrlxNetworkingTests",  # deduplicated
            "--", "--filter", "WireOnly",
            helper_status_map={"CtrlxNetworkingTests": 0, "CtrlxCommonTests": 69},
        )
        self.assertEqual(partial.returncode, 0, partial.stderr)
        self.assertEqual([c["target"] for c in self.read_jsonl(self.helper_log)], ["CtrlxNetworkingTests", "CtrlxCommonTests"])
        self.assertIn("passed: CtrlxNetworkingTests", partial.stdout)
        self.assertIn("no-match: CtrlxCommonTests", partial.stdout)
        self.assertFalse(native.exists())

        # 2. Without any --filter/--skip, exit 69 on any target is a failure and preserves caches.
        self.log.unlink(missing_ok=True)
        self.helper_log.unlink(missing_ok=True)
        native = self.file("CtrlxPackage/.build/arm64-apple-macosx/debug/object.o")
        unfiltered_empty = self.run_script(
            "--target", "CtrlxNetworkingTests",
            "--target", "StopFinalityEvaluations",
            helper_status_map={"CtrlxNetworkingTests": 0, "StopFinalityEvaluations": 69},
        )
        self.assertEqual(unfiltered_empty.returncode, 69)
        self.assertIn("passed: CtrlxNetworkingTests", unfiltered_empty.stdout)
        self.assertIn("failed: StopFinalityEvaluations(exit 69)", unfiltered_empty.stdout)
        self.assertNotIn("All unit tests passed.", unfiltered_empty.stdout)
        self.assertTrue(native.exists())

        # 3. All zero-match fails with 69 and preserves caches.
        self.log.unlink(missing_ok=True)
        self.helper_log.unlink(missing_ok=True)
        native = self.file("CtrlxPackage/.build/arm64-apple-macosx/debug/object.o")
        all_zero = self.run_script(
            "--target", "CtrlxNetworkingTests",
            "--target", "CtrlxCommonTests",
            "--", "--filter", "MissingEverywhere",
            helper_status_map={"CtrlxNetworkingTests": 69, "CtrlxCommonTests": 69},
        )
        self.assertEqual(all_zero.returncode, 69)
        self.assertIn("No tests matched across target(s)", all_zero.stderr)
        self.assertTrue(native.exists())

        # 3. First target fails, second succeeds -> overall fails with first exit code and preserves caches.
        self.log.unlink(missing_ok=True)
        self.helper_log.unlink(missing_ok=True)
        native = self.file("CtrlxPackage/.build/arm64-apple-macosx/debug/object.o")
        first_fail = self.run_script(
            "--target", "CtrlxNetworkingTests",
            "--target", "CtrlxCommonTests",
            "--save-space",
            helper_status_map={"CtrlxNetworkingTests": 3, "CtrlxCommonTests": 0},
        )
        self.assertEqual(first_fail.returncode, 3)
        self.assertIn("failed: CtrlxNetworkingTests(exit 3)", first_fail.stdout)
        self.assertIn("passed: CtrlxCommonTests", first_fail.stdout)
        self.assertTrue(native.exists())

        # 4. Build failure stops before running helper and preserves caches.
        self.log.unlink(missing_ok=True)
        self.helper_log.unlink(missing_ok=True)
        native = self.file("CtrlxPackage/.build/arm64-apple-macosx/debug/object.o")
        build_fail = self.run_script(
            "--target", "CtrlxNetworkingTests",
            "--target", "CtrlxCommonTests",
            build_status_map={"CtrlxNetworkingTests": 0, "CtrlxCommonTests": 2},
        )
        self.assertEqual(build_fail.returncode, 2)
        self.assertEqual(self.read_jsonl(self.helper_log), [])
        self.assertTrue(native.exists())

    def test_target_mode_save_space_cleans_on_success_and_keeps_products(self):
        intermediate = self.file("CtrlxPackage/.build/out/Intermediates.noindex/object.o")
        dependency = self.file("CtrlxPackage/.build/checkouts/dependency.swift")
        result = self.run_script("--target", "CtrlxNetworkingTests", "--save-space")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(intermediate.exists())
        self.assertTrue(dependency.exists())
        self.assertTrue(
            (self.root / "CtrlxPackage/.build/out/Products/Debug/CtrlxNetworkingTests.xctest/Contents/MacOS/CtrlxNetworkingTests").exists()
        )


if __name__ == "__main__":
    unittest.main()
