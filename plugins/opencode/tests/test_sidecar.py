#!/usr/bin/env python3
"""
Standalone tests for the opencode CtrlX sidecar.

Drives `bin/sidecar` as a real subprocess over its stdio JSON-RPC transport and
asserts the `translate_event` mapping, the awaitingPermission form encoding, and
the `deliver_response` round-trip (HTTP reply against a mock opencode server, and
the keystroke fallback). Zero third-party deps — just the stdlib.

Run:  python3 tests/test_sidecar.py        (from the plugin root)
"""
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import unittest
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SIDECAR = os.path.join(ROOT, "bin", "sidecar")

# Mirror the sidecar's inter-key pacing: multi-key sequences are emitted with a
# TmuxKey.delay interleaved between real keys (the host executor honors it), so
# expectations wrap their key list in _paced(). Single keys are sent unpaced.
PACE_MS = 300
PACE = {"delay": {"_0": PACE_MS}}


def _paced(keys):
    if len(keys) <= 1:
        return keys
    out = []
    for i, key in enumerate(keys):
        if i > 0:
            out.append(PACE)
        out.append(key)
    return out


def _immutable_sees_project(db):
    """True if an `immutable=1` reader (the sidecar's old WAL-blind view) can see
    any `project` row. Tolerates the table itself being WAL-only ("no such table")."""
    uri = "file:%s?mode=ro&immutable=1" % urllib.request.pathname2url(db)
    conn = sqlite3.connect(uri, uri=True)
    try:
        return conn.execute("SELECT count(*) FROM project").fetchone()[0] > 0
    except sqlite3.OperationalError:
        return False
    finally:
        conn.close()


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

    def translate(self, payload, context):
        resp = self.request("translate_event", {
            "pluginID": "opencode",
            "context": context,
            "payload": payload,
        })
        return resp.get("result")

    def deliver_capture_keys(self, request_id, response, session_id="s1"):
        """Send deliver_response and return the send_keys payloads it emits."""
        self._id += 1
        rid = "req-%d" % self._id
        self._write({"id": rid, "method": "deliver_response",
                     "params": {"sessionID": session_id, "requestID": request_id, "response": response}})
        keys = []
        while True:
            frame = self._read_frame()
            if frame is None:
                raise RuntimeError("sidecar closed stdout")
            if frame.get("method") == "send_keys":
                keys.append(frame["params"]["keys"])
            if frame.get("id") == rid:
                return keys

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
CTX = {"TMUX_PANE": PANE, "OPENCODE_PROJECT_DIR": "/Users/test/AcmeApp", "OPENCODE_RUN_ID": "test-run"}


