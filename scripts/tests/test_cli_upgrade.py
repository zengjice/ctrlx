"""Real CLI error/diagnostic envelopes against disposable Unix sockets only."""

from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import plistlib
import shutil
import socket
import subprocess
import tempfile
import unittest


CLI = os.environ.get("CTRLX_SKILL_TEST_CLI", str(Path(__file__).resolve().parents[2] / "CtrlxPackage/.build/out/Products/Debug/CtrlxCLI"))


class CLIUpgrade(unittest.TestCase):
    def run_cli(self, *args):
        return subprocess.run([CLI, *args], text=True, capture_output=True, timeout=10)

    def serve(self, replies, command):
        with tempfile.TemporaryDirectory(prefix="cx-cli-", dir="/tmp") as temporary:
            path = temporary + "/api.sock"
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
                listener.bind(path)
                listener.listen()
                listener.settimeout(10)
                def respond():
                    requests = []
                    for reply in replies:
                        connection, _ = listener.accept()
                        with connection, connection.makefile("rb") as stream:
                            request = json.loads(stream.readline())
                            requests.append(request)
                            response = {"id": request["id"], **reply}
                            connection.sendall(json.dumps(response).encode() + b"\n")
                    return requests
                with ThreadPoolExecutor(max_workers=1) as pool:
                    pending = pool.submit(respond)
                    result = self.run_cli(*command, "--socket", path, "--json")
                    return result, pending.result(timeout=12)

    def test_plugin_rpc_error_is_json_and_nonzero(self):
        result, requests = self.serve([{"ok": False, "error": {"code": "not_found", "message": "Fixture plugin absent"}}], ["plugin", "info", "missing"])
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(json.loads(result.stdout)["error"]["code"], "not_found")
        self.assertEqual(requests[0]["method"], "plugin.info")

    def test_transport_error_is_json_and_does_not_replay(self):
        result = self.run_cli("plugin", "info", "missing", "--json", "--socket", "/tmp/ctrlx-upgrade-never-created.sock")
        self.assertNotEqual(result.returncode, 0)
        error = json.loads(result.stdout)["error"]
        self.assertEqual(error["code"], "transport_error")
        self.assertIn("Failed to connect", error["message"])

    def test_old_host_capability_failure_is_json(self):
        result, requests = self.serve([{"ok": True, "result": {"methods": ["system.ping"]}}], ["doctor"])
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(json.loads(result.stdout)["error"]["code"], "unsupported_method")
        self.assertEqual(len(requests), 1)

    def test_due_filter_is_not_sent_to_a_host_without_date_support(self):
        result, requests = self.serve([{"ok": True, "result": {"methods": ["notes.list"]}}], ["notes", "list", "--room", "work", "--due"])
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(json.loads(result.stdout)["error"]["code"], "unsupported_method")
        self.assertEqual(len(requests), 1)

    def test_version_is_available_without_an_app(self):
        result = self.run_cli("version", "--json", "--socket", "/tmp/ctrlx-version-no-server.sock")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)["result"]["socket"], "/tmp/ctrlx-version-no-server.sock")
        self.assertEqual(self.run_cli("--version").returncode, 0)

    def test_packaged_cli_reports_its_enclosing_app_version(self):
        with tempfile.TemporaryDirectory(prefix="cx-cli-version-") as temporary:
            contents = Path(temporary) / "Fixture.app/Contents"
            executable = contents / "MacOS/CtrlXCLI"
            executable.parent.mkdir(parents=True)
            shutil.copy2(CLI, executable)
            (contents / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "CtrlXCLI", "CFBundleIdentifier": "example.ctrlx-cli-fixture", "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "9.8.7", "CFBundleVersion": "42"}))
            result = subprocess.run([str(executable), "--version"], text=True, capture_output=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip(), "9.8.7 (42)")
            alias = subprocess.run(["ctrlx", "version", "--json"], executable=str(executable), text=True, capture_output=True, timeout=10)
            self.assertEqual(alias.returncode, 0, alias.stderr)
            details = json.loads(alias.stdout)["result"]
            self.assertEqual(details["version"], "9.8.7 (42)")
            self.assertEqual(Path(details["executable"]).resolve(), executable.resolve())

    def test_doctor_combines_the_cli_and_the_app_build(self):
        result, requests = self.serve([
            {"ok": True, "result": {"methods": ["system.diagnostics"]}},
            {"ok": True, "result": {"app_version": "fixture", "api_version": 1}},
        ], ["doctor"])
        self.assertEqual(result.returncode, 0, result.stderr)
        value = json.loads(result.stdout)["result"]
        self.assertEqual(value["host"]["app_version"], "fixture")
        self.assertIn("executable", value["cli"])
        self.assertEqual([r["method"] for r in requests], ["system.capabilities", "system.diagnostics"])


if __name__ == "__main__":
    unittest.main()
