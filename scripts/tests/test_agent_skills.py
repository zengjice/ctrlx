#!/usr/bin/env python3
"""Bundled skills: size/link budgets, packaging and isolated protocol examples.

Run: python3 scripts/tests/test_agent_skills.py
Optional CLI override: CTRLX_SKILL_TEST_CLI=/path/to/CtrlXCLI
Never connects to a live CtrlX/tmux session or downloads/builds a simulator.
"""

import json
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import shlex
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import unittest
import uuid


ROOT = Path(__file__).resolve().parents[2]
SKILLS = ROOT / "plugin/ctrlx/skills"
TEMPLATE = SKILLS / "create-agent-plugin/assets/template"
CLI = (os.environ.get("CTRLX_SKILL_TEST_CLI") or shutil.which("ctrlx")
       or "/Applications/CtrlX.app/Contents/MacOS/CtrlXCLI")
SWIFTC = shutil.which("swiftc")


def frame(message):
    body = json.dumps(message, ensure_ascii=False).encode()
    return b"Content-Length: " + str(len(body)).encode() + b"\r\n\r\n" + body


def unframe(data):
    messages = []
    while data:
        header, data = data.split(b"\r\n\r\n", 1)
        length = int(header.removeprefix(b"Content-Length: "))
        if len(data) < length:
            raise ValueError("Truncated sidecar response")
        messages.append(json.loads(data[:length]))
        data = data[length:]
    return messages


def json_examples(path):
    """Decode runnable inline/fenced JSON, ignoring tables' schema notation."""
    text = path.read_text()
    blocks = re.findall(r"```json\s*\n(.*?)```", text, flags=re.S)
    inline = re.findall(r"`([^`\n]+)`", re.sub(r"```.*?```", "", text, flags=re.S))
    examples = []
    for value in blocks + inline:
        try:
            examples.append(json.loads(value))
        except json.JSONDecodeError:
            pass  # Command lines and schema placeholders are not JSON examples.
    return examples


class SkillResources(unittest.TestCase):
    def test_entrypoints_stay_small(self):
        skills = list(SKILLS.glob("*/SKILL.md"))
        self.assertEqual({path.parent.name for path in skills},
                         {"agent-browser", "agent-ios", "ctrlx-cli", "create-agent-plugin", "file-links", "swift-build"})
        for path in skills:
            with self.subTest(skill=path.parent.name):
                text = path.read_text()
                self.assertLessEqual(len(text.encode()), 5000)
                self.assertLessEqual(len(text.splitlines()), 90)
                frontmatter = text.split("---", 2)[1]
                fields = dict(line.split(": ", 1) for line in frontmatter.strip().splitlines())
                self.assertEqual(fields["name"], path.parent.name)
                self.assertLessEqual(len(fields["description"]), 200)

    def test_references_are_local_reachable_and_bounded(self):
        for skill in SKILLS.iterdir():
            if not skill.is_dir():
                continue
            pending = [skill / "SKILL.md"]
            visited = set()
            while pending:
                path = pending.pop().resolve()
                if path in visited:
                    continue
                visited.add(path)
                self.assertTrue(path.is_file(), str(path))
                self.assertTrue(path.is_relative_to(skill.resolve()), str(path))
                if path.suffix != ".md":
                    continue
                self.assertLessEqual(path.stat().st_size, 14000, str(path))
                prose = re.sub(r"```.*?```", "", path.read_text(), flags=re.S)
                for link in re.findall(r"\[[^\]]+\]\(([^)]+)\)", prose):
                    if "://" in link or link.startswith("#"):
                        continue
                    target = path.parent / link.split("#", 1)[0]
                    pending.append(target)
            for resource in (skill / "references").glob("*.md"):
                self.assertIn(resource.resolve(), visited, str(resource))

    @unittest.skipUnless(shutil.which("rsync"), "rsync required for bundle sync")
    def test_native_bundles_mirror_all_resources_without_editing_source(self):
        with tempfile.TemporaryDirectory(prefix="cx-sk-", dir="/tmp") as tmp:
            plugin = Path(tmp) / "CtrlX.app/Contents/Resources/plugin"
            source = plugin / "ctrlx/skills"
            destinations = [plugin / name / "ctrlx/skills" for name in ["codex", "traex"]]
            shutil.copytree(SKILLS, source)
            for marketplace in [plugin, plugin / "codex", plugin / "traex"]:
                source_marketplace = ROOT / ("plugin/" + marketplace.name if marketplace.name in ["codex", "traex"] else "plugin")
                shutil.copytree(source_marketplace / "ctrlx-hooks", marketplace / "ctrlx-hooks")
                for legacy in ["hooks", "scripts"]:
                    stale = marketplace / "ctrlx" / legacy
                    stale.mkdir(parents=True)
                    (stale / "old.txt").write_text("stale monolithic component")
            for destination in destinations:
                destination.mkdir(parents=True)
                (destination / "obsolete.md").write_text("stale built resource")
            before = {p.relative_to(source): p.read_bytes()
                      for p in source.rglob("*") if p.is_file()}
            env = dict(os.environ, BUILT_PRODUCTS_DIR=tmp, PRODUCT_NAME="CtrlX")
            for _ in range(2):
                subprocess.run(["bash", str(ROOT / "scripts/sync-codex-skills.sh")],
                               env=env, check=True, capture_output=True, timeout=15)
                for destination in destinations:
                    after = {p.relative_to(destination): p.read_bytes()
                             for p in destination.rglob("*") if p.is_file()}
                    self.assertEqual(before, after)
                for marketplace in [plugin, plugin / "codex", plugin / "traex"]:
                    self.assertFalse((marketplace / "ctrlx/hooks").exists())
                    self.assertFalse((marketplace / "ctrlx/scripts").exists())
            self.assertEqual(before, {p.relative_to(source): p.read_bytes()
                                      for p in source.rglob("*") if p.is_file()})


