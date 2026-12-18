import importlib.util
import asyncio
import json
import os
from pathlib import Path
import socket
import struct
import subprocess
import tempfile
import unittest
from types import SimpleNamespace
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
            self.assertIsNone(saved["conversationID"])
            selection.server({"id": 1, "error": {"message": "Rejected"}})
            self.assertEqual(saved["conversationID"], "old")
            selection.client({"id": 2, "method": "thread/start", "params": {}})
            self.assertIsNone(saved["conversationID"])
            selection.server({"id": 2, "result": {"thread": {"id": "new", "threadSource": "user", "ephemeral": False}}})
            self.assertEqual(saved["conversationID"], "new")

    def test_successful_switch_with_unknown_source_blocks_old_and_new_targets_until_verified(self):
        for method in ("thread/start", "thread/resume", "thread/fork"):
            for source in (None, "omitted"):
                with self.subTest(method=method, source=source):
                    saved = {"conversationID": "old", "socketPath": "/private/socket", "serverPID": 201}
                    selection = native.Selection(Path("/unused"), saved)
                    thread = {"id": "new", "ephemeral": False}
                    if source != "omitted":
                        thread["threadSource"] = source
                    with patch.object(native, "publish"):
                        selection.client({"id": 1, "method": method, "params": {"threadId": "new"}})
                        self.assertIsNone(saved["conversationID"])
                        selection.server({"id": 1, "result": {"thread": thread}})
                        for target in ("old", "new"):
                            for event in ("turn/start", "turn/steer"):
                                selection.client({"id": 2, "method": event, "params": {"threadId": target}})
                                self.assertIsNone(saved["conversationID"])
                        selection.client({"id": "retry", "method": "thread/resume", "params": {"threadId": "new"}})
                        selection.server({"id": "retry", "error": {"message": "Rejected"}})
                        selection.client({"id": "late", "method": "turn/start", "params": {"threadId": "old"}})
                        self.assertIsNone(saved["conversationID"])
                        for target in ("old", "new"):
                            rpc = RPC(loaded=["old", "new"])
                            with patch.object(native, "binding", return_value=saved), patch.object(native, "WebSocket", return_value=rpc):
                                receipt = native.submit({"processID": 200, "runtimeID": "fixture", "conversationID": target, "messageID": "fixture", "text": "fixture"})
                            self.assertEqual(receipt["state"], "notSent")
                            self.assertNotIn("turn/start", [name for name, _ in rpc.calls])
                        selection.client({"id": 3, "method": "thread/resume", "params": {"threadId": "new"}})
                        selection.server({"id": 3, "result": {"thread": {"id": "new", "threadSource": "user", "ephemeral": False}}})
                        self.assertEqual(saved["conversationID"], "new")
                        self.assertNotIn("new", selection.ignored)
                        rpc = RPC(loaded=["old", "new"])
                        with patch.object(native, "binding", return_value=saved), patch.object(native, "WebSocket", return_value=rpc):
                            receipt = native.submit({"processID": 200, "runtimeID": "fixture", "conversationID": "new", "messageID": "fixture", "text": "fixture"})
                        self.assertEqual(receipt["state"], "accepted")
                        self.assertEqual(rpc.calls[-1][1]["threadId"], "new")

    def test_verified_tui_turn_can_select_a_loaded_thread_after_unsubscribe(self):
        saved = {"conversationID": None}
        selection = native.Selection(Path("/unused"), saved)
        with patch.object(native, "publish"):
            selection.client({"id": 1, "method": "thread/start", "params": {}})
            selection.server({"id": 1, "result": {"thread": {"id": "old", "threadSource": "user", "ephemeral": False}}})
            selection.client({"id": 2, "method": "thread/unsubscribe", "params": {"threadId": "old"}})
            selection.client({"id": 3, "method": "turn/start", "params": {"threadId": "new"}})
        self.assertEqual(saved["conversationID"], "new")

    def test_auxiliary_reply_after_unclassified_request_restores_the_known_target(self):
        saved = {"conversationID": "user"}
        selection = native.Selection(Path("/unused"), saved)
        with patch.object(native, "publish"):
            selection.client({"id": 1, "method": "thread/start", "params": {}})
            selection.server({"id": 1, "result": {"thread": {"id": "title", "threadSource": "thread_title", "ephemeral": True}}})
            selection.client({"id": 2, "method": "turn/start", "params": {"threadId": "title"}})
        self.assertEqual(saved["conversationID"], "user")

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


