import importlib.util
import asyncio
import json
import os
from pathlib import Path
import socket
import struct
import tempfile
import unittest
from unittest.mock import patch


SOURCE = Path(__file__).resolve().parents[2] / "CtrlxPackage/Sources/CodexPluginCore/Resources/native_chat.py"
spec = importlib.util.spec_from_file_location("native_chat", SOURCE)
native = importlib.util.module_from_spec(spec)
spec.loader.exec_module(native)


class RPC:
    def __init__(self, failure=None, loaded=None):
        self.calls = []
        self.failure = failure
        self.loaded = loaded or ["thread"]

    def request(self, identifier, method, params):
        self.calls.append((method, params))
        if method == "thread/loaded/list":
            return {"data": self.loaded}
        if method == "thread/read":
            return {"thread": {"id": params["threadId"], "originator": "codex-tui", "threadSource": "user", "ephemeral": False, "canAcceptDirectInput": True}}
        if method == "thread/resume":
            return {"thread": {"id": params["threadId"]}}
        if method == "turn/start":
            if self.failure:
                raise self.failure
            return {"turn": {"id": "turn"}}
        return {}

    def send(self, _value):
        pass

    def close(self):
        pass


class NativeChatTests(unittest.TestCase):
    def test_native_entrypoint_detection_follows_symlinks_and_rejects_scripts(self):
        with tempfile.TemporaryDirectory() as folder:
            executable = Path(folder) / "codex"
            link = Path(folder) / "codex-link"
            link.symlink_to(executable)
            for magic in (b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xca\xfe\xba\xbe", b"\xbf\xba\xfe\xca"):
                executable.write_bytes(magic + b"fixture")
                self.assertTrue(native.is_macho(str(link)))
            for content in (b"#!/usr/bin/env node\n", b"#!/bin/sh\n", b"\x7fELF", b""):
                executable.write_bytes(content)
                self.assertFalse(native.is_macho(str(link)))
            self.assertFalse(native.is_macho(str(Path(folder) / "missing")))

    def test_script_launch_preserves_original_invocation_without_private_state(self):
        class Executed(Exception):
            pass
        with tempfile.TemporaryDirectory() as folder:
            entry = Path(folder) / "npm codex.js"
            entry.write_text("#!/usr/bin/env node\n")
            entry.chmod(0o700)
            link = Path(folder) / "codex"
            link.symlink_to(entry)
            arguments = ["resume", "session", "-C", "work space", "--no-daemon", "-c", 'model_provider="fixture"']
            with patch.dict(os.environ, {"CODEX_HOME": "/private account", "CODEX_MANAGED_BY_NPM": "1"}):
                environment = dict(os.environ)
                for executable in (entry, link):
                    with self.subTest(executable=executable), patch.object(native.os, "execv", side_effect=Executed) as execute, patch.object(native.subprocess, "run") as version, patch.object(native, "registry") as registry, patch.object(native.os, "umask") as umask:
                        with self.assertRaises(Executed):
                            native.launch(str(executable), arguments)
                        execute.assert_called_once_with(str(executable), [str(executable)] + arguments)
                        version.assert_not_called()
                        registry.assert_not_called()
                        umask.assert_not_called()
                        self.assertEqual(dict(os.environ), environment)

    def test_thread_selection_expires_the_startup_review_marker(self):
        saved = {"conversationID": None, "resumingWithHookBypass": True}
        selection = native.Selection(Path("/unused"), saved)
        with patch.object(native, "publish"):
            selection.client({"id": 1, "method": "hooks/list", "params": {}})
            self.assertTrue(saved["resumingWithHookBypass"])
            selection.client({"id": 2, "method": "thread/resume", "params": {"threadId": "user"}})
            self.assertNotIn("resumingWithHookBypass", saved)
            selection.client({"id": 3, "method": "thread/unsubscribe", "params": {"threadId": "user"}})
            self.assertIsNone(saved["conversationID"])
            self.assertNotIn("resumingWithHookBypass", saved)

    def test_disconnected_tui_cannot_leave_a_stale_chat_target(self):
        saved = {"conversationID": "user"}
        selection = native.Selection(Path("/unused"), saved)
        selection.connections = 2
        with patch.object(native, "publish") as published:
            selection.disconnected()
            self.assertEqual(saved["conversationID"], "user")
            published.assert_not_called()
            selection.disconnected()
            self.assertIsNone(saved["conversationID"])
            published.assert_called_once()

    def test_title_generation_does_not_replace_the_tui_conversation(self):
        saved = {"conversationID": "user"}
        selection = native.Selection(Path("/unused"), saved)
        with patch.object(native, "publish"):
            selection.client({"id": "title", "method": "thread/start", "params": {"ephemeral": True, "threadSource": "thread_title"}})
            selection.server({"id": "title", "result": {"thread": {"id": "title-thread", "threadSource": "thread_title", "ephemeral": True}}})
            selection.client({"id": "title-input", "method": "turn/start", "params": {"threadId": "title-thread"}})
            selection.client({"id": "title-close", "method": "thread/unsubscribe", "params": {"threadId": "title-thread"}})
        self.assertEqual(saved["conversationID"], "user")

    def test_native_resume_switches_and_rejected_resume_restores_selection(self):
        saved = {"conversationID": "old"}
        selection = native.Selection(Path("/unused"), saved)
        with patch.object(native, "publish"):
            selection.client({"id": 1, "method": "thread/resume", "params": {"threadId": "new"}})
            self.assertEqual(saved["conversationID"], "new")
            selection.server({"id": 1, "error": {"message": "Rejected"}})
            self.assertEqual(saved["conversationID"], "old")
            selection.client({"id": 2, "method": "thread/start", "params": {}})
            self.assertIsNone(saved["conversationID"])
            selection.server({"id": 2, "result": {"thread": {"id": "new", "threadSource": "user"}}})
            self.assertEqual(saved["conversationID"], "new")

    def submit(self, rpc, **overrides):
        request = {"processID": 200, "runtimeID": "501:200:1:0", "conversationID": "thread", "messageID": "message", "text": "Chat input"}
        request.update(overrides)
        with patch.object(native, "binding", return_value={"socketPath": "/private/socket", "serverPID": 201, "conversationID": "thread"}), patch.object(native, "WebSocket", return_value=rpc):
            return native.submit(request)

    def test_same_loaded_thread_and_settings_are_preserved(self):
        rpc = RPC()
        self.assertEqual(self.submit(rpc), {"state": "accepted", "turnID": "turn"})
        methods = [method for method, _ in rpc.calls]
        self.assertEqual(methods, ["initialize", "thread/loaded/list", "thread/read", "turn/start"])
        self.assertFalse(rpc.calls[0][1]["capabilities"]["requiredHumanApproval"])
        self.assertEqual(rpc.calls[0][1]["clientInfo"]["name"], "codex-backend")
        self.assertEqual(rpc.calls[2][1], {"threadId": "thread", "includeTurns": False})
        self.assertEqual(rpc.calls[3][1]["clientUserMessageId"], "message")

    def test_unloaded_thread_is_never_resumed_or_created(self):
        rpc = RPC(loaded=["replacement"])
        self.assertEqual(self.submit(rpc)["state"], "notSent")
        self.assertNotIn("thread/resume", [method for method, _ in rpc.calls])
        self.assertNotIn("turn/start", [method for method, _ in rpc.calls])

    def test_first_input_uses_only_the_tui_selected_thread(self):
        self.assertEqual(self.submit(RPC(), conversationID="")["state"], "accepted")
        rpc = RPC(loaded=["thread", "background"])
        self.assertEqual(self.submit(rpc, conversationID="")["state"], "accepted")
        self.assertEqual(rpc.calls[-1][1]["threadId"], "thread")
        self.assertEqual(self.submit(RPC(), conversationID="old")["state"], "notSent")

    def test_rejected_request_is_not_sent_but_lost_reply_is_uncertain(self):
        for failure, expected in [(native.Rejected("Denied"), "notSent"), (EOFError("Disconnected"), "uncertain")]:
            with self.subTest(expected=expected):
                rpc = RPC(failure)
                self.assertEqual(self.submit(rpc)["state"], expected)
                self.assertEqual([method for method, _ in rpc.calls].count("turn/start"), 1)

    def test_process_is_revalidated_after_attaching_and_before_submission(self):
        rpc = RPC()
        request = {"processID": 200, "runtimeID": "runtime", "conversationID": "thread", "messageID": "message", "text": "input"}
        with patch.object(native, "binding", side_effect=[{"socketPath": "/private/socket", "serverPID": 201, "conversationID": "thread"}, RuntimeError("Replaced")]), patch.object(native, "WebSocket", return_value=rpc):
            self.assertEqual(native.submit(request)["state"], "notSent")
        self.assertNotIn("turn/start", [method for method, _ in rpc.calls])

    def test_images_use_native_image_inputs_and_keep_the_original_prompt(self):
        with tempfile.TemporaryDirectory() as folder:
            image = Path(folder) / "image with spaces.JPG"
            image.write_bytes(b"fixture")
            text = "Look at <%s> and <%s>\n[CtrlX message: fixture]" % (image, image)
            rpc = RPC()
            self.assertEqual(self.submit(rpc, text=text)["state"], "accepted")
            inputs = rpc.calls[-1][1]["input"]
            self.assertEqual(inputs, [{"type": "text", "text": text, "text_elements": []}, {"type": "localImage", "path": str(image)}])

    def test_launch_flags_keep_values_and_prompt_literals(self):
        original = os.getcwd()
        server, tui, directory, bypassed_resume = native.server_options(["--no-daemon", "-m", "--no-daemon", "-c", 'model_provider="fixture"', "--dangerously-bypass-hook-trust", "--", "--no-daemon"])
        self.assertFalse(bypassed_resume)
        self.assertEqual(server, ["-c", 'model_provider="fixture"', "--dangerously-bypass-hook-trust"])
        self.assertEqual(tui, ["-m", "--no-daemon", "-c", 'model_provider="fixture"', "--dangerously-bypass-hook-trust", "--", "--no-daemon"])
        self.assertEqual(directory, original)

    def test_relative_cd_is_resolved_once_without_changing_the_launcher_cwd(self):
        original = os.getcwd()
        server, tui, directory, bypassed_resume = native.server_options(["resume", "thread", "-C", "scripts", "--no-daemon"])
        self.assertFalse(bypassed_resume)
        self.assertEqual(os.getcwd(), original)
        self.assertEqual(directory, os.path.join(original, "scripts"))
        self.assertEqual(tui, ["resume", "thread", "-C", "scripts"])
        self.assertEqual(server, [])

    def test_only_resumes_with_an_explicit_hook_bypass_can_skip_startup_review(self):
        flag = "--dangerously-bypass-hook-trust"
        for args in [["resume", "id", "-C", "/project", flag], [flag, "-c", "model='test'", "resume", "--last"]]:
            with self.subTest(args=args):
                server, tui, _, bypassed_resume = native.server_options(args)
                self.assertTrue(bypassed_resume)
                self.assertIn(flag, server)
                self.assertIn(flag, tui)
        for args in [["resume", "id"], ["fork", "id", flag], ["-m", "resume", flag],
                     [flag, "--", "resume"], ["resume", "--", flag], ["resume", "-m", flag], ["resume", "-c", flag]]:
            with self.subTest(args=args):
                self.assertFalse(native.server_options(args)[3])

    def test_unsupported_launches_keep_native_tui_behavior(self):
        for args in [["--profile", "custom"], ["-pcustom"], ["--remote", "unix:///external"], ["--oss"], ["--local-provider", "ollama"], ["--cloud"]]:
            with self.subTest(args=args):
                self.assertIsNone(native.server_options(args))

    def websocket(self):
        client, server = socket.socketpair()
        connection = native.WebSocket.__new__(native.WebSocket)
        connection.socket = client
        connection.buffer = bytearray()
        self.addCleanup(client.close)
        self.addCleanup(server.close)
        return connection, server

    def test_masked_client_frames_and_extended_lengths(self):
        for text in ["small", "large" * 100, "larger" * 12000]:
            with self.subTest(length=len(text)):
                connection, server = self.websocket()
                # Avoid socket buffer blocking for the extended-length fixture.
                connection.socket.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 262144)
                connection.frame(1, text.encode())
                frame = server.recv(len(text) + 32)
                self.assertEqual(frame[0], 0x81)
                size = frame[1] & 127
                offset = 2
                if size == 126:
                    size = struct.unpack("!H", frame[2:4])[0]
                    offset = 4
                elif size == 127:
                    size = struct.unpack("!Q", frame[2:10])[0]
                    offset = 10
                mask = frame[offset:offset + 4]
                decoded = bytes(value ^ mask[i % 4] for i, value in enumerate(frame[offset + 4:]))
                self.assertEqual(size, len(text))
                self.assertEqual(decoded.decode(), text)

    def test_fragmented_server_json(self):
        connection, server = self.websocket()
        server.sendall(b'\x01\x06{"id":' + b'\x80\x021}')
        self.assertEqual(connection.receive(), {"id": 1})

    def test_binary_masked_and_oversized_server_frames_fail(self):
        for frame in [b"\x82\x00", b"\x81\x80", b"\x81\x7f" + struct.pack("!Q", native.WebSocket.limit + 1)]:
            with self.subTest(frame=frame):
                connection, server = self.websocket()
                server.sendall(frame)
                with self.assertRaises(RuntimeError):
                    connection.receive()

    def test_closed_connection_is_an_error(self):
        connection, server = self.websocket()
        server.close()
        with self.assertRaises(EOFError):
            connection.receive()


class NativeRelayTests(unittest.IsolatedAsyncioTestCase):
    async def test_native_wire_bytes_are_preserved_including_large_payloads(self):
        class Writer:
            def __init__(self):
                self.data = bytearray()
            def write(self, data):
                self.data.extend(data)
            async def drain(self):
                pass
        for payload in [json.dumps({"id": "selection", "result": {"thread": {"id": "native"}}}).encode(), b"x" * (2 * 1024 * 1024 + 1)]:
            with self.subTest(size=len(payload)):
                http = b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\n"
                frame = b"\x81\x7f" + struct.pack("!Q", len(payload)) + payload
                reader = asyncio.StreamReader()
                reader.feed_data(http + frame)
                reader.feed_eof()
                writer = Writer()
                observed = []
                with self.assertRaises(asyncio.IncompleteReadError):
                    await native.relay_frames(reader, writer, observed.append)
                self.assertEqual(writer.data, http + frame)
                self.assertEqual(len(observed), 1 if len(payload) < 2 * 1024 * 1024 else 0)


if __name__ == "__main__":
    unittest.main()
