#!/usr/bin/env python3
"""Private, process-owned Codex transport. Never types into a terminal."""
import base64
import asyncio
import ctypes
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import time


class BSDInfo(ctypes.Structure):
    _fields_ = [(name, ctypes.c_uint32) for name in
                ("flags", "status", "xstatus", "pid", "ppid", "uid", "gid",
                 "ruid", "rgid", "svuid", "svgid", "reserved")]
    _fields_ += [("comm", ctypes.c_char * 16), ("name", ctypes.c_char * 32)]
    _fields_ += [(name, ctypes.c_uint32) for name in
                ("nfiles", "pgid", "jobc", "tty", "tpgid", "nice")]
    _fields_ += [("seconds", ctypes.c_uint64), ("microseconds", ctypes.c_uint64)]


def process_info(pid):
    info = BSDInfo()
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.proc_pidinfo(pid, 3, 0, ctypes.byref(info), ctypes.sizeof(info)) != ctypes.sizeof(info):
        raise RuntimeError("The Codex process exited.")
    if info.uid != os.getuid() or not info.seconds or info.status == 5:
        raise RuntimeError("The Codex process owner changed.")
    return info, "%d:%d:%d:%d" % (info.uid, pid, info.seconds, info.microseconds)


def registry():
    return Path("/tmp/ctrlx-native-chat-%d" % os.getuid())


def private(path, kind):
    info = path.lstat()
    if info.st_uid != os.getuid() or info.st_mode & 0o077 or not kind(info.st_mode):
        raise RuntimeError("The native Chat endpoint is not private.")


def binding(pid, runtime):
    private(registry(), stat.S_ISDIR)
    path = registry() / (str(pid) + ".json")
    private(path, stat.S_ISREG)
    if path.stat().st_size > 65536:
        raise RuntimeError("Invalid native Chat endpoint.")
    saved = json.loads(path.read_text())
    parent, live = process_info(pid)
    child, child_runtime = process_info(saved["serverPID"])
    if live != runtime or saved["runtimeID"] != runtime or child.ppid != pid or child_runtime != saved["serverRuntimeID"] or parent.name != child.name:
        raise RuntimeError("The Codex instance changed. Refresh before sending.")
    private(Path(saved["socketPath"]).parent, stat.S_ISDIR)
    private(Path(saved["socketPath"]), stat.S_ISSOCK)
    return saved


class WebSocket:
    """Bounded RFC 6455 client over a private Unix socket, not a TCP listener."""
    limit = 1024 * 1024

    def __init__(self, path, expected_pid=None, timeout=8):
        self.socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.socket.settimeout(max(0.5, float(timeout)))
        self.buffer = bytearray()
        try:
            self.socket.connect(str(path))
            if expected_pid is not None:
                # Darwin LOCAL_PEERPID authenticates the server at the socket boundary.
                peer = struct.unpack("i", self.socket.getsockopt(0, 2, 4))[0]
                if peer != expected_pid:
                    raise RuntimeError("The native Chat server changed.")
            key = base64.b64encode(os.urandom(16)).decode()
            request = ("GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n"
                       "Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\n"
                       "Sec-WebSocket-Key: " + key + "\r\n\r\n")
            self.socket.sendall(request.encode())
            while b"\r\n\r\n" not in self.buffer:
                chunk = self.socket.recv(4096)
                if not chunk:
                    raise EOFError("The native Chat handshake closed.")
                self.buffer.extend(chunk)
                if len(self.buffer) > 16384:
                    raise RuntimeError("Invalid native Chat handshake.")
            header, rest = bytes(self.buffer).split(b"\r\n\r\n", 1)
            self.buffer = bytearray(rest)
            expected = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest())
            fields = {key.lower().strip(): value.strip() for key, value in (line.split(b":", 1) for line in header.split(b"\r\n")[1:])}
            if b" 101 " not in header.split(b"\r\n")[0] or fields.get(b"sec-websocket-accept") != expected:
                raise RuntimeError("Native Chat handshake was rejected.")
        except BaseException:
            self.close()
            raise

    def close(self):
        self.socket.close()

    def exact(self, count):
        while len(self.buffer) < count:
            data = self.socket.recv(min(65536, count - len(self.buffer)))
            if not data:
                raise EOFError("The native Chat connection closed.")
            self.buffer.extend(data)
        result = bytes(self.buffer[:count])
        del self.buffer[:count]
        return result

    def frame(self, opcode, payload):
        if len(payload) > self.limit:
            raise RuntimeError("Native Chat request exceeds the transport limit.")
        size = len(payload)
        header = bytes([0x80 | opcode, 0x80 | size]) if size < 126 else bytes([0x80 | opcode, 0x80 | 126]) + struct.pack("!H", size) if size <= 65535 else bytes([0x80 | opcode, 0x80 | 127]) + struct.pack("!Q", size)
        mask = os.urandom(4)
        self.socket.sendall(header + mask + bytes(value ^ mask[i % 4] for i, value in enumerate(payload)))

    def send(self, value):
        self.frame(1, json.dumps(value, separators=(",", ":")).encode())

    def receive(self):
        message = bytearray()
        while True:
            first, second = self.exact(2)
            size = second & 127
            if size == 126:
                size = struct.unpack("!H", self.exact(2))[0]
            elif size == 127:
                size = struct.unpack("!Q", self.exact(8))[0]
            if second & 128 or first & 0x70 or size + len(message) > self.limit:
                raise RuntimeError("Invalid native Chat frame.")
            payload = self.exact(size)
            opcode = first & 15
            if opcode == 8:
                raise EOFError("The native Chat connection closed.")
            if opcode == 9:
                self.frame(10, payload)
                continue
            if opcode == 10:
                continue
            if opcode not in (0, 1):
                raise RuntimeError("Unsupported native Chat frame.")
            message.extend(payload)
            if first & 0x80:
                return json.loads(message)

    def request(self, identifier, method, params, timeout=10):
        self.send({"id": identifier, "method": method, "params": params})
        deadline = time.monotonic() + max(0.5, float(timeout))
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("Native Chat response timed out.")
            self.socket.settimeout(remaining)
            message = self.receive()
            if message.get("id") == identifier and "method" not in message:
                if "error" in message:
                    raise Rejected(message["error"].get("message", "Native Chat request was rejected."))
                return message["result"]