class NativeChatCapabilityTests(unittest.TestCase):
    def schemas(self, root):
        root = Path(root)
        (root / "v2").mkdir()
        ref = lambda name: {"$ref": "#/definitions/" + name}
        string = {"type": "string"}
        boolean = {"type": "boolean"}
        object_fields = lambda properties: {"type": "object", "properties": properties}
        definitions = {
            "RequestId": {"oneOf": [{"type": "integer"}, {"type": "string"}]},
            "ClientInfo": object_fields({"name": string, "version": string}),
            "Capabilities": object_fields({"experimentalApi": boolean, "requiredHumanApproval": boolean}),
            "Initialize": object_fields({"clientInfo": ref("ClientInfo"), "capabilities": {"anyOf": [ref("Capabilities"), {"type": "null"}]}}),
            "ThreadId": object_fields({"threadId": string}),
            "Read": object_fields({"threadId": string, "includeTurns": boolean}),
            "Empty": object_fields({}),
            "UserInput": {"oneOf": [object_fields({"type": {"enum": ["text"]}, "text": string}), object_fields({"type": {"enum": ["localImage"]}, "path": string})]},
            "Start": object_fields({"threadId": string, "clientUserMessageId": {"type": ["string", "null"]}, "input": {"type": "array", "items": ref("UserInput")}}),
        }
        methods = {"initialize": "Initialize", "thread/start": "Empty", "thread/resume": "ThreadId", "thread/fork": "ThreadId", "thread/read": "Read", "thread/loaded/list": "Empty", "turn/start": "Start"}
        request = {"definitions": definitions, "oneOf": [object_fields({"id": ref("RequestId"), "method": {"enum": [method]}, "params": ref(name)}) for method, name in methods.items()]}
        thread = object_fields({"id": string, "threadSource": {"type": ["string", "null"]}, "ephemeral": boolean, "canAcceptDirectInput": boolean})
        thread["required"] = ["id", "ephemeral"]
        response = {**object_fields({"thread": {"allOf": [ref("Thread")]}}), "definitions": {"Thread": thread}}
        documents = {
            "ClientRequest.json": request,
            "v2/ThreadReadResponse.json": response,
            "v2/ThreadLoadedListResponse.json": object_fields({"data": {"type": "array", "items": string}}),
            "v2/TurnStartResponse.json": {**object_fields({"turn": ref("Turn")}), "definitions": {"Turn": object_fields({"id": string})}},
        }
        for name in ("ThreadStartResponse", "ThreadResumeResponse", "ThreadForkResponse"):
            documents["v2/" + name + ".json"] = json.loads(json.dumps(response))
        for name, value in documents.items():
            (root / name).write_text(json.dumps(value))
        return documents

    def test_protocol_accepts_required_capabilities_without_a_release_number(self):
        with tempfile.TemporaryDirectory() as root:
            documents = self.schemas(root)
            self.assertIsNone(native.protocol_issue(root))
            # The client never asks the server to fork a conversation.
            request = documents["ClientRequest.json"]
            request["oneOf"] = [node for node in request["oneOf"] if node["properties"]["method"]["enum"] != ["thread/fork"]]
            (Path(root) / "ClientRequest.json").write_text(json.dumps(request))
            (Path(root) / "v2/ThreadForkResponse.json").unlink()
            self.assertIsNone(native.protocol_issue(root))

    def test_request_ids_match_the_types_sent_by_each_method(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            original = self.schemas(root)["ClientRequest.json"]
            for kind in ("integer", "string"):
                document = json.loads(json.dumps(original))
                document["definitions"]["RequestId"] = {"type": kind}
                (root / "ClientRequest.json").write_text(json.dumps(document))
                self.assertIsNotNone(native.protocol_issue(root))
            for numeric in ("integer", "number"):
                document = json.loads(json.dumps(original))
                for node in document["oneOf"]:
                    method = node["properties"]["method"]["enum"][0]
                    node["properties"]["id"] = {"type": "string" if method == "turn/start" else numeric}
                (root / "ClientRequest.json").write_text(json.dumps(document))
                self.assertIsNone(native.protocol_issue(root))

    def test_request_containers_and_client_identity_must_accept_actual_values(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            original = self.schemas(root)["ClientRequest.json"]
            for definition in ("Initialize", "Empty", "Read", "Start", "ThreadId"):
                document = json.loads(json.dumps(original))
                document["definitions"][definition]["type"] = "string"
                (root / "ClientRequest.json").write_text(json.dumps(document))
                self.assertIsNotNone(native.protocol_issue(root))
            for field in ("name", "version"):
                document = json.loads(json.dumps(original))
                document["definitions"]["ClientInfo"]["properties"][field] = {"type": "integer"}
                (root / "ClientRequest.json").write_text(json.dumps(document))
                self.assertIsNotNone(native.protocol_issue(root))

    def test_selection_responses_must_describe_the_metadata_observed_by_the_tui(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            documents = self.schemas(root)
            for name in ("ThreadStartResponse", "ThreadResumeResponse", "ThreadForkResponse"):
                path = "v2/" + name + ".json"
                for field in ("id", "threadSource", "ephemeral"):
                    document = json.loads(json.dumps(documents[path]))
                    del document["definitions"]["Thread"]["properties"][field]
                    (root / path).write_text(json.dumps(document))
                    self.assertIsNotNone(native.protocol_issue(root))
                (root / path).write_text(json.dumps(documents[path]))

    def test_missing_methods_and_direct_input_evidence_are_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            original = self.schemas(root)
            for omitted in ("initialize", "thread/start", "thread/resume", "thread/read", "thread/loaded/list", "turn/start"):
                with self.subTest(method=omitted):
                    document = json.loads(json.dumps(original["ClientRequest.json"]))
                    document["oneOf"] = [node for node in document["oneOf"] if node["properties"]["method"]["enum"] != [omitted]]
                    (root / "ClientRequest.json").write_text(json.dumps(document))
                    self.assertIsNotNone(native.protocol_issue(root))
            (root / "ClientRequest.json").write_text(json.dumps(original["ClientRequest.json"]))
            for name in ("id", "threadSource", "ephemeral", "canAcceptDirectInput"):
                with self.subTest(field=name):
                    document = json.loads(json.dumps(original["v2/ThreadReadResponse.json"]))
                    del document["definitions"]["Thread"]["properties"][name]
                    (root / "v2/ThreadReadResponse.json").write_text(json.dumps(document))
                    self.assertIsNotNone(native.protocol_issue(root))

    def test_wrong_types_new_required_inputs_and_approval_capabilities_are_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            original = self.schemas(root)["ClientRequest.json"]
            for definition, field in (("Start", "clientUserMessageId"), ("Capabilities", "requiredHumanApproval"), ("Capabilities", "experimentalApi")):
                with self.subTest(field=field):
                    document = json.loads(json.dumps(original))
                    document["definitions"][definition]["properties"][field] = {"type": "integer"}
                    (root / "ClientRequest.json").write_text(json.dumps(document))
                    self.assertIsNotNone(native.protocol_issue(root))
            document = json.loads(json.dumps(original))
            document["definitions"]["Start"]["required"] = ["newRequiredInput"]
            (root / "ClientRequest.json").write_text(json.dumps(document))
            self.assertIsNotNone(native.protocol_issue(root))

    def test_probe_checks_transports_and_schema_and_cleans_up_without_reading_version(self):
        temporary = []
        def run(arguments, **_):
            self.assertNotIn("--version", arguments)
            if arguments[-1] == "--help":
                return SimpleNamespace(returncode=0, stdout="  --remote <URL>\n          Accepts unix://PATH\n  --listen unix://PATH\n")
            root = Path(arguments[-1])
            temporary.append(root)
            self.schemas(root)
            return SimpleNamespace(returncode=0)
        with patch.object(native.subprocess, "run", side_effect=run):
            self.assertIsNone(native.native_chat_issue("/fixture/codex"))
        self.assertEqual(len(temporary), 1)
        self.assertFalse(temporary[0].exists())

    def test_transport_schema_failures_and_timeouts_leave_terminal_launch_intact(self):
        class Executed(Exception):
            pass
        for failure in (subprocess.TimeoutExpired("probe", 5), OSError("probe unavailable"), ValueError("malformed schema")):
            with self.subTest(failure=type(failure).__name__), patch.object(native.subprocess, "run", side_effect=failure):
                issue = native.native_chat_issue("/fixture/codex")
                self.assertIsNotNone(issue)
                with patch.object(native.shutil, "which", return_value="/fixture/codex"), patch.object(native, "is_macho", return_value=True), patch.object(native.os, "execv", side_effect=Executed) as execute, patch.object(native, "registry") as registry, patch.object(native.os, "umask") as umask:
                    with self.assertRaises(Executed):
                        native.launch("codex", ["--no-daemon"])
                    execute.assert_called_once_with("/fixture/codex", ["/fixture/codex", "--no-daemon"])
                    registry.assert_not_called()
                    umask.assert_not_called()
        for responses in ([SimpleNamespace(returncode=0, stdout="  --remote-like-option\n")], [SimpleNamespace(returncode=0, stdout="  --remote <URL>\n          Accepts ws://IP:PORT\n  --listen unix://PATH\n")], [SimpleNamespace(returncode=0, stdout="  --remote <URL>\n          Accepts unix://PATH\n"), SimpleNamespace(returncode=0, stdout="  --listen ws://IP:PORT\n")], [SimpleNamespace(returncode=0, stdout="  --remote <URL>\n          Accepts unix://PATH\n"), SimpleNamespace(returncode=0, stdout="  --listen unix://PATH\n"), SimpleNamespace(returncode=1)]):
            with self.subTest(responses=responses), patch.object(native.subprocess, "run", side_effect=responses):
                self.assertIsNotNone(native.native_chat_issue("/fixture/codex"))

    def test_unrecognized_schema_shape_does_not_abort_terminal_startup(self):
        def run(arguments, **_):
            if arguments[-1] == "--help":
                return SimpleNamespace(returncode=0, stdout="  --remote <URL>\n          Accepts unix://PATH\n  --listen unix://PATH\n")
            root = Path(arguments[-1])
            documents = self.schemas(root)
            documents["ClientRequest.json"]["definitions"]["Initialize"]["properties"]["capabilities"] = {"anyOf": [True, {"type": "null"}]}
            (root / "ClientRequest.json").write_text(json.dumps(documents["ClientRequest.json"]))
            return SimpleNamespace(returncode=0)
        with patch.object(native.subprocess, "run", side_effect=run):
            self.assertIsNotNone(native.native_chat_issue("/fixture/codex"))

    def test_unix_listen_support_cannot_come_from_another_option(self):
        class Executed(Exception):
            pass
        for option in ("--listen", "--listen-external"):
            for unrelated in (False, True):
                server = "  " + option + " <URL>\n          Accepts stdio:// or ws://IP:PORT\n"
                if unrelated:
                    server += "  --connect <URL>\n          Accepts unix://PATH\n"
                def run(arguments, **_):
                    return SimpleNamespace(returncode=0, stdout=server if "app-server" in arguments else "  --remote <URL>\n          Accepts unix://PATH\n")
                with self.subTest(option=option, unrelated=unrelated), patch.object(native.subprocess, "run", side_effect=run), patch.object(native.shutil, "which", return_value="/fixture/codex"), patch.object(native, "is_macho", return_value=True), patch.object(native.os, "execv", side_effect=Executed) as execute, patch.object(native, "registry") as registry, patch.object(native.subprocess, "Popen") as server_process:
                    with self.assertRaises(Executed):
                        native.launch("codex", ["--no-daemon"])
                    execute.assert_called_once_with("/fixture/codex", ["/fixture/codex", "--no-daemon"])
                    registry.assert_not_called()
                    server_process.assert_not_called()

    def test_both_transports_must_support_custom_unix_paths_before_private_startup(self):
        class Terminal(Exception):
            pass
        class Private(Exception):
            pass
        arguments = ["--no-daemon", "-C", "/fixture workspace", "-c", 'model_provider="fixture"']
        for listen_path in (False, True):
            for remote_path in (False, True):
                def run(command, **_):
                    if command[-1] == "--help":
                        flag, custom = ("--listen", listen_path) if "app-server" in command else ("--remote", remote_path)
                        forms = "`unix://`, `unix://PATH`" if custom else "`unix://`"
                        return SimpleNamespace(returncode=0, stdout="  " + flag + " <URL>\n          Accepted forms: " + forms + "\n  --other <URL>\n          Connects to unix://PATH\n")
                    self.schemas(Path(command[-1]))
                    return SimpleNamespace(returncode=0)
                with self.subTest(listen_path=listen_path, remote_path=remote_path), patch.object(native.subprocess, "run", side_effect=run), patch.object(native.shutil, "which", return_value="/fixture/codex"), patch.object(native, "is_macho", return_value=True), patch.object(native.os, "execv", side_effect=Terminal) as execute, patch.object(native.os, "umask", side_effect=Private) as private, patch.object(native, "registry") as registry, patch.object(native.subprocess, "Popen") as server:
                    with self.assertRaises(Private if listen_path and remote_path else Terminal):
                        native.launch("codex", arguments)
                    if listen_path and remote_path:
                        execute.assert_not_called()
                        private.assert_called_once()
                    else:
                        execute.assert_called_once_with("/fixture/codex", ["/fixture/codex"] + arguments)
                        private.assert_not_called()
                    registry.assert_not_called()
                    server.assert_not_called()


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
