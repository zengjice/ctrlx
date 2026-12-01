#!/usr/bin/env python3
"""Antigravity CLI hook → CtrlX. Never writes Antigravity's transcript."""
import hashlib
import json
import os
from pathlib import Path
import socket
import struct
import sys
import time
import uuid
import urllib.request

SOCKET_PATH = '__CTRLX_INGRESS_SOCK__'
OTLP_ENDPOINT = '__CTRLX_OTLP_ENDPOINT__'


def user_text(content):
    prefix, suffix = '<USER_REQUEST>\n', '\n</USER_REQUEST>'
    if content.startswith(prefix) and suffix in content:
        return content[len(prefix):content.rfind(suffix)]
    return content


def record_boundary(record):
    return dict(step=record.get('step_index'), type=record.get('type'), source=record.get('source'),
                digest=hashlib.sha256(json.dumps(record,sort_keys=True,separators=(',', ':')).encode()).hexdigest())


def current_turn(path, usage=None, boundary=None, requested_input=None):
    """Walk backwards to the latest explicit input; tool results are not inputs.

    The native log can contain large tool results. Bound each retained line, not
    the history depth, so a long tool run cannot hide its originating input.
    """
    with open(path, 'rb') as source:
        source.seek(0, 2)
        offset = source.tell()
        # Ignore an incomplete trailing JSONL record, even if it happens to be
        # syntactically valid before the writer appends the rest of the line.
        if offset:
            source.seek(offset - 1)
            if source.read(1) != b'\n':
                while offset:
                    count = min(offset, 128 * 1024)
                    offset -= count
                    source.seek(offset)
                    chunk = source.read(count)
                    newline = chunk.rfind(b'\n')
                    if newline >= 0:
                        offset += newline + 1
                        break
                if offset == 0:
                    return None
        tail = b''
        skipping = False
        answer = ''
        saw_response = False
        injected_matches = False
        while offset:
            count = min(offset, 128 * 1024)
            offset -= count
            source.seek(offset)
            parts = (source.read(count) + tail).split(b'\n')
            tail = parts.pop(0)
            for line in reversed(parts):
                if skipping:
                    skipping = False
                    continue
                if not line or len(line) > 2 * 1024 * 1024:
                    continue
                try:
                    record = json.loads(line)
                    if not isinstance(record, dict):
                        continue
                except (ValueError, UnicodeError):
                    continue
                if boundary is not None and not boundary:
                    boundary.update(record_boundary(record))
                if usage is not None and not usage and record.get('type') == 'PLANNER_RESPONSE':
                    usage.update({k:record[k] for k in ('input_tokens','output_tokens','cache_read_tokens','step_index') if type(record.get(k)) is int})
                if not saw_response and record.get('type') == 'PLANNER_RESPONSE':
                    saw_response = True
                    if record.get('status') == 'DONE' and not record.get('tool_calls'):
                        answer = record.get('content') or ''
                if record.get('type') == 'USER_INPUT':
                    if record.get('source') == 'SYSTEM_SDK':
                        injected_matches = injected_matches or user_text(record.get('content') or '') == requested_input
                        continue  # Hook context belongs to the same explicit input.
                    # Subagent prompts are USER_IMPLICIT; never rebind the root pane.
                    if record.get('source') != 'USER_EXPLICIT':
                        return None
                    if requested_input is not None and user_text(record.get('content') or '') != requested_input and not injected_matches:
                        return None
                    return record, answer
            if len(tail) > 2 * 1024 * 1024:
                tail = b''
                skipping = True
        if tail and not skipping:
            record = json.loads(tail)
            if boundary is not None and not boundary:
                boundary.update(record_boundary(record))
            if record.get('type') == 'USER_INPUT' and record.get('source') == 'USER_EXPLICIT':
                if requested_input is not None and user_text(record.get('content') or '') != requested_input and not injected_matches:
                    return None
                return record, answer
    return None


def matches_invocation(record, payload, boundary=None):
    # The first model call starts directly after the committed explicit input.
    # An older identical prompt must not supply the new task's native step ID.
    if payload.get('hookEventName') == 'PreInvocation' and payload.get('invocationNum') == 0:
        count = payload.get('initialNumSteps')
        return type(count) is int and (record.get('step_index') == count - 1 or (
            boundary is not None and boundary.get('step') == count - 1
            and boundary.get('type') == 'USER_INPUT' and boundary.get('source') == 'SYSTEM_SDK'))
    return True


def main():
    pane = os.environ.get('TMUX_PANE')
    if not pane:
        return
    sequence = time.clock_gettime_ns(time.CLOCK_MONOTONIC) // 1000
    payload = json.load(sys.stdin)
    conversation = str(uuid.UUID(payload['conversationId']))
    path = Path(payload['transcriptPath'])
    # The CLI supplies the full native log and its conversation's artifact root.
    artifact = Path(payload['artifactDirectoryPath']).resolve()
    if artifact.name != conversation or not path.is_absolute() or not path.resolve().is_relative_to(artifact):
        return
    usage = {}
    boundary = {}
    selected = current_turn(path, usage, boundary, requested_input=payload.get('lastUserInput'))
    if selected is None:
        return
    record, answer = selected
    if not matches_invocation(record, payload, boundary):
        return
    text = user_text(record.get('content') or '')
    index = record.get('step_index')
    if type(index) is not int or index < 0:
        return
    payload.update(nativeTurnID='step-' + str(index), input=text, answer=answer,
                   sourceSequence=sequence, nativeSubmittedAt=record.get('created_at'), nativeTranscriptTail=boundary)
    body = json.dumps({'plugin_id':'antigravity',
                       'context':{'TMUX_PANE':pane, 'CTRLX_INGRESS_ACK':'1', 'CTRLX_WORKFLOW_VERSION':'1'},
                       'payload':payload}).encode()
    if len(body) > 4 * 1024 * 1024:
        return
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
        connection.settimeout(5)
        connection.connect(SOCKET_PATH)
        connection.sendall(struct.pack('>I', len(body)) + body)
        connection.shutdown(socket.SHUT_WR)
        connection.recv(1)  # Keep ancestry available until the Host captures it.
    if payload.get('hookEventName') == 'PostInvocation' and usage and OTLP_ENDPOINT.startswith('http://127.0.0.1:'):
        attributes = [dict(key='event.name',value=dict(stringValue='antigravity.api_request')),dict(key='session.id',value=dict(stringValue=conversation)),dict(key='model',value=dict(stringValue=payload.get('modelName') or ''))]
        attributes += [dict(key=k,value=dict(intValue=max(0,usage[k]))) for k in ('input_tokens','output_tokens','cache_read_tokens') if k in usage]
        body = json.dumps(dict(resourceLogs=[dict(scopeLogs=[dict(logRecords=[dict(eventName='antigravity.api_request',attributes=attributes)])])])).encode()
        request = urllib.request.Request(OTLP_ENDPOINT+'/v1/logs',data=body,headers={'Content-Type':'application/json'})
        with urllib.request.urlopen(request,timeout=1) as response:
            response.read(128)


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
        print('CtrlX Antigravity hook: ' + str(error), file=sys.stderr)
