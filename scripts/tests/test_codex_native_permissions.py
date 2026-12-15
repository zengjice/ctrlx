#!/usr/bin/env python3
"""Run the real bridge against a private Unix socket, without a live Agent."""
import json
import os
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest

HOOK = Path(__file__).resolve().parents[2] / "plugin/codex/ctrlx-hooks/scripts/hook.py"


class NativePermissions(unittest.TestCase):
    def run_bridge(self, replies, command="echo ok", event="PermissionRequest", delay=0):
        with tempfile.TemporaryDirectory(prefix="cx-permission-", dir="/tmp") as directory:
            root = Path(directory)
            state = root / ".ctrlx/state"
            state.mkdir(parents=True)
            path = str(state / "ingress.sock")
            frames, errors = [], []
            listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            listener.bind(path)
            listener.listen()
            listener.settimeout(5)

            def exact(connection, count):
                data = b""
                while len(data) < count:
                    part = connection.recv(count - len(data))
                    if not part:
                        raise EOFError("Incomplete frame")
                    data += part
                return data

            def host():
                try:
                    for reply in replies:
                        with listener.accept()[0] as connection:
                            size = struct.unpack(">I", exact(connection, 4))[0]
                            frames.append(json.loads(exact(connection, size)))
                            self.assertEqual(connection.recv(1), b"")
                            if delay:
                                time.sleep(delay)
                            connection.sendall(reply)
                except Exception as error:
                    errors.append(error)

            worker = threading.Thread(target=host)
            worker.start()
            try:
                result = subprocess.run(
                    [sys.executable, str(HOOK)], input=json.dumps({
                        "hook_event_name": event, "session_id": "fixture",
                        "tool_name": "Bash", "tool_input": {"command": command},
                    }), text=True, capture_output=True, timeout=8 + delay,
                    env={**os.environ, "HOME": str(root), "TMUX_PANE": "%fixture"},
                )
            finally:
                worker.join(timeout=6)
                listener.close()
            self.assertFalse(worker.is_alive())
            self.assertFalse(errors, errors)
            self.assertEqual(result.returncode, 0, result.stderr)
            return result.stdout, frames

    def test_native_allow_forwards_commands_verbatim_and_outputs_once(self):
        for command in ("echo ok", 'function demoHost { echo "$@"; }\ndemoHost resources\ndf -h .',
                        'await tools.exec_command({cmd: "echo nested"})'):
            with self.subTest(command=command):
                stdout, frames = self.run_bridge([b"\x02"], command)
                self.assertEqual(json.loads(stdout), {"hookSpecificOutput": {
                    "hookEventName": "PermissionRequest", "decision": {"behavior": "allow"},
                }})
                self.assertEqual(len(stdout.splitlines()), 1)
                self.assertEqual(frames[0]["payload"]["tool_input"]["command"], command)
                self.assertEqual(frames[0]["context"]["CTRLX_NATIVE_PERMISSION"], "1")

    def test_receipt_or_fallthrough_never_means_allow(self):
        for reply in (b"\x01", b"\x03", b"invalid"):
            with self.subTest(reply=reply):
                stdout, _ = self.run_bridge([reply])
                self.assertEqual(stdout, "")

    def test_restart_retries_same_request_and_prints_only_one_native_decision(self):
        stdout, frames = self.run_bridge([b"", b"\x02"])
        self.assertEqual(len(frames), 2)
        self.assertEqual(frames[0], frames[1])
        self.assertEqual(len(stdout.splitlines()), 1)

    def test_slow_decision_keeps_the_original_connection(self):
        stdout, frames = self.run_bridge([b"\x02"], delay=5.25)
        self.assertEqual(len(frames), 1)
        self.assertEqual(json.loads(stdout)["hookSpecificOutput"]["decision"], {"behavior": "allow"})

    def test_ordinary_hooks_do_not_opt_into_native_approval(self):
        stdout, frames = self.run_bridge([b"\x02"], event="PostToolUse")
        self.assertEqual(stdout, "")
        self.assertNotIn("CTRLX_NATIVE_PERMISSION", frames[0]["context"])


if __name__ == "__main__":
    unittest.main()
