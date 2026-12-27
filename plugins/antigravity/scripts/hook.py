#!/usr/bin/env python3
"""Antigravity CLI hook → CtrlX. Never writes Antigravity's transcript."""
import hashlib
import fcntl
import errno
import json
import os
from pathlib import Path
import socket
import sqlite3
import struct
import sys
import time
import uuid
import urllib.request

SOCKET_PATH = '__CTRLX_INGRESS_SOCK__'
OTLP_ENDPOINT = '__CTRLX_OTLP_ENDPOINT__'


class HookTiming:
    """Content-free, bounded diagnostics; never block a hook on another writer."""
    maximum_bytes = 1024 * 1024

    def __init__(self, pane, sequence):
        self.started = time.time_ns() // 1_000_000
        self.sequence = sequence
        self.fields = dict(sequence=sequence)
        if pane.startswith('%') and pane[1:].isdigit() and len(pane) <= 21:
            self.fields['pane'] = pane

    def record(self, stage, **numbers):
        now = time.time_ns() // 1_000_000
        row = dict(self.fields, stage=stage, unix_ms=now,
                   elapsed_ms=(time.clock_gettime_ns(time.CLOCK_MONOTONIC)//1000-self.sequence)//1000)
        row.update({key:value for key,value in numbers.items() if type(value) is int and 0 <= value < 2**63})
        try:
            directory = Path(SOCKET_PATH).parent/'plugins/antigravity/logs'
            directory.mkdir(parents=True, exist_ok=True, mode=0o700)
            lock = os.open(directory/'hook-timing.lock', os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW, 0o600)
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                path = directory/'hook-timing.jsonl'
                if path.exists() and path.stat().st_size >= self.maximum_bytes:
                    path.replace(directory/'hook-timing.jsonl.1')
                output = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW, 0o600)
                try:
                    os.fchmod(output, 0o600)
                    os.write(output, (json.dumps(row, separators=(',', ':'))+'\n').encode())
                finally:
                    os.close(output)
            finally:
                os.close(lock)
        except OSError:
            return  # Logging failures/lock contention must not delay native execution.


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
                    tool_calls = record.get('tool_calls')
                    truncated = record.get('truncated_fields')
                    valid_tools = tool_calls is None or (isinstance(tool_calls, list) and not tool_calls)
                    valid_truncated = truncated is None or (isinstance(truncated, list) and all(type(item) is str for item in truncated))
                    if (record.get('status') == 'DONE' and valid_tools and valid_truncated
                            and 'content' not in (truncated or ()) and 'tool_calls' not in (truncated or ())):
                        content = record.get('content')
                        if content is None or isinstance(content, str):
                            answer = content or ''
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


NON_TOP_LEVEL_COLUMNS = (
    'parent_conversation_id',
    'spawner_conversation_id',
    'nesting_depth',
    'non_top_level',
    'battle_id',
)


def is_non_top_level_conversation(artifact, conversation, payload):
    if payload.get('isSubagent') is True:
        return True
    for key in ('parentConversationId', 'spawnerConversationId'):
        value = payload.get(key)
        if isinstance(value, str) and value.strip():
            return True
    database = artifact.parent.parent/'conversation_summaries.db'
    if not database.is_file():
        return False
    connection = None
    try:
        try:
            connection = sqlite3.connect(database.as_uri()+'?mode=rw', uri=True, timeout=0)
            connection.execute('PRAGMA query_only=ON')
        except sqlite3.OperationalError:
            if connection is not None:
                connection.close()
            connection = sqlite3.connect(database.as_uri()+'?mode=ro', uri=True, timeout=0)
        columns = [
            row[1] for row in connection.execute('PRAGMA table_info(conversation_summaries)').fetchall()
            if row[1] in NON_TOP_LEVEL_COLUMNS
        ]
        if not columns:
            return False
        query = 'SELECT ' + ','.join(columns) + ' FROM conversation_summaries WHERE LOWER(conversation_id)=LOWER(?)'
        row = connection.execute(query, (conversation,)).fetchone()
        if not row:
            return False
        for name, value in zip(columns, row):
            if name in ('parent_conversation_id', 'spawner_conversation_id', 'battle_id'):
                if isinstance(value, str) and value.strip():
                    return True
            elif value:
                try:
                    if int(value) > 0:
                        return True
                except (TypeError, ValueError):
                    if isinstance(value, str) and value.strip().lower() in ('true', '1', 'yes'):
                        return True
        return False
    except (OSError, ValueError, sqlite3.Error):
        return False
    finally:
        if connection is not None:
            connection.close()


def forward(pane, sequence, timing):
    payload = json.load(sys.stdin)
    conversation = str(uuid.UUID(payload['conversationId']))
    timing.fields['conversation'] = conversation
    event = payload.get('hookEventName')
    if event in ('SessionStart', 'PreInvocation', 'PostInvocation', 'Stop', 'PreToolUse', 'PostToolUse'):
        timing.fields['hook'] = event
    timing.record('started', started_unix_ms=timing.started,
                  invocation=payload.get('invocationNum'), initial_steps=payload.get('initialNumSteps'))
    path = Path(payload['transcriptPath'])
    # The CLI supplies the full native log and its conversation's artifact root.
    artifact = Path(payload['artifactDirectoryPath']).resolve()
    if artifact.name != conversation or not path.is_absolute() or not path.resolve().is_relative_to(artifact):
        timing.record('dropped_invalid_artifact')
        return
    usage = {}
    boundary = {}
    try:
        selected = current_turn(path, usage, boundary, requested_input=payload.get('lastUserInput'))
    except FileNotFoundError:
        if event != 'SessionStart':
            raise
        selected = None
    if selected is None and event != 'SessionStart':
        timing.record('dropped_turn_not_found', tail_step=boundary.get('step'))
        return
    if event == 'SessionStart':
        if (selected is None and boundary) or is_non_top_level_conversation(artifact, conversation, payload):
            timing.record('dropped_non_top_level', tail_step=boundary.get('step'))
            return
    index = None
    if selected is not None:
        record, answer = selected
        if not matches_invocation(record, payload, boundary):
            timing.record('dropped_invocation_mismatch', selected_step=record.get('step_index'),
                          tail_step=boundary.get('step'), initial_steps=payload.get('initialNumSteps'))
            return
        index = record.get('step_index')
        if type(index) is not int or index < 0:
            timing.record('dropped_invalid_step')
            return
        payload.update(nativeTurnID='step-' + str(index), input=user_text(record.get('content') or ''), answer=answer,
                       nativeSubmittedAt=record.get('created_at'), nativeTranscriptTail=boundary)
    sent = time.time_ns() // 1_000_000
    payload.update(sourceSequence=sequence,
                   hookStartedAtUnixMs=timing.started, hookSentAtUnixMs=sent)
    context = {'TMUX_PANE':pane, 'CTRLX_INGRESS_ACK':'1', 'CTRLX_WORKFLOW_VERSION':'1'}
    # Forward loopback ConversationService credentials over the private ingress
    # socket only (memory-only in Host; never logged or written to disk).
    ls_addr = (os.environ.get('ANTIGRAVITY_LS_ADDRESS') or '').strip()
    ls_csrf = (os.environ.get('ANTIGRAVITY_CSRF_TOKEN') or '').strip()
    if ls_addr and ls_csrf and (ls_addr.startswith('127.0.0.1:') or ls_addr.startswith('localhost:') or ls_addr.startswith('[::1]:')):
        context['CTRLX_AGY_LS_ADDRESS'] = ls_addr
        context['CTRLX_AGY_CSRF_TOKEN'] = ls_csrf
    call = payload.get('toolCall')
    native_permission = (event == 'PreToolUse' and isinstance(call, dict)
                         and isinstance(call.get('id'), str) and bool(call['id'])
                         and isinstance(call.get('name'), str) and bool(call['name'])
                         and call['name'] != 'ask_question')
    if event == 'PostToolUse' and isinstance(call, dict) and call.get('name') != 'ask_question':
        payload['toolCall'] = {'id':call.get('id'), 'name':call.get('name')}
        payload.pop('toolResult', None)
    if native_permission:
        context['CTRLX_NATIVE_TOOL_PERMISSION'] = '1'
        payload['toolCall'] = {'id':call['id'], 'name':call['name']}
    body = json.dumps({'plugin_id':'antigravity',
                       'context':context,
                       'payload':payload}).encode()
    if len(body) > 4 * 1024 * 1024:
        timing.record('dropped_oversized_frame')
        return
    timing.record('sending', selected_step=index, sent_unix_ms=sent)
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
        connection.settimeout(5)
        connection.connect(SOCKET_PATH)
        connection.sendall(struct.pack('>I', len(body)) + body)
        try:
            connection.shutdown(socket.SHUT_WR)
        except OSError as error:
            if error.errno != errno.ENOTCONN:
                raise
            # A peer may close immediately after sending a still-buffered ACK.
        timing.record('sent')
        ack = connection.recv(1)
        timing.record('acknowledged' if ack in (b'\x01', b'\x02') else 'ack_missing')
    if native_permission and ack == b'\x02':
        timing.record('auto_approved')
        print(json.dumps({'decision':'auto_approve'}))
    if payload.get('hookEventName') == 'PostInvocation' and usage and OTLP_ENDPOINT.startswith('http://127.0.0.1:'):
        attributes = [dict(key='event.name',value=dict(stringValue='antigravity.api_request')),dict(key='session.id',value=dict(stringValue=conversation)),dict(key='model',value=dict(stringValue=payload.get('modelName') or ''))]
        attributes += [dict(key=k,value=dict(intValue=max(0,usage[k]))) for k in ('input_tokens','output_tokens','cache_read_tokens') if k in usage]
        body = json.dumps(dict(resourceLogs=[dict(scopeLogs=[dict(logRecords=[dict(eventName='antigravity.api_request',attributes=attributes)])])])).encode()
        request = urllib.request.Request(OTLP_ENDPOINT+'/v1/logs',data=body,headers={'Content-Type':'application/json'})
        with urllib.request.urlopen(request,timeout=1) as response:
            response.read(128)


def main():
    pane = os.environ.get('TMUX_PANE')
    if not pane:
        return
    sequence = time.clock_gettime_ns(time.CLOCK_MONOTONIC) // 1000
    timing = HookTiming(pane, sequence)
    try:
        forward(pane, sequence, timing)
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
        timing.record('failed', errno=error.errno if isinstance(error, OSError) else None)
        raise


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
        print('CtrlX Antigravity hook: ' + str(error), file=sys.stderr)