class TranslateEventTests(unittest.TestCase):
    def setUp(self):
        self.sc = Sidecar()
        self.assertEqual(self.sc.request("initialize", {"appVersion": "9.9"}).get("result"), {})

    def tearDown(self):
        self.sc.close()

    def evt(self, etype, properties, ctx=None):
        return self.sc.translate({"type": etype, "properties": properties}, ctx or CTX)

    def test_busy_is_working(self):
        r = self.evt("session.status", {"sessionID": "s1", "status": {"type": "busy"}})
        self.assertEqual(r["state"], {"working": {}})
        self.assertEqual(r["sessionID"], "s1")
        self.assertEqual(r["tmuxPane"], PANE)
        self.assertEqual(r["projectPath"], "/Users/test/AcmeApp")
        # appActions is non-optional in the host's PluginEvent — omitting it makes
        # the host drop the whole event (terminal-icon bug). Must always be present.
        self.assertEqual(r["appActions"], [])

    def test_idle_after_busy_is_done_with_notification(self):
        self.evt("session.status", {"sessionID": "s1", "status": {"type": "busy"}})
        r = self.evt("session.status", {"sessionID": "s1", "status": {"type": "idle"}})
        self.assertEqual(r["state"], {"doneWorking": {"summary": None}})
        self.assertEqual(r["notification"]["title"], "opencode")
        self.assertIn("AcmeApp", r["notification"]["body"])

    def test_fresh_idle_is_idle(self):
        r = self.evt("session.status", {"sessionID": "fresh", "status": {"type": "idle"}})
        self.assertEqual(r["state"], {"idle": {}})

    def test_second_idle_does_not_clear_attention(self):
        self.evt("session.status", {"sessionID": "s1", "status": {"type": "busy"}})
        self.evt("session.status", {"sessionID": "s1", "status": {"type": "idle"}})  # -> done
        r = self.evt("session.status", {"sessionID": "s1", "status": {"type": "idle"}})
        self.assertIsNone(r)  # no opinion → attention preserved

    def test_error_is_done_with_summary(self):
        r = self.evt("session.error", {"sessionID": "s1", "error": {"name": "ApiError", "data": {"message": "boom"}}})
        self.assertEqual(r["state"], {"doneWorking": {"summary": "boom"}})
        self.assertEqual(r["notification"]["body"], "boom")
        self.assertEqual(r["notification"]["kind"], "failed")

    # --- Turn summaries ----------------------------------------------------------
    # At turn end the bridge fetches the session's last assistant text via
    # opencode's in-process SDK client and attaches it to the idle event as
    # properties.ctrlxSummary; the sidecar surfaces it as doneWorking's
    # summary and the notification body (like Claude's lastAssistantMessage).
    def test_idle_with_summary_uses_it(self):
        self.evt("session.status", {"sessionID": "s1", "status": {"type": "busy"}})
        r = self.evt(
            "session.status",
            {"sessionID": "s1", "status": {"type": "idle"}, "ctrlxSummary": "Renamed the helper."},
        )
        self.assertEqual(r["state"], {"doneWorking": {"summary": "Renamed the helper."}})
        self.assertEqual(r["notification"]["body"], "Renamed the helper.")
        self.assertEqual(r["notification"]["kind"], "replyEnded")

    def test_session_idle_alias_with_summary(self):
        self.evt("session.status", {"sessionID": "s1", "status": {"type": "busy"}})
        r = self.evt("session.idle", {"sessionID": "s1", "ctrlxSummary": "Done deal."})
        self.assertEqual(r["state"], {"doneWorking": {"summary": "Done deal."}})
        self.assertEqual(r["notification"]["body"], "Done deal.")

    def test_idle_with_blank_summary_falls_back_to_project_body(self):
        self.evt("session.status", {"sessionID": "s1", "status": {"type": "busy"}})
        r = self.evt(
            "session.status",
            {"sessionID": "s1", "status": {"type": "idle"}, "ctrlxSummary": "   "},
        )
        self.assertEqual(r["state"], {"doneWorking": {"summary": None}})
        self.assertIn("AcmeApp", r["notification"]["body"])

    def test_idle_with_non_string_summary_falls_back(self):
        self.evt("session.status", {"sessionID": "s1", "status": {"type": "busy"}})
        r = self.evt(
            "session.status",
            {"sessionID": "s1", "status": {"type": "idle"}, "ctrlxSummary": 42},
        )
        self.assertEqual(r["state"], {"doneWorking": {"summary": None}})
        self.assertIn("AcmeApp", r["notification"]["body"])

    def test_fresh_idle_ignores_summary(self):
        # A summary must not promote a never-busy session's idle into doneWorking.
        r = self.evt(
            "session.status",
            {"sessionID": "fresh", "status": {"type": "idle"}, "ctrlxSummary": "stale"},
        )
        self.assertEqual(r["state"], {"idle": {}})

    # --- Subagents (issue #670) -------------------------------------------------
    # opencode runs each task-tool subagent in a child session (info.parentID set).
    # Its busy/idle churn must NOT drive the pane or fire a "finished" notification;
    # only the main (root) session's lifecycle should.
    def test_session_created_root_is_noop(self):
        # A root session (no parentID) → tracking event, no state, not suppressed later.
        r = self.evt("session.created", {"sessionID": "root", "info": {"id": "root"}})
        self.assertIsNone(r)
        r = self.evt("session.status", {"sessionID": "root", "status": {"type": "busy"}})
        self.assertEqual(r["state"], {"working": {}})  # root still drives the pane

    def test_subagent_created_is_tracked_not_stated(self):
        r = self.evt("session.created", {"sessionID": "sub", "info": {"id": "sub", "parentID": "root"}})
        self.assertIsNone(r)  # tracking-only, no state/notification

    def test_subagent_idle_is_suppressed(self):
        # Learn the child, then its busy/idle churn is dropped entirely.
        self.evt("session.created", {"sessionID": "sub", "info": {"id": "sub", "parentID": "root"}})
        self.assertIsNone(self.evt("session.status", {"sessionID": "sub", "status": {"type": "busy"}}))
        self.assertIsNone(self.evt("session.status", {"sessionID": "sub", "status": {"type": "idle"}}))

    def test_subagent_finishing_does_not_notify_while_main_works(self):
        # The reported bug: a subagent finishing must not fire "Finished working"
        # while the main session is still mid-turn — only the main session's own
        # idle does.
        self.evt("session.status", {"sessionID": "root", "status": {"type": "busy"}})  # main working
        self.evt("session.created", {"sessionID": "sub", "info": {"id": "sub", "parentID": "root"}})
        self.evt("session.status", {"sessionID": "sub", "status": {"type": "busy"}})
        self.assertIsNone(self.evt("session.status", {"sessionID": "sub", "status": {"type": "idle"}}))  # no notify
        r = self.evt("session.status", {"sessionID": "root", "status": {"type": "idle"}})  # main done
        self.assertEqual(r["state"], {"doneWorking": {"summary": None}})
        self.assertIn("AcmeApp", r["notification"]["body"])

    def test_subagent_learned_via_session_updated(self):
        # If session.created was missed, session.updated also carries parentID.
        self.assertIsNone(self.evt("session.updated", {"sessionID": "sub", "info": {"id": "sub", "parentID": "root", "title": "Subagent Task"}}))
        self.assertIsNone(self.evt("session.idle", {"sessionID": "sub"}))

    def test_root_session_updated_emits_advisory_title_change(self):
        r = self.evt(
            "session.updated",
            {"sessionID": "ses_root1", "info": {"id": "ses_root1", "title": "Fix login bug"}},
        )
        self.assertIsNotNone(r)
        self.assertEqual(r["pluginID"], "opencode")
        self.assertEqual(r["sessionID"], "ses_root1")
        self.assertEqual(r["tmuxPane"], PANE)
        self.assertEqual(r["appActions"], [])
        self.assertTrue(r["sessionTitleChanged"])
        self.assertNotIn("state", r)
        self.assertNotIn("notification", r)

    def test_root_session_updated_ignores_placeholders_and_retired_roots(self):
        self.assertIsNone(self.evt(
            "session.updated",
            {"sessionID": "ses_root1", "info": {"id": "ses_root1", "title": "New session - 2026-12-26T00:00:00Z"}},
        ))
        self.assertIsNone(self.evt(
            "session.updated",
            {"sessionID": "ses_root1", "info": {"id": "ses_root1", "title": "Child session - helper"}},
        ))
        self.assertIsNone(self.evt(
            "session.updated",
            {"sessionID": "ses_root1", "info": {"id": "ses_root1", "title": "   "}},
        ))
        # Retiring an active ses_root1 via a new root session.created suppresses stale title updates.
        self.evt(
            "session.status",
            {"sessionID": "ses_root1", "status": {"type": "busy"}},
        )
        self.evt(
            "session.created",
            {"sessionID": "ses_root2", "info": {"id": "ses_root2"}},
        )
        self.assertIsNone(self.evt(
            "session.updated",
            {"sessionID": "ses_root1", "info": {"id": "ses_root1", "title": "Late Retired Title"}},
        ))
        r = self.evt(
            "session.updated",
            {"sessionID": "ses_root2", "info": {"id": "ses_root2", "title": "Active Root Title"}},
        )
        self.assertIsNotNone(r)
        self.assertEqual(r["sessionID"], "ses_root2")
        self.assertTrue(r["sessionTitleChanged"])

    def test_subagent_error_is_suppressed(self):
        self.evt("session.created", {"sessionID": "sub", "info": {"id": "sub", "parentID": "root"}})
        r = self.evt("session.error", {"sessionID": "sub", "error": {"data": {"message": "sub boom"}}})
        self.assertIsNone(r)  # a subagent's error must not surface as the pane's "done"

    # A subagent CAN raise its own permission/question (its ruleset only denies
    # todowrite/task), and opencode's TUI shows that prompt in the ROOT session's
    # view, blocking the turn. So those events pass through — re-keyed to the
    # root session so the child id never becomes the pane's session.
    def test_subagent_permission_rekeyed_to_root(self):
        self.evt("session.created", {"sessionID": "sub", "info": {"id": "sub", "parentID": "root"}})
        r = self.evt("permission.asked", {
            "id": "per_sub", "sessionID": "sub", "permission": "bash", "patterns": ["make"],
        })
        self.assertEqual(r["sessionID"], "root")
        self.assertEqual(r["state"]["awaitingPermission"]["requestID"], "root:permission:per_sub")

    def test_subagent_question_rekeyed_to_root(self):
        self.evt("session.created", {"sessionID": "sub", "info": {"id": "sub", "parentID": "root"}})
        r = self.evt("question.asked", {
            "id": "q_sub", "sessionID": "sub",
            "questions": [{"question": "Q", "header": "H", "options": []}],
        })
        self.assertEqual(r["sessionID"], "root")
        self.assertEqual(r["state"]["awaitingReplies"]["requestID"], "root:question:q_sub")

    def test_subagent_permission_replied_returns_root_to_working(self):
        self.evt("session.created", {"sessionID": "sub", "info": {"id": "sub", "parentID": "root"}})
        self.evt("permission.asked", {"id": "per_sub", "sessionID": "sub", "permission": "bash", "patterns": ["x"]})
        r = self.evt("permission.replied", {"sessionID": "sub", "requestID": "per_sub", "reply": "once"})
        self.assertEqual(r["sessionID"], "root")
        self.assertEqual(r["state"], {"working": {}})
        # The re-keyed permission marked the ROOT working, so the turn-ending
        # idle still resolves to doneWorking + notification.
        r = self.evt("session.status", {"sessionID": "root", "status": {"type": "idle"}})
        self.assertEqual(r["state"], {"doneWorking": {"summary": None}})

    def test_nested_subagent_resolves_to_top_root(self):
        # subagent_depth > 1: a child of a child re-keys all the way up.
        self.evt("session.created", {"sessionID": "mid", "info": {"id": "mid", "parentID": "root"}})
        self.evt("session.created", {"sessionID": "leaf", "info": {"id": "leaf", "parentID": "mid"}})
        r = self.evt("permission.asked", {"id": "per_n", "sessionID": "leaf", "permission": "bash", "patterns": ["x"]})
        self.assertEqual(r["sessionID"], "root")

    def test_permission_asked_builds_form(self):
        r = self.evt("permission.asked", {
            "id": "per_abc",
            "sessionID": "s1",
            "permission": "bash",
            "patterns": ["git push"],
            "always": ["git push *"],
            "metadata": {},
        })
        state = r["state"]["awaitingPermission"]
        self.assertEqual(state["requestID"], "s1:permission:per_abc")
        self.assertEqual(state["_0"]["title"], "Run shell command")
        self.assertEqual(state["_0"]["description"], "git push")
        self.assertTrue(state["_0"]["allowsCustomInstructions"])
        self.assertEqual(state["_0"]["suggestions"][0]["id"], "always")
        self.assertIn("Permission required", r["notification"]["body"])

    def test_permission_updated_legacy_shape(self):
        r = self.evt("permission.updated", {
            "id": "per_x", "sessionID": "s1", "type": "edit",
            "title": "Edit main.swift", "metadata": {"filepath": "main.swift"},
        })
        state = r["state"]["awaitingPermission"]
        self.assertEqual(state["requestID"], "s1:permission:per_x")
        self.assertEqual(state["_0"]["title"], "Edit file")

    def test_permission_then_idle_is_done(self):
        # A permission (even as the first event seen) marks the session working,
        # so the turn-ending idle resolves to doneWorking + notification.
        self.evt("permission.asked", {"id": "per_z", "sessionID": "p1", "permission": "bash", "patterns": ["x"]})
        r = self.evt("session.status", {"sessionID": "p1", "status": {"type": "idle"}})
        self.assertEqual(r["state"], {"doneWorking": {"summary": None}})

    def test_question_asked_builds_replies_form(self):
        r = self.evt("question.asked", {
            "id": "q_req_1",
            "sessionID": "s1",
            "questions": [{
                "question": "Pick a weekend plan",
                "header": "Plan",
                "options": [
                    {"label": "Hike", "description": "outdoors"},
                    {"label": "Beach", "description": "water"},
                ],
                "multiple": False,
                "custom": True,
            }],
        })
        form = r["state"]["awaitingReplies"]
        self.assertEqual(form["requestID"], "s1:question:q_req_1")
        q = form["_0"]["questions"][0]
        self.assertEqual(q["id"], "q0")
        self.assertEqual(q["question"], "Pick a weekend plan")
        self.assertEqual(q["header"], "Plan")
        self.assertFalse(q["multiSelect"])
        self.assertTrue(q["allowsFreeText"])
        self.assertEqual(q["options"][1], {"id": "q0-o1", "label": "Beach", "description": "water", "preview": None})
        self.assertIn("Question", r["notification"]["body"])

    def test_question_custom_defaults_on_when_absent(self):
        r = self.evt("question.asked", {
            "id": "q2", "sessionID": "s1",
            "questions": [{"question": "Q", "header": "H", "options": []}],  # no `custom`
        })
        self.assertTrue(r["state"]["awaitingReplies"]["_0"]["questions"][0]["allowsFreeText"])

    def test_permission_replied_returns_to_working(self):
        r = self.evt("permission.replied", {"sessionID": "s1", "requestID": "per_abc", "reply": "once"})
        self.assertEqual(r["state"], {"working": {}})

    def test_unknown_event_ignored(self):
        r = self.evt("message.part.updated", {"sessionID": "s1"})
        self.assertIsNone(r)

    def test_placeholder_binds_real_root_and_late_completion_cannot_rebind(self):
        ctx = {**CTX, "OPENCODE_RUN_ID": "run"}
        started = self.evt("ctrlx.lifecycle.started", {}, ctx)
        self.assertEqual(started["sessionID"], PANE)
        self.assertTrue(started["conversationStarted"])
        self.evt("session.created", {"info": {"id": "child", "parentID": "ses_A"}}, ctx)
        self.assertIsNone(self.evt("session.status", {"sessionID": "child", "status": {"type": "busy"}}, ctx))
        a = self.evt("session.status", {"sessionID": "ses_A", "status": {"type": "busy"}}, ctx)
        self.assertTrue(a["conversationStarted"])
        b = self.evt("session.status", {"sessionID": "ses_B", "status": {"type": "busy"}}, ctx)
        self.assertTrue(b["conversationStarted"])
        late = self.evt("session.status", {"sessionID": "ses_A", "status": {"type": "idle"}}, ctx)
        self.assertFalse(late["conversationStarted"])
        stopped = self.evt("ctrlx.lifecycle.stopped", {}, ctx)
        self.assertEqual(stopped["sessionID"], "ses_B")

    def test_retired_root_busy_cannot_reclaim_session_until_explicit_selection(self):
        for workflow in (False, True):
            with self.subTest(workflow=workflow):
                ctx = {**CTX, "OPENCODE_RUN_ID": f"run-r21-{workflow}"}
                if workflow:
                    ctx.update(CTRLX_WORKFLOW_VERSION="1", CTRLX_INGRESS_ACK="1")
                self.evt("ctrlx.lifecycle.started", {}, ctx)
                self.assertIsNone(self.evt("ctrlx.session.selected", {"sessionID": "ses_A"}, ctx))
                if workflow:
                    sub_a = self.evt("ctrlx.workflow.submitted", {
                        "sessionID": "ses_A", "nativeTurnID": "msg_A",
                        "transcriptPath": "/tmp/t.jsonl", "text": "a", "status": "succeeded",
                    }, ctx)
                    self.assertTrue(sub_a["conversationStarted"])
                a_busy = self.evt("session.status", {"sessionID": "ses_A", "status": {"type": "busy"}}, ctx)
                self.assertEqual(a_busy["conversationStarted"], not workflow)

                # User creates B and submits to B -> A is retired.
                self.assertIsNone(self.evt("session.created", {"info": {"id": "ses_B"}}, ctx))
                self.assertIsNone(self.evt("ctrlx.session.selected", {"sessionID": "ses_B"}, ctx))
                if workflow:
                    sub_b = self.evt("ctrlx.workflow.submitted", {
                        "sessionID": "ses_B", "nativeTurnID": "msg_B",
                        "transcriptPath": "/tmp/t.jsonl", "text": "b", "status": "succeeded",
                    }, ctx)
                    self.assertTrue(sub_b["conversationStarted"])
                b_busy = self.evt("session.status", {"sessionID": "ses_B", "status": {"type": "busy"}}, ctx)
                self.assertEqual(b_busy["conversationStarted"], not workflow)

                # Background retry & busy on retired root A must NOT reclaim RUN_SESSIONS or emit conversationStarted.
                a_retry = self.evt("session.status", {"sessionID": "ses_A", "status": {"type": "retry", "attempt": 2}}, ctx)
                self.assertFalse(a_retry["conversationStarted"])
                a_stale_busy = self.evt("session.status", {"sessionID": "ses_A", "status": {"type": "busy"}}, ctx)
                self.assertFalse(a_stale_busy["conversationStarted"])

                # B completes normally without losing session identity.
                if workflow:
                    b_done = self.evt("ctrlx.workflow.completed", {
                        "sessionID": "ses_B", "nativeTurnID": "msg_B",
                        "transcriptPath": "/tmp/t.jsonl", "text": "done", "status": "succeeded",
                    }, ctx)
                    self.assertEqual(b_done["sessionID"], "ses_B")
                else:
                    b_done = self.evt("session.status", {"sessionID": "ses_B", "status": {"type": "idle"}}, ctx)
                    self.assertEqual(b_done["sessionID"], "ses_B")
                    self.assertIn("doneWorking", b_done["state"])

                # Explicit return to A un-retires A and allows re-binding on A's next busy.
                self.assertIsNone(self.evt("ctrlx.session.selected", {"sessionID": "ses_A"}, ctx))
                a_return = self.evt("session.status", {"sessionID": "ses_A", "status": {"type": "busy"}}, ctx)
                self.assertTrue(a_return["conversationStarted"])
                stopped = self.evt("ctrlx.lifecycle.stopped", {}, ctx)
                self.assertEqual(stopped["sessionID"], "ses_A")

    def test_lifecycle_started_is_idle(self):
        # The bridge's synthetic "opencode loaded me" frame (no sessionID) →
        # session appears idle immediately, keyed by the pane (mirrors Claude's
        # SessionStart → .idle), with no notification.
        r = self.evt("ctrlx.lifecycle.started", {})
        self.assertEqual(r["state"], {"idle": {}})
        self.assertIsNone(r["notification"])
        self.assertEqual(r["appActions"], [])
        self.assertEqual(r["tmuxPane"], PANE)

    def test_lifecycle_stopped_ends_session(self):
        # The bridge's synthetic dispose frame → AppAction.sessionEnded keyed by
        # the PANE (the host's endAgentSession key), no state opinion, no
        # notification, pane left open by default.
        r = self.evt("ctrlx.lifecycle.stopped", {})
        self.assertIsNone(r["state"])
        self.assertIsNone(r["notification"])
        self.assertEqual(r["appActions"],
                         [{"sessionEnded": {"sessionID": PANE, "closePaneEligible": False}}])

    def test_lifecycle_stopped_honors_close_pane_setting(self):
        self.sc.request("apply_settings", {"settings": {"close_pane_on_session_end": True}})
        r = self.evt("ctrlx.lifecycle.stopped", {})
        self.assertEqual(r["appActions"],
                         [{"sessionEnded": {"sessionID": PANE, "closePaneEligible": True}}])

    def test_lifecycle_stopped_after_conversation_uses_native_id(self):
        for close in (False, True):
            with self.subTest(close=close):
                self.sc.request("apply_settings", {"settings": {"close_pane_on_session_end": close}})
                self.evt("ctrlx.lifecycle.started", {})
                self.evt("session.status", {"sessionID": "ses_review", "status": {"type": "busy"}})
                self.evt("session.status", {"sessionID": "ses_review", "status": {"type": "idle"}})
                r = self.evt("ctrlx.lifecycle.stopped", {})
                self.assertEqual(r["sessionID"], "ses_review")
                self.assertEqual(r["appActions"], [{"sessionEnded": {"sessionID": PANE, "closePaneEligible": close}}])
                self.assertIsNone(r["state"])
                self.assertIsNone(r["notification"])

    def test_stopped_tracks_published_state_not_ignored_idle_or_subagents(self):
        self.evt("session.status", {"sessionID": "ses_old", "status": {"type": "idle"}})
        self.evt("session.status", {"sessionID": "ses_current", "status": {"type": "busy"}})
        self.assertIsNone(self.evt("session.status", {"sessionID": "ses_old", "status": {"type": "idle"}}))
        self.evt("session.created", {"info": {"id": "ses_child", "parentID": "ses_current"}})
        self.assertIsNone(self.evt("session.status", {"sessionID": "ses_child", "status": {"type": "busy"}}))
        self.evt("permission.replied", {"sessionID": "ses_child"})
        self.assertEqual(self.evt("ctrlx.lifecycle.stopped", {})["sessionID"], "ses_current")

    def test_late_exit_keeps_each_run_and_pane_separate(self):
        old = {**CTX, "OPENCODE_RUN_ID": "old-run"}
        new = {**CTX, "OPENCODE_RUN_ID": "new-run"}
        other = {**new, "TMUX_PANE": "%8"}
        for context, native in ((old, "ses_old"), (new, "ses_new"), (other, "ses_other")):
            self.evt("ctrlx.lifecycle.started", {}, context)
            self.evt("session.status", {"sessionID": native, "status": {"type": "busy"}}, context)
        for context, native in ((old, "ses_old"), (new, "ses_new"), (other, "ses_other")):
            self.assertEqual(self.evt("ctrlx.lifecycle.stopped", {}, context)["sessionID"], native)
        # The ended run's correlation has been consumed.
        self.assertEqual(self.evt("ctrlx.lifecycle.stopped", {}, old)["sessionID"], PANE)

    def test_fresh_run_exit_keeps_launch_identity(self):
        started = self.evt("ctrlx.lifecycle.started", {})
        ended = self.evt("ctrlx.lifecycle.stopped", {})
        self.assertEqual(ended["sessionID"], started["sessionID"])

    def test_late_exit_preserves_a_resumed_conversations_working_state(self):
        old = {**CTX, "OPENCODE_RUN_ID": "old-run"}
        new = {**CTX, "OPENCODE_RUN_ID": "new-run"}
        for context in (old, new):
            self.evt("session.status", {"sessionID": "ses_shared", "status": {"type": "busy"}}, context)
        self.evt("ctrlx.lifecycle.stopped", {}, old)
        done = self.evt("session.status", {"sessionID": "ses_shared", "status": {"type": "idle"}}, new)
        self.assertIn("doneWorking", done["state"])
        self.assertIsNotNone(done["notification"])

    def test_lifecycle_stopped_without_pane_is_noop(self):
        r = self.evt("ctrlx.lifecycle.stopped", {}, ctx={"OPENCODE_PROJECT_DIR": "/x"})
        self.assertIsNone(r)  # no pane → nothing the host can key on

    def test_idle_with_no_pane_still_maps(self):
        r = self.evt("session.status", {"sessionID": "s1", "status": {"type": "busy"}},
                     ctx={"TMUX_PANE": "%9"})
        self.assertEqual(r["state"], {"working": {}})
        self.assertEqual(r["tmuxPane"], "%9")


