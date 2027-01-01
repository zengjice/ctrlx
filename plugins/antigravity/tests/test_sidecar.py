import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import sqlite3
from unittest.mock import patch
import unittest

ROOT = Path(__file__).resolve().parents[1]


def load(path, name):
    loader = importlib.machinery.SourceFileLoader(name, str(path))
    spec = importlib.util.spec_from_loader(name, loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


class AntigravityTests(unittest.TestCase):
    def setUp(self):
        self.sidecar = load(ROOT/'bin/sidecar', 'agy_sidecar')
        self.bridge = load(ROOT/'scripts/hook.py', 'agy_hook')
        self.results = []
        self.sidecar.respond = lambda i,r: self.results.append(r)

    def translate(self, event, **values):
        self.sidecar.handle_translate_event(1, dict(context={'TMUX_PANE':'%1','CTRLX_INGRESS_ACK':'1','CTRLX_WORKFLOW_VERSION':'1'}, payload=dict(hookEventName=event, conversationId='conversation', nativeTurnID='step-0', transcriptPath='/native/log.jsonl', input='Task', **values)))
        return self.results[-1]

    def test_native_launch_options_are_validated_and_do_not_change_the_cli_profile(self):
        self.sidecar.handle_apply_settings(1, {'settings':{'native_mode':'plan','native_agent':'developer'}})
        self.sidecar.handle_command_for_launch(2,{})
        self.assertEqual(self.results[-1]['args'][-4:], ['--mode','plan','--agent','developer'])
        self.sidecar.handle_apply_settings(3, {'settings':{'native_mode':'unsupported'}})
        self.assertIn('error',self.results[-1])
        self.assertEqual(self.sidecar.SETTINGS['native_mode'],'plan')

    def test_native_authentication_accepts_only_supported_selectors_without_keys(self):
        self.sidecar.handle_apply_settings(1, {'settings':{'native_authentication':'gemini'}})
        self.assertIn('applied', self.results[-1])
        self.sidecar.handle_apply_settings(2, {'settings':{'native_authentication':'arbitrary-endpoint'}})
        self.assertEqual(self.results[-1]['error']['field'], 'native_authentication')
        self.assertEqual(self.sidecar.SETTINGS['native_authentication'], 'gemini')
        self.sidecar.handle_apply_settings(3, {'settings':{'native_authentication':'adc'}})
        self.assertIn('applied', self.results[-1])
        self.sidecar.handle_command_for_launch(4, {})
        self.assertNotIn('GEMINI_API_KEY', self.results[-1]['env'])

    def test_session_start_without_a_turn_is_identity_only_and_preserves_questions(self):
        self.translate('PreToolUse', toolCall=dict(id='pending', name='ask_question', args=dict(questions=[dict(question='Which?')])))
        self.sidecar.handle_translate_event(2, dict(context={'TMUX_PANE':'%1','CTRLX_INGRESS_ACK':'1','CTRLX_WORKFLOW_VERSION':'1'},
                                                  payload=dict(hookEventName='SessionStart',conversationId='conversation',transcriptPath='/native/new.jsonl',sourceSequence=1)))
        event=self.results[-1]
        self.assertTrue(event['conversationStarted'])
        self.assertEqual(event['workflowBridgeVersion'],1)
        for field in ('workflow','state','resolvedQuestionIDs','allQuestionsResolved','notification'):
            self.assertNotIn(field,event)
        self.assertIn('%1',self.sidecar.QUESTIONS)

    def test_subagent_session_start_is_ignored_while_top_level_root_starts_conversation(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)/'antigravity-cli'
            parent_id = 'f1ba20e4-7492-40c0-89d4-93f9096a82e1'
            sub_id = '5ef5a0a4-969d-4da8-a0c7-6d8db60efe42'
            battle_id = 'a1111111-1111-4111-8111-111111111111'
            for cid in (parent_id, sub_id, battle_id):
                (root/'brain'/cid).mkdir(parents=True, exist_ok=True)
            connection = sqlite3.connect(root/'conversation_summaries.db')
            connection.execute(
                'CREATE TABLE conversation_summaries('
                'conversation_id TEXT PRIMARY KEY, parent_conversation_id TEXT, '
                'spawner_conversation_id TEXT, nesting_depth INTEGER, non_top_level INTEGER, battle_id TEXT)'
            )
            connection.execute('INSERT INTO conversation_summaries VALUES(?, ?, ?, 0, 0, ?)', (parent_id, '', '', ''))
            connection.execute('INSERT INTO conversation_summaries VALUES(?, ?, ?, 1, 1, ?)', (sub_id, parent_id, parent_id, ''))
            connection.execute('INSERT INTO conversation_summaries VALUES(?, ?, ?, 0, 0, ?)', (battle_id, '', '', 'battle-1'))
            connection.commit()
            connection.close()

            for cid, turn in ((sub_id, None), (sub_id, 'step-0'), (battle_id, None)):
                with self.subTest(cid=cid, turn=turn):
                    payload = dict(
                        hookEventName='SessionStart',
                        conversationId=cid,
                        artifactDirectoryPath=str(root/'brain'/cid),
                        transcriptPath=str(root/'brain'/cid/'transcript.jsonl'),
                        sourceSequence=2,
                    )
                    if turn is not None:
                        payload['nativeTurnID'] = turn
                    self.sidecar.handle_translate_event(
                        1,
                        dict(context={'TMUX_PANE':'%87', 'CTRLX_INGRESS_ACK':'1', 'CTRLX_WORKFLOW_VERSION':'1'}, payload=payload),
                    )
                    self.assertIsNone(self.results[-1])

            # Preserved working path: top-level root SessionStart still sets conversationStarted.
            self.sidecar.handle_translate_event(
                2,
                dict(
                    context={'TMUX_PANE':'%87', 'CTRLX_INGRESS_ACK':'1', 'CTRLX_WORKFLOW_VERSION':'1'},
                    payload=dict(
                        hookEventName='SessionStart',
                        conversationId=parent_id,
                        artifactDirectoryPath=str(root/'brain'/parent_id),
                        transcriptPath=str(root/'brain'/parent_id/'transcript.jsonl'),
                        sourceSequence=3,
                    ),
                ),
            )
            event = self.results[-1]
            self.assertIsNotNone(event)
            self.assertEqual(event['sessionID'], parent_id)
            self.assertTrue(event['conversationStarted'])

    def test_recent_projects_are_read_from_the_native_summary_without_a_hook_cache(self):
        with tempfile.TemporaryDirectory() as tmp:
            home=Path(tmp);project=home/'project';project.mkdir()
            database=home/'.gemini/antigravity-cli/conversation_summaries.db'
            database.parent.mkdir(parents=True)
            c=sqlite3.connect(database)
            c.execute('CREATE TABLE conversation_summaries(workspace_uris,last_modified_time,nesting_depth,killed)')
            c.execute('INSERT INTO conversation_summaries VALUES(?,?,0,0)',(json.dumps([project.as_uri()]),'2026-12-08 15:00:00+00:00'))
            c.commit();c.close()
            with patch.object(self.sidecar.Path,'home',return_value=home): self.sidecar.refresh_native_projects()
            self.assertIn(str(project),self.sidecar.PROJECTS)
            c=sqlite3.connect(database)
            self.assertEqual(c.execute('select count(*) from conversation_summaries').fetchone()[0],1)
            c.close()

    def test_submission_is_one_per_real_input_not_per_invocation(self):
        first = self.translate('PreInvocation')
        second = self.translate('PreInvocation')
        self.assertEqual(first['workflow']['text'], 'Task')
        self.assertFalse(first['workflow']['hasPendingWork'])
        self.assertNotIn('workflow', second)
        self.assertEqual(first['appActions'], [])
        self.assertEqual(first['workflowBridgeVersion'], 1)

    def test_question_notifies_once_without_creating_an_unverified_response_form(self):
        call = dict(id='call-1', name='ask_question', args=dict(questions=[dict(question='Which approach?', options=['One','Two'])]))
        event = self.translate('PreToolUse', toolCall=call)
        self.assertEqual(event['notification'], dict(title='Antigravity wants answers', body='Which approach?',
                         isQuestion=True, questionID='conversation:step-0:call-1', kind='question'))
        self.assertEqual(event['appActions'], [])
        self.assertEqual(event['workflowBridgeVersion'], 1)
        self.assertNotIn('state', event)
        self.assertNotIn('workflow', event)
        self.assertIsNone(self.translate('PreToolUse', toolCall=call))
        resolved = self.translate('PostToolUse', toolCall=dict(id='call-1', name='ask_question'))
        self.assertEqual(resolved['resolvedQuestionIDs'], ['conversation:step-0:call-1'])
        self.assertNotIn('notification', resolved)

    def test_question_resolution_is_call_specific_even_after_a_sidecar_restart(self):
        for call_id in ('first','second'):
            self.translate('PreToolUse', toolCall=dict(id=call_id, name='ask_question', args=dict(questions=[dict(question='Same question')])) )
        first = self.translate('PostToolUse', toolCall=dict(id='first', name='ask_question'))
        self.assertEqual(first['resolvedQuestionIDs'], ['conversation:step-0:first'])
        self.assertEqual(self.sidecar.QUESTIONS['%1'], {'conversation:step-0:second'})
        self.sidecar.QUESTIONS.clear()
        second = self.translate('PostToolUse', toolCall=dict(id='second', name='ask_question'))
        self.assertEqual(second['resolvedQuestionIDs'], ['conversation:step-0:second'])

    def test_questions_are_cleared_on_continuation_or_confirmed_end_not_pending_work(self):
        for ending in ('SessionStart','PreInvocation','Stop'):
            with self.subTest(ending=ending):
                self.translate('PreToolUse', toolCall=dict(id='pending', name='ask_question', args=dict(questions=[dict(question='Which?')])) )
                waiting = self.translate('Stop', fullyIdle=False, terminationReason='NO_TOOL_CALL')
                self.assertNotIn('resolvedQuestionIDs', waiting)
                self.assertNotIn('allQuestionsResolved', waiting)
                with patch.object(self.sidecar,'settled_stop',return_value=True):
                    event = self.translate(ending, fullyIdle=True, terminationReason='NO_TOOL_CALL', answer='Final')
                self.assertEqual(event['resolvedQuestionIDs'], ['conversation:step-0:pending'])
                self.assertTrue(event['allQuestionsResolved'])
                self.assertNotIn('%1', self.sidecar.QUESTIONS)

    def test_restart_with_a_lost_tool_completion_still_clears_questions(self):
        for ending in ('PreInvocation','Stop'):
            with self.subTest(ending=ending):
                self.translate('PreToolUse', toolCall=dict(id='lost', name='ask_question', args=dict(questions=[dict(question='Which?')])))
                self.assertTrue(self.results[-1]['notification']['isQuestion'])
                self.sidecar = load(ROOT/'bin/sidecar', 'agy_restarted')
                self.sidecar.respond = lambda i,r: self.results.append(r)
                self.assertEqual(self.sidecar.QUESTIONS, {})
                with patch.object(self.sidecar,'settled_stop',return_value=False):
                    self.assertIsNone(self.translate('Stop', fullyIdle=True, terminationReason='NO_TOOL_CALL', answer='Still unverified'))
                waiting = self.translate('Stop', fullyIdle=False, terminationReason='NO_TOOL_CALL')
                self.assertNotIn('allQuestionsResolved', waiting)
                with patch.object(self.sidecar,'settled_stop',return_value=True):
                    resolved = self.translate(ending, fullyIdle=True, terminationReason='NO_TOOL_CALL', answer='Final')
                self.assertTrue(resolved['allQuestionsResolved'])
                self.assertNotIn('resolvedQuestionIDs', resolved)

    def test_only_valid_native_questions_create_attention(self):
        for call in (dict(id='x',name='run_command'), dict(name='ask_question'),
                     dict(id='x',name='ask_question',args=dict(questions=[])),
                     dict(id='x',name='ask_question',args=dict(questions=[dict(question=' ')])),
                     dict(id='x',name='ask_question',args='invalid')):
            with self.subTest(call=call):
                self.assertIsNone(self.translate('PreToolUse',toolCall=call))
        self.assertEqual(self.sidecar.QUESTIONS,{})

    def test_native_permission_query_has_identity_but_no_form_or_question(self):
        context = {'TMUX_PANE':'%1','CTRLX_INGRESS_ACK':'1','CTRLX_WORKFLOW_VERSION':'1',
                   'CTRLX_NATIVE_TOOL_PERMISSION':'1'}
        for name in ('run_command','write_file'):
            self.sidecar.handle_translate_event(1, dict(context=context, payload=dict(
                hookEventName='PreToolUse', conversationId='conversation', nativeTurnID='step-0',
                transcriptPath='/native/log.jsonl', input='Task', toolCall=dict(id='call',name=name))))
            result = self.results[-1]
            self.assertEqual((result['sessionID'],result['tmuxPane']),('conversation','%1'))
            for key in ('state','notification','workflow'):
                self.assertNotIn(key,result)
            self.assertEqual(result['appActions'],[])

    def test_multi_question_notification_is_numbered_and_bounded(self):
        event = self.translate('PreToolUse', toolCall=dict(id='multi',name='ask_question',
                               args=dict(questions=[dict(question='First?'),dict(question='中文'*400)])))
        self.assertTrue(event['notification']['body'].startswith('2 questions: First? · 中文'))
        self.assertEqual(len(event['notification']['body']),360)

    def test_pending_work_never_notifies_or_finishes(self):
        event = self.translate('Stop', fullyIdle=False, terminationReason='NO_TOOL_CALL', answer='Proposal')
        self.assertEqual(event['state'], {'working':{}})
        self.assertTrue(event['workflow']['hasPendingWork'])
        self.assertNotIn('notification', event)

    def test_failure_and_final_stop(self):
        with patch.object(self.sidecar,'settled_stop',return_value=True):
            failed = self.translate('Stop', fullyIdle=True, terminationReason='USER_CANCELED', error='Interrupted')
        self.assertEqual(failed['workflow']['kind'], 'interrupted')
        self.assertEqual(failed['workflow']['text'], 'Interrupted')
        with patch.object(self.sidecar,'settled_stop',return_value=True):
            success = self.translate('Stop', fullyIdle=True, terminationReason='NO_TOOL_CALL', answer='Final')
        self.assertEqual(success['workflow']['kind'], 'stopCandidate')
        self.assertEqual(success['workflow']['text'], 'Final')
        self.assertEqual(success['notification']['kind'], 'replyEnded')

    def test_failure_also_waits_for_the_final_hook_decision(self):
        for fully_idle in (False,True):
            with patch.object(self.sidecar,'settled_stop',return_value=False) as verify:
                self.assertIsNone(self.translate('Stop',fullyIdle=fully_idle,terminationReason='ERROR',error='Retryable error'))
                verify.assert_called_once()
            with patch.object(self.sidecar,'settled_stop',return_value=True):
                failed=self.translate('Stop',fullyIdle=fully_idle,terminationReason='ERROR',error='Final error')
                self.assertEqual(failed['workflow']['kind'],'failed')
                self.assertEqual(failed['notification']['kind'],'failed')
                self.assertFalse(failed['workflow']['hasPendingWork'])
                self.assertIn('doneWorking',failed['state'])

    def test_terminal_native_error_is_verified_after_hooks_finish(self):
        with tempfile.TemporaryDirectory() as temporary:
            root=Path(temporary)
            artifact=root/'brain'/'conversation'
            artifact.mkdir(parents=True)
            file=artifact/'transcript.jsonl'
            user=dict(step_index=0,type='USER_INPUT',source='USER_EXPLICIT',content='Task')
            file.write_text(json.dumps(user)+'\n')
            connection=sqlite3.connect(root/'conversation_summaries.db')
            connection.execute('CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time)')
            connection.execute('INSERT INTO conversation_summaries VALUES(?,?,?,?,?)',('conversation','CASCADE_RUN_STATUS_RUNNING',1,0,'first'))
            connection.commit()
            (root/'conversations').mkdir()
            native=sqlite3.connect(root/'conversations/conversation.db')
            native.execute('CREATE TABLE steps(idx,step_type,status,step_payload)')
            native.execute('INSERT INTO steps VALUES(?,?,?,?)',(1,17,3,b'Agent execution terminated: Private fixture error'))
            native.commit()
            payload=dict(hookEventName='Stop',conversationId='conversation',nativeTurnID='step-0',transcriptPath=str(file),artifactDirectoryPath=str(artifact),fullyIdle=True,terminationReason='ERROR',error='Private fixture error',answer='',input='Task',nativeTranscriptTail=self.bridge.record_boundary(user))
            def emit():
                self.sidecar.handle_translate_event(1,dict(context={'TMUX_PANE':'%1','CTRLX_INGRESS_ACK':'1','CTRLX_WORKFLOW_VERSION':'1'},payload=payload))
                return self.results[-1]
            self.assertIsNone(emit())
            connection.execute("UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_IDLE',not_fully_idle=0,step_count=1")
            connection.commit()
            self.assertIsNone(emit())
            connection.execute("UPDATE conversation_summaries SET step_count=2")
            connection.commit()
            self.assertEqual(emit()['workflow']['text'],'Private fixture error')
            native.execute('UPDATE steps SET step_payload=?',(b'Different failure',))
            native.commit()
            self.assertIsNone(emit())
            native.execute('UPDATE steps SET step_payload=?',(b'Private fixture error',))
            native.commit()
            file.write_text(file.read_text()+json.dumps(dict(step_index=2,type='SYSTEM_MESSAGE',content='Hook continued'))+'\n')
            self.assertIsNone(emit())
            native.close()
            connection.close()

    def test_stop_waits_for_native_idle_and_the_same_final_step(self):
        with tempfile.TemporaryDirectory() as temporary:
            root=Path(temporary)
            artifact=root/'brain'/'conversation'
            artifact.mkdir(parents=True)
            file=artifact/'transcript.jsonl'
            user=dict(step_index=0,type='USER_INPUT',source='USER_EXPLICIT',content='Task')
            first=dict(step_index=1,type='PLANNER_RESPONSE',status='DONE',content='Same answer')
            def write(rows): file.write_text(''.join(json.dumps(r)+'\n' for r in rows))
            write([user,first])
            connection=sqlite3.connect(root/'conversation_summaries.db')
            connection.execute('CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time)')
            connection.execute('INSERT INTO conversation_summaries VALUES(?,?,?,?,?)',('conversation','CASCADE_RUN_STATUS_RUNNING',1,2,'first'))
            connection.commit()
            payload=dict(hookEventName='Stop',conversationId='conversation',nativeTurnID='step-0',transcriptPath=str(file),artifactDirectoryPath=str(artifact),fullyIdle=True,terminationReason='NO_TOOL_CALL',answer='Same answer',input='Task',nativeTranscriptTail=self.bridge.record_boundary(first))
            def emit():
                self.sidecar.handle_translate_event(1,dict(context={'TMUX_PANE':'%1','CTRLX_INGRESS_ACK':'1','CTRLX_WORKFLOW_VERSION':'1'},payload=payload))
                return self.results[-1]
            self.assertIsNone(emit())  # Another hook can still continue.
            connection.execute("UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_IDLE',not_fully_idle=0,step_count=0")
            connection.commit()
            self.assertIsNone(emit())  # A prior cached idle is insufficient.
            connection.execute('UPDATE conversation_summaries SET step_count=2')
            connection.commit()
            self.assertEqual(emit()['workflow']['kind'],'stopCandidate')
            continued=dict(step_index=3,type='PLANNER_RESPONSE',status='DONE',content='Same answer')
            write([user,first,dict(step_index=2,type='SYSTEM_MESSAGE'),continued])
            connection.execute('UPDATE conversation_summaries SET step_count=4')
            connection.commit()
            self.assertIsNone(emit())  # Even identical answer text is another end.
            payload['nativeTranscriptTail']=self.bridge.record_boundary(continued)
            self.assertEqual(emit()['workflow']['text'],'Same answer')
            connection.close()

    def test_system_sdk_injection_belongs_to_the_explicit_input(self):
        with tempfile.TemporaryDirectory() as temporary:
            file=Path(temporary)/'native.jsonl'
            rows=[dict(step_index=0,type='USER_INPUT',source='USER_EXPLICIT',content='Task'),dict(step_index=1,type='USER_INPUT',source='SYSTEM_SDK',content='Injected context')]
            file.write_text(''.join(json.dumps(r)+'\n' for r in rows))
            boundary={}
            selected=self.bridge.current_turn(file,boundary=boundary)
            self.assertEqual(selected[0]['step_index'],0)
            self.assertEqual(self.bridge.current_turn(file,requested_input='Injected context')[0]['step_index'],0)
            self.assertIsNone(self.bridge.current_turn(file,requested_input='Unrelated input'))
            self.assertTrue(self.bridge.matches_invocation(selected[0],dict(hookEventName='PreInvocation',invocationNum=0,initialNumSteps=2),boundary))
            with file.open('a') as output:
                output.write(json.dumps(dict(step_index=2,type='PLANNER_RESPONSE',status='DONE',content='Final answer'))+'\n')
            self.assertEqual(self.bridge.current_turn(file)[1],'Final answer')
            with file.open('a') as output:
                output.write(json.dumps(dict(step_index=3,type='USER_INPUT',source='USER_IMPLICIT',content='Child input'))+'\n')
            self.assertIsNone(self.bridge.current_turn(file))

    def test_an_old_identical_input_cannot_supply_a_new_invocations_step(self):
        payload=dict(hookEventName='PreInvocation',invocationNum=0,initialNumSteps=4)
        self.assertFalse(self.bridge.matches_invocation(dict(step_index=0),payload))
        self.assertTrue(self.bridge.matches_invocation(dict(step_index=3),payload))
        payload['invocationNum']=1
        self.assertTrue(self.bridge.matches_invocation(dict(step_index=3),payload))

    def test_no_turn_evidence_cannot_bind_or_finish(self):
        self.sidecar.handle_translate_event(1, {'context':{'TMUX_PANE':'%1'},'payload':{'hookEventName':'Stop','conversationId':'child'}})
        self.assertIsNone(self.results[-1])

    def test_reverse_scan_ignores_internal_and_large_tool_records(self):
        with tempfile.TemporaryDirectory() as temporary:
            file = Path(temporary)/'log.jsonl'
            rows = [dict(step_index=0, type='USER_INPUT', source='USER_EXPLICIT', content='<USER_REQUEST>\nTask\n</USER_REQUEST>\nmetadata'), dict(type='GENERIC', content='x'*(3*1024*1024)), dict(type='PLANNER_RESPONSE', status='DONE', content='Final')]
            file.write_text(''.join(json.dumps(r)+'\n' for r in rows))
            user, answer = self.bridge.current_turn(file)
            self.assertEqual(user['step_index'], 0)
            self.assertEqual(self.bridge.user_text(user['content']), 'Task')
            self.assertEqual(answer, 'Final')
            with file.open('a') as output:
                output.write(json.dumps(dict(type='USER_INPUT',source='USER_IMPLICIT',content='child'))+'\n')
            self.assertIsNone(self.bridge.current_turn(file))

    def test_partial_records_and_tool_calls_cannot_reuse_an_earlier_answer(self):
        with tempfile.TemporaryDirectory() as temporary:
            file=Path(temporary)/'log.jsonl'
            user=dict(type='USER_INPUT',source='USER_EXPLICIT',step_index=0,content='Task')
            old=dict(type='PLANNER_RESPONSE',status='DONE',content='Proposal')
            tool=dict(type='PLANNER_RESPONSE',status='DONE',content='Executing',tool_calls=[dict(name='run_command')],input_tokens=123)
            file.write_text(''.join(json.dumps(r)+'\n' for r in [user,old,tool])+json.dumps(dict(type='USER_INPUT',source='USER_EXPLICIT',step_index=9,content='Incomplete')))
            usage={}
            record,answer=self.bridge.current_turn(file,usage)
            self.assertEqual(record['step_index'],0)
            self.assertEqual(answer,'')
            self.assertEqual(usage['input_tokens'],123)

    def test_empty_background_stop_still_reaches_the_workflow(self):
        result=self.translate('Stop',fullyIdle=False,terminationReason='NO_TOOL_CALL',answer='')
        self.assertTrue(result['workflow']['hasPendingWork'])
        self.assertEqual(result['emptyStopTurn']['nativeTurnID'],'step-0')

    def test_install_does_not_overwrite_an_unrelated_native_plugin(self):
        from unittest.mock import patch
        with patch.object(self.sidecar,'installed_entry',return_value=dict(name='ctrlx',path='/missing/foreign')):
            with self.assertRaisesRegex(ValueError,'unrelated'):
                self.sidecar.handle_install(1,{})
            with self.assertRaisesRegex(ValueError,'not managed'):
                self.sidecar.handle_uninstall(1,{})

    def test_install_generates_an_always_on_rule_from_the_shared_skill(self):
        source = ROOT.parents[1]/'plugin'
        file_links_skill = (source/'ctrlx/skills/file-links/SKILL.md').read_text()
        swift_build_skill = (source/'ctrlx/skills/swift-build/SKILL.md').read_text()
        visual_skill = (source/'ctrlx/skills/ctrlx-visual-explainer/SKILL.md').read_text()
        visual_prefix = (
            'Skill source: `../skills/ctrlx-visual-explainer/SKILL.md` '
            '(relative to this rule file; helper script `../skills/ctrlx-visual-explainer/scripts/render-ctrlx.mjs`, '
            'workflow `../skills/ctrlx-visual-explainer/references/workflow.md`). '
            'Resolve relative references from that skill file.\n\n'
        )
        expected_rule = (
            file_links_skill.split('\n---\n', 1)[1].strip()
            + '\n\n'
            + swift_build_skill.split('\n---\n', 1)[1].strip()
            + '\n\n'
            + visual_prefix
            + visual_skill.split('\n---\n', 1)[1].strip()
            + '\n'
        )
        for upgrade in (False, True):
            with self.subTest(upgrade=upgrade), tempfile.TemporaryDirectory() as temporary:
                state = Path(temporary)
                (state/'session-skills-root').write_text(str(source/'ctrlx/skills'))
                calls = []

                def cli(params, arguments):
                    calls.append(arguments[:2])
                    if arguments[:2] == ['plugin', 'list']:
                        return json.dumps([dict(name='ctrlx',path=str(ROOT),version='0.1.1')] if upgrade else [])
                    stage = Path(arguments[-1])
                    version = json.loads((stage/'.antigravity-plugin/plugin.json').read_text())['version']
                    self.assertEqual(version, json.loads((ROOT/'plugin.json').read_text())['version'])
                    bundled = ROOT.parents[1]/'CtrlxPackage/Sources/CtrlxServerCore/PluginBundles/plugins/antigravity'
                    self.assertEqual(version, json.loads((bundled/'plugin.json').read_text())['version'])
                    rule_path = stage/'rules/AGENTS.md'
                    rule = rule_path.read_text()
                    self.assertEqual(rule, expected_rule)
                    # Verify every relative path advertised for ctrlx-visual-explainer resolves from rules/AGENTS.md.
                    for rel in (
                        '../skills/ctrlx-visual-explainer/SKILL.md',
                        '../skills/ctrlx-visual-explainer/scripts/render-ctrlx.mjs',
                        '../skills/ctrlx-visual-explainer/references/workflow.md',
                    ):
                        self.assertTrue((rule_path.parent / rel).resolve().is_file(), rel)
                    # Markdown autolinks lose their delimiters in agy's terminal.
                    examples = rule.split('```text\n', 1)[1].split('```', 1)[0].splitlines()
                    self.assertGreaterEqual(len(examples), 2)
                    for line in examples:
                        self.assertRegex(line, r'^- [^`<>]*`<repo:[^\s`<>]+>`$')
                    self.assertEqual((stage/'skills/file-links/SKILL.md').read_text(), file_links_skill)
                    self.assertEqual((stage/'skills/swift-build/SKILL.md').read_text(), swift_build_skill)
                    self.assertEqual((stage/'skills/ctrlx-visual-explainer/SKILL.md').read_text(), visual_skill)
                    self.assertTrue((stage/'skills/ctrlx-visual-explainer/scripts/render-ctrlx.mjs').is_file())
                    self.assertNotIn('__CTRLX_INGRESS_SOCK__', (stage/'scripts/hook.py').read_text())
                    self.assertEqual(set(json.loads((stage/'hooks.json').read_text())['ctrlx']),
                                     {'enabled','SessionStart','PreInvocation','PostInvocation','Stop','PreToolUse','PostToolUse'})
                    for name in ('PreToolUse','PostToolUse'):
                        self.assertEqual(json.loads((stage/'hooks.json').read_text())['ctrlx'][name][0]['matcher'],'.*')
                    return ''

                # Match makePluginEnv's sidecar contract: no marketplace/ means
                # marketplaceSource is the plugin root, not the app marketplace.
                self.sidecar.ENV['marketplaceSource'] = str(ROOT)
                with patch.dict(os.environ, CTRLX_PLUGIN_ROOT=str(ROOT), CTRLX_INGRESS_SOCK=str(state/'ingress.sock')), patch.object(self.sidecar, 'cli', side_effect=cli):
                    self.sidecar.handle_install(1, {})
                self.assertEqual(calls, [['plugin','list'],['plugin','validate'],['plugin','install']])

    @unittest.skipUnless(shutil.which('agy'), 'Native agy plugin validator is not installed.')
    def test_native_loader_discovers_the_generated_rule_and_all_skills(self):
        agy = shutil.which('agy')
        with tempfile.TemporaryDirectory(prefix='cx-agy-rules-') as temporary:
            root = Path(temporary)
            (root/'session-skills-root').write_text(str(ROOT.parents[1]/'plugin/ctrlx/skills'))
            env = dict(PATH=os.environ['PATH'], HOME=str(root/'home'), ANTIGRAVITY_GEMINI_DIR=str(root/'gemini'))
            def cli(params, arguments):
                if arguments[:2] == ['plugin','list']:
                    return '[]'
                if arguments[:2] == ['plugin','validate']:
                    result = subprocess.run([agy, *arguments, '--json'], env=env, capture_output=True, text=True, timeout=15)
                    self.assertEqual(result.returncode, 0, result.stdout+result.stderr)
                    components = json.loads(result.stdout)['components']
                    self.assertEqual(components['rules'], 1)
                    self.assertEqual(components['skills'], 7)
                    self.assertEqual(components['hooks'], 1)  # The ctrlx hook group.
                return ''  # Never install into a user's native configuration.

            self.sidecar.ENV['marketplaceSource'] = str(ROOT)
            with patch.dict(os.environ, CTRLX_PLUGIN_ROOT=str(ROOT), CTRLX_INGRESS_SOCK=str(root/'ingress.sock')), patch.object(self.sidecar, 'cli', side_effect=cli):
                self.sidecar.handle_install(1, {})

    @unittest.skipUnless(os.environ.get('CTRLX_AGY_NATIVE_PLUGIN_MAINTENANCE') == '1' and shutil.which('agy'), 'Opt-in isolated native agy plugin maintenance test.')
    def test_native_plugin_update_check_and_uninstall_in_isolated_configuration(self):
        agy = shutil.which('agy')
        target = self.sidecar.VERSION
        with tempfile.TemporaryDirectory(prefix='cx-agy-maintenance-') as temporary:
            root = Path(temporary)
            home = root/'home'
            home.mkdir()
            (root/'session-skills-root').write_text(str(ROOT.parents[1]/'plugin/ctrlx/skills'))
            environment = dict(PATH=os.environ['PATH'], HOME=str(home), AGY_CLI_DISABLE_AUTO_UPDATE='1',
                               ANTIGRAVITY_GEMINI_DIR=str(home/'.gemini'),
                               XDG_CONFIG_HOME=str(home/'.config'), XDG_CACHE_HOME=str(home/'.cache'),
                               XDG_DATA_HOME=str(home/'.local/share'), CTRLX_PLUGIN_ROOT=str(ROOT),
                               CTRLX_INGRESS_SOCK=str(root/'ingress.sock'))
            self.sidecar.SETTINGS['command_path'] = agy
            with patch.dict(os.environ, environment, clear=True):
                for config in (None, str(root/'additional-gemini')):
                    with self.subTest(configRoot=config):
                        params = dict(configRoot=config)
                        self.assertIsNone(self.sidecar.installed_entry(params))
                        self.sidecar.VERSION = '0.1.2'
                        self.sidecar.handle_install(1, params)
                        self.assertTrue(Path(self.sidecar.installed_entry(params)['path']).resolve().is_relative_to(root.resolve()))
                        self.sidecar.handle_install_status(1, params)
                        self.assertEqual(self.results[-1], dict(installed=dict(version='0.1.2')))
                        self.sidecar.VERSION = target
                        self.sidecar.handle_install(1, params)
                        self.sidecar.handle_install_status(1, params)
                        self.assertEqual(self.results[-1], dict(installed=dict(version=target)))
                        self.sidecar.handle_uninstall(1, params)
                        self.sidecar.handle_install_status(1, params)
                        self.assertEqual(self.results[-1], dict(notInstalled={}))

    def test_invalid_rule_source_does_not_install_an_incomplete_plugin(self):
        valid_body = '---\nname: fixture\n---\nValid body.\n'
        rule_skills = ('file-links', 'swift-build', 'ctrlx-visual-explainer')
        for bad_skill in rule_skills:
            for content in (None, b'missing frontmatter', b'---\nname: x\n---\n\n',
                            b'---\nname: x\n---\n' + b'a' * 5001, b'---\nname: x\n---\n\xff'):
                with self.subTest(bad_skill=bad_skill, content=content), tempfile.TemporaryDirectory() as temporary:
                    source = Path(temporary)
                    (source/'session-skills-root').write_text(str(source/'ctrlx/skills'))
                    for name in rule_skills:
                        skill = source/'ctrlx/skills'/name/'SKILL.md'
                        if name == bad_skill:
                            if content is not None:
                                skill.parent.mkdir(parents=True)
                                skill.write_bytes(content)
                        else:
                            skill.parent.mkdir(parents=True)
                            skill.write_text(valid_body, encoding='utf-8')
                        if name == 'ctrlx-visual-explainer':
                            helper = source/'ctrlx/skills'/name/'scripts/render-ctrlx.mjs'
                            helper.parent.mkdir(parents=True, exist_ok=True)
                            helper.write_text('// stub\n', encoding='utf-8')
                    self.sidecar.ENV['marketplaceSource'] = str(source)
                    with patch.dict(os.environ, CTRLX_PLUGIN_ROOT=str(ROOT), CTRLX_INGRESS_SOCK=str(source/'ingress.sock')), patch.object(self.sidecar, 'cli', return_value='[]') as cli:
                        with self.assertRaises((OSError, ValueError)):
                            self.sidecar.handle_install(1, {})
                        self.assertEqual(cli.call_count, 1)  # List only; no native install.

        # Missing helper script for ctrlx-visual-explainer must also abort install cleanly.
        with tempfile.TemporaryDirectory() as temporary:
            source = Path(temporary)
            (source/'session-skills-root').write_text(str(source/'ctrlx/skills'))
            for name in rule_skills:
                skill = source/'ctrlx/skills'/name/'SKILL.md'
                skill.parent.mkdir(parents=True)
                skill.write_text(valid_body, encoding='utf-8')
            self.sidecar.ENV['marketplaceSource'] = str(source)
            with patch.dict(os.environ, CTRLX_PLUGIN_ROOT=str(ROOT), CTRLX_INGRESS_SOCK=str(source/'ingress.sock')), patch.object(self.sidecar, 'cli', return_value='[]') as cli:
                with self.assertRaisesRegex(ValueError, 'render-ctrlx\\.mjs'):
                    self.sidecar.handle_install(1, {})
                self.assertEqual(cli.call_count, 1)

    def test_missing_or_relative_host_pointer_does_not_fall_back_to_marketplace(self):
        for content in (None, '', 'relative/skills'):
            with self.subTest(content=content), tempfile.TemporaryDirectory() as temporary:
                state = Path(temporary)
                if content is not None:
                    (state/'session-skills-root').write_text(content)
                self.sidecar.ENV['marketplaceSource'] = str(ROOT.parents[1]/'plugin')
                with patch.dict(os.environ, CTRLX_PLUGIN_ROOT=str(ROOT), CTRLX_INGRESS_SOCK=str(state/'ingress.sock')), patch.object(self.sidecar, 'cli', return_value='[]') as cli:
                    with self.assertRaises((OSError, ValueError)):
                        self.sidecar.handle_install(1, {})
                    self.assertEqual(cli.call_count, 1)

    def test_launch_uses_process_local_fullscreen_settings(self):
        with patch.object(self.sidecar.shutil, 'which', return_value=None), patch.object(Path, 'home', return_value=Path('/missing-home')):
            self.sidecar.handle_command_for_launch(1, {})
        self.assertEqual(self.results[-1], dict(command='agy', args=['--settings', '{"altScreenMode":"always","showFeedbackSurvey":false}'], env={}))
        self.sidecar.SETTINGS['command_path']='/custom/agy'
        self.sidecar.handle_command_for_launch(1, {})
        self.assertEqual(self.results[-1]['command'], '/custom/agy')
        self.sidecar.SETTINGS['auto_run']=False
        self.sidecar.handle_command_for_launch(1, {})
        self.assertIsNone(self.results[-1])

    def test_settings_and_launch_find_the_default_home_install_without_path(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary)
            executable = home/'.local/bin/agy'
            executable.parent.mkdir(parents=True)
            executable.write_text("#!/bin/sh\nprintf '[]\\n'\n")
            executable.chmod(0o755)
            with patch.object(Path, 'home', return_value=home), patch.dict(os.environ, PATH='/usr/bin:/bin'):
                for configured in ('', 'agy'):
                    self.sidecar.SETTINGS['command_path'] = configured
                    self.sidecar.handle_install_status(1, {})
                    self.assertEqual(self.results[-1], {'notInstalled': {}})
                    self.sidecar.handle_command_for_launch(1, {})
                    self.assertEqual(self.results[-1]['command'], str(executable))

    def test_path_install_takes_precedence_over_the_default_home_install(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary)
            for relative in ('.local/bin/agy', 'path-bin/agy'):
                executable = home/relative
                executable.parent.mkdir(parents=True)
                executable.write_text('#!/bin/sh\n')
                executable.chmod(0o755)
            with patch.object(Path, 'home', return_value=home), patch.dict(os.environ, PATH=str(home/'path-bin')):
                self.sidecar.handle_command_for_launch(1, {})
                self.assertEqual(self.results[-1]['command'], str(home/'path-bin/agy'))

    def test_explicit_command_does_not_fall_back_to_another_install(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary)
            executable = home/'.local/bin/agy'
            executable.parent.mkdir(parents=True)
            executable.write_text("#!/bin/sh\nprintf '[]\\n'\n")
            executable.chmod(0o755)
            with patch.object(Path, 'home', return_value=home), patch.dict(os.environ, PATH='/usr/bin:/bin'):
                for configured in ('/missing/agy', 'custom-agy'):
                    self.sidecar.SETTINGS['command_path'] = configured
                    self.sidecar.handle_install_status(1, {})
                    self.assertEqual(self.results[-1], {'agentUnavailable': {}})
                    self.sidecar.handle_command_for_launch(1, {})
                    self.assertEqual(self.results[-1]['command'], configured)

    def test_non_executable_home_install_is_not_available(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary)
            executable = home/'.local/bin/agy'
            executable.parent.mkdir(parents=True)
            executable.write_text('#!/bin/sh\n')
            executable.chmod(0o644)
            with patch.object(Path, 'home', return_value=home), patch.dict(os.environ, PATH='/usr/bin:/bin'):
                self.sidecar.handle_install_status(1, {})
                self.assertEqual(self.results[-1], {'agentUnavailable': {}})

    def test_stdio_initialize_translate_unknown_and_eof(self):
        requests = [dict(id=1,method='initialize',params={'settings':{}}),dict(id=2,method='translate_event',params={'context':{},'payload':{}}),dict(id=3,method='missing',params={})]
        body = b''
        for r in requests:
            value=json.dumps(r).encode();body += b'Content-Length: '+str(len(value)).encode()+b'\r\n\r\n'+value
        process=subprocess.run([sys.executable,str(ROOT/'bin/sidecar')],input=body,capture_output=True,timeout=5)
        self.assertEqual(process.returncode,0)
        self.assertIn(b'"result": null',process.stdout)
        self.assertIn(b'method_not_found',process.stdout)

    def test_sigterm_cancels_active_cli_subprocess_and_skips_follow_up_commands(self):
        skills = ROOT.parents[1]/'plugin/ctrlx/skills'
        for operation in ('install', 'uninstall'):
            with self.subTest(operation=operation), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                stage_tmp = root/'tmp'
                stage_tmp.mkdir()
                installed = root/'installed-ctrlx'
                (installed/'scripts').mkdir(parents=True)
                (installed/'scripts/hook.py').write_text('# CtrlX Antigravity hook\n', encoding='utf-8')
                (root/'session-skills-root').write_text(str(skills), encoding='utf-8')
                calls_log = root/'calls.log'
                entered = root/'entered'
                fake_agy = root/'fake-agy'
                installed_json = json.dumps([dict(name='ctrlx', version='0.1.0', enabled=True, path=str(installed))])
                block_on = 'validate' if operation == 'install' else 'list'
                fake_agy.write_text(
                    '#!/bin/sh\n'
                    f'printf "%s\\n" "$*" >> "{calls_log}"\n'
                    'if [ "$1" = "--gemini_dir" ]; then\n'
                    '  shift 2\n'
                    'fi\n'
                    f'if [ "$1" = "plugin" ] && [ "$2" = "{block_on}" ]; then\n'
                    f'  touch "{entered}"\n'
                    '  sleep 0.75\n'
                    'fi\n'
                    'if [ "$1" = "plugin" ] && [ "$2" = "list" ]; then\n'
                    f"  printf '%s\\n' '{installed_json}'\n"
                    'fi\n'
                    'exit 0\n',
                    encoding='utf-8',
                )
                fake_agy.chmod(0o700)

                env = dict(
                    os.environ,
                    TMPDIR=str(stage_tmp),
                    CTRLX_PLUGIN_ROOT=str(ROOT),
                    CTRLX_INGRESS_SOCK=str(root/'ingress.sock'),
                )
                proc = subprocess.Popen(
                    [sys.executable, str(ROOT/'bin/sidecar')],
                    stdin=subprocess.PIPE,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    env=env,
                )
                try:
                    def send(message):
                        encoded = json.dumps(message).encode('utf-8')
                        proc.stdin.write(b'Content-Length: ' + str(len(encoded)).encode() + b'\r\n\r\n' + encoded)
                        proc.stdin.flush()

                    send(dict(id=1, method='initialize', params=dict(settings=dict(command_path=str(fake_agy)))))
                    send(dict(id=2, method=operation, params=dict(configRoot=str(root/'gemini'))))

                    deadline = time.monotonic() + 5.0
                    while not entered.exists() and time.monotonic() < deadline:
                        time.sleep(0.01)
                    self.assertTrue(entered.exists(), f'{operation} did not reach blocked CLI stage')

                    proc.terminate()
                    returncode = proc.wait(timeout=5)
                    self.assertEqual(returncode, 0)
                finally:
                    if proc.poll() is None:
                        proc.kill()
                        proc.wait(timeout=2)
                    for stream in (proc.stdin, proc.stdout, proc.stderr):
                        if stream is not None:
                            stream.close()

                time.sleep(0.9)
                calls = calls_log.read_text(encoding='utf-8').splitlines() if calls_log.exists() else []
                self.assertFalse(any('plugin install' in line for line in calls), calls)
                self.assertFalse(any('plugin uninstall' in line for line in calls), calls)
                self.assertEqual(list(stage_tmp.glob('ctrlx-agy-*')), [])

    def test_cli_uses_gemini_dir_flag_and_scrubs_api_env_for_managed_roots(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            home = root/'home'
            managed = root/'g1'
            managed.mkdir(parents=True)
            recorded = root/'recorded.json'
            fake_agy = root/'fake-agy'
            fake_agy.write_text(
                '#!/usr/bin/env python3\n'
                'import json, os, sys\n'
                f'with open({str(recorded)!r}, "w", encoding="utf-8") as f:\n'
                '    json.dump({"argv": sys.argv[1:], "env": dict(os.environ)}, f)\n',
                encoding='utf-8',
            )
            fake_agy.chmod(0o700)
            self.sidecar.SETTINGS['command_path'] = str(fake_agy)
            polluted = {
                'GEMINI_API_KEY': 'secret',
                'GOOGLE_API_KEY': 'secret2',
                'GOOGLE_GEMINI_BASE_URL': 'https://evil.example',
                'AGY_ADC_AUTH': 'true',
                'ANTIGRAVITY_GEMINI_DIR': '/wrong/root',
                'AGY_CLI_FORCE_FILE_TOKEN_STORAGE': '0',
            }
            with patch.object(self.sidecar.Path, 'home', return_value=home), patch.dict(os.environ, polluted, clear=False):
                self.sidecar.cli({'configRoot': str(managed)}, ['plugin', 'list'])
            data = json.loads(recorded.read_text(encoding='utf-8'))
            self.assertEqual(data['argv'], ['--gemini_dir', str(managed), 'plugin', 'list'])
            self.assertEqual(data['env'].get('ANTIGRAVITY_GEMINI_DIR'), str(managed))
            self.assertEqual(data['env'].get('AGY_CLI_FORCE_FILE_TOKEN_STORAGE'), '1')
            for scrubbed in ('GEMINI_API_KEY', 'GOOGLE_API_KEY', 'GOOGLE_GEMINI_BASE_URL', 'AGY_ADC_AUTH'):
                self.assertNotIn(scrubbed, data['env'])

    def test_cli_default_root_unsets_managed_env_and_omits_gemini_dir_flag(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            home = root/'home'
            default_root = home/'.gemini'
            default_root.mkdir(parents=True)
            recorded = root/'recorded.json'
            fake_agy = root/'fake-agy'
            fake_agy.write_text(
                '#!/usr/bin/env python3\n'
                'import json, os, sys\n'
                f'with open({str(recorded)!r}, "w", encoding="utf-8") as f:\n'
                '    json.dump({"argv": sys.argv[1:], "env": dict(os.environ)}, f)\n',
                encoding='utf-8',
            )
            fake_agy.chmod(0o700)
            self.sidecar.SETTINGS['command_path'] = str(fake_agy)
            polluted = {
                'ANTIGRAVITY_GEMINI_DIR': str(root/'leaked'),
                'AGY_CLI_FORCE_FILE_TOKEN_STORAGE': '1',
                'GEMINI_API_KEY': 'secret',
            }
            for params in ({}, {'configRoot': str(default_root)}):
                with self.subTest(params=params):
                    with patch.object(self.sidecar.Path, 'home', return_value=home), patch.dict(os.environ, polluted, clear=False):
                        self.sidecar.cli(params, ['plugin', 'list'])
                    data = json.loads(recorded.read_text(encoding='utf-8'))
                    self.assertEqual(data['argv'], ['plugin', 'list'])
                    self.assertNotIn('ANTIGRAVITY_GEMINI_DIR', data['env'])
                    self.assertNotIn('AGY_CLI_FORCE_FILE_TOKEN_STORAGE', data['env'])
                    self.assertNotIn('GEMINI_API_KEY', data['env'])

    def test_refresh_native_projects_reads_managed_account_roots_from_accounts_json(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary)
            managed_root = home/'.ctrlx/a/g1'
            project = home/'managed-project'
            project.mkdir()
            db = managed_root/'antigravity-cli/conversation_summaries.db'
            db.parent.mkdir(parents=True)
            conn = sqlite3.connect(db)
            conn.execute('CREATE TABLE conversation_summaries(workspace_uris,last_modified_time,nesting_depth,killed)')
            conn.execute('INSERT INTO conversation_summaries VALUES(?,?,0,0)', (json.dumps([project.as_uri()]), '2026-12-20 12:00:00+00:00'))
            conn.commit()
            conn.close()
            accounts_file = home/'.ctrlx/vault/accounts.json'
            accounts_file.parent.mkdir(parents=True)
            accounts_file.write_text(json.dumps({
                'version': 1,
                'accounts': {
                    'antigravity': [{'id': 'g1', 'path': str(managed_root)}],
                },
            }), encoding='utf-8')
            with patch.object(self.sidecar.Path, 'home', return_value=home):
                self.sidecar.refresh_native_projects()
            self.assertIn(str(project), self.sidecar.PROJECTS)

    def test_cli_pinned_command_path_ignores_global_settings_refresh_and_finder_fallback(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            home = root/'home'
            managed = root/'managed-g1'
            managed.mkdir(parents=True)
            (home/'.local/bin').mkdir(parents=True)
            recorded = root/'recorded.txt'
            finder_agy = home/'.local/bin/agy'
            finder_agy.write_text(
                '#!/bin/sh\n'
                f'printf "FINDER:%s\\n" "$*" > "{recorded}"\n',
                encoding='utf-8',
            )
            finder_agy.chmod(0o700)
            verified_agy = root/'verified-agy'
            verified_agy.write_text(
                '#!/bin/sh\n'
                f'printf "VERIFIED:%s\\n" "$*" > "{recorded}"\n',
                encoding='utf-8',
            )
            verified_agy.chmod(0o700)
            # Simulate an interleaved external settings refresh resetting command_path to empty/'agy'.
            self.sidecar.handle_apply_settings(1, {'settings': {'command_path': ''}})
            with patch.object(self.sidecar.Path, 'home', return_value=home), patch.object(self.sidecar.shutil, 'which', return_value=str(finder_agy)):
                self.sidecar.cli({'configRoot': str(managed), 'commandPath': str(verified_agy)}, ['plugin', 'list'])
            self.assertEqual(recorded.read_text(encoding='utf-8').strip(), f'VERIFIED:--gemini_dir {managed} plugin list')
            with self.assertRaises(ValueError):
                self.sidecar.cli({'configRoot': str(managed), 'commandPath': 'relative-agy'}, ['plugin', 'list'])

    def test_stop_settles_as_workflow_only_when_closed_by_subsequent_explicit_user_input(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            artifact = root / 'brain' / 'conversation'
            artifact.mkdir(parents=True)
            file = artifact / 'transcript.jsonl'
            user1 = dict(step_index=0, type='USER_INPUT', source='USER_EXPLICIT', content='<USER_REQUEST>\nWorkflow task\n</USER_REQUEST>')
            reply1 = dict(step_index=1, type='PLANNER_RESPONSE', source='MODEL', status='DONE', content='Turn 1 report')
            user2 = dict(step_index=2, type='USER_INPUT', source='USER_EXPLICIT', content='<USER_REQUEST>\nManual follow-up\n</USER_REQUEST>')
            reply2 = dict(step_index=3, type='PLANNER_RESPONSE', source='MODEL', status='DONE', content='Turn 2 answer')

            def write(rows):
                file.write_text(''.join(json.dumps(r) + '\n' for r in rows))

            write([user1, reply1, user2])
            connection = sqlite3.connect(root / 'conversation_summaries.db')
            connection.execute('CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time)')
            connection.execute(
                'INSERT INTO conversation_summaries VALUES(?,?,?,?,?)',
                ('conversation', 'CASCADE_RUN_STATUS_RUNNING', 1, 3, 'second'),
            )
            connection.commit()

            # Turn 2 already has an open question; Turn 1's superseded Stop must not clear it.
            self.sidecar.QUESTIONS['%1'] = {'conversation:step-2:q1'}
            payload = dict(
                hookEventName='Stop',
                conversationId='conversation',
                nativeTurnID='step-0',
                transcriptPath=str(file),
                artifactDirectoryPath=str(artifact),
                fullyIdle=True,
                terminationReason='NO_TOOL_CALL',
                answer='Turn 1 report',
                input='Workflow task',
                nativeTranscriptTail=self.bridge.record_boundary(reply1),
            )

            def emit():
                self.sidecar.handle_translate_event(
                    1,
                    dict(
                        context={'TMUX_PANE': '%1', 'CTRLX_INGRESS_ACK': '1', 'CTRLX_WORKFLOW_VERSION': '1'},
                        payload=payload,
                    ),
                )
                return self.results[-1]

            event = emit()
            self.assertIsNotNone(event)
            self.assertEqual(event['workflow']['kind'], 'stopCandidate')
            self.assertEqual(event['workflow']['nativeTurnID'], 'step-0')
            self.assertEqual(event['workflow']['text'], 'Turn 1 report')
            self.assertFalse(event['workflow']['hasPendingWork'])
            self.assertNotIn('state', event)
            self.assertNotIn('notification', event)
            self.assertNotIn('allQuestionsResolved', event)
            self.assertNotIn('resolvedQuestionIDs', event)
            self.assertEqual(self.sidecar.QUESTIONS['%1'], {'conversation:step-2:q1'})

            # Remains verifiable even after Turn 2 finishes and summary returns to IDLE with higher step_count.
            write([user1, reply1, user2, reply2])
            connection.execute("UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_IDLE',not_fully_idle=0,step_count=4")
            connection.commit()
            event_after = emit()
            self.assertIsNotNone(event_after)
            self.assertEqual(event_after['workflow']['kind'], 'stopCandidate')
            self.assertEqual(event_after['workflow']['text'], 'Turn 1 report')
            self.assertNotIn('state', event_after)
            self.assertNotIn('notification', event_after)

            # Hook continuation (SYSTEM_MESSAGE or SYSTEM_SDK) between reply1 and user2 MUST stay rejected.
            for continuation in (
                dict(step_index=2, type='SYSTEM_MESSAGE', content='Hook continued'),
                dict(step_index=2, type='USER_INPUT', source='SYSTEM_SDK', content='Hook injected'),
            ):
                with self.subTest(continuation=continuation['type']):
                    write([
                        user1,
                        reply1,
                        continuation,
                        dict(step_index=3, type='USER_INPUT', source='USER_EXPLICIT', content='Later input'),
                    ])
                    connection.execute("UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_RUNNING',not_fully_idle=1,step_count=4")
                    connection.commit()
                    self.assertIsNone(emit())

            # Terminal ERROR closed by a subsequent USER_EXPLICIT (gap 2 for omitted error step) also settles workflow-only.
            (root / 'conversations').mkdir()
            native = sqlite3.connect(root / 'conversations/conversation.db')
            native.execute('CREATE TABLE steps(idx,step_type,status,step_payload)')
            native.execute('INSERT INTO steps VALUES(?,?,?,?)', (1, 17, 3, b'Agent execution terminated: Turn 1 error'))
            native.commit()
            write([user1, dict(step_index=2, type='USER_INPUT', source='USER_EXPLICIT', content='Manual retry')])
            connection.execute("UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_RUNNING',not_fully_idle=1,step_count=3")
            connection.commit()
            error_payload = dict(
                hookEventName='Stop',
                conversationId='conversation',
                nativeTurnID='step-0',
                transcriptPath=str(file),
                artifactDirectoryPath=str(artifact),
                fullyIdle=True,
                terminationReason='ERROR',
                error='Turn 1 error',
                answer='',
                input='Workflow task',
                nativeTranscriptTail=self.bridge.record_boundary(user1),
            )
            self.sidecar.handle_translate_event(
                1,
                dict(
                    context={'TMUX_PANE': '%1', 'CTRLX_INGRESS_ACK': '1', 'CTRLX_WORKFLOW_VERSION': '1'},
                    payload=error_payload,
                ),
            )
            failed_event = self.results[-1]
            self.assertIsNotNone(failed_event)
            self.assertEqual(failed_event['workflow']['kind'], 'failed')
            self.assertEqual(failed_event['workflow']['text'], 'Turn 1 error')
            self.assertNotIn('state', failed_event)
            self.assertNotIn('notification', failed_event)
            native.close()
            connection.close()

    def test_settled_stop_rejects_missing_or_corrupted_steps_and_truncated_replies(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            artifact = root / 'brain' / 'conversation'
            artifact.mkdir(parents=True)
            file = artifact / 'transcript.jsonl'
            connection = sqlite3.connect(root / 'conversation_summaries.db')
            connection.execute('CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time)')
            connection.execute(
                'INSERT INTO conversation_summaries VALUES(?,?,?,?,?)',
                ('conversation', 'CASCADE_RUN_STATUS_RUNNING', 1, 5, 'r1'),
            )
            connection.commit()

            def emit_stop(tail_row, answer, mode='superseded', step_count=None):
                if mode == 'idle':
                    connection.execute(
                        "UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_IDLE',not_fully_idle=0,step_count=?",
                        (step_count if step_count is not None else tail_row['step_index'] + 1,),
                    )
                else:
                    connection.execute(
                        "UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_RUNNING',not_fully_idle=1,step_count=?",
                        (step_count if step_count is not None else tail_row['step_index'] + 2,),
                    )
                connection.commit()
                payload = dict(
                    hookEventName='Stop',
                    conversationId='conversation',
                    nativeTurnID='step-0',
                    transcriptPath=str(file),
                    artifactDirectoryPath=str(artifact),
                    fullyIdle=True,
                    terminationReason='NO_TOOL_CALL',
                    answer=answer,
                    input='Original task',
                    nativeTranscriptTail=self.bridge.record_boundary(tail_row),
                )
                self.sidecar.handle_translate_event(
                    1,
                    dict(
                        context={'TMUX_PANE': '%1', 'CTRLX_INGRESS_ACK': '1', 'CTRLX_WORKFLOW_VERSION': '1'},
                        payload=payload,
                    ),
                )
                return self.results[-1]

            def assert_idle_only_without_workflow(event):
                self.assertIsNotNone(event)
                self.assertEqual(event['state'], {'doneWorking': {'summary': None}})
                self.assertTrue(event['allQuestionsResolved'])
                self.assertEqual(event['notification']['body'], 'Finished working')
                self.assertNotIn('workflow', event)
                self.assertNotIn('emptyStopTurn', event)

            user0 = dict(step_index=0, type='USER_INPUT', source='USER_EXPLICIT', content='<USER_REQUEST>\nOriginal task\n</USER_REQUEST>')
            reply1 = dict(step_index=1, type='PLANNER_RESPONSE', source='MODEL', status='DONE', content='Original answer')
            reply3 = dict(step_index=3, type='PLANNER_RESPONSE', source='MODEL', status='DONE', content='Follow-up answer')
            user4 = dict(step_index=4, type='USER_INPUT', source='USER_EXPLICIT', content='<USER_REQUEST>\nNext\n</USER_REQUEST>')

            # R1: Missing step 2 (0 -> 1 -> 3 -> 4) must never produce workflow handoff in either mode.
            file.write_text(''.join(json.dumps(r) + '\n' for r in [user0, reply1, reply3, user4]))
            self.assertIsNone(emit_stop(reply3, 'Follow-up answer', mode='superseded', step_count=5))
            file.write_text(''.join(json.dumps(r) + '\n' for r in [user0, reply1, reply3]))
            assert_idle_only_without_workflow(emit_stop(reply3, 'Follow-up answer', mode='idle', step_count=4))

            # R1/R4: Corrupted JSON line, oversized (>2 MiB) line, unknown type, or USER_* source on non-input
            # never produce workflow handoff, while a verified IDLE stop still restores live pane idle state.
            bad_middle_lines = [
                '{corrupted-json-line\n',
                json.dumps(dict(step_index=2, type='GENERIC', content='x' * (3 * 1024 * 1024))) + '\n',
                json.dumps(dict(step_index=2, type='UNKNOWN_RECORD', content='opaque')) + '\n',
                json.dumps(dict(step_index=2, type='GENERIC', source='USER_EXPLICIT', content='misclassified')) + '\n',
            ]
            for middle in bad_middle_lines:
                with self.subTest(middle=middle[:40]):
                    file.write_text(
                        json.dumps(user0) + '\n'
                        + json.dumps(reply1) + '\n'
                        + middle
                        + json.dumps(reply3) + '\n'
                        + json.dumps(user4) + '\n'
                    )
                    self.assertIsNone(emit_stop(reply3, 'Follow-up answer', mode='superseded', step_count=5))
                    file.write_text(
                        json.dumps(user0) + '\n'
                        + json.dumps(reply1) + '\n'
                        + middle
                        + json.dumps(reply3) + '\n'
                    )
                    assert_idle_only_without_workflow(emit_stop(reply3, 'Follow-up answer', mode='idle', step_count=4))

            # R4: A large 3 MiB GENERIC tool record in a non-idle turn still waits (returns None);
            # once IDLE with matching step_count, it restores doneWorking without workflow evidence.
            user2 = dict(step_index=2, type='USER_INPUT', source='USER_EXPLICIT', content='<USER_REQUEST>\nManual follow-up\n</USER_REQUEST>')
            big_tool = dict(step_index=3, type='GENERIC', content='x' * (3 * 1024 * 1024))
            reply4 = dict(step_index=4, type='PLANNER_RESPONSE', source='MODEL', status='DONE', content='Manual answer')
            file.write_text(''.join(json.dumps(r) + '\n' for r in [user0, reply1, user2, big_tool, reply4]))
            t2_payload = dict(
                hookEventName='Stop',
                conversationId='conversation',
                nativeTurnID='step-2',
                transcriptPath=str(file),
                artifactDirectoryPath=str(artifact),
                fullyIdle=True,
                terminationReason='NO_TOOL_CALL',
                answer='Manual answer',
                input='Manual follow-up',
                nativeTranscriptTail=self.bridge.record_boundary(reply4),
            )
            connection.execute("UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_RUNNING',not_fully_idle=1,step_count=5")
            connection.commit()
            self.sidecar.handle_translate_event(
                1,
                dict(context={'TMUX_PANE': '%1', 'CTRLX_INGRESS_ACK': '1', 'CTRLX_WORKFLOW_VERSION': '1'}, payload=t2_payload),
            )
            self.assertIsNone(self.results[-1])
            connection.execute("UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_IDLE',not_fully_idle=0,step_count=5")
            connection.commit()
            self.sidecar.handle_translate_event(
                1,
                dict(context={'TMUX_PANE': '%1', 'CTRLX_INGRESS_ACK': '1', 'CTRLX_WORKFLOW_VERSION': '1'}, payload=t2_payload),
            )
            assert_idle_only_without_workflow(self.results[-1])

            # R2: Truncated content or tool_calls never produces workflow handoff even when payload carries partial or empty answer.
            for truncated_fields in (['content'], ['tool_calls']):
                truncated_reply = dict(
                    step_index=1,
                    type='PLANNER_RESPONSE',
                    source='MODEL',
                    status='DONE',
                    content='Partial',
                    tool_calls=[],
                    truncated_fields=truncated_fields,
                )
                user2 = dict(step_index=2, type='USER_INPUT', source='USER_EXPLICIT', content='<USER_REQUEST>\nFollow up\n</USER_REQUEST>')
                file.write_text(''.join(json.dumps(r) + '\n' for r in [user0, truncated_reply]))
                self.assertEqual(self.bridge.current_turn(file)[1], '')
                for claimed_answer in ('Partial', ''):
                    with self.subTest(truncated=truncated_fields, answer=claimed_answer, mode='idle'):
                        assert_idle_only_without_workflow(emit_stop(truncated_reply, claimed_answer, mode='idle', step_count=2))
                file.write_text(''.join(json.dumps(r) + '\n' for r in [user0, truncated_reply, user2]))
                for claimed_answer in ('Partial', ''):
                    with self.subTest(truncated=truncated_fields, answer=claimed_answer, mode='superseded'):
                        self.assertIsNone(emit_stop(truncated_reply, claimed_answer, mode='superseded', step_count=3))

            # R2 preserved path: truncating only "thinking" remains a valid complete reply in both modes.
            thinking_only = dict(
                step_index=1,
                type='PLANNER_RESPONSE',
                source='MODEL',
                status='DONE',
                content='Complete answer',
                tool_calls=[],
                truncated_fields=['thinking'],
            )
            user2 = dict(step_index=2, type='USER_INPUT', source='USER_EXPLICIT', content='<USER_REQUEST>\nFollow up\n</USER_REQUEST>')
            file.write_text(''.join(json.dumps(r) + '\n' for r in [user0, thinking_only]))
            self.assertEqual(self.bridge.current_turn(file)[1], 'Complete answer')
            idle_event = emit_stop(thinking_only, 'Complete answer', mode='idle', step_count=2)
            self.assertIsNotNone(idle_event)
            self.assertEqual(idle_event['workflow']['text'], 'Complete answer')
            file.write_text(''.join(json.dumps(r) + '\n' for r in [user0, thinking_only, user2]))
            superseded_event = emit_stop(thinking_only, 'Complete answer', mode='superseded', step_count=3)
            self.assertIsNotNone(superseded_event)
            self.assertEqual(superseded_event['workflow']['text'], 'Complete answer')
            self.assertNotIn('state', superseded_event)
            connection.close()

    def test_historical_stop_preserves_other_conversation_question_deduplication(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            conv_a = '11111111-1111-4111-8111-111111111111'
            conv_b = '22222222-2222-4222-8222-222222222222'
            art_a = root / 'brain' / conv_a
            art_b = root / 'brain' / conv_b
            art_a.mkdir(parents=True)
            art_b.mkdir(parents=True)
            file_a = art_a / 'transcript.jsonl'
            file_b = art_b / 'transcript.jsonl'
            user_a = dict(step_index=0, type='USER_INPUT', source='USER_EXPLICIT', content='<USER_REQUEST>\nTask A\n</USER_REQUEST>')
            reply_a = dict(step_index=1, type='PLANNER_RESPONSE', source='MODEL', status='DONE', content='Done A', tool_calls=[])
            user_b = dict(step_index=0, type='USER_INPUT', source='USER_EXPLICIT', content='<USER_REQUEST>\nTask B\n</USER_REQUEST>')
            reply_b = dict(step_index=1, type='PLANNER_RESPONSE', source='MODEL', status='DONE', content='Done B', tool_calls=[])
            file_a.write_text(''.join(json.dumps(r) + '\n' for r in (user_a, reply_a)))
            file_b.write_text(''.join(json.dumps(r) + '\n' for r in (user_b, reply_b)))

            db = root / 'conversation_summaries.db'
            conn = sqlite3.connect(db)
            conn.execute('CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, status TEXT, not_fully_idle INTEGER, step_count INTEGER, last_modified_time TEXT)')
            conn.execute("INSERT INTO conversation_summaries VALUES (?, 'CASCADE_RUN_STATUS_IDLE', 0, 2, '1')", (conv_a,))
            conn.execute("INSERT INTO conversation_summaries VALUES (?, 'CASCADE_RUN_STATUS_IDLE', 0, 2, '2')", (conv_b,))
            conn.commit()
            conn.close()

            base_ctx = {'TMUX_PANE': '%1', 'CTRLX_INGRESS_ACK': '1', 'CTRLX_WORKFLOW_VERSION': '1'}
            question_b_payload = dict(
                hookEventName='PreToolUse',
                conversationId=conv_b,
                nativeTurnID='step-0',
                artifactDirectoryPath=str(art_b),
                transcriptPath=str(file_b),
                toolCall=dict(id='call-b', name='ask_question', args=dict(questions=[dict(question='Ship it?')])),
                sourceSequence=10,
            )
            stop_a_payload = dict(
                hookEventName='Stop',
                conversationId=conv_a,
                nativeTurnID='step-0',
                artifactDirectoryPath=str(art_a),
                transcriptPath=str(file_a),
                input='Task A',
                answer='Done A',
                fullyIdle=True,
                terminationReason='NO_TOOL_CALL',
                nativeTranscriptTail=self.bridge.record_boundary(reply_a),
                sourceSequence=5,
            )
            stop_b_payload = dict(
                hookEventName='Stop',
                conversationId=conv_b,
                nativeTurnID='step-0',
                artifactDirectoryPath=str(art_b),
                transcriptPath=str(file_b),
                input='Task B',
                answer='Done B',
                fullyIdle=True,
                terminationReason='NO_TOOL_CALL',
                nativeTranscriptTail=self.bridge.record_boundary(reply_b),
                sourceSequence=12,
            )

            # 1. Conversation B opens a pending question on pane %1.
            self.sidecar.handle_translate_event(1, dict(context=base_ctx, payload=question_b_payload))
            first_q = self.results[-1]
            self.assertIsNotNone(first_q)
            self.assertEqual(first_q['notification']['questionID'], f'{conv_b}:step-0:call-b')

            # 2a. Historical Stop for A with CTRLX_HISTORICAL_WORKFLOW_ONLY='1' leaves B's question dedup intact.
            hist_ctx = dict(base_ctx, CTRLX_HISTORICAL_WORKFLOW_ONLY='1')
            self.sidecar.handle_translate_event(2, dict(context=hist_ctx, payload=stop_a_payload))
            hist_event = self.results[-1]
            self.assertIsNotNone(hist_event)
            self.assertEqual(hist_event['workflow']['text'], 'Done A')
            self.assertNotIn('state', hist_event)
            self.assertNotIn('notification', hist_event)
            self.assertNotIn('allQuestionsResolved', hist_event)
            self.assertIn(f'{conv_b}:step-0:call-b', self.sidecar.QUESTIONS.get('%1', set()))

            # 2b. Even a raw Stop for A (without historical flag, e.g. already queued before switch)
            # clears only A's question prefix and preserves B's question dedup entry.
            self.sidecar.handle_translate_event(3, dict(context=base_ctx, payload=stop_a_payload))
            raw_a_event = self.results[-1]
            self.assertIsNotNone(raw_a_event)
            self.assertEqual(raw_a_event['workflow']['text'], 'Done A')
            self.assertNotIn('resolvedQuestionIDs', raw_a_event)
            self.assertIn(f'{conv_b}:step-0:call-b', self.sidecar.QUESTIONS.get('%1', set()))

            # 3. Re-receiving B's identical ask_question is still deduplicated (returns None).
            self.sidecar.handle_translate_event(4, dict(context=base_ctx, payload=question_b_payload))
            self.assertIsNone(self.results[-1])

            # 4. Preserved path: B's own final Stop clears B's question and reports resolvedQuestionIDs.
            self.sidecar.handle_translate_event(5, dict(context=base_ctx, payload=stop_b_payload))
            stop_b_event = self.results[-1]
            self.assertIsNotNone(stop_b_event)
            self.assertTrue(stop_b_event['allQuestionsResolved'])
            self.assertEqual(stop_b_event['resolvedQuestionIDs'], [f'{conv_b}:step-0:call-b'])
            self.assertNotIn('%1', self.sidecar.QUESTIONS)

    def test_settled_stop_allows_verified_omitted_native_error_step_and_rejects_unverified_gap(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            conv_id = '11111111-1111-1111-1111-111111111111'
            artifact = root/'brain'/conv_id
            logs = artifact/'.system_generated'/'logs'
            logs.mkdir(parents=True)
            file = logs/'transcript_full.jsonl'
            user = dict(step_index=0, type='USER_INPUT', source='USER_EXPLICIT', content='<USER_REQUEST>\nTask\n</USER_REQUEST>')
            interim = dict(step_index=1, type='PLANNER_RESPONSE', source='MODEL', status='DONE', content='Interim reply', tool_calls=[])
            # step_index 2 omitted from JSONL
            sys_msg = dict(step_index=3, type='SYSTEM_MESSAGE', source='SYSTEM', status='DONE', content='Background finished')
            final = dict(step_index=4, type='PLANNER_RESPONSE', source='MODEL', status='DONE', content='Recovered final answer', tool_calls=[])
            file.write_text(''.join(json.dumps(r) + '\n' for r in (user, interim, sys_msg, final)))
            summary_db = sqlite3.connect(root/'conversation_summaries.db')
            summary_db.execute('CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time)')
            summary_db.execute('INSERT INTO conversation_summaries VALUES(?,?,?,?,?)', (conv_id, 'CASCADE_RUN_STATUS_IDLE', 0, 5, 'r1'))
            summary_db.commit()

            payload = dict(
                hookEventName='Stop',
                conversationId=conv_id,
                nativeTurnID='step-0',
                transcriptPath=str(file),
                artifactDirectoryPath=str(artifact),
                fullyIdle=True,
                terminationReason='NO_TOOL_CALL',
                answer='Recovered final answer',
                input='Task',
                nativeTranscriptTail=self.bridge.record_boundary(final),
            )
            ctx = {'TMUX_PANE': '%1', 'CTRLX_INGRESS_ACK': '1', 'CTRLX_WORKFLOW_VERSION': '1'}

            # Without native DB confirming step 2 is step_type=17, workflow verification fails closed (idle_only, no workflow receipt).
            self.sidecar.handle_translate_event(1, dict(context=ctx, payload=payload))
            no_db = self.results[-1]
            self.assertIsNotNone(no_db)
            self.assertNotIn('workflow', no_db)

            # With native DB confirming step 2 is non-error (step_type=14 USER_INPUT), still fails closed.
            (root/'conversations').mkdir()
            native_db = sqlite3.connect(root/'conversations'/(conv_id + '.db'))
            native_db.execute('CREATE TABLE steps(idx,step_type,status,step_payload)')
            native_db.execute('INSERT INTO steps VALUES(?,?,?,?)', (2, 14, 3, b'hidden user input'))
            native_db.commit()
            self.sidecar.handle_translate_event(2, dict(context=ctx, payload=payload))
            non_error = self.results[-1]
            self.assertIsNotNone(non_error)
            self.assertNotIn('workflow', non_error)

            # With native DB confirming step 2 is a committed native ERROR (step_type=17, status=3), Stop verifies cleanly.
            native_db.execute('UPDATE steps SET step_type=17, status=3, step_payload=? WHERE idx=2', (b'network EOF',))
            native_db.commit()
            self.sidecar.handle_translate_event(3, dict(context=ctx, payload=payload))
            verified = self.results[-1]
            self.assertIsNotNone(verified)
            self.assertEqual(verified['workflow']['kind'], 'stopCandidate')
            self.assertEqual(verified['workflow']['text'], 'Recovered final answer')

            # R1: Transient SQLite write lock returns None (preserving bounded retry) instead of dropping to idle_only;
            # once the lock clears, the exact same payload succeeds with workflow stopCandidate.
            locker = sqlite3.connect(root/'conversations'/(conv_id + '.db'), isolation_level=None)
            try:
                locker.execute('BEGIN EXCLUSIVE')
                self.sidecar.handle_translate_event(4, dict(context=ctx, payload=payload))
                self.assertIsNone(self.results[-1])
            finally:
                locker.execute('ROLLBACK')
                locker.close()
            self.sidecar.handle_translate_event(5, dict(context=ctx, payload=payload))
            retried = self.results[-1]
            self.assertIsNotNone(retried)
            self.assertEqual(retried['workflow']['kind'], 'stopCandidate')
            self.assertEqual(retried['workflow']['text'], 'Recovered final answer')
            native_db.close()
            summary_db.close()

    def test_trailing_canceled_error_idle_and_mid_turn_error_before_terminal_failure(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            conv_id = '22222222-2222-4222-8222-222222222222'
            artifact = root/'brain'/conv_id
            logs = artifact/'.system_generated'/'logs'
            logs.mkdir(parents=True)
            file = logs/'transcript_full.jsonl'
            user = dict(step_index=0, type='USER_INPUT', source='USER_EXPLICIT', content='<USER_REQUEST>\nTask\n</USER_REQUEST>')
            interim = dict(step_index=1, type='PLANNER_RESPONSE', source='MODEL', status='DONE', content='Interim reply', tool_calls=[])
            # step_index 2 omitted (mid-turn native ERROR)
            sys_msg = dict(step_index=3, type='SYSTEM_MESSAGE', source='SYSTEM', status='DONE', content='Background finished')
            file.write_text(''.join(json.dumps(r) + '\n' for r in (user, interim, sys_msg)))

            # Verify hook.py attaches the pre-error interim text to payload['answer'] when scanning JSONL.
            boundary = {}
            hook_turn, hook_answer = self.bridge.current_turn(file, boundary=boundary)
            self.assertEqual(hook_turn['step_index'], 0)
            self.assertEqual(hook_answer, 'Interim reply')
            self.assertEqual(boundary['step'], 3)

            summary_db = sqlite3.connect(root/'conversation_summaries.db')
            summary_db.execute('CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time)')
            summary_db.execute('INSERT INTO conversation_summaries VALUES(?,?,?,?,?)', (conv_id, 'CASCADE_RUN_STATUS_IDLE', 0, 5, 'r1'))
            summary_db.commit()

            (root/'conversations').mkdir()
            native_db = sqlite3.connect(root/'conversations'/(conv_id + '.db'))
            native_db.execute('CREATE TABLE steps(idx,step_type,status,step_payload)')
            native_db.execute('INSERT INTO steps VALUES(?,?,?,?)', (2, 17, 3, b'mid-turn EOF'))
            native_db.execute('INSERT INTO steps VALUES(?,?,?,?)', (4, 17, 5, b'Agent execution terminated: Final canceled failure'))
            native_db.commit()

            ctx = {'TMUX_PANE': '%1', 'CTRLX_INGRESS_ACK': '1', 'CTRLX_WORKFLOW_VERSION': '1'}
            base_payload = dict(
                hookEventName='Stop',
                conversationId=conv_id,
                nativeTurnID='step-0',
                transcriptPath=str(file),
                artifactDirectoryPath=str(artifact),
                fullyIdle=True,
                answer=hook_answer,
                input='Task',
                nativeTranscriptTail=boundary,
            )

            # R3 + R4: Terminal (17, 5) ERROR after a mid-turn omitted error verifies cleanly and preserves failed receipt
            # despite hook.py supplying the stale pre-error interim answer.
            err_payload = dict(base_payload, terminationReason='ERROR', error='Final canceled failure')
            self.sidecar.handle_translate_event(1, dict(context=ctx, payload=err_payload))
            failed_event = self.results[-1]
            self.assertIsNotNone(failed_event)
            self.assertIn('doneWorking', failed_event['state'])
            self.assertEqual(failed_event['workflow']['kind'], 'failed')
            self.assertEqual(failed_event['workflow']['text'], 'Final canceled failure')

            # R3 preserved path: ERROR with mismatched step_payload still returns None (never forges failed or idle_only).
            wrong_err = dict(base_payload, terminationReason='ERROR', error='Unrelated failure')
            self.sidecar.handle_translate_event(2, dict(context=ctx, payload=wrong_err))
            self.assertIsNone(self.results[-1])

            # R3: USER_CANCELED with trailing omitted (17, 5) emits doneWorking (idle_only) without forging workflow.
            canceled_payload = dict(base_payload, terminationReason='USER_CANCELED', error='Canceled by user')
            self.sidecar.handle_translate_event(3, dict(context=ctx, payload=canceled_payload))
            canceled_event = self.results[-1]
            self.assertIsNotNone(canceled_event)
            self.assertIn('doneWorking', canceled_event['state'])
            self.assertNotIn('workflow', canceled_event)

            # R4 preserved path: Success NO_TOOL_CALL with stale pre-error hook answer MUST NOT emit stopCandidate.
            summary_db.execute('UPDATE conversation_summaries SET step_count=4')
            summary_db.commit()
            stale_success = dict(base_payload, terminationReason='NO_TOOL_CALL')
            self.sidecar.handle_translate_event(4, dict(context=ctx, payload=stale_success))
            stale_event = self.results[-1]
            self.assertIsNotNone(stale_event)
            self.assertIn('doneWorking', stale_event['state'])
            self.assertNotIn('workflow', stale_event)

            # R4 sibling path: Superseded mode with mid-turn omitted error + terminal ERROR + queued follow-up.
            followup = dict(step_index=5, type='USER_INPUT', source='USER_EXPLICIT', content='<USER_REQUEST>\nNext\n</USER_REQUEST>')
            file.write_text(''.join(json.dumps(r) + '\n' for r in (user, interim, sys_msg, followup)))
            summary_db.execute('UPDATE conversation_summaries SET step_count=6')
            summary_db.commit()
            self.sidecar.handle_translate_event(5, dict(context=ctx, payload=err_payload))
            superseded_failed = self.results[-1]
            self.assertIsNotNone(superseded_failed)
            self.assertNotIn('state', superseded_failed)
            self.assertEqual(superseded_failed['workflow']['kind'], 'failed')
            self.assertEqual(superseded_failed['workflow']['text'], 'Final canceled failure')

            native_db.close()
            summary_db.close()

    def test_stuck_error_requires_two_second_stability_and_blocks_active_work(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            conv_id = '33333333-3333-4333-8333-333333333333'
            child_id = '44444444-4444-4444-8444-444444444444'
            artifact = root/'brain'/conv_id
            logs = artifact/'.system_generated'/'logs'
            logs.mkdir(parents=True)
            file = logs/'transcript_full.jsonl'
            user = dict(step_index=0, type='USER_INPUT', source='USER_EXPLICIT', content='<USER_REQUEST>\nTask\n</USER_REQUEST>')
            cmd = dict(step_index=1, type='GENERIC', source='MODEL', status='DONE', content='bg run_command finished')
            file.write_text(''.join(json.dumps(r) + '\n' for r in (user, cmd)))

            summary_db = sqlite3.connect(root/'conversation_summaries.db')
            summary_db.execute(
                'CREATE TABLE conversation_summaries('
                'conversation_id,status,not_fully_idle,step_count,last_modified_time,'
                'has_waiting_steps,parent_conversation_id,spawner_conversation_id)'
            )
            summary_db.execute(
                'INSERT INTO conversation_summaries VALUES(?,?,?,?,?,?,?,?)',
                (conv_id, 'CASCADE_RUN_STATUS_IDLE', 1, 3, 'r1', 0, '', ''),
            )
            summary_db.commit()

            (root/'conversations').mkdir()
            native_db_path = root/'conversations'/(conv_id + '.db')
            native_db = sqlite3.connect(native_db_path)
            native_db.execute('CREATE TABLE steps(idx,step_type,status,step_payload)')
            native_db.execute('INSERT INTO steps VALUES(?,?,?,?)', (1, 10, 3, b'command done'))
            native_db.execute(
                'INSERT INTO steps VALUES(?,?,?,?)',
                (2, 17, 3, b'generating and executing: request failed: Post "https://daily-cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse": EOF'),
            )
            native_db.commit()

            ctx = {'TMUX_PANE': '%1', 'CTRLX_INGRESS_ACK': '1', 'CTRLX_WORKFLOW_VERSION': '1'}
            err_msg = 'generating and executing: request failed: Post "https://daily-cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse": EOF'
            payload = dict(
                hookEventName='Stop',
                conversationId=conv_id,
                nativeTurnID='step-0',
                transcriptPath=str(file),
                artifactDirectoryPath=str(artifact),
                fullyIdle=False,
                terminationReason='ERROR',
                error=err_msg,
                answer='',
                input='Task',
                sourceSequence=101,
                nativeTranscriptTail=self.bridge.record_boundary(cmd),
            )

            clock = [100.0]
            orig_monotonic = self.sidecar._monotonic
            self.sidecar._monotonic = lambda: clock[0]
            try:
                # 1) Fig. 1 stuck error (IDLE, not_fully_idle=1, zero active steps): waits 2.0s then settles.
                self.sidecar.handle_translate_event(1, dict(context=ctx, payload=payload))
                self.assertIsNone(self.results[-1])
                clock[0] = 101.9
                self.sidecar.handle_translate_event(2, dict(context=ctx, payload=payload))
                self.assertIsNone(self.results[-1])
                clock[0] = 102.0
                self.sidecar.handle_translate_event(3, dict(context=ctx, payload=payload))
                settled = self.results[-1]
                self.assertIsNotNone(settled)
                self.assertIn('doneWorking', settled['state'])
                self.assertEqual(settled['workflow']['kind'], 'failed')
                self.assertEqual(settled['workflow']['text'], err_msg)

                # 2) Normal non-ERROR background reply with fullyIdle=False still keeps hasPendingWork=True.
                bg_payload = dict(payload, terminationReason='NO_TOOL_CALL', error=None, answer='Background running', sourceSequence=102)
                self.sidecar.handle_translate_event(4, dict(context=ctx, payload=bg_payload))
                bg = self.results[-1]
                self.assertIsNotNone(bg)
                self.assertEqual(bg['state'], {'working': {}})
                self.assertEqual(bg['workflow']['kind'], 'stopCandidate')
                self.assertTrue(bg['workflow']['hasPendingWork'])

                # 3) Running tool (status=2) blocks settlement and resets stability window.
                native_db.execute('UPDATE steps SET status=2 WHERE idx=1')
                native_db.commit()
                p3 = dict(payload, sourceSequence=103)
                clock[0] = 200.0
                self.sidecar.handle_translate_event(5, dict(context=ctx, payload=p3))
                self.assertIsNone(self.results[-1])
                clock[0] = 205.0
                self.sidecar.handle_translate_event(6, dict(context=ctx, payload=p3))
                self.assertIsNone(self.results[-1])
                native_db.execute('UPDATE steps SET status=3 WHERE idx=1')
                native_db.commit()
                # Must wait a full fresh 2.0s after work finishes.
                clock[0] = 205.5
                self.sidecar.handle_translate_event(7, dict(context=ctx, payload=p3))
                self.assertIsNone(self.results[-1])
                clock[0] = 207.4
                self.sidecar.handle_translate_event(8, dict(context=ctx, payload=p3))
                self.assertIsNone(self.results[-1])
                clock[0] = 207.5
                self.sidecar.handle_translate_event(9, dict(context=ctx, payload=p3))
                self.assertEqual(self.results[-1]['workflow']['kind'], 'failed')

                # 4) has_waiting_steps=1 blocks settlement.
                summary_db.execute('UPDATE conversation_summaries SET has_waiting_steps=1 WHERE conversation_id=?', (conv_id,))
                summary_db.commit()
                p4 = dict(payload, sourceSequence=104)
                clock[0] = 300.0
                self.sidecar.handle_translate_event(10, dict(context=ctx, payload=p4))
                clock[0] = 305.0
                self.sidecar.handle_translate_event(11, dict(context=ctx, payload=p4))
                self.assertIsNone(self.results[-1])
                summary_db.execute('UPDATE conversation_summaries SET has_waiting_steps=0 WHERE conversation_id=?', (conv_id,))
                summary_db.commit()

                # 5) Active child subagent blocks settlement (parent_conversation_id and spawner_conversation_id).
                summary_db.execute(
                    'INSERT INTO conversation_summaries VALUES(?,?,?,?,?,?,?,?)',
                    (child_id, 'CASCADE_RUN_STATUS_RUNNING', 1, 2, 'c1', 0, conv_id, ''),
                )
                summary_db.commit()
                p5 = dict(payload, sourceSequence=105)
                clock[0] = 400.0
                self.sidecar.handle_translate_event(12, dict(context=ctx, payload=p5))
                clock[0] = 405.0
                self.sidecar.handle_translate_event(13, dict(context=ctx, payload=p5))
                self.assertIsNone(self.results[-1])
                summary_db.execute(
                    'UPDATE conversation_summaries SET status=?, not_fully_idle=0 WHERE conversation_id=?',
                    ('CASCADE_RUN_STATUS_IDLE', child_id),
                )
                summary_db.commit()

                # 6) Transient SQLite lock resets stability window.
                p6 = dict(payload, sourceSequence=106)
                clock[0] = 500.0
                self.sidecar.handle_translate_event(14, dict(context=ctx, payload=p6))
                self.assertIsNone(self.results[-1])
                locker = sqlite3.connect(native_db_path, isolation_level=None)
                try:
                    locker.execute('BEGIN EXCLUSIVE')
                    clock[0] = 501.5
                    self.sidecar.handle_translate_event(15, dict(context=ctx, payload=p6))
                    self.assertIsNone(self.results[-1])
                finally:
                    locker.execute('ROLLBACK')
                    locker.close()
                clock[0] = 502.5
                self.sidecar.handle_translate_event(16, dict(context=ctx, payload=p6))
                self.assertIsNone(self.results[-1])
                clock[0] = 504.4
                self.sidecar.handle_translate_event(17, dict(context=ctx, payload=p6))
                self.assertIsNone(self.results[-1])
                clock[0] = 504.5
                self.sidecar.handle_translate_event(18, dict(context=ctx, payload=p6))
                self.assertEqual(self.results[-1]['workflow']['kind'], 'failed')

                # 7) Summary mutation (last_modified_time change) resets stability window.
                p7 = dict(payload, sourceSequence=107)
                clock[0] = 600.0
                self.sidecar.handle_translate_event(19, dict(context=ctx, payload=p7))
                summary_db.execute('UPDATE conversation_summaries SET last_modified_time=? WHERE conversation_id=?', ('r2', conv_id))
                summary_db.commit()
                clock[0] = 601.5
                self.sidecar.handle_translate_event(20, dict(context=ctx, payload=p7))
                self.assertIsNone(self.results[-1])
                clock[0] = 603.4
                self.sidecar.handle_translate_event(21, dict(context=ctx, payload=p7))
                self.assertIsNone(self.results[-1])
                clock[0] = 603.5
                self.sidecar.handle_translate_event(22, dict(context=ctx, payload=p7))
                self.assertEqual(self.results[-1]['workflow']['kind'], 'failed')

                # 8) Mismatched error text stays rejected even after 2.0s.
                p8 = dict(payload, error='Unrelated error text', sourceSequence=108)
                clock[0] = 700.0
                self.sidecar.handle_translate_event(23, dict(context=ctx, payload=p8))
                clock[0] = 705.0
                self.sidecar.handle_translate_event(24, dict(context=ctx, payload=p8))
                self.assertIsNone(self.results[-1])

                # 9) Fig. 2 normal not_fully_idle=0 settles immediately without waiting 2.0s.
                summary_db.execute('UPDATE conversation_summaries SET not_fully_idle=0 WHERE conversation_id=?', (conv_id,))
                summary_db.commit()
                p9 = dict(payload, fullyIdle=True, sourceSequence=109)
                clock[0] = 800.0
                self.sidecar.handle_translate_event(25, dict(context=ctx, payload=p9))
                fig2 = self.results[-1]
                self.assertIsNotNone(fig2)
                self.assertIn('doneWorking', fig2['state'])
                self.assertEqual(fig2['workflow']['kind'], 'failed')
            finally:
                self.sidecar._monotonic = orig_monotonic
                native_db.close()
                summary_db.close()

    def test_superseded_error_with_flushed_system_message_and_post_invocation_backfill(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            conv_id = '55555555-5555-4555-8555-555555555555'
            artifact = root/'brain'/conv_id
            logs = artifact/'.system_generated'/'logs'
            logs.mkdir(parents=True)
            file = logs/'transcript_full.jsonl'
            t1_user = dict(step_index=0, type='USER_INPUT', source='USER_EXPLICIT', content='<USER_REQUEST>\nTask 1\n</USER_REQUEST>')
            t1_cmd = dict(step_index=1, type='GENERIC', source='MODEL', status='DONE', content='bg run_command finished')
            # step_index 2 omitted native ERROR
            flushed_sys = dict(step_index=3, type='SYSTEM_MESSAGE', source='SYSTEM', status='DONE', content='Background command finished')
            t2_user = dict(step_index=4, type='USER_INPUT', source='USER_EXPLICIT', content='<USER_REQUEST>\n继续\n</USER_REQUEST>')
            file.write_text(''.join(json.dumps(r) + '\n' for r in (t1_user, t1_cmd, flushed_sys, t2_user)))

            summary_db = sqlite3.connect(root/'conversation_summaries.db')
            summary_db.execute('CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time)')
            summary_db.execute('INSERT INTO conversation_summaries VALUES(?,?,?,?,?)', (conv_id, 'CASCADE_RUN_STATUS_RUNNING', 1, 5, 'r1'))
            summary_db.commit()

            (root/'conversations').mkdir()
            native_db = sqlite3.connect(root/'conversations'/(conv_id + '.db'))
            native_db.execute('CREATE TABLE steps(idx,step_type,status,step_payload)')
            native_db.execute('INSERT INTO steps VALUES(?,?,?,?)', (2, 17, 3, b'request failed: EOF'))
            native_db.commit()

            ctx = {'TMUX_PANE': '%1', 'CTRLX_INGRESS_ACK': '1', 'CTRLX_WORKFLOW_VERSION': '1'}
            err_payload = dict(
                hookEventName='Stop',
                conversationId=conv_id,
                nativeTurnID='step-0',
                transcriptPath=str(file),
                artifactDirectoryPath=str(artifact),
                fullyIdle=False,
                terminationReason='ERROR',
                error='request failed: EOF',
                answer='',
                input='Task 1',
                sourceSequence=201,
                nativeTranscriptTail=self.bridge.record_boundary(t1_cmd),
            )

            # Superseded ERROR across flushed SYSTEM_MESSAGE + USER_EXPLICIT settles immediately as workflow-only .failed.
            self.sidecar.handle_translate_event(1, dict(context=ctx, payload=err_payload))
            superseded = self.results[-1]
            self.assertIsNotNone(superseded)
            self.assertNotIn('state', superseded)
            self.assertEqual(superseded['workflow']['kind'], 'failed')
            self.assertEqual(superseded['workflow']['text'], 'request failed: EOF')

            # Wrong error payload across SYSTEM_MESSAGE still fails closed.
            self.sidecar.handle_translate_event(2, dict(context=ctx, payload=dict(err_payload, error='Different failure', sourceSequence=202)))
            self.assertIsNone(self.results[-1])

            # PostInvocation backfills submitted when PreInvocation(0) was skipped.
            post_t2 = dict(
                hookEventName='PostInvocation',
                conversationId=conv_id,
                nativeTurnID='step-4',
                transcriptPath=str(file),
                artifactDirectoryPath=str(artifact),
                input='继续',
                nativeSubmittedAt='2026-12-28T10:00:00Z',
                sourceSequence=203,
            )
            self.sidecar.handle_translate_event(3, dict(context=ctx, payload=post_t2))
            backfilled = self.results[-1]
            self.assertIsNotNone(backfilled)
            self.assertEqual(backfilled['state'], {'working': {}})
            self.assertEqual(backfilled['workflow']['kind'], 'submitted')
            self.assertEqual(backfilled['workflow']['nativeTurnID'], 'step-4')
            self.assertEqual(backfilled['workflow']['text'], '继续')

            # Duplicate PostInvocation for the same turn is deduplicated.
            self.sidecar.handle_translate_event(4, dict(context=ctx, payload=dict(post_t2, sourceSequence=204)))
            self.assertIsNone(self.results[-1])

            # PostInvocation after PreInvocation for a new turn is also deduplicated.
            pre_t3 = dict(
                hookEventName='PreInvocation',
                conversationId=conv_id,
                nativeTurnID='step-6',
                transcriptPath=str(file),
                artifactDirectoryPath=str(artifact),
                input='Task 3',
                nativeSubmittedAt='2026-12-28T10:01:00Z',
                sourceSequence=205,
            )
            self.sidecar.handle_translate_event(5, dict(context=ctx, payload=pre_t3))
            self.assertEqual(self.results[-1]['workflow']['kind'], 'submitted')
            self.sidecar.handle_translate_event(6, dict(context=ctx, payload=dict(pre_t3, hookEventName='PostInvocation', sourceSequence=206)))
            self.assertIsNone(self.results[-1])

            # PostInvocation without workflow bridge returns None.
            self.sidecar.handle_translate_event(7, dict(context={'TMUX_PANE': '%1'}, payload=dict(post_t2, nativeTurnID='step-8', input='No bridge', sourceSequence=207)))
            self.assertIsNone(self.results[-1])

            # PostInvocation arriving late after a settled non-superseded Stop does not revert doneWorking to working.
            t4_user = dict(step_index=5, type='USER_INPUT', source='USER_EXPLICIT', content='<USER_REQUEST>\nTask 4\n</USER_REQUEST>')
            t4_reply = dict(step_index=6, type='PLANNER_RESPONSE', source='MODEL', status='DONE', content='Done 4', tool_calls=[])
            file.write_text(''.join(json.dumps(r) + '\n' for r in (t1_user, t1_cmd, flushed_sys, t2_user, t4_user, t4_reply)))
            summary_db.execute('UPDATE conversation_summaries SET status=?, not_fully_idle=0, step_count=7 WHERE conversation_id=?', ('CASCADE_RUN_STATUS_IDLE', conv_id))
            summary_db.commit()
            stop_t4 = dict(
                hookEventName='Stop',
                conversationId=conv_id,
                nativeTurnID='step-5',
                transcriptPath=str(file),
                artifactDirectoryPath=str(artifact),
                fullyIdle=True,
                terminationReason='NO_TOOL_CALL',
                answer='Done 4',
                input='Task 4',
                nativeSubmittedAt='2026-12-28T10:02:00Z',
                sourceSequence=208,
                nativeTranscriptTail=self.bridge.record_boundary(t4_reply),
            )
            self.sidecar.handle_translate_event(8, dict(context=ctx, payload=stop_t4))
            self.assertEqual(self.results[-1]['workflow']['kind'], 'stopCandidate')
            late_post_t4 = dict(
                hookEventName='PostInvocation',
                conversationId=conv_id,
                nativeTurnID='step-5',
                transcriptPath=str(file),
                artifactDirectoryPath=str(artifact),
                input='Task 4',
                nativeSubmittedAt='2026-12-28T10:02:00Z',
                sourceSequence=209,
            )
            self.sidecar.handle_translate_event(9, dict(context=ctx, payload=late_post_t4))
            self.assertIsNone(self.results[-1])

            native_db.close()
            summary_db.close()

    def test_omitted_canceled_tool_step_before_terminal_error_and_fail_closed_guards(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            conv_id = '55555555-5555-4555-8555-555555555555'
            artifact = root/'brain'/conv_id
            logs = artifact/'.system_generated'/'logs'
            logs.mkdir(parents=True)
            file = logs/'transcript_full.jsonl'
            user = dict(step_index=0, type='USER_INPUT', source='USER_EXPLICIT', content='<USER_REQUEST>\nFix accepted items\n</USER_REQUEST>')
            interim = dict(step_index=1, type='PLANNER_RESPONSE', source='MODEL', status='DONE', content='Interim background reply', tool_calls=[])
            sys_msg = dict(step_index=2, type='SYSTEM_MESSAGE', source='SYSTEM', status='DONE', content='Background finished')
            planner_tools = dict(step_index=3, type='PLANNER_RESPONSE', source='MODEL', status='DONE', content='', tool_calls=[dict(name='edit_file'), dict(name='run_command')])
            edit_done = dict(step_index=4, type='GENERIC', source='MODEL', status='DONE', content='Made 1 replacement')
            # step_index 5 omitted: (132, 6) CORTEX_STEP_STATUS_CANCELED run_command
            # step_index 6 omitted: (17, 3) terminal executor ERROR referencing canceled step 5
            file.write_text(''.join(json.dumps(r) + '\n' for r in (user, interim, sys_msg, planner_tools, edit_done)))

            err_msg = 'agent executor error: expected pending tool step at index 5, got status CORTEX_STEP_STATUS_CANCELED'
            summary_db = sqlite3.connect(root/'conversation_summaries.db')
            summary_db.execute('CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time)')
            summary_db.execute('INSERT INTO conversation_summaries VALUES(?,?,?,?,?)', (conv_id, 'CASCADE_RUN_STATUS_IDLE', 0, 7, 'r1'))
            summary_db.commit()

            (root/'conversations').mkdir()
            native_db = sqlite3.connect(root/'conversations'/(conv_id + '.db'))
            native_db.execute('CREATE TABLE steps(idx,step_type,status,step_payload)')
            native_db.execute('INSERT INTO steps VALUES(?,?,?,?)', (5, 132, 6, b'run_command canceled'))
            native_db.execute('INSERT INTO steps VALUES(?,?,?,?)', (6, 17, 3, ('Agent execution terminated due to error. ' + err_msg).encode()))
            native_db.commit()

            ctx = {'TMUX_PANE': '%1', 'CTRLX_INGRESS_ACK': '1', 'CTRLX_WORKFLOW_VERSION': '1'}
            base_payload = dict(
                hookEventName='Stop',
                conversationId=conv_id,
                nativeTurnID='step-0',
                transcriptPath=str(file),
                artifactDirectoryPath=str(artifact),
                fullyIdle=True,
                answer='',
                input='Fix accepted items',
                nativeTranscriptTail=self.bridge.record_boundary(edit_done),
            )
            err_payload = dict(base_payload, terminationReason='ERROR', error=err_msg)

            # 1) Live perf-cpu shape (idle): omitted (132, 6) + (17, 3) verifies and emits failed workflow receipt.
            self.sidecar.handle_translate_event(1, dict(context=ctx, payload=err_payload))
            failed_event = self.results[-1]
            self.assertIsNotNone(failed_event)
            self.assertIn('doneWorking', failed_event['state'])
            self.assertEqual(failed_event['workflow']['kind'], 'failed')
            self.assertEqual(failed_event['workflow']['text'], err_msg)

            # 2) Fail-closed guards: DONE/RUNNING/WAITING tool steps and USER_INPUT in the gap remain rejected.
            for req_id, (bad_type, bad_status) in enumerate(((132, 3), (132, 5), (132, 2), (132, 9), (14, 3), (15, 3)), start=2):
                native_db.execute('UPDATE steps SET step_type=?, status=? WHERE idx=5', (bad_type, bad_status))
                native_db.commit()
                self.sidecar.handle_translate_event(req_id, dict(context=ctx, payload=err_payload))
                self.assertIsNone(self.results[-1], f'Expected fail-closed for omitted ({bad_type}, {bad_status})')

            native_db.execute('UPDATE steps SET step_type=132, status=6 WHERE idx=5')
            native_db.commit()

            # 3) Live perf-cpu shape (superseded): user follow-up after omitted (132, 6) + (17, 3) still settles failed receipt.
            followup = dict(step_index=7, type='USER_INPUT', source='USER_EXPLICIT', content='<USER_REQUEST>\n继续\n</USER_REQUEST>')
            followup_reply = dict(step_index=8, type='PLANNER_RESPONSE', source='MODEL', status='DONE', content='Final report', tool_calls=[])
            file.write_text(''.join(json.dumps(r) + '\n' for r in (user, interim, sys_msg, planner_tools, edit_done, followup, followup_reply)))
            summary_db.execute('UPDATE conversation_summaries SET step_count=9, last_modified_time=?', ('r2',))
            summary_db.commit()
            self.sidecar.handle_translate_event(10, dict(context=ctx, payload=err_payload))
            superseded_event = self.results[-1]
            self.assertIsNotNone(superseded_event)
            self.assertNotIn('state', superseded_event)
            self.assertEqual(superseded_event['workflow']['kind'], 'failed')
            self.assertEqual(superseded_event['workflow']['text'], err_msg)

            # 4) Mid-turn omitted (132, 6) before a genuine recovered reply verifies stopCandidate,
            # while a stale pre-cancel interim reply without a post-cancel reply stays blocked.
            recovered = dict(step_index=7, type='PLANNER_RESPONSE', source='MODEL', status='DONE', content='Recovered after cancel', tool_calls=[])
            file.write_text(''.join(json.dumps(r) + '\n' for r in (user, interim, sys_msg, planner_tools, edit_done, recovered)))
            summary_db.execute('UPDATE conversation_summaries SET step_count=8, last_modified_time=?', ('r3',))
            summary_db.commit()
            recovered_payload = dict(
                base_payload,
                terminationReason='NO_TOOL_CALL',
                answer='Recovered after cancel',
                nativeTranscriptTail=self.bridge.record_boundary(recovered),
            )
            self.sidecar.handle_translate_event(11, dict(context=ctx, payload=recovered_payload))
            recovered_event = self.results[-1]
            self.assertIsNotNone(recovered_event)
            self.assertEqual(recovered_event['workflow']['kind'], 'stopCandidate')
            self.assertEqual(recovered_event['workflow']['text'], 'Recovered after cancel')

            stale_sys = dict(step_index=6, type='SYSTEM_MESSAGE', source='SYSTEM', status='DONE', content='After cancel')
            file.write_text(''.join(json.dumps(r) + '\n' for r in (user, interim, sys_msg, planner_tools, edit_done, stale_sys)))
            summary_db.execute('UPDATE conversation_summaries SET step_count=7, last_modified_time=?', ('r4',))
            summary_db.commit()
            stale_payload = dict(
                base_payload,
                terminationReason='NO_TOOL_CALL',
                answer='Interim background reply',
                nativeTranscriptTail=self.bridge.record_boundary(stale_sys),
            )
            self.sidecar.handle_translate_event(12, dict(context=ctx, payload=stale_payload))
            stale_event = self.results[-1]
            self.assertIsNotNone(stale_event)
            self.assertIn('doneWorking', stale_event['state'])
            self.assertNotIn('workflow', stale_event)

            native_db.close()
            summary_db.close()

    def test_bundle_matches_canonical_plugin(self):
        bundled = ROOT.parents[1]/'CtrlxPackage/Sources/CtrlxServerCore/PluginBundles/plugins/antigravity'
        for name in ('plugin.json','bin/sidecar','scripts/hook.py','README.md'):
            self.assertEqual((ROOT/name).read_bytes(),(bundled/name).read_bytes())


if __name__ == '__main__':
    unittest.main()
