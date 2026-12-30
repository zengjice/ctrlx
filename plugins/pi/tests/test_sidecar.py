#!/usr/bin/env python3
"""
Standalone tests for the pi CtrlX sidecar.

Drives `bin/sidecar` as a real subprocess over its stdio JSON-RPC transport and
asserts the `translate_event` mapping (session lifecycle, working/done states),
the install/uninstall/install_status round-trip (placeholder substitution into
the pi bridge extension), project discovery from pi's session store, and the
generic-settings handlers. Zero third-party deps — just the stdlib.

Run:  python3 tests/test_sidecar.py        (from the plugin root)
"""
import json
import shutil
import os
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SIDECAR = os.path.join(ROOT, "bin", "sidecar")

# Seconds between 1970-01-01 and 2001-01-01 (AgentProject.lastUsed reference).
EPOCH_2001 = 978307200.0


# --- Sidecar RPC client -------------------------------------------------------
class Sidecar:
    def __init__(self, env=None):
        full_env = dict(os.environ)
        if env:
            full_env.update(env)
        self.proc = subprocess.Popen(
            [sys.executable, SIDECAR],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=full_env,
        )
        self._id = 0

    def _write(self, msg):
        body = json.dumps(msg).encode("utf-8")
        self.proc.stdin.write(b"Content-Length: " + str(len(body)).encode() + b"\r\n\r\n" + body)
        self.proc.stdin.flush()

    def _read_frame(self):
        header = b""
        while b"\r\n\r\n" not in header:
            ch = self.proc.stdout.read(1)
            if not ch:
                return None
            header += ch
        length = 0
        for line in header.split(b"\r\n"):
            if line.lower().startswith(b"content-length:"):
                length = int(line.split(b":", 1)[1].strip())
        body = self.proc.stdout.read(length) if length else b""
        return json.loads(body)

    def request(self, method, params=None):
        """Send a request and return the matching response (skips notifications)."""
        self._id += 1
        rid = "req-%d" % self._id
        self._write({"id": rid, "method": method, "params": params})
        while True:
            frame = self._read_frame()
            if frame is None:
                raise RuntimeError("sidecar closed stdout while awaiting %s" % method)
            if frame.get("id") == rid:
                return frame

    def request_capture(self, method, params, capture):
        """Send a request; return (response, [captured notification params])."""
        self._id += 1
        rid = "req-%d" % self._id
        self._write({"id": rid, "method": method, "params": params})
        captured = []
        while True:
            frame = self._read_frame()
            if frame is None:
                raise RuntimeError("sidecar closed stdout while awaiting %s" % method)
            if frame.get("method") == capture:
                captured.append(frame.get("params"))
            if frame.get("id") == rid:
                return frame, captured

    def translate(self, payload, context):
        resp = self.request("translate_event", {
            "pluginID": "pi",
            "context": context,
            "payload": payload,
        })
        return resp.get("result")

    def close(self):
        try:
            self.request("shutdown")
        except Exception:
            pass
        try:
            self.proc.stdin.close()
        except Exception:
            pass
        self.proc.wait(timeout=5)
        for stream in (self.proc.stdout, self.proc.stderr):
            try:
                stream.close()
            except Exception:
                pass


PANE = "%7"
SESSION = "019f3643-2895-7f0e-8298-b5843d4841e3"
CTX = {"TMUX_PANE": PANE, "PI_PROJECT_DIR": "/Users/test/AcmeApp"}