@unittest.skipUnless(shutil.which("node"), "Node.js is needed to exercise the real ingress bridge")
class BridgeLifecycleTests(unittest.TestCase):
    def test_bridge_runs_keep_native_exit_identity_through_sidecar(self):
        # Real bridge -> isolated Unix socket -> real sidecar. No installed
        # OpenCode process, live tmux pane or CtrlX socket is used.
        script = r'''
import net from "node:net"
import fs from "node:fs"
const frames = []
const server = net.createServer(socket => {
  const chunks = []
  socket.on("data", chunk => chunks.push(chunk))
  socket.on("end", () => {
    const bytes = Buffer.concat(chunks)
    frames.push(JSON.parse(bytes.subarray(4, 4 + bytes.readUInt32BE(0))))
    socket.end()
  })
})
await new Promise(resolve => server.listen(process.env.CTRLX_INGRESS_SOCK, resolve))
const source = fs.readFileSync(process.argv[1]).toString("base64")
const { CtrlXMonitor } = await import(`data:text/javascript;base64,${source}`)
try {
  const old = await CtrlXMonitor({})
  await old.event({event: {type: "session.status", properties: {sessionID: "ses_old", status: {type: "busy"}}}})
  await old.event({event: {type: "session.status", properties: {sessionID: "ses_old", status: {type: "idle"}}}})
  const current = await CtrlXMonitor({})
  await current.event({event: {type: "session.status", properties: {sessionID: "ses_current", status: {type: "busy"}}}})
  await old.dispose()
  await current.dispose()
} finally {
  await new Promise(resolve => server.close(resolve))
}
console.log(JSON.stringify(frames))
'''
        with tempfile.TemporaryDirectory(prefix="cx-oc-", dir="/tmp") as root:
            env = {**os.environ, "CTRLX_INGRESS_SOCK": os.path.join(root, "ingress.sock"),
                   "TMUX_PANE": PANE, "CTRLX_PLUGIN_ID": "opencode", "CTRLX_OTLP_ENDPOINT": ""}
            output = subprocess.run([shutil.which("node"), "--input-type=module", "-e", script,
                                     os.path.join(ROOT, "opencode-bridge", "ctrlx.js")],
                                    env=env, check=True, capture_output=True, text=True, timeout=15)
            frames = json.loads(output.stdout)
            sequences = [f["payload"]["sourceSequence"] for f in frames]
            self.assertEqual(sequences, list(range(1, len(frames) + 1)))
            starts = [f for f in frames if f["payload"]["type"] == "ctrlx.lifecycle.started"]
            self.assertEqual(len(starts), 2)
            self.assertNotEqual(starts[0]["context"]["OPENCODE_RUN_ID"], starts[1]["context"]["OPENCODE_RUN_ID"])
            sc = Sidecar(env={"HOME": root, "XDG_DATA_HOME": root})
            try:
                sc.request("initialize", {"settings": {"close_pane_on_session_end": True}})
                ends = []
                starts = []
                for frame in frames:
                    event = sc.translate(frame["payload"], frame["context"])
                    if event:
                        self.assertEqual(event["sourceSequence"], frame["payload"]["sourceSequence"])
                        if event["conversationStarted"]:
                            starts.append(event["sessionID"])
                    if event and event["appActions"]:
                        ends.append(event)
                self.assertEqual(starts, [PANE, "ses_old", PANE, "ses_current"])
                self.assertEqual([e["sessionID"] for e in ends], ["ses_old", "ses_current"])
                for event in ends:
                    self.assertEqual(event["appActions"], [{"sessionEnded": {"sessionID": PANE, "closePaneEligible": True}}])
            finally:
                sc.close()


