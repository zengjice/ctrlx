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

    def __init__(self, path, expected_pid=None):
        self.socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.socket.settimeout(8)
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

    def request(self, identifier, method, params):
        self.send({"id": identifier, "method": method, "params": params})
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            message = self.receive()
            if message.get("id") == identifier and "method" not in message:
                if "error" in message:
                    raise Rejected(message["error"].get("message", "Native Chat request was rejected."))
                return message["result"]
        raise TimeoutError("Native Chat response timed out.")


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

    def disconnected(self):
        self.connections -= 1
        if self.connections == 0:
            self.pending.clear()
            self.latest = None
            self.unverified = False
            self.ignored.clear()
            self.saved["conversationID"] = None
            publish(self.record, self.saved)

    def client(self, message):
        method, params = message.get("method"), message.get("params", {})
        identifier = message.get("id")
        if os.environ.get("CTRLX_NATIVE_CHAT_TRACE"):
            with (Path(self.saved["tuiSocketPath"]).parent / "selection.jsonl").open("a") as file:
                file.write(json.dumps({"direction": "client", "method": method, "id": identifier, "threadId": params.get("threadId")}) + "\n")
        if identifier is not None and method in ("thread/start", "thread/resume", "thread/fork"):
            # The startup review precedes thread selection. Never rearm it on /resume.
            self.saved.pop("resumingWithHookBypass", None)
            self.pending[identifier] = (self.saved.get("conversationID"), self.unverified)
            if not params.get("ephemeral") and params.get("threadSource") in (None, "user"):
                self.latest = identifier
                self.unverified = True
                self.saved["conversationID"] = None
                publish(self.record, self.saved)
        elif method == "thread/unsubscribe":
            self.ignored.discard(params.get("threadId"))
            if params.get("threadId") == self.saved.get("conversationID"):
                self.saved["conversationID"] = None
                publish(self.record, self.saved)
        elif method in ("turn/start", "turn/steer") and not self.unverified and params.get("threadId") and params["threadId"] not in self.ignored:
            self.saved["conversationID"] = params["threadId"]
            publish(self.record, self.saved)

    def server(self, message):
        identifier = message.get("id")
        if identifier not in self.pending or "method" in message:
            return
        previous, was_unverified = self.pending.pop(identifier)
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
            self.saved["conversationID"] = previous
        else:
            self.unverified = not verified
            self.saved["conversationID"] = thread["id"] if verified else None
        publish(self.record, self.saved)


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


def option_help(text, option):
    match = re.search(r"(?ms)^[ \t]+" + re.escape(option) + r"(?:[ =][^\n]*)?\n(.*?)(?=^[ \t]+--?[A-Za-z]|\Z)", text)
    return match.group() if match else ""


def native_chat_issue(executable):
    try:
        help_result = subprocess.run([executable, "--help"], capture_output=True, text=True, timeout=5)
        if help_result.returncode or "unix://PATH" not in option_help(help_result.stdout, "--remote"):
            return "The native CLI does not expose a remote TUI transport with a custom Unix socket path."
        help_result = subprocess.run([executable, "app-server", "--help"], capture_output=True, text=True, timeout=5)
        if help_result.returncode or "unix://PATH" not in option_help(help_result.stdout, "--listen"):
            return "The native app-server does not expose a transport with a custom Unix socket path."
        with tempfile.TemporaryDirectory(prefix="cx-chat-capabilities-", dir="/tmp") as directory:
            result = subprocess.run([executable, "app-server", "generate-json-schema", "--experimental", "--out", directory], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=10)
            if result.returncode:
                return "The native CLI could not describe its Chat protocol."
            return protocol_issue(directory)
    except (OSError, ValueError, TypeError, KeyError, AttributeError, subprocess.TimeoutExpired):
        return "The native Chat protocol capabilities could not be verified."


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
    issue = "These launch options do not support independent Chat." if options is None else native_chat_issue(executable)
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
        saved = {"runtimeID": runtime, "serverPID": server.pid, "serverRuntimeID": child_runtime, "socketPath": str(endpoint), "tuiSocketPath": str(tui_path), "conversationID": None}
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
    else:
        raise SystemExit("Expected launch <codex> [arguments] or submit.")