class Rejected(RuntimeError):
    pass


def publish(record, saved):
    with tempfile.NamedTemporaryFile(mode="w", dir=record.parent, delete=False) as file:
        json.dump(saved, file)
        temporary = Path(file.name)
    temporary.replace(record)


class Selection:
    """Observe only the authenticated TUI's native thread selection, never Chat RPCs."""
    def __init__(self, record, saved):
        self.record, self.saved = record, saved
        self.pending = {}
        self.latest = None
        self.unverified = False
        self.ignored = set()
        self.tui_name = None
        self.connections = 0
        self.has_had_conversation = bool(saved.get("hasHadConversation") or saved.get("conversationID"))
        self.epoch = int(saved.get("selectionEpoch", 0))
        if "selectionState" not in self.saved:
            self.saved["selectionState"] = "verified" if self.saved.get("conversationID") else ("unverified" if self.has_had_conversation else "initial")
        self.saved["hasHadConversation"] = self.has_had_conversation
        self.saved["selectionEpoch"] = self.epoch

    def _sync_fields(self, state, conversation_id):
        self.saved["conversationID"] = conversation_id
        self.saved["selectionState"] = state
        self.saved["hasHadConversation"] = self.has_had_conversation
        self.saved["selectionEpoch"] = self.epoch
        publish(self.record, self.saved)

    def disconnected(self):
        self.connections -= 1
        if self.connections == 0:
            self.pending.clear()
            self.latest = None
            self.unverified = True
            self.ignored.clear()
            self.has_had_conversation = True
            self.epoch += 1
            self._sync_fields("unverified", None)

    def client(self, message):
        method, params = message.get("method"), message.get("params", {})
        identifier = message.get("id")
        if os.environ.get("CTRLX_NATIVE_CHAT_TRACE"):
            with (Path(self.saved["tuiSocketPath"]).parent / "selection.jsonl").open("a") as file:
                file.write(json.dumps({"direction": "client", "method": method, "id": identifier, "threadId": params.get("threadId")}) + "\n")
        if identifier is not None and method in ("thread/start", "thread/resume", "thread/fork"):
            # The startup review precedes thread selection. Never rearm it on /resume.
            self.saved.pop("resumingWithHookBypass", None)
            previous_state = self.saved.get("selectionState", "verified" if self.saved.get("conversationID") else "unverified")
            self.pending[identifier] = (self.saved.get("conversationID"), self.unverified, previous_state)
            if not params.get("ephemeral") and params.get("threadSource") in (None, "user"):
                self.latest = identifier
                self.unverified = True
                if method == "thread/start" and not self.has_had_conversation:
                    self._sync_fields("initial", None)
                else:
                    self.has_had_conversation = True
                    self.epoch += 1
                    self._sync_fields("switching", None)
        elif method == "thread/unsubscribe":
            self.ignored.discard(params.get("threadId"))
            if params.get("threadId") == self.saved.get("conversationID"):
                self.has_had_conversation = True
                self.unverified = True
                self.epoch += 1
                self._sync_fields("unverified", None)
        elif method in ("turn/start", "turn/steer") and not self.unverified and params.get("threadId") and params["threadId"] not in self.ignored:
            self.has_had_conversation = True
            if self.saved.get("conversationID") != params["threadId"] or self.saved.get("selectionState") != "verified":
                self.epoch += 1
            self._sync_fields("verified", params["threadId"])

    def server(self, message):
        identifier = message.get("id")
        if identifier not in self.pending or "method" in message:
            return
        previous, was_unverified, previous_state = self.pending.pop(identifier)
        thread = message.get("result", {}).get("thread", {})
        verified = bool(thread.get("id")) and thread.get("threadSource") == "user" and thread.get("ephemeral") is False
        auxiliary = thread.get("ephemeral") is True or thread.get("threadSource") not in (None, "user")
        if thread.get("id"):
            if verified:
                self.ignored.discard(thread["id"])
            else:
                self.ignored.add(thread["id"])
        if identifier != self.latest:
            return
        if os.environ.get("CTRLX_NATIVE_CHAT_TRACE"):
            with (Path(self.saved["tuiSocketPath"]).parent / "selection.jsonl").open("a") as file:
                file.write(json.dumps({"direction": "server", "id": identifier, "thread": {key: thread.get(key) for key in ("id", "threadSource", "ephemeral", "originator")}, "error": message.get("error")}) + "\n")
        if "error" in message or auxiliary:
            self.unverified = was_unverified
            restored_state = "verified" if previous else ("unverified" if self.has_had_conversation else previous_state)
            self._sync_fields(restored_state, previous)
        else:
            self.has_had_conversation = True
            self.epoch += 1
            self.unverified = not verified
            self._sync_fields("verified" if verified else "unverified", thread["id"] if verified else None)


async def relay_frames(reader, writer, observe, enabled=lambda: True):
    # Forward original HTTP bytes and every WebSocket frame, including large
    # tool/image payloads. Observation is bounded and cannot change the wire.
    header = await reader.readuntil(b"\r\n\r\n")
    writer.write(header)
    await writer.drain()
    retained = bytearray()
    while True:
        header = await reader.readexactly(2)
        first, second = header
        size = second & 127
        if size in (126, 127):
            length = await reader.readexactly(2 if size == 126 else 8)
            header += length
            size = struct.unpack("!H" if size == 126 else "!Q", length)[0]
        mask = await reader.readexactly(4) if second & 128 else b""
        writer.write(header + mask)
        opcode = first & 15
        if opcode == 1:
            retained = bytearray()
        capture = opcode in (0, 1) and enabled() and retained is not None and len(retained) + size <= 2 * 1024 * 1024
        if opcode in (0, 1) and not capture:
            retained = None
        offset = 0
        while offset < size:
            data = await reader.readexactly(min(65536, size - offset))
            if capture:
                retained.extend(bytes(value ^ mask[(offset + i) % 4] for i, value in enumerate(data)) if mask else data)
            offset += len(data)
            # Observe a complete selection before forwarding its final bytes.
            if offset == size and first & 128 and capture:
                try:
                    observe(json.loads(retained))
                except (ValueError, TypeError):
                    pass  # Binary/non-JSON payloads are forwarded unchanged.
            writer.write(data)
            await writer.drain()


