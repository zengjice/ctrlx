#!/usr/bin/env python3
"""Real Codex TUI + loopback fake model. No account, live pane, or real model calls.

python3 scripts/tests/run_codex_native_chat.py --swift-tests
"""
import argparse
import fcntl
import http.server
import importlib.util
import json
import os
from pathlib import Path
import pty
import select
import shutil
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
import uuid

REPO = Path(__file__).resolve().parents[2]
HELPER = REPO / "CtrlxPackage/Sources/CodexPluginCore/Resources/native_chat.py"
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("native_chat", HELPER)
native = importlib.util.module_from_spec(spec)
spec.loader.exec_module(native)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=REPO / ".build-local/diagnostics/native-chat-runtime")
    parser.add_argument("--codex", default="codex", help="Native executable to validate without replacing the installed CLI")
    parser.add_argument("--swift-tests", action="store_true")
    options = parser.parse_args()
    output = options.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    (output / "result.json").unlink(missing_ok=True)
    executable = shutil.which(options.codex)
    if not executable:
        raise SystemExit("Install the supported native Codex CLI before running this probe.")
    executable = str(Path(executable).resolve())
    version = subprocess.check_output([executable, "--version"], text=True).strip()
    issue = native.native_chat_issue(executable)
    if issue:
        raise SystemExit(issue)
    requests = []
    hold_started, hold_released = threading.Event(), threading.Event()

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            requests.append(body)
            if "Busy native fixture" in json.dumps(body) and not hold_started.is_set():
                hold_started.set()
                hold_released.wait(15)
            identifier = str(len(requests))
            item = {"type": "message", "id": "msg_" + identifier, "role": "assistant", "content": [{"type": "output_text", "text": "Native fixture answer " + identifier}], "status": "completed"}
            events = [{"type": "response.created", "response": {"id": "resp_" + identifier}}, {"type": "response.output_item.done", "item": item}, {"type": "response.completed", "response": {"id": "resp_" + identifier, "status": "completed", "output": [item], "usage": {"input_tokens": 10, "output_tokens": 10, "total_tokens": 20}}}]
            data = "".join("event: " + event["type"] + "\ndata: " + json.dumps(event) + "\n\n" for event in events).encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(target=server.serve_forever)
    thread.start()
    result = {"version": version}
    try:
        with tempfile.TemporaryDirectory(prefix="cx-chat-probe-", dir="/tmp") as folder:
            root = Path(folder)
            home, config, workspace = root / "home", root / "config", root / "work"
            for path in (home, config, workspace):
                path.mkdir()
            (config / "config.toml").write_text('model="gpt-5.4"\nmodel_provider="fixture"\nmodel_reasoning_effort="low"\n[model_providers.fixture]\nname="Fixture"\nbase_url="http://127.0.0.1:%d/v1"\nwire_api="responses"\nrequires_openai_auth=false\n[projects."%s"]\ntrust_level="trusted"\n' % (server.server_address[1], workspace))
            events = root / "hooks.jsonl"
            hook = root / "hook.py"
            hook.write_text("import json,sys\nwith open(" + repr(str(events)) + ",'a') as f:f.write(json.dumps(json.load(sys.stdin))+'\\n')\n")
            (config / "hooks.json").write_text(json.dumps({"hooks": {event: [{"hooks": [{"type": "command", "command": sys.executable + " " + str(hook)}]}] for event in ("SessionStart", "UserPromptSubmit", "Stop")}}))
            environment = {key: value for key, value in os.environ.items() if not key.startswith(("CTRLX_", "OPENAI_", "TMUX", "CODEX_"))}
            environment.update(HOME=str(home), CODEX_HOME=str(config), TERM="xterm-256color", OTEL_SDK_DISABLED="true")
            master, slave = pty.openpty()
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 35, 100, 0, 0))
            process = subprocess.Popen([sys.executable, "-I", str(HELPER), "launch", executable, "--no-daemon", "--no-alt-screen", "--dangerously-bypass-hook-trust", "-C", str(workspace)], env=environment, cwd=workspace, stdin=slave, stdout=slave, stderr=slave, start_new_session=True)
            os.close(slave)
            transcript = bytearray()
            record = native.registry() / (str(process.pid) + ".json")

            def pump(seconds):
                deadline = time.monotonic() + seconds
                while time.monotonic() < deadline:
                    ready, _, _ = select.select([master], [], [], .05)
                    if ready:
                        data = os.read(master, 65536)
                        transcript.extend(data)
                        if b"\x1b[6n" in data:
                            os.write(master, b"\x1b[1;1R")
                        if b"\x1b[c" in data:
                            os.write(master, b"\x1b[?1;2c")

            def selected():
                saved = json.loads(record.read_text())
                return native.binding(process.pid, saved["runtimeID"])

            def send(text, conversation):
                source = root / "outgoing.txt"
                source.write_text(text)
                saved = selected()
                sent = subprocess.run([sys.executable, "-I", str(HELPER), "submit", str(process.pid), saved["runtimeID"], conversation, str(uuid.uuid4()), str(source)], capture_output=True, text=True, env=environment, timeout=25)
                assert sent.returncode == 0, sent.stderr
                return json.loads(sent.stdout)

            try:
                deadline = time.monotonic() + 15
                while time.monotonic() < deadline:
                    pump(.1)
                    if record.exists():
                        try:
                            if selected().get("conversationID"):
                                break
                        except RuntimeError:
                            continue  # The launcher may still be execing the native TUI.
                assert selected().get("conversationID"), "TUI did not select its initial conversation"
                pump(1)
                draft = b"TERMINAL_DRAFT_MUST_SURVIVE"
                os.write(master, draft)
                pump(.5)
                offset = len(transcript)
                first = send("First native Chat fixture", "")
                assert first["state"] == "accepted", first
                pump(4)
                assert draft in transcript[offset:], "First Chat input changed the Terminal draft"
                conversation = selected()["conversationID"]
                result["firstInputPreservesDraft"] = True

                busy = send("Busy native fixture", conversation)
                assert busy["state"] == "accepted", busy
                assert hold_started.wait(5), "The fixture did not reach the model"
                following = send("Native follow-up fixture", conversation)
                assert following["state"] == "accepted", following
                assert following["turnID"] == busy["turnID"], (busy, following)
                offset = len(transcript)
                hold_released.set()
                pump(5)
                assert draft in transcript[offset:], "Busy Chat input changed the Terminal draft"
                assert "Native follow-up fixture" in json.dumps(requests), "Native follow-up was not delivered"
                result["busyFollowUpPreservesDraft"] = True

                os.write(master, b"\x15/new\r")
                pump(2)
                os.write(master, b"New TUI conversation fixture\r")
                pump(4)
                current = selected()["conversationID"]
                assert current and current != conversation, "The selected TUI conversation did not change"
                assert send("Do not send to the old conversation", conversation)["state"] == "notSent"
                os.write(master, draft)
                pump(.5)
                offset = len(transcript)
                assert send("Chat in the new conversation", current)["state"] == "accepted"
                pump(4)
                assert draft in transcript[offset:], "Chat in the new conversation changed the Terminal draft"
                result["conversationSwitchRejectsOldTarget"] = True

                if options.swift_tests:
                    offset = len(transcript)
                    saved = selected()
                    rollout = next(path for path in config.rglob("rollout-*.jsonl") if json.loads(path.open().readline())["payload"]["id"] == current)
                    fixture = output / "live-fixture.json"
                    fixture.write_text(json.dumps({"processID": process.pid, "runtimeID": saved["runtimeID"], "conversationID": current, "transcriptPath": str(rollout.resolve())}))
                    with (output / "swift-runtime-tests.log").open("w") as log:
                        checked = subprocess.run([str(REPO / "scripts/unit-tests.sh"), "--", "--no-parallel", "--filter", "CodexNativeChatRuntimeTests|nativeChatServerUsesItsOwningTUI"], cwd=REPO, env={**os.environ, "CTRLX_NATIVE_CHAT_FIXTURE": str(fixture)}, stdout=log, stderr=subprocess.STDOUT, timeout=600)
                    assert checked.returncode == 0, "Native Swift checks failed; see swift-runtime-tests.log"
                    pump(2)
                    assert draft in transcript[offset:], "Swift Chat input changed the Terminal draft"
                    result["swiftRuntimeIdentityAndRecovery"] = True
                assert draft.decode() not in json.dumps(requests), "The unsent Terminal draft reached the model"
                result["terminalDraftNeverSubmitted"] = True
                (output / "tui.ansi").write_bytes(transcript)
                (output / "hooks.jsonl").write_bytes(events.read_bytes())
            finally:
                (output / "tui.ansi").write_bytes(transcript)
                hold_released.set()
                if process.poll() is None:
                    process.terminate()
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait()
                os.close(master)
                deadline = time.monotonic() + 8
                while record.exists() and time.monotonic() < deadline:
                    time.sleep(.1)
                assert not record.exists(), "The private server outlived its native TUI"
            result["ownedRuntimeCleanup"] = True
    finally:
        hold_released.set()
        server.shutdown()
        thread.join()
        server.server_close()
    (output / "result.json").write_text(json.dumps(result, indent=2) + "\n")
    print(json.dumps(result))


if __name__ == "__main__":
    main()