@unittest.skipUnless(shutil.which("rsync"), "rsync required for bundle sync")
class PluginSessionContext(unittest.TestCase):
    sources = ("startup", "resume", "clear", "compact", "fork")
    entrypoints = ("file-links", "swift-build", "agent-ios", "agent-browser")

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="cx-hooks-", dir="/tmp")
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        bundle = self.directory / "CtrlX.app/Contents/Resources/plugin"
        self.skills = {"claude-code": bundle / "ctrlx", "codex": bundle / "codex/ctrlx", "traex": bundle / "traex/ctrlx"}
        self.plugins = {"claude-code": bundle / "ctrlx-hooks", "codex": bundle / "codex/ctrlx-hooks", "traex": bundle / "traex/ctrlx-hooks"}
        for name, path in self.plugins.items():
            source = "plugin" if name == "claude-code" else "plugin/" + name
            shutil.copytree(ROOT / source / "ctrlx-hooks", path)
            shutil.copytree(ROOT / source / "ctrlx", self.skills[name])
        subprocess.run(["bash", str(ROOT / "scripts/sync-codex-skills.sh")],
                       env=dict(os.environ, BUILT_PRODUCTS_DIR=str(self.directory),
                                PRODUCT_NAME="CtrlX"),
                       check=True, capture_output=True, timeout=15)

    def run_hook(self, plugin, payload, *, pane="%999", available=True, forward=True,
                 acknowledge=True):
        # Override only the socket in the loaded script: never change HOME or
        # connect test lifecycle events to the user's running app.
        driver = "\n".join((
            "import runpy, sys",
            "main = runpy.run_path(sys.argv[1])['main']",
            "main.__globals__['SOCKET_PATH'] = sys.argv[2]",
            "main.__globals__['NATIVE_PERMISSION_RETRY_SECONDS'] = 0.2",
            "main()",
        ))
        with tempfile.TemporaryDirectory(dir=self.directory) as ipc:
            path = str(Path(ipc) / "ingress.sock")
            (Path(ipc) / "session-skills-root").write_text(str(self.skills[plugin] / "skills"), encoding="utf-8")
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
                if available:
                    listener.bind(path)
                    listener.listen(1)
                    listener.settimeout(2)
                raw = payload if isinstance(payload, bytes) else json.dumps(payload).encode()
                def receive():
                    connection, _ = listener.accept()
                    with connection, connection.makefile("rb") as stream:
                        length = struct.unpack(">I", stream.read(4))[0]
                        message = json.loads(stream.read(length))
                        self.assertEqual(stream.read(), b"")
                        if acknowledge:
                            connection.sendall(b"\x01")
                    return message

                with ThreadPoolExecutor(max_workers=1) as pool:
                    received = pool.submit(receive) if available and forward else None
                    result = subprocess.run(
                        [sys.executable, "-c", driver,
                         str(self.plugins[plugin] / "scripts/hook.py"), path],
                        input=raw, cwd=ipc, capture_output=True, timeout=5,
                        env=dict(os.environ, TMUX_PANE=pane, CLAUDE_PROJECT_DIR="/tmp/project"))
                    message = received.result(timeout=2) if received else None
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stderr, b"")
                if available and forward:
                    context = {"TMUX_PANE": pane, "CTRLX_INGRESS_ACK": "1", "CTRLX_WORKFLOW_VERSION": "1"}
                    if plugin == "codex" and isinstance(payload, dict) and payload.get("hook_event_name") == "PermissionRequest":
                        request_id = message["context"]["CTRLX_PERMISSION_REQUEST_ID"]
                        self.assertEqual(str(uuid.UUID(request_id)), request_id)
                        context.update(CTRLX_NATIVE_PERMISSION="1", CTRLX_PERMISSION_REQUEST_ID=request_id)
                    if plugin == "claude-code":
                        context["CLAUDE_PROJECT_DIR"] = "/tmp/project"
                    self.assertEqual(message, {"plugin_id": plugin, "context": context,
                                               "payload": payload})
                elif available:
                    listener.setblocking(False)
                    with self.assertRaises(BlockingIOError):
                        listener.accept()
                return result.stdout

    def test_skills_updates_do_not_change_hook_plugin_contents(self):
        for plugin, path in self.plugins.items():
            before = {p.relative_to(path): p.read_bytes()
                      for p in path.rglob("*") if p.is_file()}
            skill = self.skills[plugin] / "skills/file-links/SKILL.md"
            skill.write_text("---\nname: file-links\n---\nUpdated skill content.\n", encoding="utf-8")
            stdout = self.run_hook(plugin, {"hook_event_name": "SessionStart"})
            self.assertIn("Updated skill content.", json.loads(stdout)["hookSpecificOutput"]["additionalContext"])
            self.assertEqual(before, {p.relative_to(path): p.read_bytes()
                                     for p in path.rglob("*") if p.is_file()})
            self.assertFalse((self.skills[plugin] / "hooks").exists())
            self.assertFalse((self.skills[plugin] / "scripts").exists())
            self.assertFalse((path / "skills").exists())

    def test_legacy_host_eof_keeps_hooks_compatible(self):
        for plugin in self.plugins:
            with self.subTest(plugin=plugin):
                stdout = self.run_hook(plugin, {"hook_event_name": "SessionStart"},
                                       acknowledge=False)
                self.assertTrue(stdout)

    def skill_context(self, plugin, name):
        skill = (self.skills[plugin] / "skills" / name / "SKILL.md").resolve()
        body = skill.read_text().split("---", 2)[2].strip()
        if name not in ("file-links", "swift-build"):
            return f"Skill source: `{skill}`. Resolve relative references from this file.\n\n{body}"
        return body

    def test_registered_session_start_covers_all_sources(self):
        for plugin, path in self.plugins.items():
            groups = json.loads((path / "hooks/hooks.json").read_text())["hooks"]["SessionStart"]
            for source in self.sources:
                with self.subTest(plugin=plugin, source=source):
                    handlers = [handler for group in groups
                                if re.search(group.get("matcher", ".*"), source)
                                for handler in group["hooks"]]
                    self.assertEqual(len(handlers), 1)
                    handler = handlers[0]
                    self.assertEqual(handler["type"], "command")
                    self.assertFalse(handler.get("async", False))
                    variable = "CLAUDE_PLUGIN_ROOT" if plugin == "claude-code" else "PLUGIN_ROOT"
                    command = shlex.split(handler["command"].replace("${" + variable + "}", str(path)))
                    expected = [str(path / "scripts/hook.py")]
                    if plugin == "claude-code":
                        expected.insert(0, "python3")
                    else:
                        self.assertTrue(os.access(path / "scripts/hook.py", os.X_OK))
                    self.assertEqual(command, expected)

    def test_session_start_forwards_event_and_emits_canonical_body(self):
        for plugin in self.plugins:
            contexts = [self.skill_context(plugin, name) for name in self.entrypoints]
            for source in self.sources:
                with self.subTest(plugin=plugin, source=source):
                    payload = {"hook_event_name": "SessionStart", "source": source,
                               "session_id": "isolated-session", "cwd": "/tmp/project"}
                    stdout = self.run_hook(plugin, payload)
                    self.assertTrue(stdout, "SessionStart did not deliver the skill entrypoints")
                    self.assertEqual(json.loads(stdout), {"hookSpecificOutput": {
                        "hookEventName": "SessionStart", "additionalContext": "\n\n".join(contexts)}})

    def test_reads_current_bundled_skill_not_a_second_copy(self):
        bodies = {"file-links": "# Repository references\n\nFixture: `<repo:报告.md>` (line 12).",
                  "swift-build": "# Queued Swift builds\n\nUse `ctrlx build run -- swift build`.",
                  "agent-ios": "# Simulator fixture\n\nRead [workflow](references/workflow.md).",
                  "agent-browser": "# Browser fixture\n\nRead [workflow](references/workflow.md)."}
        for plugin, path in self.plugins.items():
            with self.subTest(plugin=plugin):
                for name, body in bodies.items():
                    (self.skills[plugin] / "skills" / name / "SKILL.md").write_text(
                        f"---\nname: {name}\ndescription: fixture\n---\n\n{body}\n",
                        encoding="utf-8")
                contexts = [self.skill_context(plugin, name) for name in bodies]
                stdout = self.run_hook(plugin, {"hook_event_name": "SessionStart", "source": "resume"})
                self.assertTrue(stdout)
                self.assertEqual(json.loads(stdout)["hookSpecificOutput"]["additionalContext"],
                                 "\n\n".join(contexts))

    def test_other_events_only_forward_without_repeating_context(self):
        for plugin, path in self.plugins.items():
            events = json.loads((path / "hooks/hooks.json").read_text())["hooks"]
            for event in set(events) - {"SessionStart"}:
                with self.subTest(plugin=plugin, event=event):
                    self.assertEqual(self.run_hook(plugin, {"hook_event_name": event}), b"")

    def test_no_context_outside_tmux_or_without_ingress(self):
        payload = {"hook_event_name": "SessionStart", "source": "startup"}
        for plugin in self.plugins:
            with self.subTest(plugin=plugin):
                self.assertEqual(self.run_hook(plugin, payload, pane="", forward=False), b"")
                self.assertEqual(self.run_hook(plugin, payload, available=False), b"")

    def test_missing_or_invalid_skill_does_not_interrupt_event_forwarding(self):
        contents = (b"missing frontmatter", b"---\nname: file-links\n",
                    b"---\nname: file-links\n---\n\n",
                    b"---\nname: file-links\n---\n\xff",
                    b"---\nname: file-links\n---\n" + b"x" * 5001, None)
        for plugin, path in self.plugins.items():
            names = self.entrypoints
            for name in names:
                skill = self.skills[plugin] / "skills" / name / "SKILL.md"
                original = skill.read_bytes()
                remaining = "\n\n".join(self.skill_context(plugin, other)
                                        for other in names if other != name)
                for index, content in enumerate(contents):
                    with self.subTest(plugin=plugin, skill=name, case=index):
                        if content is None:
                            skill.unlink()
                        else:
                            skill.write_bytes(content)
                        stdout = self.run_hook(plugin, {"hook_event_name": "SessionStart"})
                        if remaining:
                            self.assertEqual(json.loads(stdout), {"hookSpecificOutput": {
                                "hookEventName": "SessionStart", "additionalContext": remaining}})
                        else:
                            self.assertEqual(stdout, b"")
                skill.write_bytes(original)

    def test_no_context_when_all_entrypoints_are_missing(self):
        for plugin, path in self.plugins.items():
            with self.subTest(plugin=plugin):
                for name in self.entrypoints:
                    (self.skills[plugin] / "skills" / name / "SKILL.md").unlink()
                self.assertEqual(self.run_hook(plugin, {"hook_event_name": "SessionStart"}), b"")

    def test_invalid_input_does_not_emit_context(self):
        for plugin in self.plugins:
            with self.subTest(plugin=plugin):
                self.assertEqual(self.run_hook(plugin, b"{", forward=False), b"")
                for payload in ({}, None, []):
                    self.assertEqual(self.run_hook(plugin, payload), b"")