async def supervise(listener, pid, runtime, server_pid, child_runtime, endpoint, selection):
    async def accept(reader, writer):
        upstream = None
        tasks = []
        authenticated = False
        try:
            peer = struct.unpack("i", writer.get_extra_info("socket").getsockopt(0, 2, 4))[0]
            if peer != pid or process_info(pid)[1] != runtime:
                return
            selection.connections += 1
            authenticated = True
            selection.tui_name = process_info(pid)[0].name
            remote, upstream = await asyncio.open_unix_connection(str(endpoint))
            tasks = [asyncio.create_task(relay_frames(reader, upstream, selection.client)), asyncio.create_task(relay_frames(remote, writer, selection.server, lambda: bool(selection.pending)))]
            done, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
            for task in done:
                task.result()
        except (OSError, EOFError, asyncio.IncompleteReadError, asyncio.LimitOverrunError, RuntimeError):
            # Closing either side closes this transport, never the Agent's input.
            pass
        finally:
            for task in tasks:
                task.cancel()
            if tasks:
                await asyncio.gather(*tasks, return_exceptions=True)
            if authenticated:
                selection.disconnected()
            writer.close()
            if upstream:
                upstream.close()

    server = await asyncio.start_unix_server(accept, sock=listener)
    try:
        while True:
            await asyncio.sleep(.5)
            try:
                parent, current = process_info(pid)
                if current == runtime and process_info(server_pid)[1] == child_runtime and (selection.tui_name is None or parent.name == selection.tui_name):
                    continue
            except RuntimeError:
                pass
            break
    finally:
        server.close()
        await server.wait_closed()


def _open_control_connection(saved, timeout):
    connection = WebSocket(saved["socketPath"], saved["serverPID"], timeout=timeout)
    try:
        connection.request(
            1,
            "initialize",
            {"clientInfo": {"name": "codex-backend", "version": "1"}, "capabilities": {"experimentalApi": True, "requiredHumanApproval": False}},
            timeout=timeout,
        )
        connection.send({"method": "initialized"})
        return connection
    except BaseException:
        connection.close()
        raise


def _binding_matches_conversation(saved, conversation_id):
    state = saved.get("selectionState")
    if state in ("switching", "unverified", "initial"):
        return False
    return bool(conversation_id) and saved.get("conversationID") == conversation_id


def _read_thread_once(saved, conversation_id, timeout):
    connection = None
    try:
        connection = _open_control_connection(saved, timeout=timeout)
        response = connection.request(10, "thread/read", {"threadId": conversation_id, "includeTurns": False}, timeout=timeout)
        return response.get("thread", {})
    except Exception:
        return None
    finally:
        if connection:
            connection.close()


def _load_binding_for_control(pid, runtime):
    try:
        return binding(pid, runtime), None, False
    except FileNotFoundError:
        return None, "Codex native control channel is unavailable.", True
    except OSError as error:
        return None, str(error), True
    except RuntimeError as error:
        return None, str(error), False


def rename_thread(request):
    attempted = False
    mutated = False
    connection = None
    saved = None
    total_timeout = max(0.5, float(request.get("timeout", 7.0)))
    readback_timeout = min(2.5, total_timeout * 0.35)
    rpc_timeout = max(0.5, total_timeout - readback_timeout)
    pid, runtime = request["processID"], request["runtimeID"]
    conversation_id = request["conversationID"]
    title = request["title"]
    try:
        if not title or len(title.encode("utf-8")) > 4096:
            return {"state": "rejected", "issue": "Invalid conversation title."}
        saved, issue, fallback = _load_binding_for_control(pid, runtime)
        if saved is None:
            return {"state": "notSent", "fallbackEligible": fallback, "issue": issue}
        caps = saved.get("controlCapabilities") or {}
        if not (caps.get("threadNameSet") and caps.get("threadReadSettings")):
            return {"state": "unsupported", "issue": "This Codex CLI does not advertise native session renaming."}
        if not _binding_matches_conversation(saved, conversation_id):
            return {"state": "notSent", "fallbackEligible": False, "issue": "The active Codex conversation changed."}
        connection = _open_control_connection(saved, timeout=rpc_timeout)
        loaded = connection.request(2, "thread/loaded/list", {}, timeout=rpc_timeout)
        if conversation_id not in loaded.get("data", []):
            return {"state": "notSent", "fallbackEligible": False, "issue": "The conversation is no longer loaded in this Codex instance."}
        # Final pre-send binding recheck before emitting any mutating RPC.
        live = binding(pid, runtime)
        if not _binding_matches_conversation(live, conversation_id):
            return {"state": "notSent", "fallbackEligible": False, "issue": "The active Codex conversation changed before renaming."}
        attempted = True
        connection.request(3, "thread/name/set", {"threadId": conversation_id, "name": title}, timeout=rpc_timeout)
        mutated = True
        thread = connection.request(4, "thread/read", {"threadId": conversation_id, "includeTurns": False}, timeout=readback_timeout).get("thread", {})
        if thread.get("id") == conversation_id and thread.get("name") == title:
            return {"state": "applied", "title": title}
        return {"state": "uncertain", "issue": "Codex did not confirm the updated conversation title."}
    except Rejected as error:
        if not mutated:
            return {"state": "rejected", "issue": str(error)}
        # The mutating RPC already succeeded; a rejected readback must NEVER
        # be misreported as a rejected write or downgraded/replayed.
        if saved is not None:
            thread = _read_thread_once(saved, conversation_id, timeout=readback_timeout)
            if isinstance(thread, dict) and thread.get("id") == conversation_id and thread.get("name") == title:
                return {"state": "applied", "title": title}
        return {"state": "uncertain", "issue": str(error)}
    except Exception as error:
        if attempted and saved is not None:
            # Post-send timeout/disconnect: read-only verification only, never resend.
            thread = _read_thread_once(saved, conversation_id, timeout=readback_timeout)
            if isinstance(thread, dict) and thread.get("id") == conversation_id and thread.get("name") == title:
                return {"state": "applied", "title": title}
            return {"state": "uncertain", "issue": str(error)}
        return {"state": "notSent", "fallbackEligible": False, "issue": str(error)}
    finally:
        if connection:
            connection.close()


