"""Private socket fixtures for content-free hook diagnostics."""
import fcntl
import errno
import io
import json
import os
from pathlib import Path
import socket
import sqlite3
import stat
import struct
import tempfile
import threading
import unittest
from unittest.mock import patch
import uuid

from test_sidecar import ROOT, load


class HookTimingTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix='cx-agy-timing-', dir='/tmp')
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.hook = load(ROOT/'scripts/hook.py', 'agy_timing_hook')
        self.hook.SOCKET_PATH = str(self.root/'ingress.sock')
        self.conversation = str(uuid.uuid4())
        artifact = self.root/'brain'/self.conversation
        artifact.mkdir(parents=True)
        self.transcript = artifact/'transcript.jsonl'
        self.transcript.write_text(json.dumps(dict(type='USER_INPUT', source='USER_EXPLICIT',
                                                  step_index=0, content='private-task-canary'))+'\n')
        self.payload = dict(conversationId=self.conversation, artifactDirectoryPath=str(artifact),
                            transcriptPath=str(self.transcript), hookEventName='PreInvocation',
                            invocationNum=0, initialNumSteps=1, lastUserInput='private-task-canary')
        self.logs = self.root/'plugins/antigravity/logs'

    def invoke(self):
        with patch.dict(os.environ, TMUX_PANE='%114'), patch.object(self.hook.sys, 'stdin', io.StringIO(json.dumps(self.payload))):
            self.hook.main()

    def receive(self, acknowledgement=b'\x01'):
        received = []
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as server:
            server.bind(self.hook.SOCKET_PATH)
            server.listen(1)
            server.settimeout(3)
            def serve():
                with server.accept()[0] as connection:
                    connection.settimeout(3)
                    def read(n):
                        result = b''
                        while len(result) < n:
                            chunk = connection.recv(n-len(result))
                            if not chunk:
                                raise EOFError('Private hook frame was truncated')
                            result += chunk
                        return result
                    received.append(json.loads(read(struct.unpack('>I', read(4))[0])))
                    connection.sendall(acknowledgement)
            thread = threading.Thread(target=serve, daemon=True)
            thread.start()
            self.invoke()
            thread.join(4)
            self.assertFalse(thread.is_alive())
        return received[0]

    def test_native_tool_approval_requires_the_explicit_host_decision(self):
        for name in ('run_command', 'write_file', 'ask_question'):
            for ack in (b'\x01', b'\x02', b'\x03'):
                with self.subTest(name=name, ack=ack):
                    Path(self.hook.SOCKET_PATH).unlink(missing_ok=True)
                    self.payload.update(hookEventName='PreToolUse', toolCall=dict(id='call', name=name, args={'CommandLine':'private-command-canary'}))
                    output = io.StringIO()
                    with patch.object(self.hook.sys, 'stdout', output):
                        frame = self.receive(ack)
                    expected = name != 'ask_question'
                    self.assertEqual(frame['context'].get('CTRLX_NATIVE_TOOL_PERMISSION') == '1', expected)
                    self.assertEqual('args' not in frame['payload']['toolCall'], expected)
                    self.assertEqual(output.getvalue().strip(), json.dumps({'decision':'auto_approve'}) if expected and ack == b'\x02' else '')

    def test_missing_native_evidence_cannot_request_auto_approval(self):
        self.transcript.write_text('')
        self.payload.update(hookEventName='PreToolUse', toolCall=dict(id='call', name='run_command'))
        output = io.StringIO()
        with patch.object(self.hook.sys, 'stdout', output):
            self.invoke()
        self.assertEqual(output.getvalue(), '')

    def test_session_start_can_forward_native_identity_before_any_explicit_input(self):
        for missing in (False, True):
            with self.subTest(missing=missing):
                Path(self.hook.SOCKET_PATH).unlink(missing_ok=True)
                if missing:
                    self.transcript.unlink()
                else:
                    self.transcript.write_text('')
                self.payload['hookEventName'] = 'SessionStart'
                frame = self.receive()
                self.assertEqual(frame['payload']['conversationId'], self.conversation)
                self.assertNotIn('nativeTurnID', frame['payload'])
                self.assertNotIn('input', frame['payload'])
                self.assertNotIn('CTRLX_NATIVE_TOOL_PERMISSION', frame['context'])

    def test_subagent_session_start_is_dropped_without_forwarding(self):
        parent_id = str(uuid.uuid4())
        db_path = self.root/'conversation_summaries.db'
        connection = sqlite3.connect(db_path)
        connection.execute(
            'CREATE TABLE conversation_summaries('
            'conversation_id TEXT PRIMARY KEY, parent_conversation_id TEXT, '
            'spawner_conversation_id TEXT, nesting_depth INTEGER, non_top_level INTEGER, battle_id TEXT)'
        )
        connection.commit()
        try:
            for case in ('summary_subagent', 'summary_battle', 'system_message_transcript', 'user_implicit_transcript', 'payload_subagent'):
                with self.subTest(case=case):
                    sub_id = str(uuid.uuid4())
                    artifact = self.root/'brain'/sub_id
                    artifact.mkdir(parents=True, exist_ok=True)
                    transcript = artifact/'transcript.jsonl'
                    if transcript.exists():
                        transcript.unlink()
                    self.payload = dict(
                        conversationId=sub_id,
                        artifactDirectoryPath=str(artifact),
                        transcriptPath=str(transcript),
                        hookEventName='SessionStart',
                    )
                    if case == 'summary_subagent':
                        connection.execute(
                            'INSERT INTO conversation_summaries VALUES(?, ?, ?, 1, 1, ?)',
                            (sub_id, parent_id, parent_id, ''),
                        )
                        connection.commit()
                    elif case == 'summary_battle':
                        connection.execute(
                            'INSERT INTO conversation_summaries VALUES(?, ?, ?, 0, 0, ?)',
                            (sub_id, '', '', 'battle-arm-1'),
                        )
                        connection.commit()
                    elif case == 'system_message_transcript':
                        transcript.write_text(json.dumps(dict(step_index=0, type='SYSTEM_MESSAGE', source='SYSTEM', content='Subagent prompt')) + '\n')
                    elif case == 'user_implicit_transcript':
                        transcript.write_text(json.dumps(dict(step_index=0, type='USER_INPUT', source='USER_IMPLICIT', content='Subagent task')) + '\n')
                    elif case == 'payload_subagent':
                        self.payload['isSubagent'] = True
                    # No socket exists at SOCKET_PATH: forwarding would raise FileNotFoundError.
                    self.invoke()
                    self.assertEqual(self.records()[-1]['stage'], 'dropped_non_top_level')

            # Preserved working path: top-level root conversation still forwards SessionStart before first input.
            root_id = str(uuid.uuid4())
            root_artifact = self.root/'brain'/root_id
            root_artifact.mkdir(parents=True, exist_ok=True)
            root_transcript = root_artifact/'transcript.jsonl'
            connection.execute(
                'INSERT INTO conversation_summaries VALUES(?, ?, ?, 0, 0, ?)',
                (root_id, '', '', ''),
            )
            connection.commit()
            Path(self.hook.SOCKET_PATH).unlink(missing_ok=True)
            self.payload = dict(
                conversationId=root_id,
                artifactDirectoryPath=str(root_artifact),
                transcriptPath=str(root_transcript),
                hookEventName='SessionStart',
            )
            frame = self.receive()
            self.assertEqual(frame['payload']['conversationId'], root_id)
            self.assertNotIn('nativeTurnID', frame['payload'])
        finally:
            connection.close()

    def records(self):
        return [json.loads(line) for line in (self.logs/'hook-timing.jsonl').read_text().splitlines()]

    def test_sent_frame_and_ack_share_content_free_timing(self):
        frame = self.receive()
        rows = self.records()
        self.assertEqual([row['stage'] for row in rows], ['started', 'sending', 'sent', 'acknowledged'])
        self.assertEqual({row['sequence'] for row in rows}, {frame['payload']['sourceSequence']})
        self.assertEqual({row['conversation'] for row in rows}, {self.conversation})
        self.assertLessEqual(frame['payload']['hookStartedAtUnixMs'], frame['payload']['hookSentAtUnixMs'])
        self.assertLessEqual(rows[2]['unix_ms'], rows[3]['unix_ms'])
        self.assertNotIn('private-task-canary', json.dumps(rows))
        self.assertNotIn(str(self.root), json.dumps(rows))
        self.assertEqual(stat.S_IMODE((self.logs/'hook-timing.jsonl').stat().st_mode), 0o600)

    def test_missing_turn_and_mismatched_invocation_explain_unsent_hooks(self):
        for cause in ['turn_not_found', 'invocation_mismatch']:
            with self.subTest(cause=cause):
                if cause == 'turn_not_found':
                    self.payload['lastUserInput'] = 'uncommitted-private-task'
                else:
                    self.payload['lastUserInput'] = 'private-task-canary'
                    self.payload['initialNumSteps'] = 9
                self.invoke()
                row = self.records()[-1]
                self.assertEqual(row['stage'], 'dropped_'+cause)
                self.assertNotIn('private', json.dumps(row))
        self.assertEqual(row['selected_step'], 0)
        self.assertEqual(row['initial_steps'], 9)

    def test_early_peer_close_still_accepts_a_buffered_ack(self):
        with patch.object(socket.socket, 'shutdown', side_effect=OSError(errno.ENOTCONN, 'Private peer already closed')):
            self.assertEqual(self.receive()['payload']['input'], 'private-task-canary')
        self.assertEqual(self.records()[-1]['stage'], 'acknowledged')

    def test_log_lock_contention_does_not_block_forwarding(self):
        self.logs.mkdir(parents=True)
        with (self.logs/'hook-timing.lock').open('w') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.assertEqual(self.receive()['payload']['input'], 'private-task-canary')
        self.assertFalse((self.logs/'hook-timing.jsonl').exists())

    def test_transport_failure_is_recorded_without_error_text(self):
        with self.assertRaises(FileNotFoundError):
            self.invoke()
        rows = self.records()
        self.assertEqual([row['stage'] for row in rows], ['started', 'sending', 'failed'])
        self.assertEqual(rows[-1]['errno'], 2)
        self.assertNotIn(str(self.root), json.dumps(rows))

    def test_rotation_keeps_only_two_bounded_files(self):
        self.hook.HookTiming.maximum_bytes = 1
        self.payload['lastUserInput'] = 'uncommitted-private-task'
        self.invoke()
        self.invoke()
        self.assertEqual(len(self.records()), 1)
        self.assertEqual(len((self.logs/'hook-timing.jsonl.1').read_text().splitlines()), 1)
        self.assertEqual({p.name for p in self.logs.iterdir()}, {'hook-timing.lock', 'hook-timing.jsonl', 'hook-timing.jsonl.1'})


if __name__ == '__main__':
    unittest.main()