class SidecarTemplate(unittest.TestCase):
    def test_framing_context_states_and_ignored_child_completion(self):
        requests = [{"id": "init", "method": "initialize", "params": {"settings": {}}}]
        for event in ("turn_start", "Stop", "SubagentStop", "unknown"):
            requests.append({"id": event, "method": "translate_event", "params": {
                "pluginID": "sample-agent", "context": {"TMUX_PANE": "%999"},
                "payload": {"session_id": "session-1", "event": event,
                            "summary": "完成", "cwd": "/tmp/project"}}})
        requests.append({"id": "unsupported", "method": "not_a_method", "params": {}})
        result = subprocess.run([sys.executable, str(TEMPLATE / "sidecar.py")],
                                input=b"".join(map(frame, requests)),
                                capture_output=True, check=True, timeout=5)
        messages = {m["id"]: m for m in unframe(result.stdout) if "id" in m}
        self.assertEqual(messages["init"]["result"], {})
        for name, state in (("turn_start", {"working": {}}),
                            ("Stop", {"doneWorking": {"summary": "完成"}})):
            event = messages[name]["result"]
            self.assertEqual(event, {"pluginID": "sample-agent", "sessionID": "session-1",
                                     "state": state, "appActions": [], "tmuxPane": "%999",
                                     "projectPath": "/tmp/project"})
        self.assertIsNone(messages["SubagentStop"]["result"])
        self.assertIsNone(messages["unknown"]["result"])
        self.assertEqual(messages["unsupported"]["error"]["code"], "method_not_found")
        self.assertEqual(result.stderr, b"")

    def test_eof_mid_frame_exits_cleanly(self):
        result = subprocess.run([sys.executable, str(TEMPLATE / "sidecar.py")],
                                input=b"Content-Length: 50\r\n\r\n{}",
                                capture_output=True, check=True, timeout=5)
        self.assertEqual(result.stdout, b"")

    def test_hook_uses_ingress_framing_and_snake_case(self):
        with tempfile.TemporaryDirectory(prefix="cx-sk-", dir="/tmp") as tmp:
            path = str(Path(tmp) / "ingress.sock")
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
                listener.bind(path)
                listener.listen(1)
                listener.settimeout(5)
                env = dict(os.environ, CTRLX_INGRESS_SOCK=path,
                           CTRLX_PLUGIN_ID="sample-agent", TMUX_PANE="%999")
                payload = {"event": "turn_start", "text": "中文"}
                subprocess.run([sys.executable, str(TEMPLATE / "hook.py")],
                               input=json.dumps(payload).encode(), env=env,
                               capture_output=True, check=True, timeout=5)
                connection, _ = listener.accept()
                with connection, connection.makefile("rb") as stream:
                    length = struct.unpack(">I", stream.read(4))[0]
                    message = json.loads(stream.read(length))
                    self.assertEqual(stream.read(), b"")
                self.assertEqual(message["plugin_id"], "sample-agent")
                self.assertEqual(message["context"]["TMUX_PANE"], "%999")
                self.assertEqual(message["payload"], payload)