def _parse_native_models(items):
    models = []
    seen = set()
    for item in items:
        if not isinstance(item, dict) or item.get("hidden") is True:
            continue
        model_id = item.get("model") or item.get("id")
        if not isinstance(model_id, str) or not model_id or model_id in seen:
            continue
        seen.add(model_id)
        display_name = item.get("displayName")
        name = display_name if isinstance(display_name, str) and display_name else model_id
        efforts = []
        for entry in item.get("supportedReasoningEfforts") or []:
            if isinstance(entry, dict) and isinstance(entry.get("reasoningEffort"), str) and entry["reasoningEffort"]:
                efforts.append(entry["reasoningEffort"])
        default_effort = item.get("defaultReasoningEffort")
        if not isinstance(default_effort, str) or not default_effort:
            default_effort = efforts[0] if efforts else None
        context_window = item.get("contextWindow")
        if not isinstance(context_window, int) or context_window <= 0:
            context_window = None
        models.append({
            "id": model_id,
            "name": name,
            "efforts": efforts,
            "defaultEffort": default_effort,
            "contextWindowTokens": context_window,
        })
    return models


def list_models(request):
    connection = None
    total_timeout = max(0.5, float(request.get("timeout", 10.0)))
    rpc_timeout = min(6.0, total_timeout * 0.65)
    readback_timeout = max(0.5, total_timeout - rpc_timeout)
    pid, runtime = request["processID"], request["runtimeID"]
    conversation_id = request["conversationID"]
    try:
        saved, issue, fallback = _load_binding_for_control(pid, runtime)
        if saved is None:
            if fallback:
                return {"state": "unsupported", "issue": issue}
            return {"state": "notSent", "fallbackEligible": False, "issue": issue}
        caps = saved.get("controlCapabilities") or {}
        if not (caps.get("modelList") and caps.get("threadReadSettings")):
            return {"state": "unsupported", "issue": "This Codex CLI does not advertise native model inspection."}
        if not _binding_matches_conversation(saved, conversation_id):
            return {"state": "notSent", "fallbackEligible": False, "issue": "The active Codex conversation changed."}
        connection = _open_control_connection(saved, timeout=rpc_timeout)
        loaded = connection.request(2, "thread/loaded/list", {}, timeout=rpc_timeout)
        if conversation_id not in loaded.get("data", []):
            return {"state": "notSent", "fallbackEligible": False, "issue": "The conversation is no longer loaded in this Codex instance."}
        raw_models = []
        cursor = None
        request_id = 3
        for _ in range(10):
            params = {"includeHidden": False, "limit": 100}
            if cursor:
                params["cursor"] = cursor
            page = connection.request(request_id, "model/list", params, timeout=rpc_timeout)
            request_id += 1
            raw_models.extend(page.get("data") or [])
            cursor = page.get("nextCursor")
            if not cursor or len(raw_models) >= 200:
                break
        models = _parse_native_models(raw_models)
        if not models:
            return {"state": "unsupported", "issue": "Codex returned an empty native model catalog."}
        thread = connection.request(request_id, "thread/read", {"threadId": conversation_id, "includeTurns": False}, timeout=readback_timeout).get("thread", {})
        if thread.get("id") != conversation_id:
            return {"state": "notSent", "issue": "The active Codex conversation changed."}
        current_model = thread.get("model")
        current_effort = thread.get("reasoningEffort")
        selection = None
        if isinstance(current_model, str) and current_model:
            if not current_effort:
                matched = next((m for m in models if m["id"] == current_model), None)
                if matched:
                    current_effort = matched.get("defaultEffort")
            selection = {"model": current_model, "effort": current_effort}
        return {
            "state": "ok",
            "conversationID": conversation_id,
            "allowsSwitchWhileWorking": bool(caps.get("threadSettingsUpdate")),
            "models": models,
            "selection": selection,
        }
    except Exception as error:
        return {"state": "error", "issue": str(error)}
    finally:
        if connection:
            connection.close()