class DeliverResponseTests(unittest.TestCase):
    """Permission answers → keystrokes into the pane (opencode's TUI has no
    reachable HTTP server, so forms are answered the way the built-in agents are)."""

    def setUp(self):
        self.sc = Sidecar()
        self.sc.request("initialize", {})

    def tearDown(self):
        self.sc.close()

    def answer(self, decision, applied=None):
        return self.sc.deliver_capture_keys(
            "s1:permission:per_1",
            {"permission": {"decision": decision, "appliedSuggestionID": applied}})

    def test_allow_once_is_enter(self):
        self.assertEqual(self.answer({"allow": {}}), [[{"enter": {}}]])

    def test_allow_always_is_right_enter_enter(self):
        # Paced: opencode's TUI needs a beat to render the allow-always confirm
        # sub-prompt before the confirming Enter, else the sequence reads as deny.
        self.assertEqual(self.answer({"allow": {}}, applied="always"),
                         [_paced([{"right": {}}, {"enter": {}}, {"enter": {}}])])

    def test_deny_is_escape(self):
        self.assertEqual(self.answer({"deny": {}}), [[{"escape": {}}]])

    def test_deny_with_feedback_is_escape(self):
        # No inline feedback box for a top-level session → reject (Escape).
        self.assertEqual(self.answer({"denyWithFeedback": "use tabs"}), [[{"escape": {}}]])

    def test_prompt_is_typed_then_submitted(self):
        keys = self.sc.deliver_capture_keys("rid", {"prompt": {"text": "hello"}})
        self.assertEqual(keys, [_paced([{"text": {"_0": "hello"}}, {"enter": {}}])])


