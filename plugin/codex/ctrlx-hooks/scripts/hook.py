#!/usr/bin/env python3
import json
import os
from pathlib import Path
import socket
import struct
import sys
import time
import uuid

PLUGIN_ID = "codex"
SOCKET_PATH = os.path.expanduser("~/.ctrlx/state/ingress.sock")
MAX_SKILL_BYTES = 5000
NATIVE_PERMISSION_RETRY_SECONDS = 22


def read_skill_body(skill):
    try:
        with skill.open("rb") as source:
            data = source.read(MAX_SKILL_BYTES + 1)
        if len(data) > MAX_SKILL_BYTES:
            return
        text = data.decode("utf-8")
    except (OSError, UnicodeError):
        return  # Optional context must not interrupt lifecycle forwarding.

    header, separator, body = text.partition("\n---\n")
    if not header.startswith("---\n") or not separator or not body.strip():
        return
    return body.strip()


def emit_session_context(payload):
    if not isinstance(payload, dict) or payload.get("hook_event_name") != "SessionStart":
        return

    # The Host publishes its current skills location outside this stable plugin.
    # Skills updates must not change this plugin's content fingerprint.
    try:
        pointer = Path(SOCKET_PATH).parent / "session-skills-root"
        skills = Path(pointer.read_text(encoding="utf-8").strip())
        if not skills.is_absolute():
            return
        skills = skills.resolve()
    except (OSError, UnicodeError):
        return
    contexts = []
    for name in ("file-links", "swift-build", "agent-ios", "agent-browser", "ctrlx-visual-explainer"):
        skill = skills / name / "SKILL.md"
        body = read_skill_body(skill)
        if body:
            if name not in ("file-links", "swift-build"):
                body = (f"Skill source: `{skill}`. Resolve relative references from this file.\n\n"
                        + body)
            contexts.append(body)
    if not contexts:
        return
    print(json.dumps({"hookSpecificOutput": {
        "hookEventName": "SessionStart", "additionalContext": "\n\n".join(contexts),
    }}))


def main():
    tmux_pane = os.environ.get("TMUX_PANE", "")
    if not tmux_pane:
        return

    raw = sys.stdin.read()
    try:
        payload = json.loads(raw) if raw.strip() else {}
    except Exception:
        return

    native_permission = isinstance(payload, dict) and payload.get("hook_event_name") == "PermissionRequest"
    context = {"TMUX_PANE": tmux_pane, "CTRLX_INGRESS_ACK": "1", "CTRLX_WORKFLOW_VERSION": "1"}
    if native_permission:
        context.update({"CTRLX_NATIVE_PERMISSION": "1", "CTRLX_PERMISSION_REQUEST_ID": str(uuid.uuid4())})
    body = json.dumps({"plugin_id": PLUGIN_ID, "context": context, "payload": payload}).encode("utf-8")
    frame = struct.pack(">I", len(body)) + body
    # A reconnect is the same still-blocked native hook, never a new approval.
    # Leave time for Codex's 30-second hook deadline and normal prompt fallback.
    deadline = time.monotonic() + (NATIVE_PERMISSION_RETRY_SECONDS if native_permission else 5)
    while time.monotonic() < deadline:
        try:
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
                sock.settimeout(min(5, max(0.1, deadline - time.monotonic())))
                sock.connect(SOCKET_PATH)
                sock.sendall(frame)
                sock.shutdown(socket.SHUT_WR)
                if native_permission:
                    # Keep the reply channel open while the Host is deciding.
                    # Reconnecting on a short read timeout queues the same work again.
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        return
                    sock.settimeout(remaining)
                acknowledgement = sock.recv(1)
            if native_permission and acknowledgement == b"\x02":
                print(json.dumps({"hookSpecificOutput": {
                    "hookEventName": "PermissionRequest", "decision": {"behavior": "allow"},
                }}), flush=True)
                return
            # 3 is native-policy fallthrough. 1 is a legacy Host receipt, which
            # must never be upgraded to a native allow. EOF may be a Host restart.
            if acknowledgement or not native_permission:
                break
        except (OSError, TimeoutError):
            if not native_permission:
                return
        time.sleep(min(0.5, max(0, deadline - time.monotonic())))

    emit_session_context(payload)


if __name__ == "__main__":
    main()