class TranslateEventTests(unittest.TestCase):
    def setUp(self):
        self.sc = Sidecar()
        self.assertEqual(self.sc.request("initialize", {"appVersion": "9.9"}).get("result"), {})

    def tearDown(self):
        self.sc.close()

    def evt(self, etype, extra=None, ctx=None):
        payload = {"type": etype, "sessionId": SESSION}
        if extra:
            payload.update(extra)
        return self.sc.translate(payload, ctx if ctx is not None else CTX)

    def test_native_submission_and_settled_result_keep_full_text_and_identity(self):
        context = {**CTX, "CTRLX_INGRESS_ACK": "1", "CTRLX_WORKFLOW_VERSION": "1"}
        native = {"nativeTurnID": "user1", "transcriptPath": "/tmp/pi-session.jsonl"}
        event = self.evt("submitted", {**native, "input": "Exact task"}, context)
        self.assertEqual(event["workflowBridgeVersion"], 1)
        self.assertEqual(event["workflow"], {"kind": "submitted", **native, "text": "Exact task"})
        answer = "Full answer " * 100
        event = self.evt("agent_end", {**native, "answer": answer, "summary": "Short preview", "stopReason": "stop"}, context)
        self.assertEqual(event["workflow"]["text"], answer)
        self.assertEqual(event["workflow"]["kind"], "stopCandidate")
        self.assertFalse(event["workflow"]["hasPendingWork"])

    def test_failure_is_not_a_success_and_legacy_frames_have_no_workflow(self):
        native = {"nativeTurnID": "user1", "transcriptPath": "/tmp/pi-session.jsonl", "answer": "Interrupted", "stopReason": "aborted"}
        self.assertNotIn("workflow", self.evt("agent_end", native))
        event = self.evt("agent_end", native, {**CTX, "CTRLX_INGRESS_ACK": "1", "CTRLX_WORKFLOW_VERSION": "1"})
        self.assertEqual(event["workflow"]["kind"], "failed")
        self.assertEqual(event["workflow"]["text"], "Interrupted")

    @unittest.skipUnless(shutil.which("node"), "Node with TypeScript support is required")
    def test_real_bridge_resume_and_reload_keep_process_order(self):
        support = subprocess.run([shutil.which("node"), "--experimental-strip-types", "-e", ""],
                                 capture_output=True, timeout=5)
        if support.returncode:
            self.skipTest("Node does not support native TypeScript stripping")
        with tempfile.TemporaryDirectory(prefix="cx-bridge-", dir="/tmp") as root:
            env = {**os.environ, "CTRLX_INGRESS_SOCK": os.path.join(root, "ingress.sock"),
                   "TMUX_PANE": PANE, "CTRLX_PLUGIN_ID": "pi", "CTRLX_OTLP_ENDPOINT": ""}
            script = os.path.join(ROOT, "..", "tests", "resident-bridge.mjs")
            # Supply the native version export alongside the mocked extension API.
            module = os.path.join(root, "node_modules", "@earendil-works", "pi-coding-agent")
            os.makedirs(module)
            with open(os.path.join(module, "package.json"), "w") as f:
                json.dump({"type": "module", "exports": "./index.js"}, f)
            with open(os.path.join(module, "index.js"), "w") as f:
                f.write('export const VERSION = "0.80.3";')
            bridge = shutil.copyfile(os.path.join(ROOT, "pi-bridge", "ctrlx.ts"), os.path.join(root, "ctrlx.ts"))
            output = subprocess.run([shutil.which("node"), "--experimental-strip-types", script, bridge], env=env,
                                    check=True, capture_output=True, text=True, timeout=15)
            trace = json.loads(output.stdout)
            self.assertEqual(trace["nativeCalls"], ["session_start", "session_start", "session_start",
                                                   "agent_start", "agent_end", "session_shutdown"])
            frames = trace["frames"]
            self.assertTrue(all(f["plugin_id"] == "pi" for f in frames))
            self.assertEqual([f["payload"]["sourceSequence"] for f in frames], list(range(1, 7)))
            self.assertEqual([f["payload"]["sessionId"] for f in frames], ["A", "B", "A", "A", "A", "A"])
            events = [self.sc.translate(f["payload"], f["context"]) for f in frames]
            self.assertEqual([e["sourceSequence"] for e in events], list(range(1, 7)))
            self.assertEqual([e["conversationStarted"] for e in events], [True, True, True, False, False, False])
            self.assertEqual(events[4]["state"], {"doneWorking": {"summary": "Done"}})
            self.assertIsNotNone(events[4]["notification"])

    def test_session_start_is_idle(self):
        r = self.evt("session_start", {"reason": "startup"})
        self.assertEqual(r["state"], {"idle": {}})
        self.assertEqual(r["sessionID"], SESSION)
        self.assertEqual(r["tmuxPane"], PANE)
        self.assertEqual(r["projectPath"], "/Users/test/AcmeApp")
        self.assertIsNone(r["notification"])
        # appActions is non-optional in the host's PluginEvent — omitting it makes
        # the host drop the whole event. Must always be present.
        self.assertEqual(r["appActions"], [])

    def test_session_start_on_resume_is_idle(self):
        r = self.evt("session_start", {"reason": "resume"})
        self.assertEqual(r["state"], {"idle": {}})

    def test_resident_bridge_sequence_and_native_resume(self):
        for sequence, session in enumerate(("A", "B", "A"), start=1):
            r = self.evt("session_start", {"sessionId": session, "sourceSequence": sequence})
            self.assertTrue(r["conversationStarted"])
            self.assertEqual(r["sessionID"], session)
            self.assertEqual(r["sourceSequence"], sequence)
        r = self.evt("agent_start", {"sessionId": "A", "sourceSequence": 4})
        self.assertFalse(r["conversationStarted"])
        self.assertEqual(r["sourceSequence"], 4)
        for invalid in (None, True, -1, 0, "5", 1.5, 9007199254740992):
            self.assertIsNone(self.evt("session_start", {"sourceSequence": invalid})["sourceSequence"])

    def test_agent_start_is_working(self):
        r = self.evt("agent_start")
        self.assertEqual(r["state"], {"working": {}})
        self.assertEqual(r["appActions"], [])

    def test_agent_end_is_done_with_summary_and_notification(self):
        r = self.evt("agent_end", {"summary": "Fixed the bug.", "stopReason": "stop"})
        self.assertEqual(r["state"], {"doneWorking": {"summary": "Fixed the bug."}})
        self.assertEqual(r["notification"]["title"], "pi")
        self.assertEqual(r["notification"]["kind"], "replyEnded")
        self.assertEqual(r["notification"]["body"], "Fixed the bug.")

    def test_agent_end_without_summary(self):
        r = self.evt("agent_end", {"stopReason": "stop"})
        self.assertEqual(r["state"], {"doneWorking": {"summary": None}})
        self.assertIn("AcmeApp", r["notification"]["body"])

    def test_agent_end_without_project_path(self):
        r = self.evt("agent_end", {"stopReason": "stop"}, ctx={"TMUX_PANE": PANE})
        self.assertEqual(r["notification"]["body"], "Finished working")

    def test_agent_end_error_uses_error_message(self):
        r = self.evt("agent_end", {"stopReason": "error", "errorMessage": "rate limited"})
        self.assertEqual(r["state"], {"doneWorking": {"summary": "rate limited"}})
        self.assertEqual(r["notification"]["body"], "rate limited")
        self.assertEqual(r["notification"]["kind"], "failed")

    def test_agent_end_error_without_message_falls_back(self):
        r = self.evt("agent_end", {"stopReason": "error"})
        self.assertEqual(r["state"], {"doneWorking": {"summary": "pi hit an error"}})

    def test_agent_end_aborted_is_interrupted(self):
        r = self.evt("agent_end", {"stopReason": "aborted"})
        self.assertEqual(r["state"], {"doneWorking": {"summary": "Interrupted"}})
        self.assertEqual(r["notification"]["body"], "Interrupted")
        self.assertEqual(r["notification"]["kind"], "interrupted")

    def test_shutdown_quit_ends_session_keyed_by_pane(self):
        r = self.evt("session_shutdown", {"reason": "quit"})
        self.assertIsNone(r["state"])
        # sessionEnded is keyed by the PANE id (the host ends sessions by pane).
        self.assertEqual(r["appActions"], [
            {"sessionEnded": {"sessionID": PANE, "closePaneEligible": False}},
        ])

    def test_shutdown_for_session_replacement_is_ignored(self):
        # /new, /resume, /fork, /reload replace the session; a session_start
        # follows immediately. Ending here would flicker the sidebar row.
        for reason in ("new", "resume", "fork", "reload"):
            self.assertIsNone(self.evt("session_shutdown", {"reason": reason}))

    def test_shutdown_unknown_reason_still_ends_session(self):
        # Anything outside the finite replacement set is terminal — a signal path
        # a future pi might rename (SIGHUP → "hangup", say), or a missing reason,
        # still clears the sidebar row instead of stranding it.
        for reason in ("hangup", "terminated", None):
            r = self.evt("session_shutdown", {"reason": reason} if reason else {})
            self.assertIsNone(r["state"])
            self.assertEqual(r["appActions"], [
                {"sessionEnded": {"sessionID": PANE, "closePaneEligible": False}},
            ])

    def test_shutdown_quit_without_pane_is_ignored(self):
        r = self.evt("session_shutdown", {"reason": "quit"}, ctx={})
        self.assertIsNone(r)

    def test_close_pane_setting_honored_on_quit(self):
        self.sc.request("apply_settings", {"settings": {"close_pane_on_session_end": True}})
        r = self.evt("session_shutdown", {"reason": "quit"})
        self.assertTrue(r["appActions"][0]["sessionEnded"]["closePaneEligible"])

    def test_unknown_event_is_ignored(self):
        self.assertIsNone(self.evt("message_end"))
        self.assertIsNone(self.evt("something_else"))

    def test_missing_session_id_falls_back_to_pane(self):
        r = self.sc.translate({"type": "agent_start"}, CTX)
        self.assertEqual(r["sessionID"], PANE)

    def test_unknown_method_fails_cleanly(self):
        resp = self.sc.request("bogus_method")
        self.assertEqual(resp["error"]["code"], "method_not_found")