@unittest.skipUnless(SWIFTC, "Swift compiler required for source contract check")
class WireContractExamples(unittest.TestCase):
    def test_documented_json_matches_real_swift_models(self):
        models = ROOT / "CtrlxPackage/Sources/CtrlxNetworking/Models"
        sources = [models / name for name in (
            "JSONRPC.swift", "APIModels.swift", "Plugin/AgentProject.swift",
            "Plugin/AgentResponse.swift")]
        with tempfile.TemporaryDirectory(prefix="cx-sk-", dir="/tmp") as tmp:
            executable = Path(tmp) / "wire-examples"
            # Compile only Foundation-based model files, not the app/package or SDK downloads.
            subprocess.run([SWIFTC, "-module-cache-path", str(Path(tmp) / "cache"),
                            *map(str, sources),
                            str(ROOT / "scripts/tests/fixtures/agent_skill_wire.swift"),
                            "-o", str(executable)],
                           check=True, capture_output=True, timeout=60)
            result = subprocess.run([str(executable)], check=True, capture_output=True, timeout=5)
        actual = json.loads(result.stdout)
        api = json_examples(SKILLS / "ctrlx-cli/references/api-reference.md")
        forms = json_examples(SKILLS / "create-agent-plugin/references/forms-and-input.md")
        self.assertIn(actual["identify"], api)
        self.assertIn(actual["ack"]["result"], api)
        for decision in actual["permission_decisions"] + actual["plan_decisions"]:
            self.assertIn(decision, forms)