class QuestionDeliveryTests(unittest.TestCase):
    """Question answers → opencode TUI number-key sequences into the pane."""

    def setUp(self):
        self.sc = Sidecar()
        self.sc.request("initialize", {})

    def tearDown(self):
        self.sc.close()

    def _ask(self, questions):
        r = self.sc.translate({
            "type": "question.asked",
            "properties": {"id": "q_req_1", "sessionID": "s1", "questions": questions},
        }, CTX)
        return r["state"]["awaitingReplies"]["requestID"]

    @staticmethod
    def _opts(*labels):
        return [{"label": x, "description": ""} for x in labels]

    def _deliver(self, rid, answers):
        return self.sc.deliver_capture_keys(rid, {"askUserQuestion": {"answers": answers}})

    # --- single non-multi question: number key picks + submits, no tabs --------
    def test_single_select_picks_number_and_submits(self):
        rid = self._ask([{"question": "Pick", "header": "P", "options": self._opts("Hike", "Beach"), "multiple": False}])
        keys = self._deliver(rid, [{"questionID": "q0", "selectedOptionIDs": ["q0-o1"], "freeText": None}])
        self.assertEqual(keys, [[{"text": {"_0": "2"}}]])  # option 2 → pick → auto-submit

    def test_single_select_free_text(self):
        rid = self._ask([{"question": "Pick", "header": "P", "options": self._opts("Hike", "Beach"), "multiple": False}])
        keys = self._deliver(rid, [{"questionID": "q0", "selectedOptionIDs": [], "freeText": "Road trip"}])
        # "Type your own" = number 3 (2 options + 1); type; Enter commits + submits.
        self.assertEqual(keys, [_paced([{"text": {"_0": "3"}}, {"text": {"_0": "Road trip"}}, {"enter": {}}])])

    # --- single multi-select: toggles, then Right to Confirm, Enter submits -----
    def test_multiselect_toggles_then_confirm(self):
        rid = self._ask([{"question": "Toppings", "header": "T",
                          "options": self._opts("Cheese", "Mushroom", "Onion"), "multiple": True}])
        keys = self._deliver(rid, [{"questionID": "q0", "selectedOptionIDs": ["q0-o0", "q0-o2"], "freeText": None}])
        self.assertEqual(keys, [_paced([{"text": {"_0": "1"}}, {"text": {"_0": "3"}}, {"right": {}}, {"enter": {}}])])

    # --- two questions: multi (toggle+Right) then single (pick auto-advances) ---
    def test_two_questions_multi_then_single(self):
        rid = self._ask([
            {"question": "Toppings", "header": "T", "options": self._opts("Cheese", "Mushroom", "Onion"), "multiple": True},
            {"question": "Size", "header": "S", "options": self._opts("Small", "Large"), "multiple": False},
        ])
        keys = self._deliver(rid, [
            {"questionID": "q0", "selectedOptionIDs": ["q0-o0", "q0-o2"], "freeText": None},
            {"questionID": "q1", "selectedOptionIDs": ["q1-o1"], "freeText": None},
        ])
        # Q0 toggle 1,3 then Right → Size; Q1 pick 2 (auto-advance to Confirm); Enter submit.
        self.assertEqual(keys, [_paced([{"text": {"_0": "1"}}, {"text": {"_0": "3"}}, {"right": {}}, {"text": {"_0": "2"}}, {"enter": {}}])])