class LaunchAndSettingsTests(unittest.TestCase):
    def setUp(self):
        self.sc = Sidecar()
        self.sc.request("initialize", {})

    def tearDown(self):
        self.sc.close()

    def test_default_launch_command(self):
        r = self.sc.request("command_for_launch", {"projectPath": "/tmp"})
        self.assertEqual(r["result"], {"command": "pi", "args": [], "env": {}})

    def test_command_path_override(self):
        self.sc.request("apply_settings", {"settings": {"command_path": "/opt/pi/bin/pi"}})
        r = self.sc.request("command_for_launch", {"projectPath": "/tmp"})
        self.assertEqual(r["result"]["command"], "/opt/pi/bin/pi")

    def test_auto_run_off_suppresses_launch(self):
        self.sc.request("apply_settings", {"settings": {"auto_run": False}})
        r = self.sc.request("command_for_launch", {"projectPath": "/tmp"})
        self.assertIsNone(r["result"])

    def test_deliver_response_is_acknowledged(self):
        r = self.sc.request("deliver_response", {
            "sessionID": "s1", "requestID": "r1", "response": {"prompt": {"text": "hi"}},
        })
        self.assertEqual(r["result"], {})


class InstallTests(unittest.TestCase):
    """install/uninstall/install_status against a scratch HOME."""

    def setUp(self):
        self.home = tempfile.mkdtemp(prefix="pi-sidecar-test-")
        self.sc = Sidecar(env={
            "HOME": self.home,
            "CTRLX_INGRESS_SOCK": "/tmp/test-ingress.sock",
            "CTRLX_PLUGIN_ID": "pi",
            "CTRLX_PLUGIN_ROOT": ROOT,
        })
        self.sc.request("initialize", {"otlpReceiverEndpoint": "http://127.0.0.1:9999"})

    def tearDown(self):
        self.sc.close()
        import shutil
        shutil.rmtree(self.home, ignore_errors=True)

    def bridge_path(self):
        return os.path.join(self.home, ".pi", "agent", "extensions", "ctrlx.ts")

    def test_install_bakes_tokens_and_status_roundtrip(self):
        r = self.sc.request("install_status", {"configRoot": None})
        self.assertEqual(r["result"], {"notInstalled": {}})

        r = self.sc.request("install", {"configRoot": None})
        self.assertIn("installed", r["result"])

        with open(self.bridge_path(), "r", encoding="utf-8") as f:
            content = f.read()
        self.assertIn('"/tmp/test-ingress.sock"', content)
        self.assertIn('"http://127.0.0.1:9999"', content)
        self.assertNotIn("__CTRLX_INGRESS_SOCK__", content)
        self.assertNotIn("__CTRLX_PLUGIN_ID__", content)
        self.assertNotIn("__CTRLX_OTLP_ENDPOINT__", content)
        self.assertIn("CtrlXPiBridge", content)

        r = self.sc.request("install_status", {"configRoot": None})
        self.assertEqual(r["result"], {"installed": {"version": "0.2.1"}})

        r = self.sc.request("uninstall", {"configRoot": None})
        self.assertEqual(r["result"], {})
        self.assertFalse(os.path.exists(self.bridge_path()))
        r = self.sc.request("install_status", {"configRoot": None})
        self.assertEqual(r["result"], {"notInstalled": {}})

    def test_per_project_install_targets_local_pi_dir(self):
        project = os.path.join(self.home, "proj")
        os.makedirs(project)
        r = self.sc.request("install", {"configRoot": project})
        self.assertIn("installed", r["result"])
        local = os.path.join(project, ".pi", "extensions", "ctrlx.ts")
        self.assertTrue(os.path.exists(local))
        r = self.sc.request("install_status", {"configRoot": project})
        self.assertEqual(r["result"], {"installed": {"version": "0.2.1"}})
        # The global row is unaffected.
        r = self.sc.request("install_status", {"configRoot": None})
        self.assertEqual(r["result"], {"notInstalled": {}})

    def test_uninstall_missing_bridge_is_fine(self):
        r = self.sc.request("uninstall", {"configRoot": None})
        self.assertEqual(r["result"], {})

    def test_skill_installation_and_cleanup_keep_unrelated_files(self):
        marketplace = os.path.join(self.home, "marketplace")
        source = os.path.join(marketplace, "ctrlx", "skills")
        os.makedirs(source)
        self.sc.request("initialize", {"marketplaceSource": marketplace})
        target = os.path.join(self.home, ".pi", "agent", "skills", "ctrlx")
        self.assertIn("installed", self.sc.request("install", {})["result"])
        self.assertTrue(os.path.islink(target))
        self.assertEqual(os.path.realpath(target), os.path.realpath(source))
        # An extension removed independently must not strand our owned link.
        os.remove(self.bridge_path())
        self.assertEqual(self.sc.request("uninstall", {})["result"], {})
        self.assertFalse(os.path.lexists(target))
        os.makedirs(target)
        sentinel = os.path.join(target, "user-skill.txt")
        with open(sentinel, "w") as f:
            f.write("keep")
        self.assertEqual(self.sc.request("install", {})["error"]["code"], "install_error")
        self.assertFalse(os.path.exists(self.bridge_path()))
        self.sc.request("uninstall", {})
        self.assertTrue(os.path.isfile(sentinel))

    def test_skills_fallback_switching_repeat_install_and_user_symlink_protection(self):
        sock_dir = os.path.join(self.home, "state")
        os.makedirs(sock_dir)
        sock = os.path.join(sock_dir, "ingress.sock")
        pointer = os.path.join(sock_dir, "session-skills-root")
        session_skills = os.path.join(self.home, "session-skills")
        os.makedirs(session_skills)
        marketplace = os.path.join(self.home, "marketplace")
        mp_skills = os.path.join(marketplace, "ctrlx", "skills")
        os.makedirs(mp_skills)
        target = os.path.join(self.home, ".pi", "agent", "skills", "ctrlx")

        sc = Sidecar(env={
            "HOME": self.home,
            "CTRLX_INGRESS_SOCK": sock,
            "CTRLX_PLUGIN_ID": "pi",
            "CTRLX_PLUGIN_ROOT": ROOT,
        })
        try:
            # 1. Install via session-skills-root when marketplace has no ctrlx/skills.
            with open(pointer, "w", encoding="utf-8") as f:
                f.write(session_skills + "\n")
            sc.request("initialize", {"marketplaceSource": ROOT})
            self.assertIn("installed", sc.request("install", {})["result"])
            self.assertTrue(os.path.islink(target))
            self.assertEqual(os.path.realpath(target), os.path.realpath(session_skills))

            # 2. Repeat install with the same source is idempotent.
            self.assertIn("installed", sc.request("install", {})["result"])
            self.assertEqual(os.path.realpath(target), os.path.realpath(session_skills))

            # 3. Switch managed symlink from session-skills-root -> marketplace/ctrlx/skills.
            sc.request("initialize", {"marketplaceSource": marketplace})
            self.assertIn("installed", sc.request("install", {})["result"])
            self.assertEqual(os.path.realpath(target), os.path.realpath(mp_skills))

            # 4. Delete old marketplace dir (making symlink dangling), then switch back to session-skills-root.
            import shutil
            shutil.rmtree(marketplace)
            sc.request("initialize", {"marketplaceSource": ROOT})
            self.assertIn("installed", sc.request("install", {})["result"])
            self.assertEqual(os.path.realpath(target), os.path.realpath(session_skills))

            # 5. Uninstall removes managed link cleanly.
            self.assertEqual(sc.request("uninstall", {})["result"], {})
            self.assertFalse(os.path.lexists(target))

            # 6. Legacy Host (missing/invalid session-skills-root, no marketplace skills) still installs bridge.
            for bad in (None, "", "relative/skills", os.path.join(self.home, "missing")):
                if bad is None:
                    if os.path.exists(pointer):
                        os.remove(pointer)
                else:
                    with open(pointer, "w", encoding="utf-8") as f:
                        f.write(bad)
                self.assertIn("installed", sc.request("install", {})["result"])
                self.assertEqual(sc.request("install_status", {})["result"], {"installed": {"version": "0.2.1"}})
                self.assertFalse(os.path.lexists(target))

            # 7. Unrelated user symlink at skills/ctrlx is protected on install and uninstall.
            sc.request("uninstall", {})
            user_dir = os.path.join(self.home, "my-own-skills")
            os.makedirs(user_dir)
            os.makedirs(os.path.dirname(target), exist_ok=True)
            os.symlink(user_dir, target, target_is_directory=True)
            with open(pointer, "w", encoding="utf-8") as f:
                f.write(session_skills)
            self.assertEqual(sc.request("install", {})["error"]["code"], "install_error")
            self.assertFalse(os.path.exists(self.bridge_path()))
            self.assertEqual(os.path.realpath(target), os.path.realpath(user_dir))
            sc.request("uninstall", {})
            self.assertTrue(os.path.islink(target))
            self.assertEqual(os.path.realpath(target), os.path.realpath(user_dir))
        finally:
            sc.close()

    def test_failed_source_switch_preserves_prior_record_cleans_temp_and_recovers(self):
        import importlib.machinery
        import importlib.util
        from unittest.mock import patch

        loader = importlib.machinery.SourceFileLoader("pi_sidecar_r04", SIDECAR)
        spec = importlib.util.spec_from_loader(loader.name, loader)
        mod = importlib.util.module_from_spec(spec)
        loader.exec_module(mod)

        sock_dir = os.path.join(self.home, "r04-state")
        os.makedirs(sock_dir)
        sock = os.path.join(sock_dir, "ingress.sock")
        pointer = os.path.join(sock_dir, "session-skills-root")
        source_a = os.path.join(self.home, "source-a")
        source_b = os.path.join(self.home, "source-b")
        os.makedirs(source_a)
        os.makedirs(source_b)
        target = os.path.join(self.home, ".pi", "agent", "skills", "ctrlx")
        bridge = self.bridge_path()

        responses = []
        mod.respond = lambda req_id, result: responses.append({"id": req_id, "result": result})
        mod.fail = lambda req_id, code, message: responses.append({"id": req_id, "error": {"code": code, "message": message}})
        mod.MARKETPLACE_SOURCE = ROOT
        mod.OTLP_ENDPOINT = ""

        env = {
            "HOME": self.home,
            "CTRLX_INGRESS_SOCK": sock,
            "CTRLX_PLUGIN_ID": "pi",
            "CTRLX_PLUGIN_ROOT": ROOT,
        }
        with patch.dict(os.environ, env, clear=False):
            # 1. Install source A cleanly.
            with open(pointer, "w", encoding="utf-8") as f:
                f.write(source_a)
            mod.handle_install(1, {})
            self.assertIn("result", responses[-1])
            self.assertEqual(os.path.realpath(target), os.path.realpath(source_a))

            # 2. Switch A -> B, injecting PermissionError on symlink os.replace (R04).
            with open(pointer, "w", encoding="utf-8") as f:
                f.write(source_b)
            real_replace = os.replace

            def fail_link_replace(src, dst):
                if dst == target:
                    raise PermissionError("simulated link replace denial")
                return real_replace(src, dst)

            with patch.object(os, "replace", side_effect=fail_link_replace):
                mod.handle_install(2, {})
            self.assertEqual(responses[-1]["error"]["code"], "install_error")
            # Prior source A record in bridge and link to A are preserved; no temp leftovers.
            self.assertEqual(mod._recorded_skills_dir(bridge), source_a)
            self.assertEqual(os.path.realpath(target), os.path.realpath(source_a))
            self.assertEqual([n for n in os.listdir(os.path.dirname(target)) if ".tmp" in n], [])
            self.assertFalse(os.path.exists(bridge + ".tmp"))

            # 3. Retry switching A -> B after permission is restored succeeds cleanly.
            mod.handle_install(3, {})
            self.assertIn("result", responses[-1])
            self.assertEqual(os.path.realpath(target), os.path.realpath(source_b))
            self.assertEqual(mod._recorded_skills_dir(bridge), source_b)

            # 4. Also verify uninstall recovers cleanly right after a failed switch (B -> A denied).
            with open(pointer, "w", encoding="utf-8") as f:
                f.write(source_a)
            with patch.object(os, "replace", side_effect=fail_link_replace):
                mod.handle_install(4, {})
            self.assertEqual(responses[-1]["error"]["code"], "install_error")
            self.assertEqual(mod._recorded_skills_dir(bridge), source_b)
            mod.handle_uninstall(5, {})
            self.assertEqual(responses[-1]["result"], {})
            self.assertFalse(os.path.lexists(target))
            self.assertFalse(os.path.exists(bridge))

    def test_bridge_publish_and_uninstall_link_failures_preserve_ownership(self):
        import importlib.machinery
        import importlib.util
        from unittest.mock import patch

        loader = importlib.machinery.SourceFileLoader("pi_sidecar_r04_r2", SIDECAR)
        spec = importlib.util.spec_from_loader(loader.name, loader)
        mod = importlib.util.module_from_spec(spec)
        loader.exec_module(mod)

        sock_dir = os.path.join(self.home, "r04-r2-state")
        os.makedirs(sock_dir)
        sock = os.path.join(sock_dir, "ingress.sock")
        pointer = os.path.join(sock_dir, "session-skills-root")
        source_a = os.path.join(self.home, "r2-source-a")
        source_b = os.path.join(self.home, "r2-source-b")
        os.makedirs(source_a)
        os.makedirs(source_b)
        target = os.path.join(self.home, ".pi", "agent", "skills", "ctrlx")
        bridge = self.bridge_path()

        responses = []
        mod.respond = lambda req_id, result: responses.append({"id": req_id, "result": result})
        mod.fail = lambda req_id, code, message: responses.append({"id": req_id, "error": {"code": code, "message": message}})
        mod.MARKETPLACE_SOURCE = ROOT
        mod.OTLP_ENDPOINT = ""

        env = {
            "HOME": self.home,
            "CTRLX_INGRESS_SOCK": sock,
            "CTRLX_PLUGIN_ID": "pi",
            "CTRLX_PLUGIN_ROOT": ROOT,
        }
        real_replace = os.replace
        real_remove = os.remove

        def fail_bridge_replace(src, dst):
            if dst == bridge:
                raise PermissionError("simulated bridge replace denial")
            return real_replace(src, dst)

        def fail_link_remove(path):
            if path == target:
                raise PermissionError("simulated link remove denial")
            return real_remove(path)

        with patch.dict(os.environ, env, clear=False):
            # 1. Fresh install: bridge replace fails after symlink creation -> rollback removes stranded link.
            with open(pointer, "w", encoding="utf-8") as f:
                f.write(source_a)
            with patch.object(os, "replace", side_effect=fail_bridge_replace):
                mod.handle_install(1, {})
            self.assertEqual(responses[-1]["error"]["code"], "install_error")
            self.assertFalse(os.path.lexists(target))
            self.assertFalse(os.path.exists(bridge))
            self.assertFalse(os.path.exists(bridge + ".tmp"))
            mod.handle_install_status(2, {})
            self.assertEqual(responses[-1]["result"], {"notInstalled": {}})

            # Install A cleanly now.
            mod.handle_install(3, {})
            self.assertIn("result", responses[-1])
            self.assertEqual(os.path.realpath(target), os.path.realpath(source_a))
            self.assertEqual(mod._recorded_skills_dir(bridge), source_a)

            # 2. Switch A -> B: symlink switches to B, then bridge replace fails -> rollback restores link to A.
            with open(pointer, "w", encoding="utf-8") as f:
                f.write(source_b)
            with patch.object(os, "replace", side_effect=fail_bridge_replace):
                mod.handle_install(4, {})
            self.assertEqual(responses[-1]["error"]["code"], "install_error")
            self.assertEqual(os.path.realpath(target), os.path.realpath(source_a))
            self.assertEqual(mod._recorded_skills_dir(bridge), source_a)
            self.assertEqual([n for n in os.listdir(os.path.dirname(target)) if ".tmp" in n], [])
            self.assertFalse(os.path.exists(bridge + ".tmp"))

            # Switching back to A works (not misclassified as a user symlink).
            with open(pointer, "w", encoding="utf-8") as f:
                f.write(source_a)
            mod.handle_install(5, {})
            self.assertIn("result", responses[-1])
            self.assertEqual(os.path.realpath(target), os.path.realpath(source_a))

            # 3. Switch A -> no-source: symlink removed, then bridge replace fails -> rollback restores link to A.
            os.remove(pointer)
            with patch.object(os, "replace", side_effect=fail_bridge_replace):
                mod.handle_install(6, {})
            self.assertEqual(responses[-1]["error"]["code"], "install_error")
            self.assertEqual(os.path.realpath(target), os.path.realpath(source_a))
            self.assertEqual(mod._recorded_skills_dir(bridge), source_a)

            # 4. Uninstall after pointer moved A -> B with link-remove PermissionError preserves bridge record.
            with open(pointer, "w", encoding="utf-8") as f:
                f.write(source_b)
            with patch.object(os, "remove", side_effect=fail_link_remove):
                mod.handle_uninstall(7, {})
            self.assertEqual(responses[-1]["error"]["code"], "uninstall_error")
            self.assertTrue(os.path.exists(bridge))
            self.assertEqual(mod._recorded_skills_dir(bridge), source_a)
            self.assertEqual(os.path.realpath(target), os.path.realpath(source_a))

            # Once permission recovers, retry uninstall removes BOTH target and bridge, and install B succeeds.
            mod.handle_uninstall(8, {})
            self.assertEqual(responses[-1]["result"], {})
            self.assertFalse(os.path.lexists(target))
            self.assertFalse(os.path.exists(bridge))

            mod.handle_install(9, {})
            self.assertIn("result", responses[-1])
            self.assertEqual(os.path.realpath(target), os.path.realpath(source_b))
            self.assertEqual(mod._recorded_skills_dir(bridge), source_b)

    def test_post_commit_reply_failure_and_ownership_permission_errors(self):
        import builtins
        import importlib.machinery
        import importlib.util
        from unittest.mock import patch

        loader = importlib.machinery.SourceFileLoader("pi_sidecar_r04_r3", SIDECAR)
        spec = importlib.util.spec_from_loader(loader.name, loader)
        mod = importlib.util.module_from_spec(spec)
        loader.exec_module(mod)

        sock_dir = os.path.join(self.home, "r04-r3-state")
        os.makedirs(sock_dir)
        sock = os.path.join(sock_dir, "ingress.sock")
        pointer = os.path.join(sock_dir, "session-skills-root")
        source_a = os.path.join(self.home, "r3-source-a")
        source_b = os.path.join(self.home, "r3-source-b")
        os.makedirs(source_a)
        os.makedirs(source_b)
        target = os.path.join(self.home, ".pi", "agent", "skills", "ctrlx")
        bridge = self.bridge_path()

        responses = []
        ok_respond = lambda req_id, result: responses.append({"id": req_id, "result": result})
        mod.respond = ok_respond
        mod.fail = lambda req_id, code, message: responses.append({"id": req_id, "error": {"code": code, "message": message}})
        mod.MARKETPLACE_SOURCE = ROOT
        mod.OTLP_ENDPOINT = ""

        env = {
            "HOME": self.home,
            "CTRLX_INGRESS_SOCK": sock,
            "CTRLX_PLUGIN_ID": "pi",
            "CTRLX_PLUGIN_ROOT": ROOT,
        }
        real_lstat = os.lstat
        real_readlink = os.readlink
        real_open = builtins.open

        def fail_target_lstat(path, *args, **kwargs):
            if path == target:
                raise PermissionError("simulated lstat denial")
            return real_lstat(path, *args, **kwargs)

        def fail_target_readlink(path, *args, **kwargs):
            if path == target:
                raise PermissionError("simulated readlink denial")
            return real_readlink(path, *args, **kwargs)

        def fail_bridge_read(path, *args, **kwargs):
            mode = args[0] if args else kwargs.get("mode", "r")
            if path == bridge and "r" in mode:
                raise PermissionError("simulated bridge read denial")
            return real_open(path, *args, **kwargs)

        with patch.dict(os.environ, env, clear=False):
            # 1. Post-commit RPC reply BrokenPipeError must NOT roll back a committed A -> B switch.
            with open(pointer, "w", encoding="utf-8") as f:
                f.write(source_a)
            mod.handle_install(1, {})
            self.assertIn("result", responses[-1])

            with open(pointer, "w", encoding="utf-8") as f:
                f.write(source_b)
            mod.respond = lambda req_id, result: (_ for _ in ()).throw(BrokenPipeError("broken rpc pipe"))
            with self.assertRaises(BrokenPipeError):
                mod.handle_install(2, {})
            mod.respond = ok_respond
            self.assertEqual(os.path.realpath(target), os.path.realpath(source_b))
            self.assertEqual(mod._recorded_skills_dir(bridge), source_b)
            mod.handle_install_status(3, {})
            self.assertEqual(responses[-1]["result"], {"installed": {"version": "0.2.1"}})
            mod.handle_uninstall(4, {})
            self.assertEqual(responses[-1]["result"], {})
            self.assertFalse(os.path.lexists(target))
            self.assertFalse(os.path.exists(bridge))

            # 2. Reinstall A, move pointer to B, then inject ownership-check PermissionErrors on uninstall.
            with open(pointer, "w", encoding="utf-8") as f:
                f.write(source_a)
            mod.handle_install(5, {})
            self.assertIn("result", responses[-1])
            with open(pointer, "w", encoding="utf-8") as f:
                f.write(source_b)

            with patch.object(os, "lstat", side_effect=fail_target_lstat):
                mod.handle_uninstall(6, {})
            self.assertEqual(responses[-1]["error"]["code"], "uninstall_error")
            self.assertTrue(os.path.exists(bridge))
            self.assertEqual(mod._recorded_skills_dir(bridge), source_a)
            self.assertEqual(os.path.realpath(target), os.path.realpath(source_a))

            with patch.object(os, "readlink", side_effect=fail_target_readlink):
                mod.handle_uninstall(7, {})
            self.assertEqual(responses[-1]["error"]["code"], "uninstall_error")
            self.assertTrue(os.path.exists(bridge))
            self.assertEqual(mod._recorded_skills_dir(bridge), source_a)

            with patch.object(builtins, "open", side_effect=fail_bridge_read):
                mod.handle_uninstall(8, {})
            self.assertEqual(responses[-1]["error"]["code"], "uninstall_error")
            self.assertTrue(os.path.exists(bridge))
            self.assertEqual(mod._recorded_skills_dir(bridge), source_a)
            self.assertEqual(os.path.realpath(target), os.path.realpath(source_a))

            # 3. Sibling: install with no source (legacy Host) must also fail rather than overwrite bridge
            # and orphan skills/ctrlx when lstat or bridge read hits PermissionError.
            os.remove(pointer)
            with patch.object(os, "lstat", side_effect=fail_target_lstat):
                mod.handle_install(9, {})
            self.assertEqual(responses[-1]["error"]["code"], "install_error")
            self.assertEqual(mod._recorded_skills_dir(bridge), source_a)
            self.assertEqual(os.path.realpath(target), os.path.realpath(source_a))

            with patch.object(builtins, "open", side_effect=fail_bridge_read):
                mod.handle_install(10, {})
            self.assertEqual(responses[-1]["error"]["code"], "install_error")
            self.assertEqual(mod._recorded_skills_dir(bridge), source_a)
            self.assertEqual(os.path.realpath(target), os.path.realpath(source_a))

            # 4. Once permissions recover, uninstall removes BOTH target and bridge and install B succeeds.
            with open(pointer, "w", encoding="utf-8") as f:
                f.write(source_b)
            mod.handle_uninstall(11, {})
            self.assertEqual(responses[-1]["result"], {})
            self.assertFalse(os.path.lexists(target))
            self.assertFalse(os.path.exists(bridge))

            mod.handle_install(12, {})
            self.assertIn("result", responses[-1])
            self.assertEqual(os.path.realpath(target), os.path.realpath(source_b))
            self.assertEqual(mod._recorded_skills_dir(bridge), source_b)

    def test_bundled_mirror_matches_manifest_bridge_and_sidecar_versions(self):
        repo_root = os.path.dirname(os.path.dirname(ROOT))
        bundled = os.path.join(repo_root, "CtrlxPackage", "Sources", "CtrlxServerFeature", "PluginBundles", "plugins", "pi")
        with open(os.path.join(ROOT, "plugin.json"), encoding="utf-8") as manifest:
            expected = json.load(manifest)["version"]
        self.assertEqual(expected, "0.2.1")
        for rel in ("plugin.json", os.path.join("bin", "sidecar"), os.path.join("pi-bridge", "ctrlx.ts")):
            with open(os.path.join(ROOT, rel), "rb") as a, open(os.path.join(bundled, rel), "rb") as b:
                self.assertEqual(a.read(), b.read(), rel)

    def test_old_bridge_version_is_not_reported_as_updated(self):
        os.makedirs(os.path.dirname(self.bridge_path()), exist_ok=True)
        with open(self.bridge_path(), "w") as f:
            f.write("// CtrlXPiBridge\n")
        self.assertEqual(self.sc.request("install_status", {})["result"], {"installed": {"version": "0.1.1"}})

    def test_install_json_escapes_special_chars_in_socket_path(self):
        # A socket path holding a quote/backslash must be JSON-escaped into the
        # TS string literal, not spliced raw (which would break out of the string
        # and make pi fail to load the extension).
        home = tempfile.mkdtemp(prefix="pi-sidecar-test-")
        nasty = '/tmp/a"b\\c'
        sc = Sidecar(env={
            "HOME": home,
            "CTRLX_INGRESS_SOCK": nasty,
            "CTRLX_PLUGIN_ID": "pi",
            "CTRLX_PLUGIN_ROOT": ROOT,
        })
        try:
            sc.request("initialize", {})
            self.assertIn("installed", sc.request("install", {"configRoot": None})["result"])
            bridge = os.path.join(home, ".pi", "agent", "extensions", "ctrlx.ts")
            with open(bridge, "r", encoding="utf-8") as f:
                content = f.read()
            # The RAW_SOCK assignment is a single balanced, escaped string literal.
            self.assertIn("const RAW_SOCK = %s" % json.dumps(nasty), content)
        finally:
            sc.close()
            import shutil
            shutil.rmtree(home, ignore_errors=True)