def set_model(request):
    attempted = False
    mutated = False
    connection = None
    saved = None
    total_timeout = max(0.5, float(request.get("timeout", 10.0)))
    readback_timeout = min(3.0, total_timeout * 0.35)
    rpc_timeout = max(0.5, total_timeout - readback_timeout)
    pid, runtime = request["processID"], request["runtimeID"]
    conversation_id = request["conversationID"]
    target_model = request.get("model")
    target_effort = request.get("effort")
    expected_model = request.get("expectedModel")
    expected_effort = request.get("expectedEffort")
    try:
        if not isinstance(target_model, str) or not target_model:
            return {"state": "rejected", "issue": "Invalid target model."}
        saved, issue, fallback = _load_binding_for_control(pid, runtime)
        if saved is None:
            return {"state": "notSent", "fallbackEligible": fallback, "issue": issue}
        caps = saved.get("controlCapabilities") or {}
        if not (caps.get("threadSettingsUpdate") and caps.get("threadReadSettings")):
            return {"state": "unsupported", "issue": "This Codex CLI does not advertise native thread settings updates."}
        if not _binding_matches_conversation(saved, conversation_id):
            return {"state": "notSent", "fallbackEligible": False, "issue": "The active Codex conversation changed."}
        connection = _open_control_connection(saved, timeout=rpc_timeout)
        loaded = connection.request(2, "thread/loaded/list", {}, timeout=rpc_timeout)
        if conversation_id not in loaded.get("data", []):
            return {"state": "notSent", "fallbackEligible": False, "issue": "The conversation is no longer loaded in this Codex instance."}
        before = connection.request(3, "thread/read", {"threadId": conversation_id, "includeTurns": False}, timeout=readback_timeout).get("thread", {})
        if before.get("id") != conversation_id:
            return {"state": "notSent", "fallbackEligible": False, "issue": "The active Codex conversation changed."}
        if expected_model:
            before_model = before.get("model")
            before_effort = before.get("reasoningEffort")
            if before_model != expected_model:
                return {"state": "notSent", "fallbackEligible": False, "issue": "The active model changed. Refresh model controls before trying again."}
            if expected_effort and before_effort is not None and before_effort != expected_effort:
                return {"state": "notSent", "fallbackEligible": False, "issue": "The active reasoning effort changed. Refresh model controls before trying again."}
        live = binding(pid, runtime)
        if not _binding_matches_conversation(live, conversation_id):
            return {"state": "notSent", "fallbackEligible": False, "issue": "The active Codex conversation changed before applying the update."}
        params = {"threadId": conversation_id, "model": target_model}
        if target_effort:
            params["effort"] = target_effort
        attempted = True
        connection.request(4, "thread/settings/update", params, timeout=rpc_timeout)
        mutated = True
        after = connection.request(5, "thread/read", {"threadId": conversation_id, "includeTurns": False}, timeout=readback_timeout).get("thread", {})
        if after.get("id") == conversation_id and after.get("model") == target_model and (not target_effort or after.get("reasoningEffort") == target_effort):
            return {"state": "applied", "selection": {"model": after.get("model"), "effort": after.get("reasoningEffort")}}
        return {"state": "uncertain", "issue": "Codex did not confirm the updated model settings."}
    except Rejected as error:
        if not mutated:
            return {"state": "rejected", "issue": str(error)}
        # The mutating RPC already succeeded; a rejected readback must NEVER
        # be misreported as a rejected write or downgraded/replayed.
        if saved is not None:
            after = _read_thread_once(saved, conversation_id, timeout=readback_timeout)
            if isinstance(after, dict) and after.get("id") == conversation_id and after.get("model") == target_model and (not target_effort or after.get("reasoningEffort") == target_effort):
                return {"state": "applied", "selection": {"model": after.get("model"), "effort": after.get("reasoningEffort")}}
        return {"state": "uncertain", "issue": str(error)}
    except Exception as error:
        if attempted and saved is not None:
            # Post-send timeout/disconnect: read-only verification only, never resend or downgrade.
            after = _read_thread_once(saved, conversation_id, timeout=readback_timeout)
            if isinstance(after, dict) and after.get("id") == conversation_id and after.get("model") == target_model and (not target_effort or after.get("reasoningEffort") == target_effort):
                return {"state": "applied", "selection": {"model": after.get("model"), "effort": after.get("reasoningEffort")}}
            return {"state": "uncertain", "issue": str(error)}
        return {"state": "notSent", "fallbackEligible": False, "issue": str(error)}
    finally:
        if connection:
            connection.close()


def submit(request):
    attempted = False
    connection = None
    try:
        pid, runtime = request["processID"], request["runtimeID"]
        saved = binding(pid, runtime)
        connection = WebSocket(saved["socketPath"], saved["serverPID"])
        # This sending client neither changes the TUI's originator nor claims
        # to present human approvals; those remain with the native TUI.
        connection.request(1, "initialize", {"clientInfo": {"name": "codex-backend", "version": "1"}, "capabilities": {"experimentalApi": True, "requiredHumanApproval": False}})
        connection.send({"method": "initialized"})
        loaded = connection.request(2, "thread/loaded/list", {})
        thread = saved.get("conversationID")
        if not thread or request["conversationID"] and thread != request["conversationID"]:
            raise RuntimeError("The TUI conversation changed. Refresh Chat before sending.")
        if thread not in loaded["data"]:
            raise RuntimeError("The conversation is no longer loaded in this Codex instance.")
        # Never resume or create a thread: only the TUI's already loaded runtime can accept input.
        metadata = connection.request(3, "thread/read", {"threadId": thread, "includeTurns": False})["thread"]
        if metadata["id"] != thread or metadata.get("canAcceptDirectInput") is not True:
            raise RuntimeError("The Codex conversation changed.")
        inputs = [{"type": "text", "text": request["text"], "text_elements": []}]
        for path in dict.fromkeys(re.findall(r"<(/[^<>\n]+\.(?:png|jpe?g|webp|gif))>", request["text"], re.IGNORECASE)):
            if Path(path).is_file():
                inputs.append({"type": "localImage", "path": path})
        if binding(pid, runtime).get("conversationID") != thread:
            raise RuntimeError("The TUI conversation changed before submission.")
        attempted = True
        response = connection.request(request["messageID"], "turn/start", {"threadId": thread, "clientUserMessageId": request["messageID"], "input": inputs})
        return {"state": "accepted", "turnID": response["turn"]["id"]}
    except Exception as error:
        return {"state": "uncertain" if attempted and not isinstance(error, Rejected) else "notSent", "issue": str(error)}
    finally:
        if connection:
            connection.close()


def server_options(arguments):
    """The server owns authentication/provider config; the TUI owns thread launch choices."""
    result = []
    native = []
    directory = os.getcwd()
    subcommand = None
    bypass_hooks = False
    index = 0
    while index < len(arguments):
        arg = arguments[index]
        if arg in ("--remote", "--profile", "-p", "--oss", "--local-provider", "--cloud") or arg.startswith(("--remote=", "--profile=")) or arg.startswith("-p") and len(arg) > 2:
            return None
        if arg == "--":
            native += arguments[index:]
            break
        if arg in ("-c", "--config", "--enable", "--disable"):
            if index + 1 >= len(arguments):
                return None
            result += arguments[index:index + 2]
            native += arguments[index:index + 2]
            index += 2
            continue
        if arg == "--no-daemon":
            index += 1
            continue
        if arg.startswith(("--config=", "--enable=", "--disable=")) or arg.startswith("-c") and len(arg) > 2:
            result.append(arg)
        elif arg == "--dangerously-bypass-hook-trust":
            result.append(arg)
            bypass_hooks = True
        elif arg in ("-C", "--cd"):
            if index + 1 >= len(arguments):
                return None
            directory = os.path.abspath(arguments[index + 1])
            native += arguments[index:index + 2]
            index += 2
            continue
        elif arg.startswith("--cd="):
            directory = os.path.abspath(arg.split("=", 1)[1])
        elif arg.startswith("-C") and len(arg) > 2:
            directory = os.path.abspath(arg[2:])
        elif arg in ("-m", "--model", "-s", "--sandbox", "-a", "--ask-for-approval", "-i", "--image", "--add-dir"):
            native += arguments[index:index + 2]
            index += 1  # A value named --profile or -c is not an option.
            index += 1
            continue
        elif subcommand is None and not arg.startswith("-"):
            subcommand = arg
        native.append(arg)
        index += 1
    return result, native, directory, subcommand == "resume" and bypass_hooks