class SettingsTests(unittest.TestCase):
    def test_command_for_launch_default(self):
        sc = Sidecar()
        try:
            sc.request("initialize", {})
            self.assertEqual(sc.request("command_for_launch").get("result"),
                             {"command": "opencode", "args": [], "env": {}})
        finally:
            sc.close()

    def test_command_path_override_via_initialize(self):
        sc = Sidecar()
        try:
            sc.request("initialize", {"settings": {"command_path": "/opt/oc/opencode", "auto_run": True}})
            self.assertEqual(sc.request("command_for_launch").get("result")["command"], "/opt/oc/opencode")
        finally:
            sc.close()

    def test_auto_run_off_returns_null(self):
        sc = Sidecar()
        try:
            sc.request("initialize", {})
            # apply_settings turns auto-run off → command_for_launch yields null.
            sc.request("apply_settings", {"settings": {"auto_run": False}})
            self.assertIsNone(sc.request("command_for_launch").get("result"))
        finally:
            sc.close()


class InstallTests(unittest.TestCase):
    def test_project_install_honors_config_root(self):
        with tempfile.TemporaryDirectory() as proj:
            env = {"CTRLX_INGRESS_SOCK": "/tmp/s.sock", "CTRLX_PLUGIN_ID": "opencode",
                   "CTRLX_PLUGIN_ROOT": ROOT}
            sc = Sidecar(env)
            try:
                sc.request("initialize", {})
                # Additional-folder row passes an absolute project root.
                self.assertEqual(sc.request("install_status", {"configRoot": proj}).get("result"),
                                 {"notInstalled": {}})
                sc.request("install", {"configRoot": proj})
                dest = os.path.join(proj, ".opencode", "plugin", "ctrlx.js")
                self.assertTrue(os.path.exists(dest))
                self.assertEqual(sc.request("install_status", {"configRoot": proj}).get("result"),
                                 {"installed": {"version": "0.3.2"}})
            finally:
                sc.close()

    def test_install_substitutes_and_status(self):
        with tempfile.TemporaryDirectory() as cfg:
            env = {
                "CTRLX_INGRESS_SOCK": "/tmp/fake-ingress.sock",
                "CTRLX_PLUGIN_ID": "opencode",
                "CTRLX_PLUGIN_ROOT": ROOT,
                "XDG_CONFIG_HOME": cfg,
            }
            sc = Sidecar(env)
            try:
                sc.request("initialize", {"otlpReceiverEndpoint": "http://127.0.0.1:24318"})
                self.assertEqual(sc.request("install_status").get("result"), {"notInstalled": {}})

                res = sc.request("install").get("result")
                self.assertIn("installed", res)

                dest = os.path.join(cfg, "opencode", "plugin", "ctrlx.js")
                with open(dest) as f:
                    content = f.read()
                self.assertIn("/tmp/fake-ingress.sock", content)
                self.assertNotIn("__CTRLX_INGRESS_SOCK__", content)
                # The OTLP receiver endpoint from initialize is baked in the same
                # way (issue #617) — opencode doesn't inherit CtrlX's env.
                self.assertIn("http://127.0.0.1:24318", content)
                self.assertNotIn("__CTRLX_OTLP_ENDPOINT__", content)
                self.assertIn("CtrlXMonitor", content)

                self.assertEqual(sc.request("install_status").get("result"),
                                 {"installed": {"version": "0.3.2"}})

                sc.request("uninstall")
                self.assertFalse(os.path.exists(dest))
                self.assertEqual(sc.request("install_status").get("result"), {"notInstalled": {}})
            finally:
                sc.close()

    def test_install_without_otlp_endpoint_bakes_empty(self):
        # No receiver bound this launch → initialize carries no endpoint → the
        # token is substituted with "" (NOT left in place, which would trip the
        # bridge's env-var fallback on a real install).
        with tempfile.TemporaryDirectory() as cfg:
            env = {"CTRLX_INGRESS_SOCK": "/tmp/s.sock", "CTRLX_PLUGIN_ID": "opencode",
                   "CTRLX_PLUGIN_ROOT": ROOT, "XDG_CONFIG_HOME": cfg}
            sc = Sidecar(env)
            try:
                sc.request("initialize", {})
                sc.request("install")
                with open(os.path.join(cfg, "opencode", "plugin", "ctrlx.js")) as f:
                    content = f.read()
                self.assertNotIn("__CTRLX_OTLP_ENDPOINT__", content)
            finally:
                sc.close()


    def test_install_quotes_paths_and_checks_foreign_ownership(self):
        with tempfile.TemporaryDirectory() as base:
            cfg = os.path.join(base, 'config "quoted"')
            state = os.path.join(base, 'state "quoted"')
            marketplace = os.path.join(base, "marketplace")
            os.makedirs(os.path.join(marketplace, "ctrlx", "skills"))
            sc = Sidecar({"XDG_CONFIG_HOME": cfg, "CTRLX_PLUGIN_ROOT": ROOT, "CTRLX_INGRESS_SOCK": "/tmp/ingress.sock"})
            try:
                sc.request("initialize", dict(stateDir=state, marketplaceSource=marketplace))
                self.assertIn("result", sc.request("install"))
                dest = os.path.join(cfg, "opencode", "plugin", "ctrlx.js")
                with open(dest) as f:
                    content = f.read()
                self.assertIn(json.dumps(os.path.join(state, "workflows")), content)
                self.assertIn(json.dumps(os.path.join(marketplace, "ctrlx", "skills")), content)
                with open(dest, "w") as f:
                    f.write("// Foreign plugin")
                self.assertIn("error", sc.request("install"))
            finally:
                sc.close()

    def test_install_falls_back_to_session_skills_root_and_preserves_legacy_host_compat(self):
        with tempfile.TemporaryDirectory() as base:
            cfg = os.path.join(base, "config")
            sock_dir = os.path.join(base, "state")
            os.makedirs(sock_dir)
            sock = os.path.join(sock_dir, "ingress.sock")
            shared_skills = os.path.join(base, "shared-skills")
            os.makedirs(shared_skills)
            pointer = os.path.join(sock_dir, "session-skills-root")

            # 1. Host passes sidecar pluginRoot (no ctrlx/skills) -> reads session-skills-root.
            with open(pointer, "w", encoding="utf-8") as f:
                f.write(shared_skills + "\n")
            sc = Sidecar({"XDG_CONFIG_HOME": cfg, "CTRLX_PLUGIN_ROOT": ROOT, "CTRLX_INGRESS_SOCK": sock})
            try:
                sc.request("initialize", dict(marketplaceSource=ROOT))
                self.assertIn("result", sc.request("install"))
                dest = os.path.join(cfg, "opencode", "plugin", "ctrlx.js")
                with open(dest, encoding="utf-8") as f:
                    content = f.read()
                self.assertIn("const RAW_SKILLS_DIR = %s" % json.dumps(shared_skills), content)
                self.assertEqual(sc.request("install_status").get("result"),
                                 {"installed": {"version": "0.3.2"}})

                # 2. Marketplace ctrlx/skills keeps precedence when both exist.
                marketplace = os.path.join(base, "marketplace")
                mp_skills = os.path.join(marketplace, "ctrlx", "skills")
                os.makedirs(mp_skills)
                sc.request("initialize", dict(marketplaceSource=marketplace))
                self.assertIn("result", sc.request("install"))
                with open(dest, encoding="utf-8") as f:
                    content = f.read()
                self.assertIn("const RAW_SKILLS_DIR = %s" % json.dumps(mp_skills), content)

                # 3. Legacy/invalid pointers still install bridge cleanly with empty skills dir.
                sc.request("initialize", dict(marketplaceSource=ROOT))
                for bad in (None, "", "relative/skills", os.path.join(base, "missing-dir")):
                    if bad is None:
                        if os.path.exists(pointer):
                            os.remove(pointer)
                    else:
                        with open(pointer, "w", encoding="utf-8") as f:
                            f.write(bad)
                    self.assertIn("result", sc.request("install"))
                    with open(dest, encoding="utf-8") as f:
                        content = f.read()
                    self.assertIn('const RAW_SKILLS_DIR = ""', content)
                    self.assertEqual(sc.request("install_status").get("result"),
                                     {"installed": {"version": "0.3.2"}})
            finally:
                sc.close()

    def test_bundled_mirror_matches_manifest_bridge_and_sidecar_versions(self):
        repo_root = os.path.dirname(os.path.dirname(ROOT))
        bundled = os.path.join(repo_root, "CtrlxPackage", "Sources", "CtrlxServerFeature", "PluginBundles", "plugins", "opencode")
        with open(os.path.join(ROOT, "plugin.json"), encoding="utf-8") as manifest:
            expected = json.load(manifest)["version"]
        self.assertEqual(expected, "0.3.2")
        for rel in ("plugin.json", os.path.join("bin", "sidecar"), os.path.join("opencode-bridge", "ctrlx.js")):
            with open(os.path.join(ROOT, rel), "rb") as a, open(os.path.join(bundled, rel), "rb") as b:
                self.assertEqual(a.read(), b.read(), rel)


