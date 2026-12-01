"""Offline native pi replay. Set CTRLX_PI_TEST_EXECUTABLE to a private pi 1.7 CLI.

Uses an isolated agent directory, local fake model and private ingress socket;
no user credentials, global extensions, live Host or tmux panes are touched.
"""
import http.server
import json
import os
from pathlib import Path
import socket
import shlex
import shutil
import struct
import subprocess
import tempfile
import threading
import time
import types
import unittest


@unittest.skipUnless(os.environ.get("CTRLX_PI_TEST_EXECUTABLE"), "Set a private pi 1.7 executable for native verification")
class NativePiBridgeTests(unittest.TestCase):
    def test_submitted_and_stop_match_the_persisted_native_entries(self):
        self.native_case()

    @unittest.skipUnless(shutil.which("tmux"), "A private tmux server is required for TUI verification")
    def test_native_tui_composer_and_model_command(self):
        self.native_case(interactive=True)

    def native_case(self, interactive=False):
        frames = []

        class Model(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_POST(self):
                self.rfile.read(int(self.headers.get("Content-Length", 0)))
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                for delta, reason in [({"role": "assistant", "content": "Native pi answer"}, None), ({}, "stop")]:
                    chunk = {"id": "test", "object": "chat.completion.chunk", "created": 1, "model": "test", "choices": [{"index": 0, "delta": delta, "finish_reason": reason}]}
                    self.wfile.write(("data: " + json.dumps(chunk) + "\n\n").encode())
                self.wfile.write(b"data: [DONE]\n\n")

        with tempfile.TemporaryDirectory(prefix="cx-pi-", dir="/tmp") as directory:
            root = Path(directory)
            agent = root / "agent"
            agent.mkdir()
            server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Model)
            model_thread = threading.Thread(target=server.serve_forever, daemon=True)
            model_thread.start()
            ingress = socket.socket(socket.AF_UNIX)
            sock_path = str(root / "ingress.sock")
            ingress.bind(sock_path)
            ingress.listen()
            ingress.settimeout(1)
            stopped = threading.Event()

            def receive():
                while not stopped.is_set():
                    try:
                        connection, _ = ingress.accept()
                    except socket.timeout:
                        continue
                    with connection:
                        connection.settimeout(5)
                        data = b""
                        while len(data) < 4:
                            data += connection.recv(4 - len(data))
                        length = struct.unpack(">I", data)[0]
                        body = b""
                        while len(body) < length:
                            body += connection.recv(length - len(body))
                        frames.append(json.loads(body))
                        connection.sendall(b"\x01")

            ingress_thread = threading.Thread(target=receive, daemon=True)
            ingress_thread.start()
            (agent / "models.json").write_text(json.dumps({"providers": {"fixture": {
                "baseUrl": "http://127.0.0.1:%d/v1" % server.server_port, "apiKey": "fixture-only",
                "api": "openai-completions", "models": [{"id": "test", "name": "test", "reasoning": False,
                "input": ["text"], "contextWindow": 32000, "maxTokens": 1024,
                "cost": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0}}]}}}))
            (agent / "settings.json").write_text(json.dumps({"retry": {"enabled": False}}))
            configuration = json.loads((agent / "models.json").read_text())
            second = dict(configuration["providers"]["fixture"]["models"][0])
            second["id"] = "second"
            configuration["providers"]["fixture"]["models"].append(second)
            (agent / "models.json").write_text(json.dumps(configuration))
            env = {"PATH": os.environ.get("PATH", ""), "HOME": directory,
                   "PI_CODING_AGENT_DIR": str(agent), "CTRLX_INGRESS_SOCK": sock_path,
                   "CTRLX_PLUGIN_ID": "pi", "CTRLX_OTLP_ENDPOINT": "", "TMUX_PANE": "%999"}
            bridge = Path(__file__).resolve().parents[1] / "pi-bridge" / "ctrlx.ts"
            task = "Exact native task [CtrlX workflow invocation: 00000000-0000-0000-0000-000000000001]"
            try:
                metadata_env = {**env, "TMUX_PANE": ""}
                metadata = subprocess.run([os.environ["CTRLX_PI_TEST_EXECUTABLE"], "--mode", "rpc", "--no-session", "--no-extensions", "--no-skills", "--no-prompt-templates"],
                                          input='{"id":"ctrlx-models","type":"get_available_models"}\n', cwd=directory, env=metadata_env,
                                          capture_output=True, text=True, timeout=15)
                self.assertEqual(metadata.returncode, 0, metadata.stderr[-4000:])
                response = next(json.loads(line) for line in metadata.stdout.splitlines() if json.loads(line).get("id") == "ctrlx-models")
                self.assertTrue(response["success"])
                self.assertEqual({model["id"] for model in response["data"]["models"]}, {"test", "second"})
                evidence = os.environ.get("CTRLX_PI_UI_EVIDENCE")
                if evidence:
                    Path(evidence).mkdir(parents=True, exist_ok=True)
                    (Path(evidence) / "models.jsonl").write_text(metadata.stdout)
                arguments = [os.environ["CTRLX_PI_TEST_EXECUTABLE"], "--model", "fixture/test",
                             "--no-tools", "--no-skills", "--no-prompt-templates", "-e", str(bridge), task]
                if not interactive:
                    result = subprocess.run(arguments[:1] + ["--mode", "json"] + arguments[1:], cwd=directory, env=env, capture_output=True, text=True, timeout=40)
                else:
                    socket_name = "cx-pi-" + root.name

                    def tmux(*args):
                        return subprocess.run([shutil.which("tmux"), "-L", socket_name, *args], check=True, capture_output=True, text=True, timeout=10).stdout

                    command = shlex.join(["env", "-i", *[key + "=" + value for key, value in env.items()], *arguments])
                    try:
                        tmux("-f", "/dev/null", "new-session", "-d", "-s", "probe", "-x", "100", "-y", "30", "-c", directory, command)
                        deadline = time.monotonic() + 25
                        while not any(frame["payload"]["type"] == "agent_end" for frame in frames) and time.monotonic() < deadline:
                            time.sleep(0.05)
                        time.sleep(0.2)  # let the last native TUI render reach tmux
                        capture = tmux("display-message", "-p", "-t", "probe:0.0", "#{pane_width}\x1f#{pane_height}\x1f#{cursor_x}\x1f#{cursor_y}\x1f#{cursor_flag}\x1f#{bracketed_paste}\x1f#{pane_in_mode}\x1f#{pane_current_command}")
                        capture += tmux("capture-pane", "-e", "-p", "-t", "probe:0.0")
                        evidence = os.environ.get("CTRLX_PI_UI_EVIDENCE")
                        if evidence:
                            Path(evidence).mkdir(parents=True, exist_ok=True)
                            (Path(evidence) / "composer.txt").write_text(capture)
                        tmux("send-keys", "-t", "probe:0.0", "-l", "unsent draft")
                        time.sleep(0.1)
                        draft = tmux("display-message", "-p", "-t", "probe:0.0", "#{pane_width}\x1f#{pane_height}\x1f#{cursor_x}\x1f#{cursor_y}\x1f#{cursor_flag}\x1f#{bracketed_paste}\x1f#{pane_in_mode}\x1f#{pane_current_command}")
                        draft += tmux("capture-pane", "-e", "-p", "-t", "probe:0.0")
                        if evidence:
                            (Path(evidence) / "draft.txt").write_text(draft)
                        tmux("send-keys", "-t", "probe:0.0", "C-u")
                        tmux("send-keys", "-t", "probe:0.0", "-l", "\x1b[200~/model fixture/second\x1b[201~\r")
                        deadline = time.monotonic() + 3
                        while time.monotonic() < deadline:
                            switched = tmux("capture-pane", "-p", "-t", "probe:0.0")
                            if switched.rstrip().endswith("second"):
                                break
                            time.sleep(0.05)
                        if evidence:
                            (Path(evidence) / "model.txt").write_text(switched)
                        self.assertTrue(switched.rstrip().endswith("second"), switched)
                        self.assertNotIn("unsent draft", switched.split("Native pi answer")[-1])
                        result = types.SimpleNamespace(returncode=0, stdout=capture, stderr="")
                    finally:
                        subprocess.run([shutil.which("tmux"), "-L", socket_name, "kill-server"], capture_output=True, timeout=10)
                self.assertEqual(result.returncode, 0, result.stderr[-6000:])
                submissions = [frame["payload"] for frame in frames if frame["payload"]["type"] == "submitted"]
                stops = [frame["payload"] for frame in frames if frame["payload"]["type"] == "agent_end"]
                diagnostic = json.dumps(frames) + result.stdout[-8000:] + result.stderr[-4000:]
                self.assertEqual(len(submissions), 1, diagnostic)
                self.assertEqual(len(stops), 1, diagnostic)
                receipt, stop = submissions[0], stops[0]
                self.assertEqual(receipt["input"], task)
                self.assertEqual(stop["answer"], "Native pi answer")
                self.assertEqual(receipt["nativeTurnID"], stop["nativeTurnID"])
                records = [json.loads(line) for line in Path(receipt["transcriptPath"]).read_text().splitlines()]
                user = next(entry for entry in records if entry.get("id") == receipt["nativeTurnID"])
                self.assertEqual(user["message"]["role"], "user")
                settled = next(entry for entry in records if entry.get("customType") == "ctrlx.turn_end")
                self.assertEqual(settled["data"]["text"], stop["answer"])
                self.assertEqual(settled["data"]["nativeTurnID"], receipt["nativeTurnID"])
                self.assertEqual(settled["data"]["outcome"], "succeeded")
                self.assertEqual([frame["payload"]["sourceSequence"] for frame in frames], list(range(1, len(frames) + 1)))
                if interactive:
                    launch = next(entry["data"] for entry in records if entry.get("customType") == "ctrlx.launch")
                    self.assertTrue(launch["complete"])
                    self.assertEqual(launch["arguments"], ["--extension" if arg == "-e" else arg for arg in arguments[1:-1]])
                    source = Path(receipt["transcriptPath"])
                    original = source.read_bytes()
                    fork_env = {**env, "TMUX_PANE": ""}
                    fork_dir = root / "fork"
                    fork_dir.mkdir()
                    common = [os.environ["CTRLX_PI_TEST_EXECUTABLE"], "--mode", "json", "--no-extensions", "--no-tools", "--no-skills", "--no-prompt-templates", "--model", "fixture/test"]
                    fork = subprocess.run(common + ["--fork", str(source), "Fork continuation"], cwd=fork_dir, env=fork_env,
                                          capture_output=True, text=True, timeout=20)
                    self.assertEqual(fork.returncode, 0, fork.stderr)
                    forked = [path for path in agent.glob("sessions/**/*.jsonl") if path.resolve() != source.resolve() and Path(json.loads(path.read_text().splitlines()[0])["cwd"]).resolve() == fork_dir.resolve()]
                    self.assertEqual(len(forked), 1)
                    resumed = subprocess.run(common + ["--session", str(forked[0]), "Resume continuation"], cwd=fork_dir, env=fork_env,
                                             capture_output=True, text=True, timeout=20)
                    self.assertEqual(resumed.returncode, 0, resumed.stderr)
                    inputs = [entry["message"]["content"] for entry in map(json.loads, forked[0].read_text().splitlines()) if entry.get("message", {}).get("role") == "user"]
                    self.assertIn("Fork continuation", json.dumps(inputs))
                    self.assertIn("Resume continuation", json.dumps(inputs))
                    self.assertEqual(source.read_bytes(), original)
                if evidence and not interactive:
                    (Path(evidence) / "session.jsonl").write_text(Path(receipt["transcriptPath"]).read_text())
                    (Path(evidence) / "turn.json").write_text(json.dumps({"sessionID": next(entry["id"] for entry in records if entry["type"] == "session"),
                                                                       "nativeTurnID": receipt["nativeTurnID"], "input": task, "answer": stop["answer"]}))
            finally:
                stopped.set()
                ingress_thread.join(timeout=2)
                ingress.close()
                server.shutdown()
                model_thread.join(timeout=2)
                server.server_close()


if __name__ == "__main__":
    unittest.main(verbosity=2)