def is_macho(executable):
    try:
        with open(executable, "rb") as file:
            return file.read(4) in {
                b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe",
                b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca", b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca",
            }
    except OSError:
        return False


def protocol_issue(directory):
    """Check the wire contract we use, rather than a CLI release number."""
    def load(name):
        path = Path(directory) / name
        if path.stat().st_size > 8 * 1024 * 1024:
            raise ValueError("The native protocol schema is too large.")
        document = json.loads(path.read_text())
        if not isinstance(document, dict):
            raise ValueError("Invalid native protocol schema.")
        return document

    def resolve(document, node):
        seen = set()
        while isinstance(node, dict):
            reference = node.get("$ref")
            if reference:
                if not isinstance(reference, str) or not reference.startswith("#/") or reference in seen:
                    return {}
                seen.add(reference)
                node = document
                for part in reference[2:].split("/"):
                    if not isinstance(node, dict):
                        return {}
                    node = node.get(part.replace("~1", "/").replace("~0", "~"), {})
                continue
            choices = node.get("anyOf", node.get("allOf", []))
            choices = [choice for choice in choices if choice.get("type") != "null"]
            if len(choices) == 1:
                node = choices[0]
                continue
            return node
        return {}

    def fields(document, node):
        return resolve(document, node).get("properties", {})

    def has_type(document, node, kind, depth=0):
        if depth > 8:
            return False
        node = resolve(document, node)
        value = node.get("type", [])
        types = [value] if isinstance(value, str) else value
        if kind in types or kind == "integer" and "number" in types:
            return True
        return any(has_type(document, choice, kind, depth + 1) for choice in node.get("oneOf", node.get("anyOf", [])))

    requests = load("ClientRequest.json")
    methods = {}
    for request in requests.get("oneOf", []):
        properties = fields(requests, request)
        for method in properties.get("method", {}).get("enum", []):
            methods[method] = properties

    def parameters(method):
        return methods[method].get("params", {})
    required = {
        "initialize": {"clientInfo": "object", "capabilities": "object"},
        "thread/start": {}, "thread/resume": {"threadId": "string"},
        "thread/read": {"threadId": "string", "includeTurns": "boolean"},
        "thread/loaded/list": {},
        "turn/start": {"threadId": "string", "clientUserMessageId": "string", "input": "array"},
    }
    for method, expected in required.items():
        if method not in methods or not has_type(requests, parameters(method), "object") or any(not has_type(requests, fields(requests, parameters(method)).get(name, {}), kind) for name, kind in expected.items()):
            return "The native Chat protocol is missing " + method + " input capabilities."
    for method, kind in (("initialize", "integer"), ("thread/loaded/list", "integer"), ("thread/read", "integer"), ("turn/start", "string")):
        if not has_type(requests, methods[method].get("id", {}), kind):
            return "The native Chat protocol cannot accept the " + method + " request ID."
    for method, supplied in (("initialize", {"clientInfo", "capabilities"}), ("thread/read", {"threadId", "includeTurns"}), ("thread/loaded/list", set()), ("turn/start", {"threadId", "clientUserMessageId", "input"})):
        if not set(resolve(requests, parameters(method)).get("required", [])) <= supplied:
            return "The native Chat protocol requires additional " + method + " inputs."
    client = fields(requests, fields(requests, parameters("initialize"))["clientInfo"])
    if any(not has_type(requests, client.get(name, {}), "string") for name in ("name", "version")):
        return "The native Chat protocol cannot accept the client identity."
    capabilities = fields(requests, fields(requests, parameters("initialize"))["capabilities"])
    if any(not has_type(requests, capabilities.get(name, {}), "boolean") for name in ("experimentalApi", "requiredHumanApproval")):
        return "The native Chat protocol cannot declare its approval capabilities."
    for node, supplied in ((fields(requests, parameters("initialize"))["clientInfo"], {"name", "version"}), (fields(requests, parameters("initialize"))["capabilities"], {"experimentalApi", "requiredHumanApproval"})):
        if not set(resolve(requests, node).get("required", [])) <= supplied:
            return "The native Chat protocol requires additional client capabilities."
    inputs = resolve(requests, fields(requests, parameters("turn/start"))["input"]).get("items", {})
    variants = resolve(requests, inputs).get("oneOf", [])
    for kind, supplied in (("text", {"type", "text", "text_elements"}), ("localImage", {"type", "path"})):
        variant = next((node for node in variants if fields(requests, node).get("type", {}).get("enum") == [kind]), {})
        name = "text" if kind == "text" else "path"
        if not has_type(requests, fields(requests, variant).get(name, {}), "string") or not set(resolve(requests, variant).get("required", [])) <= supplied:
            return "The native Chat protocol cannot submit " + kind + " input."
    responses = ["ThreadReadResponse", "ThreadStartResponse", "ThreadResumeResponse"]
    if "thread/fork" in methods:
        responses.append("ThreadForkResponse")
    for name in responses:
        response = load("v2/" + name + ".json")
        thread = fields(response, fields(response, response).get("thread", {}))
        expected = {"id": "string", "threadSource": "string", "ephemeral": "boolean"}
        if name == "ThreadReadResponse":
            expected["canAcceptDirectInput"] = "boolean"
        if any(not has_type(response, thread.get(field, {}), kind) for field, kind in expected.items()):
            return "The native Chat protocol cannot verify " + name + " conversation metadata."
    response = load("v2/ThreadLoadedListResponse.json")
    data = resolve(response, fields(response, response).get("data", {}))
    if not has_type(response, data, "array") or not has_type(response, data.get("items", {}), "string"):
        return "The native Chat protocol cannot list loaded conversations."
    response = load("v2/TurnStartResponse.json")
    turn = fields(response, fields(response, response).get("turn", {}))
    if not has_type(response, turn.get("id", {}), "string"):
        return "The native Chat protocol cannot confirm a submitted turn."
    return None