class WorkflowEventsTests(unittest.TestCase):
    def setUp(self):
        self.sc = Sidecar()
        self.sc.request("initialize", {})
        self.context = dict(CTX, CTRLX_INGRESS_ACK="1", CTRLX_WORKFLOW_VERSION="1")
        self.props = dict(sessionID="ses_native", nativeTurnID="msg_native", transcriptPath="/private/workflow/session.jsonl", text="Exact task")

    def tearDown(self):
        self.sc.close()

    def test_start_confirms_bridge_without_inventing_a_conversation(self):
        started = self.sc.translate(dict(type="ctrlx.lifecycle.started", properties={}), self.context)
        self.assertEqual(started["sessionID"], PANE)
        self.assertEqual(started["workflowBridgeVersion"], 1)
        self.assertNotIn("workflow", started)

    def test_durable_receipts_and_outcomes_use_native_ids_and_full_text(self):
        received = self.sc.translate(dict(type="ctrlx.workflow.submitted", properties=self.props), self.context)
        self.assertEqual(received["workflow"]["kind"], "submitted")
        self.assertEqual(received["workflowBridgeVersion"], 1)
        self.assertTrue(received["conversationStarted"])
        answer = "Full native answer. " * 100
        done = self.sc.translate(dict(type="ctrlx.workflow.completed", properties=dict(self.props, status="succeeded", text=answer)), self.context)
        self.assertEqual(done["workflow"]["kind"], "stopCandidate")
        self.assertEqual(done["workflow"]["text"], answer)
        failed = self.sc.translate(dict(type="ctrlx.workflow.completed", properties=dict(self.props, status="failed", text="API failed")), self.context)
        self.assertEqual(failed["workflow"]["kind"], "failed")

    def test_raw_idle_error_and_malformed_proof_cannot_finish_enhanced_turns(self):
        for kind in ("session.idle", "session.error"):
            self.assertIsNone(self.sc.translate(dict(type=kind, properties=self.props), self.context))
        self.assertIsNone(self.sc.translate(dict(type="session.status", properties=dict(self.props, status=dict(type="idle"))), self.context))
        for values in (dict(nativeTurnID="not-native"), dict(transcriptPath="relative.jsonl"), dict(sessionID="not-native"), dict(status="unknown")):
            self.assertIsNone(self.sc.translate(dict(type="ctrlx.workflow.completed", properties={**self.props, "status": "succeeded", **values}), self.context))


