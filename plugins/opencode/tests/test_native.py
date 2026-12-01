#!/usr/bin/env python3
"""Opt-in OpenCode 1.18 native acceptance with private config, DB, HTTP and tmux.

CTRLX_OPENCODE_NATIVE_TESTS=1 python3 plugins/opencode/tests/test_native.py
No user credentials, tmux sessions or installed CtrlX are used.
"""
import http.server
import json
import os
from pathlib import Path
import shutil
import socket
import struct
import subprocess
import tempfile
import threading
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]


@unittest.skipUnless(os.environ.get("CTRLX_OPENCODE_NATIVE_TESTS") == "1" and shutil.which("opencode"), "opt-in native OpenCode required")
class NativeOpenCodeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory(prefix="cx-oc-", dir="/tmp")
        cls.root = Path(cls.temp.name)
        cls.frames = []
        cls.requests = []
        cls.stopped = threading.Event()

        class API(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                cls.requests.append(body)
                if "NATIVE_FAIL" in json.dumps(body.get("messages", [])):
                    self.send_response(400)
                    self.send_header("Content-Type", "application/json")
                    self.end_headers()
                    self.wfile.write(b'{"error":{"message":"Fixture rejected request","type":"invalid_request_error"}}')
                    return
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                for delta, reason in ((dict(role="assistant", content="Fixture answer"), None), ({}, "stop")):
                    chunk = dict(id="fixture", object="chat.completion.chunk", created=1700000000, model="test", choices=[dict(index=0, delta=delta, finish_reason=reason)])
                    self.wfile.write(("data: " + json.dumps(chunk) + "\n\n").encode())
                self.wfile.write(b"data: [DONE]\n\n")

        cls.api = http.server.ThreadingHTTPServer(("127.0.0.1", 0), API)
        cls.api_thread = threading.Thread(target=cls.api.serve_forever, daemon=True)
        cls.api_thread.start()
        cls.ingress = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        cls.ingress.bind(str(cls.root / "ingress.sock"))
        cls.ingress.listen()
        cls.ingress.settimeout(.1)

        def exact(connection, count):
            data = b""
            while len(data) < count:
                chunk = connection.recv(count - len(data))
                if not chunk:
                    raise EOFError("incomplete ingress frame")
                data += chunk
            return data

        def receive():
            while not cls.stopped.is_set():
                try:
                    connection, _ = cls.ingress.accept()
                except socket.timeout:
                    continue
                with connection:
                    connection.settimeout(5)
                    length = struct.unpack(">I", exact(connection, 4))[0]
                    cls.frames.append(json.loads(exact(connection, length)))
                    connection.sendall(b"\x01")

        cls.ingress_thread = threading.Thread(target=receive)
        cls.ingress_thread.start()
        cls.addClassCleanup(cls.close)
        dependencies = os.environ.get("CTRLX_OPENCODE_TEST_DEPENDENCIES")
        if dependencies:
            shutil.copytree(dependencies, cls.root / "config" / "opencode")
        cls.bridge = cls.root / "bridge.js"
        cls.bridge.write_text((ROOT / "opencode-bridge/ctrlx.js").read_text())
        models = {
            "test": dict(name="Fixture One", limit=dict(context=65536, output=4096), variants=dict(low={}, high={})),
            "other": dict(name="Fixture Two", limit=dict(context=65536, output=4096)),
        }
        config = dict(plugin=[cls.bridge.as_uri()], enabled_providers=["fixture"], model="fixture/test", small_model="fixture/test", provider=dict(fixture=dict(npm="@ai-sdk/openai-compatible", name="Fixture", options=dict(baseURL=f"http://127.0.0.1:{cls.api.server_port}/v1", apiKey="fixture-only"), models=models)))
        (cls.root / "config.json").write_text(json.dumps(config))
        cls.env = dict(PATH=os.environ["PATH"], HOME=str(cls.root), TERM="xterm-256color", TMPDIR="/tmp", XDG_DATA_HOME=str(cls.root / "data"), XDG_CONFIG_HOME=str(cls.root / "config"), XDG_CACHE_HOME=str(cls.root / "cache"), XDG_STATE_HOME=str(cls.root / "state"), OPENCODE_CONFIG=str(cls.root / "config.json"), OPENCODE_DISABLE_AUTOUPDATE="1", OPENCODE_DISABLE_MODELS_FETCH="1", CTRLX_INGRESS_SOCK=str(cls.root / "ingress.sock"), CTRLX_OPENCODE_WORKFLOW_DIR=str(cls.root / "journals"), TMUX_PANE="%98")
        version = cls.command("--version").stdout.strip()
        if not version.startswith("1.18."):
            raise unittest.SkipTest("requires pinned OpenCode 1.18.x, got " + version)
        # The first private config load may install its native SDK dependencies.
        cls.catalog = cls.command("models", "--pure", "--verbose").stdout

    @classmethod
    def command(cls, *args, cwd=None, expected_exit=0):
        result = subprocess.run(["opencode", *args], cwd=cwd or cls.root, env=cls.env, capture_output=True, text=True, timeout=180)
        if result.returncode != expected_exit:
            raise AssertionError(f"opencode {args}: {result.returncode}\n{result.stdout[-3000:]}\n{result.stderr[-3000:]}")
        return result

    @classmethod
    def close(cls):
        cls.api.shutdown()
        cls.api.server_close()
        cls.stopped.set()
        cls.ingress_thread.join(timeout=10)
        cls.ingress.close()
        cls.temp.cleanup()

    def test_native_receipt_result_resume_fork_and_failure(self):
        start = len(self.frames)
        self.assertIn("fixture/test", self.catalog)
        self.assertIn('"high"', self.catalog)
        self.command("run", "--format", "json", "--model", "fixture/test", "Native original task")
        receipts = [f for f in self.frames[start:] if f["payload"]["type"] == "ctrlx.workflow.submitted"]
        self.assertEqual(len(receipts), 1)
        receipt = receipts[0]["payload"]["properties"]
        sid = receipt["sessionID"]
        original = json.loads(self.command("export", "--pure", sid).stdout)
        self.assertEqual(original["info"]["id"], sid)
        users = [e for e in original["messages"] if e["info"]["role"] == "user"]
        self.assertEqual(receipt["nativeTurnID"], users[0]["info"]["id"])
        journal = [json.loads(row) for row in Path(receipt["transcriptPath"]).read_text().splitlines()]
        native_text = "\n".join(p["text"] for p in users[0]["parts"] if p["type"] == "text" and not p.get("synthetic"))
        self.assertEqual(journal[1]["content"], native_text)
        self.assertEqual(journal[-1]["parentId"], receipt["nativeTurnID"])
        self.assertEqual(journal[-1]["content"], "Fixture answer")
        self.assertEqual(journal[-1]["status"], "succeeded")
        completed = [f for f in self.frames[start:] if f["payload"]["type"] == "ctrlx.workflow.completed"]
        self.assertEqual(len(completed), 1)
        self.command("run", "--format", "json", "--session", sid, "Native resumed task")
        resumed = json.loads(self.command("export", "--pure", sid).stdout)
        self.assertGreater(len(resumed["messages"]), len(original["messages"]))
        self.command("run", "--format", "json", "--session", sid, "--fork", "Native fork task")
        fork_receipt = [f for f in self.frames if f["payload"]["type"] == "ctrlx.workflow.submitted"][-1]["payload"]["properties"]
        self.assertNotEqual(fork_receipt["sessionID"], sid)
        fork = json.loads(self.command("export", "--pure", fork_receipt["sessionID"]).stdout)
        self.assertEqual(Path(fork["info"]["directory"]).resolve(), self.root.resolve())
        self.assertEqual(json.loads(self.command("export", "--pure", sid).stdout)["messages"], resumed["messages"])
        self.command("run", "--format", "json", "--model", "fixture/test", "NATIVE_FAIL", expected_exit=1)
        failure = [f for f in self.frames if f["payload"]["type"] == "ctrlx.workflow.completed"][-1]["payload"]["properties"]
        self.assertEqual(failure["status"], "failed")
        self.assertIn("Fixture rejected request", failure["text"])

    @unittest.skipUnless(shutil.which("tmux"), "tmux required")
    def test_native_full_tui_model_variant_and_prompt(self):
        sock = str(self.root / "tmux.sock")
        def tmux(*args):
            return subprocess.run(["tmux", "-S", sock, *args], check=True, capture_output=True, text=True).stdout
        def wait_for(text, timeout=30):
            deadline = time.monotonic() + timeout
            last = ""
            while time.monotonic() < deadline:
                last = tmux("capture-pane", "-p")
                if text in last:
                    return last
                time.sleep(.1)
            self.fail(f"TUI did not display {text!r}:\n{last}")
        def literal(text):
            tmux("send-keys", "-l", text)
        def submit(text):
            tmux("set-buffer", "--", text)
            tmux("paste-buffer", "-p", "-r", "-d")
            tmux("send-keys", "Enter")
        def capture(name):
            artifacts = os.environ.get("CTRLX_OPENCODE_NATIVE_ARTIFACTS")
            if not artifacts:
                return
            values = tmux("display-message", "-p", "#{pane_width} #{pane_height} #{cursor_x} #{cursor_y} #{cursor_flag} #{bracket_paste_flag}").split()
            width, height, x, y, visible = map(int, values[:5])
            folder = Path(artifacts)
            folder.mkdir(parents=True, exist_ok=True)
            (folder / (name + ".json")).write_text(json.dumps(dict(ansi=tmux("capture-pane", "-p", "-e"), width=width, height=height, cursorX=x, cursorY=y, cursorVisible=bool(visible), bracketedPaste=values[5] == "1" if len(values) > 5 else None)))
        tmux("-f", "/dev/null", "new-session", "-d", "-s", "fixture", "-x", "100", "-y", "32", "-c", str(self.root), "env", "-i", *[k+"="+v for k, v in self.env.items()], "opencode", "--model", "fixture/test")
        try:
            wait_for("Ask anything", timeout=180)
            capture("empty-home")
            cursor = tmux("display-message", "-p", "#{cursor_x} #{cursor_flag} #{bracket_paste_flag}").split()
            self.assertEqual(cursor, ["16", "1", "1"])
            literal("Unsent draft")
            wait_for("Unsent draft")
            capture("draft-home")
            tmux("send-keys", "C-u")
            submit("/models")
            wait_for("Select model")
            tmux("send-keys", "C-u")
            literal("Fixture Two")
            wait_for("Fixture Two")
            tmux("send-keys", "Enter")
            wait_for("Build · Fixture Two")
            submit("/models")
            wait_for("Select model")
            tmux("send-keys", "C-u")
            literal("Fixture One")
            tmux("send-keys", "Enter")
            # Native One has variants: OpenCode may show the variant picker itself.
            screen = wait_for("Fixture One")
            if "Select variant" not in screen:
                submit("/variants")
            wait_for("Select variant")
            tmux("send-keys", "C-u")
            literal("high")
            tmux("send-keys", "Enter")
            wait_for("Fixture One Fixture · high")
            before = len([f for f in self.frames if f["payload"]["type"] == "ctrlx.workflow.completed"])
            submit("Native full TUI task")
            wait_for("Fixture answer")
            deadline = time.monotonic() + 20
            while time.monotonic() < deadline:
                after = len([f for f in self.frames if f["payload"]["type"] == "ctrlx.workflow.completed"])
                if after > before:
                    break
                time.sleep(.1)
            self.assertGreater(after, before)
            capture("empty-session")
        finally:
            tmux("kill-server")

    @unittest.skipUnless(os.environ.get("CTRLX_OPENCODE_SWIFT_PICKER_TESTS") == "1" and shutil.which("tmux"), "opt-in Swift/native picker required")
    def test_swift_picker_selects_exact_names_and_variants(self):
        repo = ROOT.parents[1]
        config_path = self.root / "config.json"
        original = config_path.read_text()
        config = json.loads(original)
        models = config["provider"]["fixture"]["models"]
        models["test-plus"] = dict(name="Fixture One Plus", release_date="2030-01-01", limit=dict(context=65536, output=4096))
        sock = str(self.root / "swift-tmux.sock")
        tmux = shutil.which("tmux")
        try:
            for date in ("2020-01-01", "2031-01-01"):
                models["test"]["release_date"] = date
                config_path.write_text(json.dumps(config))
                subprocess.run([tmux, "-S", sock, "-f", "/dev/null", "new-session", "-d", "-s", "fixture", "-x", "100", "-y", "32", "-c", str(self.root), "env", "-i", *[k+"="+v for k, v in self.env.items()], "opencode", "--model", "fixture/other"], check=True, capture_output=True)
                try:
                    deadline = time.monotonic() + 180
                    while time.monotonic() < deadline:
                        screen = subprocess.check_output([tmux, "-S", sock, "capture-pane", "-p"], text=True)
                        if "Ask anything" in screen:
                            break
                        time.sleep(.1)
                    self.assertIn("Ask anything", screen)
                    result = subprocess.run([str(repo / "scripts/unit-tests.sh"), "--", "--no-parallel", "--filter", "OpenCodeNativeModelPickerTests|OpenCodeModelPickerTests"], cwd=repo, env=dict(os.environ, CTRLX_OPENCODE_MODEL_SOCKET=sock, CTRLX_OPENCODE_MODEL_TMUX=tmux), capture_output=True, text=True, timeout=240)
                    screen = subprocess.check_output([tmux, "-S", sock, "capture-pane", "-p"], text=True)
                    self.assertEqual(result.returncode, 0, date + "\n" + result.stdout[-10000:] + result.stderr[-3000:] + screen)
                finally:
                    subprocess.run([tmux, "-S", sock, "kill-server"], capture_output=True)
        finally:
            config_path.write_text(original)



if __name__ == "__main__":
    unittest.main(verbosity=2)