def control_capabilities(directory):
    """Inspect optional control-plane capabilities without blocking Chat launch."""
    caps = {
        "threadNameSet": False,
        "threadSettingsUpdate": False,
        "modelList": False,
        "threadReadSettings": False,
    }
    try:
        def load(name):
            path = Path(directory) / name
            if not path.is_file() or path.stat().st_size > 8 * 1024 * 1024:
                return None
            document = json.loads(path.read_text())
            return document if isinstance(document, dict) else None

        def resolve(document, node):
            seen = set()
            while isinstance(node, dict):
                reference = node.get("$ref")
                if reference:
                    if not isinstance(reference, str) or not reference.startswith("#/") or reference in seen:
                        return {}
                    seen.add(reference)
                    node = document
                    for part in reference[2:].split("/"):
                        if not isinstance(node, dict):
                            return {}
                        node = node.get(part.replace("~1", "/").replace("~0", "~"), {})
                    continue
                choices = node.get("anyOf", node.get("allOf", []))
                choices = [choice for choice in choices if choice.get("type") != "null"]
                if len(choices) == 1:
                    node = choices[0]
                    continue
                return node
            return {}

        def fields(document, node):
            return resolve(document, node).get("properties", {})

        def has_type(document, node, kind, depth=0):
            if depth > 8:
                return False
            node = resolve(document, node)
            value = node.get("type", [])
            types = [value] if isinstance(value, str) else value
            if kind in types or kind == "integer" and "number" in types:
                return True
            return any(has_type(document, choice, kind, depth + 1) for choice in node.get("oneOf", node.get("anyOf", [])))

        requests = load("ClientRequest.json")
        if not requests:
            return caps
        methods = {}
        for request in requests.get("oneOf", []):
            properties = fields(requests, request)
            for method in properties.get("method", {}).get("enum", []):
                methods[method] = properties

        if "thread/name/set" in methods:
            params = methods["thread/name/set"].get("params", {})
            props = fields(requests, params)
            required = set(resolve(requests, params).get("required", []))
            if has_type(requests, props.get("threadId", {}), "string") and has_type(requests, props.get("name", {}), "string") and required <= {"threadId", "name"}:
                caps["threadNameSet"] = True

        if "thread/settings/update" in methods:
            params = methods["thread/settings/update"].get("params", {})
            props = fields(requests, params)
            required = set(resolve(requests, params).get("required", []))
            if (
                has_type(requests, props.get("threadId", {}), "string")
                and has_type(requests, props.get("model", {}), "string")
                and has_type(requests, props.get("effort", {}), "string")
                and required <= {"threadId", "model", "effort"}
            ):
                caps["threadSettingsUpdate"] = True

        if "model/list" in methods:
            model_list_resp = load("v2/ModelListResponse.json")
            if model_list_resp:
                data_prop = resolve(model_list_resp, fields(model_list_resp, model_list_resp).get("data", {}))
                item_props = fields(model_list_resp, data_prop.get("items", {}))
                if (
                    has_type(model_list_resp, data_prop, "array")
                    and (has_type(model_list_resp, item_props.get("model", {}), "string") or has_type(model_list_resp, item_props.get("id", {}), "string"))
                    and has_type(model_list_resp, item_props.get("supportedReasoningEfforts", {}), "array")
                ):
                    caps["modelList"] = True

        thread_read = load("v2/ThreadReadResponse.json")
        if thread_read:
            thread_props = fields(thread_read, fields(thread_read, thread_read).get("thread", {}))
            if (
                has_type(thread_read, thread_props.get("name", {}), "string")
                and has_type(thread_read, thread_props.get("model", {}), "string")
                and has_type(thread_read, thread_props.get("reasoningEffort", {}), "string")
            ):
                caps["threadReadSettings"] = True
    except Exception:
        return caps
    return caps


def option_help(text, option):
    match = re.search(r"(?ms)^[ \t]+" + re.escape(option) + r"(?:[ =][^\n]*)?\n(.*?)(?=^[ \t]+--?[A-Za-z]|\Z)", text)
    return match.group() if match else ""


def native_chat_probe(executable):
    empty_caps = {"threadNameSet": False, "threadSettingsUpdate": False, "modelList": False, "threadReadSettings": False}
    try:
        help_result = subprocess.run([executable, "--help"], capture_output=True, text=True, timeout=5)
        if help_result.returncode or "unix://PATH" not in option_help(help_result.stdout, "--remote"):
            return "The native CLI does not expose a remote TUI transport with a custom Unix socket path.", empty_caps
        help_result = subprocess.run([executable, "app-server", "--help"], capture_output=True, text=True, timeout=5)
        if help_result.returncode or "unix://PATH" not in option_help(help_result.stdout, "--listen"):
            return "The native app-server does not expose a transport with a custom Unix socket path.", empty_caps
        with tempfile.TemporaryDirectory(prefix="cx-chat-capabilities-", dir="/tmp") as directory:
            result = subprocess.run([executable, "app-server", "generate-json-schema", "--experimental", "--out", directory], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=10)
            if result.returncode:
                return "The native CLI could not describe its Chat protocol.", empty_caps
            issue = protocol_issue(directory)
            if issue:
                return issue, empty_caps
            return None, control_capabilities(directory)
    except (OSError, ValueError, TypeError, KeyError, AttributeError, subprocess.TimeoutExpired):
        return "The native Chat protocol capabilities could not be verified.", empty_caps


def native_chat_issue(executable):
    return native_chat_probe(executable)[0]


