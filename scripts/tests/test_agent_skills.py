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
                         {"agent-browser", "agent-ios", "ctrlx-cli", "create-agent-plugin",
                          "ctrlx-visual-explainer", "file-links", "swift-build"})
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
    entrypoints = ("file-links", "swift-build", "agent-ios", "agent-browser", "ctrlx-visual-explainer")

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
                  "agent-browser": "# Browser fixture\n\nRead [workflow](references/workflow.md).",
                  "ctrlx-visual-explainer": "# Visual fixture\n\nRead [workflow](references/workflow.md)."}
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


@unittest.skipUnless(shutil.which("node"), "node required for render-ctrlx.mjs tests")
class VisualExplainerAdapter(unittest.TestCase):
    SCRIPT = SKILLS / "ctrlx-visual-explainer/scripts/render-ctrlx.mjs"

    def run_adapter(self, args, *, cwd, home, env_extra=None):
        env = {
            "PATH": os.environ.get("PATH", ""),
            "HOME": str(home),
            "LC_ALL": "C",
        }
        if env_extra:
            env.update(env_extra)
        return subprocess.run(
            ["node", str(self.SCRIPT), *args],
            cwd=str(cwd),
            env=env,
            capture_output=True,
            text=True,
            timeout=15,
        )

    def make_fake_upstream(self, base_dir, *, body_html=None, exit_code=0, write_output=True):
        renderer = Path(base_dir) / "kit/render.mjs"
        renderer.parent.mkdir(parents=True, exist_ok=True)
        default_html = (
            '<!doctype html>\n<html lang="zh-CN" data-register="blueprint">\n<head>\n'
            '<meta charset="utf-8">\n'
            '<link rel="preconnect" href="https://fonts.googleapis.com">\n'
            '<link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>\n'
            '<link href="https://fonts.googleapis.com/css2?family=IBM+Plex+Sans&amp;display=swap" rel="stylesheet">\n'
            '<style data-ve-kit>/* mentions <ve-flow> in comment */ :where(:root){--bg:#0d1520}</style>\n'
            '</head>\n<body><main><h1>OK</h1></main><script data-ve-kit>/* ready */</script></body>\n</html>\n'
        )
        payload = json.dumps(body_html if body_html is not None else default_html)
        script = (
            'import { writeFileSync } from "node:fs";\n'
            'const argv = process.argv.slice(2);\n'
            'if (argv.includes("--lint")) { console.log("lint ok"); process.exit(0); }\n'
            'const oi = argv.indexOf("-o");\n'
            'const out = oi >= 0 ? argv[oi + 1] : null;\n'
            f'if ({str(write_output).lower()} && out) writeFileSync(out, {payload}, "utf8");\n'
            f'process.exit({int(exit_code)});\n'
        )
        renderer.write_text(script, encoding="utf-8")
        return renderer

    def init_git_repo(self, path):
        path.mkdir(parents=True, exist_ok=True)
        subprocess.run(["git", "-C", str(path), "init"], check=True, capture_output=True, timeout=10)

    def test_multi_agent_upstream_discovery(self):
        agent_subdirs = [
            (".agents/skills/visual-explainer", None),
            (".gemini/config/skills/visual-explainer", None),
            (".gemini/skills/visual-explainer", None),
            (".claude/skills/visual-explainer", None),
            (".claude/plugins/cache/nicobailon/visual-explainer/0.16.0", None),
            (".codex/skills/visual-explainer", None),
            (".traex/skills/visual-explainer", None),
            (".config/opencode/skills/visual-explainer", None),
            (".pi/agent/skills/visual-explainer", None),
            ("custom-ve", "VISUAL_EXPLAINER_DIR"),
        ]
        for subdir, env_var in agent_subdirs:
            with self.subTest(subdir=subdir), tempfile.TemporaryDirectory(prefix="cx-ve-disc-", dir="/tmp") as tmp:
                root = Path(tmp)
                home = root / "home"
                ws = root / "ws"
                ws.mkdir(parents=True)
                home.mkdir(parents=True)
                install_dir = home / subdir
                self.make_fake_upstream(install_dir)
                src = ws / "outputs/visuals/demo.src.html"
                src.parent.mkdir(parents=True)
                src.write_text("<link data-ve-kit><ve-flow/>", encoding="utf-8")
                extra = {env_var: str(install_dir)} if env_var else None
                res = self.run_adapter(["outputs/visuals/demo.src.html"], cwd=ws, home=home, env_extra=extra)
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                out = ws / "outputs/visuals/demo.html"
                self.assertTrue(out.is_file())
                self.assertIn("`<repo:outputs/visuals/demo.html>`", res.stdout)
                self.assertEqual(list(out.parent.glob(".*.tmp.html")), [])

    def test_google_fonts_stripped_and_reprocessing_is_byte_identical(self):
        layouts = [
            (
                '<!doctype html>\r\n<html lang="zh-CN">\r\n<head>\r\n'
                '  <link rel="preconnect" href="https://fonts.googleapis.com">\r\n'
                '  <link href="https://fonts.googleapis.com/css2?family=Geist" rel="stylesheet">\r\n'
                '  <style data-ve-kit>/* <ve-flow> */ body{color:red}</style>\r\n'
                '  </head>\r\n<body><main><p>ok</p></main><script data-ve-kit>1</script></body>\r\n</html>\r\n'
            ),
            (
                '<!doctype html><html><head><link href="https://fonts.googleapis.com/css2?family=Geist" rel="stylesheet">'
                '<title>T</title>\n    </head><body><main>hi</main></body></html>'
            ),
        ]
        for idx, html in enumerate(layouts):
            with self.subTest(layout=idx), tempfile.TemporaryDirectory(prefix="cx-ve-idem-", dir="/tmp") as tmp:
                root = Path(tmp)
                home = root / "home"
                ws = root / "ws"
                home.mkdir()
                ws.mkdir()
                self.make_fake_upstream(home / ".agents/skills/visual-explainer", body_html=html)
                src = ws / "outputs/visuals/page.src.html"
                src.parent.mkdir(parents=True)
                src.write_text("<link data-ve-kit>", encoding="utf-8")
                first = self.run_adapter(["outputs/visuals/page.src.html"], cwd=ws, home=home)
                self.assertEqual(first.returncode, 0, first.stdout + first.stderr)
                out = ws / "outputs/visuals/page.html"
                bytes_first = out.read_bytes()
                self.assertNotIn(b"fonts.googleapis.com", bytes_first)
                self.assertNotIn(b"fonts.gstatic.com", bytes_first)
                self.assertEqual(bytes_first.count(b"data-ctrlx-ve"), 1)
                # Re-running --standalone on the already-compiled kit page must succeed
                # (must not reject <style data-ve-kit> / <script data-ve-kit> / CSS comment <ve-flow>)
                # and leave output byte-for-byte identical.
                second = self.run_adapter(["--standalone", "outputs/visuals/page.html"], cwd=ws, home=home)
                self.assertEqual(second.returncode, 0, second.stdout + second.stderr)
                self.assertEqual(out.read_bytes(), bytes_first)

    def test_atomic_publish_preserves_existing_output_on_every_failure(self):
        with tempfile.TemporaryDirectory(prefix="cx-ve-atomic-", dir="/tmp") as tmp:
            root = Path(tmp)
            home = root / "home"
            ws = root / "ws"
            home.mkdir()
            ws.mkdir()
            src = ws / "outputs/visuals/report.src.html"
            out = ws / "outputs/visuals/report.html"
            src.parent.mkdir(parents=True)
            src.write_text("<link data-ve-kit>", encoding="utf-8")
            sentinel = b"<!-- ORIGINAL GOOD OUTPUT -->"
            out.write_bytes(sentinel)

            # 1. Upstream writes temp file then exits non-zero (e.g. visual check failed).
            self.make_fake_upstream(home / ".agents/skills/visual-explainer", exit_code=1, write_output=True)
            res = self.run_adapter(["outputs/visuals/report.src.html"], cwd=ws, home=home)
            self.assertNotEqual(res.returncode, 0)
            self.assertEqual(out.read_bytes(), sentinel)
            self.assertNotIn("<repo:", res.stdout)
            self.assertEqual(list(out.parent.glob(".*.tmp.html")), [])

            # 2. Upstream exits 0 but fails to produce output.
            self.make_fake_upstream(home / ".agents/skills/visual-explainer", exit_code=0, write_output=False)
            res = self.run_adapter(["outputs/visuals/report.src.html"], cwd=ws, home=home)
            self.assertNotEqual(res.returncode, 0)
            self.assertEqual(out.read_bytes(), sentinel)
            self.assertNotIn("<repo:", res.stdout)

            # 3. External CDN violation.
            cdn_html = '<!doctype html><html><head><script src="https://cdn.example.com/a.js"></script></head><body></body></html>'
            self.make_fake_upstream(home / ".agents/skills/visual-explainer", body_html=cdn_html)
            res = self.run_adapter(["outputs/visuals/report.src.html"], cwd=ws, home=home)
            self.assertNotEqual(res.returncode, 0)
            self.assertEqual(out.read_bytes(), sentinel)
            self.assertNotIn("<repo:", res.stdout)
            self.assertEqual(list(out.parent.glob(".*.tmp.html")), [])

            # 4. Exceeds 512 KiB limit.
            big_html = "<!doctype html><html><head></head><body>" + ("x" * (513 * 1024)) + "</body></html>"
            self.make_fake_upstream(home / ".agents/skills/visual-explainer", body_html=big_html)
            res = self.run_adapter(["outputs/visuals/report.src.html"], cwd=ws, home=home)
            self.assertNotEqual(res.returncode, 0)
            self.assertEqual(out.read_bytes(), sentinel)
            self.assertNotIn("<repo:", res.stdout)

            # 5. --open (including --open=...) and option-smuggling via --root / -o are forbidden.
            self.make_fake_upstream(home / ".agents/skills/visual-explainer")
            escape_target = root / "smuggled-outside.html"
            for bad_args in (
                ["outputs/visuals/report.src.html", "--open"],
                ["outputs/visuals/report.src.html", "--open=1"],
                ["outputs/visuals/report.src.html", "--root", "-o", str(escape_target)],
                ["outputs/visuals/report.src.html", "--root", "--open"],
                ["outputs/visuals/report.src.html", "--root=-o"],
                ["outputs/visuals/report.src.html", "-o", "--no-check"],
                ["outputs/visuals/report.src.html", "--root", ".", "--root", "."],
                ["outputs/visuals/report.src.html", "-o", "outputs/visuals/a.html", "-o", "outputs/visuals/b.html"],
            ):
                with self.subTest(bad_args=bad_args):
                    res = self.run_adapter(bad_args, cwd=ws, home=home)
                    self.assertEqual(res.returncode, 2, res.stdout + res.stderr)
                    self.assertEqual(out.read_bytes(), sentinel)
                    self.assertFalse(escape_target.exists())

            # 6. Output ending in .src.html is rejected.
            res = self.run_adapter(["outputs/visuals/report.src.html", "-o", "outputs/visuals/bad.src.html"], cwd=ws, home=home)
            self.assertNotEqual(res.returncode, 0)
            self.assertFalse((ws / "outputs/visuals/bad.src.html").exists())

            # 7. --lint writes nothing and preserves existing output.
            res = self.run_adapter(["outputs/visuals/report.src.html", "--lint"], cwd=ws, home=home)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertEqual(out.read_bytes(), sentinel)

    def test_workspace_containment_symlink_escapes_and_special_char_encoding(self):
        with tempfile.TemporaryDirectory(prefix="cx-ve-ws-", dir="/tmp") as tmp:
            root = Path(tmp)
            home = root / "home"
            home.mkdir()
            ws_a = root / "repo-a"
            ws_b = root / "repo-b"
            self.init_git_repo(ws_a)
            self.init_git_repo(ws_b)
            self.make_fake_upstream(home / ".agents/skills/visual-explainer")

            src = ws_a / "outputs/visuals/demo.src.html"
            src.parent.mkdir(parents=True)
            src.write_text("<link data-ve-kit>", encoding="utf-8")

            # Cross-repo output must fail BEFORE writing and preserve existing files in repo-b.
            existing_b = ws_b / "outputs/existing.html"
            existing_b.parent.mkdir(parents=True)
            existing_b.write_text("KEEP_REPO_B", encoding="utf-8")
            res = self.run_adapter(["outputs/visuals/demo.src.html", "-o", str(existing_b)], cwd=ws_a, home=home)
            self.assertNotEqual(res.returncode, 0)
            self.assertEqual(existing_b.read_text(encoding="utf-8"), "KEEP_REPO_B")
            self.assertNotIn("<repo:", res.stdout)

            # Symlinked parent escaping workspace must fail before writing.
            escape_dir = ws_a / "outputs/escape"
            escape_dir.symlink_to(ws_b)
            res = self.run_adapter(["outputs/visuals/demo.src.html", "-o", "outputs/escape/nested/x.html"], cwd=ws_a, home=home)
            self.assertNotEqual(res.returncode, 0)
            self.assertFalse((ws_b / "nested").exists())

            # Dangling symlink parent pointing outside must fail before writing.
            dangling = ws_a / "outputs/dangling"
            dangling.symlink_to(root / "nonexistent-outside")
            res = self.run_adapter(["outputs/visuals/demo.src.html", "-o", "outputs/dangling/sub/x.html"], cwd=ws_a, home=home)
            self.assertNotEqual(res.returncode, 0)

            # Target file itself is a symlink -> refuse.
            link_target = ws_a / "outputs/visuals/link.html"
            link_target.symlink_to(existing_b)
            res = self.run_adapter(["outputs/visuals/demo.src.html", "-o", "outputs/visuals/link.html"], cwd=ws_a, home=home)
            self.assertNotEqual(res.returncode, 0)
            self.assertEqual(existing_b.read_text(encoding="utf-8"), "KEEP_REPO_B")

            # Valid nested workspace output with spaces & reserved/non-allowlisted ASCII chars (R06).
            special = "outputs/visuals/John's report (1) %20#a+b&c.html"
            res = self.run_adapter(["outputs/visuals/demo.src.html", "-o", special], cwd=ws_a, home=home)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertTrue((ws_a / special).is_file())
            self.assertIn(
                "`<repo:outputs/visuals/John%27s%20report%20%281%29%20%2520%23a%2Bb%26c.html>`",
                res.stdout,
            )

            # Git unavailable or unreadable inside a repo subdirectory must fail clearly instead of
            # silently falling back to cwd (R07).
            subdir = ws_a / "nested/sub"
            subdir.mkdir(parents=True)
            sub_src = subdir / "s.src.html"
            sub_src.write_text("<link data-ve-kit>", encoding="utf-8")
            # Simulate git missing from PATH inside a git repo subdirectory.
            fake_bin = root / "no-git-bin"
            fake_bin.mkdir()
            node_path = shutil.which("node")
            (fake_bin / "node").symlink_to(node_path)
            no_git = self.run_adapter(
                ["s.src.html", "-o", "s.html"],
                cwd=subdir,
                home=home,
                env_extra={"PATH": str(fake_bin)},
            )
            self.assertNotEqual(no_git.returncode, 0)
            self.assertFalse((subdir / "s.html").exists())
            self.assertNotIn("<repo:", no_git.stdout)

            # Corrupt .git pointer in a workspace subdirectory must also fail clearly.
            corrupt_repo = root / "corrupt-repo"
            (corrupt_repo / "sub").mkdir(parents=True)
            (corrupt_repo / ".git").write_text("gitdir: /nonexistent/broken/gitdir\n", encoding="utf-8")
            corrupt_src = corrupt_repo / "sub/c.src.html"
            corrupt_src.write_text("<link data-ve-kit>", encoding="utf-8")
            corrupt = self.run_adapter(["c.src.html", "-o", "c.html"], cwd=corrupt_repo / "sub", home=home)
            self.assertNotEqual(corrupt.returncode, 0)
            self.assertFalse((corrupt_repo / "sub/c.html").exists())
            self.assertNotIn("<repo:", corrupt.stdout)

    def test_external_resource_detection_precision_and_allow_cdn(self):
        violations = [
            '<script src="https://cdn.example.com/a.js"></script>',
            '<script data-note="x > y" src="//cdn.example.com/proto.js"></script>',
            '<link rel="stylesheet" href="https://cdn.example.com/a.css">',
            '<img src="https://cdn.example.com/p.png">',
            '<img alt="p99 > 100 ms" src="//cdn.example/p99.png">',
            '<img srcset="https://cdn.example.com/1.png 1x, local.png 2x">',
            '<iframe src="https://example.com/embed"></iframe>',
            '<object data="https://example.com/doc.pdf"></object>',
            '<svg><image href="https://example.com/x.png"/></svg>',
            '<style>@import "https://cdn.example.com/b.css";</style>',
            '<style>@import"https://cdn.example/page.css";</style>',
            '<style>@import/*c*/url("https://cdn.example/c.css");</style>',
            '<style>body{background:url(//cdn.example.com/bg.png)}</style>',
            '<div style="background:url(\'https://cdn.example.com/i.png\')"></div>',
            '<div style="background-image:url(&quot;https://cdn.example/a.png&quot;)"></div>',
            '<div style="background-image:image-set(&quot;https://cdn.example/set.png&quot; 1x)"></div>',
            '<img src="&#104;ttps://cdn.example/e.png">',
            '<img src="https&colon;&sol;&sol;cdn.example/named.png">',
            '<link rel="preload" as="image" imagesrcset="https://cdn.example/preload.png 1x">',
            '<svg><use href="https://cdn.example/icons.svg#a"/></svg>',
            '<script type="importmap">{"imports":{"three":"https://cdn.jsdelivr.net/npm/three"}}</script>',
            '<script type="importmap">{"imports":{"chart":"https:\\/\\/cdn.example\\/chart.js"}}</script>',
            '<script type="module">import x from "https://esm.sh/pkg";</script>',
            '<script type="module">\nimport {\n  Chart\n} from "https://cdn.example/charts.mjs";\n</script>',
            '<script type="module">\nexport {\n  Chart\n} from "https://cdn.example/reexport.mjs";\n</script>',
            '<script type="module">import"https://cdn.example/side-effect.mjs";</script>',
            '<script type="module">import(\n  `https://cdn.example/dyn.mjs`\n);</script>',
            '<script type="module">const v = "4"; const Chart = await import(`https://cdn.jsdelivr.net/npm/chart.js@${v}/+esm`);</script>',
            '<script type="module">const Chart = await import(`https://cdn.jsdelivr.net/npm/chart.js@${\n  v\n}/+esm`);</script>',
            '<script type="module">import(`https://${host}/pkg.mjs`);</script>',
            '<script type="module">import(`//${host}/pkg.mjs`);</script>',
            '<script type="module">import(`https://cdn.example.com/$pkg/index.mjs`);</script>',
            '<script type="module">import("https://cdn.example.com/" + pkg);</script>',
            '<script type="module">import { x } from "https:\\/\\/cdn.example\\/esc.mjs";</script>',
            '<base href="https://evil.example/">',
        ]
        with tempfile.TemporaryDirectory(prefix="cx-ve-cdn-", dir="/tmp") as tmp:
            root = Path(tmp)
            home = root / "home"
            ws = root / "ws"
            home.mkdir()
            ws.mkdir()
            (ws / "outputs/visuals").mkdir(parents=True)
            for idx, snippet in enumerate(violations):
                with self.subTest(violation=snippet):
                    page = ws / f"outputs/visuals/bad-{idx}.html"
                    page.write_text(f"<!doctype html><html><head></head><body>{snippet}</body></html>", encoding="utf-8")
                    res = self.run_adapter(["--standalone", f"outputs/visuals/bad-{idx}.html"], cwd=ws, home=home)
                    self.assertNotEqual(res.returncode, 0, f"Missed external resource: {snippet}")

            # --allow-cdn explicitly permits browser-only CDN pages and reports bypassed CDN check in lint too (R08).
            cdn_page = ws / "outputs/visuals/browser-only.html"
            cdn_page.write_text(
                '<!doctype html><html><head><script src="https://cdn.example.com/three.js"></script></head><body></body></html>',
                encoding="utf-8",
            )
            lint_allowed = self.run_adapter(
                ["--standalone", "--lint", "--allow-cdn", "outputs/visuals/browser-only.html"],
                cwd=ws,
                home=home,
            )
            self.assertEqual(lint_allowed.returncode, 0, lint_allowed.stdout + lint_allowed.stderr)
            self.assertIn("CDN check bypassed (--allow-cdn)", lint_allowed.stdout)
            self.assertNotIn("0 external CDNs", lint_allowed.stdout)

            allowed = self.run_adapter(["--standalone", "--allow-cdn", "outputs/visuals/browser-only.html"], cwd=ws, home=home)
            self.assertEqual(allowed.returncode, 0, allowed.stdout + allowed.stderr)
            self.assertIn("`<repo:outputs/visuals/browser-only.html>`", allowed.stdout)

            # Safe page: local importmap + separate script with https string + normal <a> + SVG xmlns + comments.
            safe_html = (
                '<!doctype html><html><head>'
                '<link rel="icon" href="data:image/svg+xml,%3Csvg%20xmlns=%27http://www.w3.org/2000/svg%27/%3E">'
                '<style>/* url(https://ignored.example/x.png) */ body { color: #eee; }</style>'
                '<script type="importmap">{"imports":{"local":"./mod.js"}}</script>'
                '<script>// import { Chart } from "https://example.com"\n'
                '// import(`https://cdn.example.com/${v}/ignored.mjs`)\n'
                'export const docs = "https://example.com/docs"\n'
                'const localChunk = () => import(`./chunks/${name}.js`);\n'
                'const dynLocal = () => import(`${prefix}/local.js`);\n'
                'const note = "copied from \'https://example.com/other\'";</script>'
                '</head><body><!-- <script src="https://ignored.example/a.js"></script> -->'
                '<a href="https://example.com">Reference</a>'
                '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10"><rect width="10" height="10"/></svg>'
                '</body></html>'
            )
            safe_page = ws / "outputs/visuals/safe.html"
            safe_page.write_text(safe_html, encoding="utf-8")
            ok = self.run_adapter(["--standalone", "outputs/visuals/safe.html"], cwd=ws, home=home)
            self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)

    def test_standalone_rejects_uncompiled_source_and_missing_upstream_fails_clearly(self):
        with tempfile.TemporaryDirectory(prefix="cx-ve-std-", dir="/tmp") as tmp:
            root = Path(tmp)
            home = root / "home"
            ws = root / "ws"
            home.mkdir()
            ws.mkdir()
            (ws / "outputs/visuals").mkdir(parents=True)

            # Missing upstream without --standalone exits 2 with install + --standalone guidance.
            src = ws / "outputs/visuals/a.src.html"
            src.write_text('<link rel="stylesheet" href="kit.css" data-ve-kit><ve-flow/>', encoding="utf-8")
            missing = self.run_adapter(["outputs/visuals/a.src.html"], cwd=ws, home=home)
            self.assertEqual(missing.returncode, 2)
            self.assertIn("npx -y skills add nicobailon/visual-explainer", missing.stderr)
            self.assertIn("--standalone", missing.stderr)

            # --standalone refuses ANY real uncompiled kit/plan <ve-*> source tag (R03) and preserves existing target.
            out = ws / "outputs/visuals/out.html"
            out.write_text("KEEP_OLD", encoding="utf-8")
            for raw in (
                '<html><head><link rel="stylesheet" href="kit.css" data-ve-kit></head><body></body></html>',
                '<html><head><link title="a > b" data-ve-kit href="kit.css"></head><body></body></html>',
                '<html><body><script src="../kit/kit.js" data-ve-kit></script></body></html>',
                '<html><body><script title="a > b" data-ve-kit src="../kit/kit.js"></script></body></html>',
                '<html><body><script data-ve-kit src="&#46;./kit/kit.js"></script></body></html>',
                '<html><body><ve-flow label="x"></ve-flow></body></html>',
                '<html><body><ve-plan></ve-plan></body></html>',
                '<html><body><ve-code src="lib.ts" lines="1-5"></ve-code></body></html>',
                '<html><body><ve-claim id="c1">Claim</ve-claim></body></html>',
                '<html><body><ve-files></ve-files></body></html>',
                '<html><body><ve-bars max="10" label="x"><ve-bar value="5">a</ve-bar></ve-bars></body></html>',
            ):
                with self.subTest(raw=raw):
                    src.write_text(raw, encoding="utf-8")
                    res = self.run_adapter(["--standalone", "outputs/visuals/a.src.html", "-o", "outputs/visuals/out.html"], cwd=ws, home=home)
                    self.assertEqual(res.returncode, 2)
                    self.assertEqual(out.read_text(encoding="utf-8"), "KEEP_OLD")

            # --standalone --lint must also reject uncompiled kit script tags (R03).
            src.write_text('<!doctype html><html><body><script src="../kit/kit.js" data-ve-kit></script></body></html>', encoding="utf-8")
            lint_kit_script = self.run_adapter(["--standalone", "--lint", "outputs/visuals/a.src.html"], cwd=ws, home=home)
            self.assertEqual(lint_kit_script.returncode, 2)

            # --standalone publishing from .src.html auto-derives .html and preserves existing .html on failure (R05).
            draft = ws / "outputs/visuals/report.src.html"
            published = ws / "outputs/visuals/report.html"
            published.write_text("KEEP_PUBLISHED", encoding="utf-8")
            draft.write_text('<!doctype html><html><body><img src="https://cdn.example/bad.png"></body></html>', encoding="utf-8")
            bad_pub = self.run_adapter(["--standalone", "outputs/visuals/report.src.html"], cwd=ws, home=home)
            self.assertNotEqual(bad_pub.returncode, 0)
            self.assertEqual(published.read_text(encoding="utf-8"), "KEEP_PUBLISHED")
            draft.write_text("<!doctype html><html><head></head><body><main><p>Good</p></main></body></html>", encoding="utf-8")
            good_pub = self.run_adapter(["--standalone", "outputs/visuals/report.src.html"], cwd=ws, home=home)
            self.assertEqual(good_pub.returncode, 0, good_pub.stdout + good_pub.stderr)
            self.assertIn("`<repo:outputs/visuals/report.html>`", good_pub.stdout)
            self.assertIn("<p>Good</p>", published.read_text(encoding="utf-8"))

            # --standalone accepts plain HTML, compiled inline <script data-ve-kit>, and code/comment examples.
            plain = ws / "outputs/visuals/plain.html"
            plain.write_text(
                '<!doctype html><html><head></head><body><main>'
                '<!-- <script src="../kit/kit.js" data-ve-kit></script> -->'
                '<code><script src="../kit/kit.js" data-ve-kit></script>&lt;ve-flow&gt;</code>'
                '</main><script data-ve-kit>/* compiled */</script></body></html>',
                encoding="utf-8",
            )
            ok = self.run_adapter(["--standalone", "outputs/visuals/plain.html"], cwd=ws, home=home)
            self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)
            self.assertIn("`<repo:outputs/visuals/plain.html>`", ok.stdout)
            self.assertIn("npx -y skills add nicobailon/visual-explainer", ok.stdout)


if __name__ == "__main__":
    unittest.main(verbosity=2)
