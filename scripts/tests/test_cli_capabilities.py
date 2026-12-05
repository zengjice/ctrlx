"""Run a built CLI against private, in-memory socket fixtures; never the live Host."""

import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import threading
import unittest
import uuid


class CLIServer:
    def __init__(self, root):
        self.path = str(root / "api.sock")
        self.socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.socket.bind(self.path)
        self.socket.listen()
        self.methods = {"notes.rooms", "notes.list", "notes.get", "notes.create", "notes.update", "notes.setStatus", "notes.delete", "cache.info", "cache.clean", "relay.speedTest"}
        self.calls = []
        self.note = {"id": str(uuid.uuid4()), "text": "正文\n" * 30_000, "content": {"blocks": [{"text": {"_0": "before"}}, {"image": {"_0": {"format": "png", "data": "eHh4"}}}, {"text": {"_0": "after"}}]}}
        self.revision = str(uuid.uuid4())
        self.thread = threading.Thread(target=self.serve, daemon=True)
        self.thread.start()

    def serve(self):
        while True:
            connection, _ = self.socket.accept()
            with connection:
                data = connection.makefile("rb").readline()
                if not data:
                    return
                request = json.loads(data)
                self.calls.append(request)
                method, params = request["method"], request["params"]
                if method == "system.capabilities":
                    result = {"methods": sorted(self.methods)}
                elif method == "notes.get":
                    result = {"note": self.note, "revision": self.revision}
                elif method == "notes.list":
                    result = {"notes": [{"id": self.note["id"], "text": "Preview", "image_count": 1}], "revision": self.revision, "next_offset": None}
                else:
                    result = {"received_method": method, "received_params": params}
                response = {"id": request["id"], "ok": True, "result": result}
                connection.sendall(json.dumps(response, ensure_ascii=False).encode() + b"\n")

    def close(self):
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.connect(self.path)
            client.shutdown(socket.SHUT_WR)
        self.thread.join(timeout=5)
        self.socket.close()
        if self.thread.is_alive():
            raise RuntimeError("CLI fixture did not stop")


class CLICapabilitiesTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        executable = os.environ.get("CTRLX_CLI_TEST_EXECUTABLE")
        if not executable or not Path(executable).is_file():
            raise unittest.SkipTest("Set CTRLX_CLI_TEST_EXECUTABLE to the built CLI")
        cls.executable = str(Path(executable).resolve())

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="ctrlx-cli-test-", dir="/tmp")
        self.root = Path(self.temporary.name)
        self.server = CLIServer(self.root)

    def tearDown(self):
        self.server.close()
        self.temporary.cleanup()

    def run_cli(self, *args, success=True, json_output=True):
        command = [self.executable, *args, "--socket", self.server.path]
        if json_output:
            command.append("--json")
        result = subprocess.run(command, capture_output=True, text=True, timeout=15)
        self.assertEqual(result.returncode == 0, success, result.stderr)
        return json.loads(result.stdout) if success and json_output else result

    def test_help_and_shell_completion_include_new_commands(self):
        result = subprocess.run([self.executable, "--help"], capture_output=True, text=True, check=True)
        for command in ("notes", "cache", "relay"):
            self.assertIn(command, result.stdout)
        completion = subprocess.run([self.executable, "--generate-completion-script", "zsh"], capture_output=True, text=True, check=True)
        self.assertIn("notes", completion.stdout)
        self.assertIn("speed-test", completion.stdout)

    def test_large_note_show_and_ordered_export_are_not_truncated(self):
        result = self.run_cli("notes", "show", self.server.note["id"], "--room", "work")
        self.assertEqual(result["result"]["note"], self.server.note)
        plain = self.run_cli("notes", "show", self.server.note["id"], "--room", "work", json_output=False)
        self.assertEqual(plain.stdout, self.server.note["text"] + "\n")
        output = self.root / "note.json"
        self.run_cli("notes", "export", self.server.note["id"], "--room", "work", "--output", str(output))
        self.assertEqual(json.loads(output.read_text()), self.server.note["content"])

    def test_note_writes_status_and_file_paths_use_the_selected_room(self):
        content = self.root / "note.json"
        content.write_text(json.dumps(self.server.note["content"]))
        identifier = str(uuid.uuid4())
        result = self.run_cli("note", "add", "--room", "work", "--id", identifier, "--text", "New draft")
        self.assertEqual(result["result"]["received_params"]["id"], identifier.upper())
        self.run_cli("notes", "update", identifier, "--room", "work", "--revision", self.server.revision, "--content-file", str(content))
        self.assertEqual(self.server.calls[-1]["params"]["content_file"], str(content))
        result = self.run_cli("notes", "status", identifier, "pending", "--room", "work", "--revision", self.server.revision)
        self.assertEqual(result["result"]["received_params"]["status"], "pendingAcceptance")
        self.run_cli("notes", "delete", identifier, "--room", "work", "--revision", self.server.revision)
        self.assertEqual(self.server.calls[-1]["method"], "notes.delete")

    def test_old_hosts_are_rejected_before_mutation(self):
        self.server.methods.clear()
        result = self.run_cli("notes", "add", "--room", "work", "--text", "Must not save", success=False)
        self.assertIn("Update the CtrlX app", result.stderr)
        self.assertEqual([call["method"] for call in self.server.calls], ["system.capabilities"])

    def test_cache_and_relay_parameters_do_not_expose_credentials(self):
        result = self.run_cli("cache", "clean", "--kind", "network")
        self.assertEqual(result["result"]["received_params"], {"kind": "network"})
        result = self.run_cli("relay", "speed-test", "--server", "wss://fixture.test")
        self.assertEqual(result["result"]["received_params"], {"server": "wss://fixture.test"})
        before = len(self.server.calls)
        self.run_cli("cache", "clean", "--room", "work", success=False)
        self.assertEqual(len(self.server.calls), before)

    def test_workflow_start_transmits_only_explicit_overrides(self):
        role = str(uuid.uuid4())
        targets = {role: {key: str(uuid.uuid4()) for key in ("hostID", "windowID", "paneID")}}
        bindings = self.root / "roles.json"
        bindings.write_text(json.dumps(targets))
        request = str(uuid.uuid4())
        result = self.run_cli("orbie", "workflows", "start", str(uuid.uuid4()), "--revision", "3", "--request-id", request, "--expires-at", "2026-12-06T00:00:00Z", "--task", "Run-specific task", "--bindings", str(bindings))
        params = result["result"]["received_params"]
        self.assertEqual(params["requestID"], request.upper())
        self.assertEqual(params["initialInput"], {"text": "Run-specific task", "attachmentIDs": []})
        self.assertEqual(params["roleBindings"], targets)


if __name__ == "__main__":
    unittest.main()