class ProjectDiscoveryTests(unittest.TestCase):
    def _refresh_and_capture(self, sc):
        sc._id += 1
        rid = "req-%d" % sc._id
        sc._write({"id": rid, "method": "refresh_projects", "params": None})
        projects = []
        while True:
            frame = sc._read_frame()
            if frame is None:
                self.fail("stdout closed")
            if frame.get("method") == "set_projects":
                projects = frame["params"]["projects"]
            if frame.get("id") == rid:
                return projects

    def test_refresh_projects_emits_from_db(self):
        with tempfile.TemporaryDirectory() as data_home, tempfile.TemporaryDirectory() as real_proj:
            dbdir = os.path.join(data_home, "opencode")
            os.makedirs(dbdir)
            db = os.path.join(dbdir, "opencode.db")
            conn = sqlite3.connect(db)
            conn.execute(
                "CREATE TABLE project (id TEXT PRIMARY KEY, worktree TEXT NOT NULL, name TEXT, time_updated INTEGER NOT NULL)"
            )
            conn.execute("INSERT INTO project VALUES (?,?,?,?)", ("p1", real_proj, "", 1782781263179))
            conn.execute("INSERT INTO project VALUES (?,?,?,?)", ("p2", "/no/such/dir/xyz", "Ghost", 1782781263179))
            conn.commit()
            conn.close()

            sc = Sidecar({"XDG_DATA_HOME": data_home})
            try:
                sc.request("initialize", {})  # also emits set_projects (skipped by request())
                projects = self._refresh_and_capture(sc)
                paths = [p["path"] for p in projects]
                self.assertIn(real_proj, paths)               # existing dir surfaces
                self.assertNotIn("/no/such/dir/xyz", paths)    # missing dir filtered out
                p = next(p for p in projects if p["path"] == real_proj)
                self.assertEqual(p["pluginID"], "opencode")
                self.assertEqual(p["name"], os.path.basename(real_proj))  # derived from path
                self.assertIsInstance(p["lastUsed"], (int, float))        # 2001-reference seconds
            finally:
                sc.close()

    @unittest.skipUnless(shutil.which("git"), "git required")
    def test_all_repo_worktrees_surface(self):
        # opencode keys projects by repo and stores only ONE worktree. The scan
        # expands it to EVERY worktree so each is launchable — the main checkout
        # AND any linked `git worktree`, regardless of which one opencode recorded.
        with tempfile.TemporaryDirectory() as data_home, tempfile.TemporaryDirectory() as base:
            main = os.path.join(base, "main")
            linked = os.path.join(base, "linked")  # created by `git worktree add`
            env = dict(
                os.environ,
                GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t",
                GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@t",
            )

            def git(*args, cwd):
                subprocess.run(["git", *args], cwd=cwd, env=env, check=True,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

            os.makedirs(main)
            git("init", "-q", cwd=main)
            open(os.path.join(main, "f"), "w").close()
            git("add", "f", cwd=main)
            git("commit", "-qm", "init", cwd=main)
            git("worktree", "add", "-q", linked, cwd=main)

            dbdir = os.path.join(data_home, "opencode")
            os.makedirs(dbdir)
            conn = sqlite3.connect(os.path.join(dbdir, "opencode.db"))
            conn.execute(
                "CREATE TABLE project (id TEXT PRIMARY KEY, worktree TEXT NOT NULL, name TEXT, time_updated INTEGER NOT NULL)"
            )
            # opencode recorded only the LINKED worktree.
            conn.execute("INSERT INTO project VALUES (?,?,?,?)", ("p1", linked, "", 1782781263179))
            conn.commit()
            conn.close()

            sc = Sidecar({"XDG_DATA_HOME": data_home})
            try:
                sc.request("initialize", {})
                projects = self._refresh_and_capture(sc)
                paths = [os.path.realpath(p["path"]) for p in projects]
                self.assertIn(os.path.realpath(main), paths)     # main checkout surfaces
                self.assertIn(os.path.realpath(linked), paths)   # linked one too
                self.assertEqual(len(paths), 2)                  # no duplicates
            finally:
                sc.close()

    def test_wal_only_project_is_visible(self):
        # A brand-new opencode project lives in the DB's -wal until opencode
        # checkpoints it into the main .db file. The scan must see it immediately
        # (mode=ro reads the WAL), not stay blind until a checkpoint (immutable=1).
        with tempfile.TemporaryDirectory() as data_home, tempfile.TemporaryDirectory() as real_proj:
            dbdir = os.path.join(data_home, "opencode")
            os.makedirs(dbdir)
            db = os.path.join(dbdir, "opencode.db")

            # Writer stays OPEN for the whole test so the row (and even the table)
            # stays in the -wal, exactly as with a live opencode holding the DB.
            writer = sqlite3.connect(db)
            try:
                writer.execute("PRAGMA journal_mode=WAL")
                writer.execute(
                    "CREATE TABLE project (id TEXT PRIMARY KEY, worktree TEXT NOT NULL, name TEXT, time_updated INTEGER NOT NULL)"
                )
                writer.execute("INSERT INTO project VALUES (?,?,?,?)", ("p1", real_proj, "", 1782781263179))
                writer.commit()

                # Precondition: an immutable reader (old behavior) is blind to the
                # WAL — proves this test actually guards the fix, not a checkpoint.
                self.assertFalse(_immutable_sees_project(db))

                sc = Sidecar({"XDG_DATA_HOME": data_home})
                try:
                    sc.request("initialize", {})
                    projects = self._refresh_and_capture(sc)
                    self.assertIn(real_proj, [p["path"] for p in projects])
                finally:
                    sc.close()
            finally:
                writer.close()

    def test_no_db_emits_empty(self):
        with tempfile.TemporaryDirectory() as data_home:
            sc = Sidecar({"XDG_DATA_HOME": data_home})
            try:
                sc.request("initialize", {})
                self.assertEqual(self._refresh_and_capture(sc), [])
            finally:
                sc.close()


if __name__ == "__main__":
    if not os.access(SIDECAR, os.X_OK):
        print("sidecar not executable: %s" % SIDECAR)
        sys.exit(1)
    unittest.main(verbosity=2)