def launch(executable, arguments):
    executable = shutil.which(executable)
    if not executable:
        raise RuntimeError("Codex executable was not found.")
    # Script entrypoints (including npm) may spawn the real Codex under another
    # PID. Preserve their TUI launch rather than issuing a false native binding.
    if not is_macho(executable):
        print("CtrlX: independent Chat requires a native Codex executable; this script keeps its normal Terminal behavior.", file=sys.stderr)
        os.execv(executable, [executable] + arguments)
    options = server_options(arguments)
    if options is None:
        issue, capabilities = "These launch options do not support independent Chat.", {}
    else:
        issue, capabilities = native_chat_probe(executable)
    if issue:
        print("CtrlX: " + issue + " Continuing in Terminal mode.", file=sys.stderr)
        os.execv(executable, [executable] + arguments)
    original_mask = os.umask(0o077)
    registry().mkdir(mode=0o700, exist_ok=True)
    private(registry(), stat.S_ISDIR)
    folder = Path(tempfile.mkdtemp(prefix="cx-native-", dir="/tmp"))
    path = folder / "control.sock"
    pid = os.getpid()
    _, runtime = process_info(pid)
    server_arguments, native_arguments, directory, bypassed_resume = options
    with (folder / "server.log").open("wb") as log:
        server = subprocess.Popen([executable] + server_arguments + ["app-server", "--listen", "unix://" + str(path)], cwd=directory, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=log, start_new_session=True, umask=original_mask)
    record = registry() / (str(pid) + ".json")
    try:
        deadline = time.monotonic() + 12
        while not path.exists():
            if server.poll() is not None or time.monotonic() > deadline:
                raise RuntimeError("The private Codex server could not start. See " + str(folder / "server.log"))
            time.sleep(.05)
        os.chmod(path, 0o600)
        endpoint = path.resolve(strict=True)
        private(endpoint.parent, stat.S_ISDIR)
        private(endpoint, stat.S_ISSOCK)
        _, child_runtime = process_info(server.pid)
        tui_path = folder / "tui.sock"
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        listener.bind(str(tui_path))
        listener.listen(8)
        listener.setblocking(False)
        saved = {
            "runtimeID": runtime,
            "serverPID": server.pid,
            "serverRuntimeID": child_runtime,
            "socketPath": str(endpoint),
            "tuiSocketPath": str(tui_path),
            "conversationID": None,
            "selectionState": "initial",
            "hasHadConversation": False,
            "selectionEpoch": 0,
            "controlCapabilities": capabilities,
        }
        if bypassed_resume:
            saved["resumingWithHookBypass"] = True
        publish(record, saved)
        watcher = os.fork()
        if watcher == 0:
            os.setsid()
            # This child never shares the terminal input or emits terminal output.
            null = os.open(os.devnull, os.O_RDWR)
            for descriptor in (0, 1, 2):
                os.dup2(null, descriptor)
            os.close(null)
            asyncio.run(supervise(listener, pid, runtime, server.pid, child_runtime, endpoint, Selection(record, saved)))
            try:
                if process_info(server.pid)[1] == child_runtime:
                    os.kill(server.pid, signal.SIGTERM)
                    deadline = time.monotonic() + 5
                    while time.monotonic() < deadline:
                        info, current = process_info(server.pid)
                        if current != child_runtime or info.status == 5:
                            break
                        time.sleep(.1)
                    else:
                        if process_info(server.pid)[1] == child_runtime:
                            os.kill(server.pid, signal.SIGKILL)
            except (RuntimeError, ProcessLookupError):
                pass
            try:
                if record.exists() and json.loads(record.read_text()).get("runtimeID") == runtime:
                    record.unlink()
                shutil.rmtree(folder)
            except OSError:
                pass
            os._exit(0)
        # exec preserves PID/start time: hooks remain descendants of the native TUI.
        listener.close()
        os.umask(original_mask)
        os.execv(executable, [executable, "--remote", "unix://" + str(tui_path)] + native_arguments)
    except BaseException:
        if server.poll() is None:
            server.terminate()
            server.wait(timeout=5)
        record.unlink(missing_ok=True)
        raise


if __name__ == "__main__":
    if len(sys.argv) > 2 and sys.argv[1] == "launch":
        launch(sys.argv[2], sys.argv[3:])
    elif len(sys.argv) == 7 and sys.argv[1] == "submit":
        source = Path(sys.argv[6])
        if source.stat().st_size > 65536:
            raise SystemExit("Native Chat input is too large.")
        print(json.dumps(submit({"processID": int(sys.argv[2]), "runtimeID": sys.argv[3], "conversationID": sys.argv[4], "messageID": sys.argv[5], "text": source.read_text()})))
    elif len(sys.argv) in (6, 7) and sys.argv[1] == "rename":
        source = Path(sys.argv[5])
        if source.stat().st_size > 4096:
            raise SystemExit("Native rename title is too large.")
        timeout = float(sys.argv[6]) if len(sys.argv) == 7 else 7.0
        print(json.dumps(rename_thread({"processID": int(sys.argv[2]), "runtimeID": sys.argv[3], "conversationID": sys.argv[4], "title": source.read_text(), "timeout": timeout})))
    elif len(sys.argv) in (5, 6) and sys.argv[1] == "models":
        timeout = float(sys.argv[5]) if len(sys.argv) == 6 else 10.0
        print(json.dumps(list_models({"processID": int(sys.argv[2]), "runtimeID": sys.argv[3], "conversationID": sys.argv[4], "timeout": timeout})))
    elif len(sys.argv) in (6, 7) and sys.argv[1] == "set-model":
        source = Path(sys.argv[5])
        if source.stat().st_size > 16384:
            raise SystemExit("Native model update payload is too large.")
        payload = json.loads(source.read_text())
        timeout = float(sys.argv[6]) if len(sys.argv) == 7 else 10.0
        print(json.dumps(set_model({
            "processID": int(sys.argv[2]),
            "runtimeID": sys.argv[3],
            "conversationID": sys.argv[4],
            "model": payload.get("model"),
            "effort": payload.get("effort"),
            "expectedModel": payload.get("expectedModel"),
            "expectedEffort": payload.get("expectedEffort"),
            "timeout": timeout,
        })))
    else:
        raise SystemExit("Expected launch, submit, rename, models, or set-model.")