class ProjectScanTests(unittest.TestCase):
    """refresh_projects reads session headers from pi's session store."""

    def setUp(self):
        self.home = tempfile.mkdtemp(prefix="pi-sidecar-test-")
        self.sessions = os.path.join(self.home, ".pi", "agent", "sessions")
        os.makedirs(self.sessions)
        self.sc = Sidecar(env={"HOME": self.home})
        self.sc.request("initialize", {})
        # initialize pushes a set_projects seed AFTER its response — drain it so
        # it doesn't leak into the next request's capture window.
        frame = self.sc._read_frame()
        assert frame.get("method") == "set_projects", frame

    def tearDown(self):
        self.sc.close()
        import shutil
        shutil.rmtree(self.home, ignore_errors=True)

    def add_session(self, dirname, cwd, session_id="s", mtime=None, header_type="session"):
        d = os.path.join(self.sessions, dirname)
        os.makedirs(d, exist_ok=True)
        path = os.path.join(d, "2026-01-01T00-00-00-000Z_%s.jsonl" % session_id)
        with open(path, "w", encoding="utf-8") as f:
            f.write(json.dumps({"type": header_type, "version": 3, "id": session_id, "cwd": cwd}) + "\n")
        if mtime is not None:
            os.utime(path, (mtime, mtime))
        return path

    def refresh(self):
        resp, captured = self.sc.request_capture("refresh_projects", None, "set_projects")
        self.assertEqual(resp["result"], {})
        self.assertEqual(len(captured), 1)
        return captured[0]["projects"]

    def test_projects_come_from_session_headers(self):
        proj_dir = os.path.join(self.home, "code", "AcmeApp")
        os.makedirs(proj_dir)
        then = time.time() - 5000
        self.add_session("--munged-acme--", proj_dir, "a1", mtime=then)
        projects = self.refresh()
        self.assertEqual(len(projects), 1)
        self.assertEqual(projects[0]["name"], "AcmeApp")
        self.assertEqual(projects[0]["path"], proj_dir)
        self.assertEqual(projects[0]["pluginID"], "pi")
        self.assertAlmostEqual(projects[0]["lastUsed"], then - EPOCH_2001, delta=2)

    def test_newest_session_wins_per_directory(self):
        proj_dir = os.path.join(self.home, "proj")
        os.makedirs(proj_dir)
        gone = os.path.join(self.home, "gone")  # never created on disk
        now = time.time()
        self.add_session("--d--", gone, "old", mtime=now - 100)
        self.add_session("--d--", proj_dir, "new", mtime=now)
        projects = self.refresh()
        self.assertEqual([p["path"] for p in projects], [proj_dir])

    def test_missing_cwd_dir_is_skipped(self):
        self.add_session("--x--", os.path.join(self.home, "deleted-project"), "x1")
        self.assertEqual(self.refresh(), [])

    def test_non_session_header_is_skipped(self):
        proj_dir = os.path.join(self.home, "p2")
        os.makedirs(proj_dir)
        self.add_session("--y--", proj_dir, "y1", header_type="other")
        self.assertEqual(self.refresh(), [])

    def test_duplicate_cwd_keeps_most_recent(self):
        proj_dir = os.path.join(self.home, "dup")
        os.makedirs(proj_dir)
        now = time.time()
        self.add_session("--dup-a--", proj_dir, "a", mtime=now - 500)
        self.add_session("--dup-b--", proj_dir, "b", mtime=now)
        projects = self.refresh()
        self.assertEqual(len(projects), 1)
        self.assertAlmostEqual(projects[0]["lastUsed"], now - EPOCH_2001, delta=2)

    def test_empty_store_yields_no_projects(self):
        self.assertEqual(self.refresh(), [])

    def test_initialize_seeds_projects(self):
        proj_dir = os.path.join(self.home, "seeded")
        os.makedirs(proj_dir)
        self.add_session("--seed--", proj_dir, "s1")
        sc = Sidecar(env={"HOME": self.home})
        resp, captured = sc.request_capture("initialize", {}, "set_projects")
        # initialize responds first, then pushes set_projects — read one more frame.
        if not captured:
            frame = sc._read_frame()
            self.assertEqual(frame.get("method"), "set_projects")
            captured = [frame.get("params")]
        self.assertEqual([p["path"] for p in captured[0]["projects"]], [proj_dir])
        sc.close()


if __name__ == "__main__":
    unittest.main(verbosity=2)