@unittest.skipUnless(Path(CLI).is_file(), "Set CTRLX_SKILL_TEST_CLI to a built CLI")
class CLIExamples(unittest.TestCase):
    def request(self, args, result, stdin=None):
        """Serve exactly one fake API request, never the running app's socket."""
        with tempfile.TemporaryDirectory(prefix="cx-sk-", dir="/tmp") as tmp:
            path = str(Path(tmp) / "api.sock")
            extra = ["--socket", path, "--json"]
            if "--" in args:
                sep = args.index("--")
                cmd = [CLI, *args[:sep], *extra, *args[sep:]]
            else:
                cmd = [CLI, *args, *extra]
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
                listener.bind(path)
                listener.listen(1)
                listener.settimeout(5)
                env = dict(os.environ, TMUX_PANE="%999", CTRLX_SOCKET=path)
                with subprocess.Popen(cmd,
                                      stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                      stderr=subprocess.PIPE, env=env) as process:
                    try:
                        if stdin is not None:
                            process.stdin.write(stdin)
                        process.stdin.close()
                        process.stdin = None
                        connection, _ = listener.accept()
                        with connection, connection.makefile("rb") as stream:
                            request = json.loads(stream.readline())
                            response = {"id": request["id"], "ok": True, "result": result}
                            connection.sendall(json.dumps(response).encode() + b"\n")
                        stdout, stderr = process.communicate(timeout=5)
                    finally:
                        if process.poll() is None:
                            process.kill()
                            process.wait()
                    self.assertEqual(process.returncode, 0, stderr)
                    return request, json.loads(stdout)

    def test_capture_json_content_and_explicit_target(self):
        request, response = self.request(["capture-pane", "--pane", "%17"], {"content": "hello\n"})
        self.assertEqual(request["method"], "pane.capture")
        self.assertEqual(request["params"], {"pane_id": "%17"})
        self.assertEqual(response["result"]["content"], "hello\n")

    def test_caller_context_is_not_current_session(self):
        request, _ = self.request(["identify"], {"session": None, "window": None, "pane": None})
        self.assertEqual(request["params"], {"pane_id": "%999"})
        request, _ = self.request(["current-session"], {"id": "attached", "name": "attached"})
        self.assertEqual(request["params"], {})

    def test_labels_use_session_or_explicit_pane(self):
        request, _ = self.request(["set-title", "Build", "--session", "work"], {"ok": True})
        self.assertEqual(request["params"], {"title": "Build", "session_id": "work"})
        request, _ = self.request(["set-title", "Build", "--pane", "%17"], {"ok": True})
        self.assertEqual(request["params"], {"title": "Build", "pane_id": "%17"})
        request, _ = self.request(["set-title", "Build"], {"ok": True})
        self.assertEqual(request["params"], {"title": "Build", "pane_id": "%999"})

    def test_send_requires_explicit_enter(self):
        request, _ = self.request(["send", "make test", "--pane", "%17"], {"ok": True})
        self.assertEqual(request["params"], {"text": "make test", "pane_id": "%17"})
        request, _ = self.request(["send", "make test", "--pane", "%17", "--enter"], {"ok": True})
        self.assertIs(request["params"]["enter"], True)

    def test_idempotent_create_exposes_created_false(self):
        request, response = self.request(["new-session", "--name", "work", "--if-missing"],
                                         {"id": "work", "created": False})
        self.assertEqual(request["params"], {"name": "work", "if_missing": True})
        self.assertIs(response["result"]["created"], False)

    def test_plugin_json_trust_preview_does_not_confirm_install(self):
        request, response = self.request(["plugin", "install", "https://example.com/plugin.json"],
                                         {"status": "needs_trust", "trust": {}})
        self.assertIs(request["params"]["trustConfirmed"], False)
        self.assertEqual(response["result"]["status"], "needs_trust")

    def test_layout_dry_run_never_requests_rebuild(self):
        config = {"session_name": "work", "windows": [{"window_name": "build", "panes": [{}]}]}
        request, _ = self.request(["apply", "-", "--dry-run"],
                                 {"planned_actions": [], "created": False}, json.dumps(config).encode())
        self.assertEqual(request["method"], "layout.apply")
        self.assertIs(request["params"]["dry_run"], True)
        self.assertIs(request["params"]["rebuild"], False)

    def test_build_status_and_config_wire_contract(self):
        status_req, _ = self.request(["build", "status"], {"running": [], "queued": [], "completed": []})
        self.assertEqual(status_req["method"], "build.status")
        list_req, _ = self.request(["build", "list", "--active-only"], {"running": [], "queued": [], "completed": []})
        self.assertEqual(list_req["method"], "build.list")
        self.assertIs(list_req["params"]["include_completed"], False)
        cfg_req, _ = self.request(["build", "config"], {"max_parallel": 2, "compiler_jobs": "auto", "compiler_jobs_mode": "auto", "effective_compiler_jobs": 4, "host_processor_count": 8})
        self.assertEqual(cfg_req["method"], "build.config.get")

    def test_build_run_rejects_json_and_acquires_lease_for_local_execution(self):
        # 1. `build run` rejects `--json` without contacting any socket.
        rejected = subprocess.run(
            [CLI, "build", "run", "--json", "--", "swift", "build"],
            capture_output=True, text=True, timeout=5,
        )
        self.assertNotEqual(rejected.returncode, 0)
        rejected_payload = json.loads(rejected.stdout)
        self.assertIs(rejected_payload["ok"], False)
        self.assertIn("--json", rejected_payload["error"]["message"])

        # 2. `build run` acquires a Host slot lease (sending only safe tool/label metadata,
        #    never raw command arguments), runs locally with native stdio, reports `build.release`,
        #    and exits with the exact child exit code.
        with tempfile.TemporaryDirectory(prefix="cx-sk-", dir="/tmp") as tmp:
            path = str(Path(tmp) / "api.sock")
            job_id = "00000000-0000-0000-0000-000000000002"
            recorded = []
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
                listener.bind(path)
                listener.listen(4)
                listener.settimeout(5)
                env = dict(os.environ, TMUX_PANE="%999", CTRLX_SOCKET=path)
                env.pop("CTRLX_BUILD_LEASE_ID", None)
                with subprocess.Popen(
                    [
                        CLI, "build", "run", "--socket", path, "--cwd", tmp, "--",
                        "/bin/sh", "-c",
                        'data=$(cat); printf "OUT:%s:%s" "$data" "$CTRLX_BUILD_JOBS"; printf "ERR:diag" >&2; exit 7',
                    ],
                    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env,
                ) as process:
                    try:
                        process.stdin.write(b"stdin-payload")
                        process.stdin.close()
                        process.stdin = None
                        # Connection 1: `build.acquire` stream held until child exits.
                        acquire_conn, _ = listener.accept()
                        with acquire_conn:
                            buf = bytearray()
                            while not buf.endswith(b"\n"):
                                chunk = acquire_conn.recv(1)
                                if not chunk:
                                    break
                                buf.extend(chunk)
                            req = json.loads(buf.decode())
                            recorded.append(req)
                            self.assertEqual(req["method"], "build.acquire")
                            self.assertNotIn("command", req["params"])
                            self.assertEqual(req["params"]["tool"], "sh")
                            self.assertEqual(req["params"]["label"], "sh")
                            handshake = {
                                "id": req["id"], "ok": True, "stream": True,
                                "result": {
                                    "job": {
                                        "id": job_id,
                                        "state": "running",
                                        "effective_compiler_jobs": 3,
                                        "compiler_jobs_source": "configured",
                                    },
                                    "config": {"max_parallel": 2},
                                },
                            }
                            acquire_conn.sendall(json.dumps(handshake).encode() + b"\n")

                            # Connection 2: `build.release` after child completes.
                            release_conn, _ = listener.accept()
                            with release_conn:
                                rbuf = bytearray()
                                while not rbuf.endswith(b"\n"):
                                    chunk = release_conn.recv(1)
                                    if not chunk:
                                        break
                                    rbuf.extend(chunk)
                                rel_req = json.loads(rbuf.decode())
                                recorded.append(rel_req)
                                self.assertEqual(rel_req["method"], "build.release")
                                self.assertEqual(rel_req["params"]["job_id"], job_id)
                                self.assertEqual(rel_req["params"]["exit_code"], 7)
                                self.assertEqual(rel_req["params"]["state"], "failed")
                                release_conn.sendall(json.dumps({
                                    "id": rel_req["id"], "ok": True,
                                    "result": {"job": {"id": job_id, "state": "failed"}, "already_terminal": False},
                                }).encode() + b"\n")
                        stdout, stderr = process.communicate(timeout=5)
                    finally:
                        if process.poll() is None:
                            process.kill()
                            process.wait()
                    self.assertEqual(process.returncode, 7)
                    self.assertEqual(stdout, b"OUT:stdin-payload:3")
                    self.assertEqual(stderr, b"ERR:diag")


if __name__ == "__main__":
    unittest.main(verbosity=2)
