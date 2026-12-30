"""Private agy 1.5.x/1.6.x acceptance. No real account, global install or live pane.

CTRLX_ANTIGRAVITY_NATIVE_TESTS=1 python3 -m unittest discover -s plugins/antigravity/tests -p test_native_bridge.py -v
The loopback TLS proxy only answers Gemini requests made with the fixture key.
"""
import http.server
import json
import os
import queue
import shlex
import concurrent.futures
from pathlib import Path
import shutil
import socket
import ssl
import struct
import subprocess
import tempfile
import threading
import unittest
from unittest.mock import patch

from test_sidecar import ROOT, load

AGY = shutil.which('agy')


@unittest.skipUnless(os.environ.get('CTRLX_ANTIGRAVITY_NATIVE_TESTS') == '1' and AGY, 'Enable native Antigravity acceptance explicitly with agy installed.')
class NativeAntigravityTests(unittest.TestCase):
    def test_native_install_execute_resume_and_failure(self):
        self.native_case()

    def test_native_upgrade_uses_the_host_published_skills(self):
        self.native_case(upgrade=True)

    def test_native_stop_hooks_can_continue_twice_without_an_early_completion(self):
        self.native_case(continue_count=2)

    def test_native_user_message_injection_keeps_completion_on_the_original_input(self):
        self.native_case(inject=True)

    def test_native_error_stop_can_continue_to_success_without_failing_the_workflow(self):
        self.native_case(recover_error=True)

    def test_native_question_hooks_notify_and_resolve_the_same_call(self):
        self.native_case(question=True)

    def test_native_question_recovers_when_sidecar_restarts_and_tool_completion_is_lost(self):
        self.native_case(question=True, restart_question=True)

    def test_native_yolo_approves_commands_only_when_enabled_and_preserves_rules(self):
        for mode in ('off', 'on', 'ask', 'deny'):
            with self.subTest(mode=mode):
                self.native_case(permission=mode)

    @unittest.skipUnless(os.environ.get('CTRLX_NATIVE_CLI'), 'Provide the current-source CtrlxCLI for native caller acceptance.')
    def test_native_browser_command_identifies_the_actual_agy_process(self):
        cli = str(Path(os.environ['CTRLX_NATIVE_CLI']).resolve())
        check = 'import json,pathlib,subprocess;v=json.loads(pathlib.Path("caller.json").read_text());pathlib.Path("caller-executable.txt").write_bytes(subprocess.check_output(["ps","-p",str(v["pid"]),"-o","comm="]))'
        command = shlex.quote(cli) + ' browser identity > caller.json && python3 -c ' + shlex.quote(check) + ' && printf fixture-approved > permission-proof.txt'
        self.native_case(permission='on', tool_command=command)

    def native_case(self, continue_count=0, inject=False, recover_error=False, upgrade=False, question=False, restart_question=False, permission=None, tool_command=None):
        with tempfile.TemporaryDirectory(prefix='cx-agy-',dir='/tmp') as directory:
            root = Path(directory)
            version_env = dict(PATH=os.environ['PATH'], HOME=str(root), XDG_CONFIG_HOME=str(root/'.config'),
                               AGY_CLI_DISABLE_AUTO_UPDATE='1')
            version = subprocess.check_output([AGY, '--version'], env=version_env, text=True, timeout=5).strip()
            self.assertRegex(version, r'^1\.[56]\.\d+$')
            standalone = ['--no-server'] if version.startswith('1.6.') else []
            cert, key = root/'cert.pem', root/'key.pem'
            subprocess.run(['openssl','req','-x509','-newkey','rsa:2048','-nodes','-days','1','-keyout',str(key),'-out',str(cert),'-subj','/CN=generativelanguage.googleapis.com','-addext','subjectAltName=DNS:generativelanguage.googleapis.com'],check=True,capture_output=True)
            tls=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            tls.load_cert_chain(cert,key)
            requests=[]
            request_bodies=[]
            telemetry=[]
            mode={'failed':False}
            continuing=threading.Event()
            first_stop_checked=threading.Event()
            release=threading.Event()
            completion_events=queue.Queue()

            class Proxy(http.server.BaseHTTPRequestHandler):
                def log_message(self,*args): pass
                def do_CONNECT(self):
                    if self.path != 'generativelanguage.googleapis.com:443':
                        self.send_error(502)
                        return
                    self.send_response(200); self.end_headers()
                    self.connection=tls.wrap_socket(self.connection,server_side=True)
                    self.rfile=self.connection.makefile('rb'); self.wfile=self.connection.makefile('wb')
                    self.close_connection=False
                    try:
                        self.handle_one_request()
                    finally:
                        self.connection.close()
                def do_POST(self):
                    body=self.rfile.read(int(self.headers.get('Content-Length','0')))
                    if self.path == '/v1/logs':
                        telemetry.append(json.loads(body));self.send_response(200);self.end_headers();self.wfile.write(b'{}');return
                    requests.append(self.path)
                    request_bodies.append(json.loads(body))
                    if mode['failed'] or (recover_error and len(requests)==1):
                        self.send_response(400);self.send_header('Content-Type','application/json');self.end_headers()
                        self.wfile.write(b'{"error":{"code":400,"message":"Private fixture error","status":"INVALID_ARGUMENT"}}')
                        return
                    if (continue_count or recover_error) and len(requests) == 2:
                        continuing.set()
                        release.wait(timeout=15)
                    answer='Same answer' if continue_count else 'Fixture answer '+str(len(requests))
                    parts = [{'text':answer}]
                    if question and len(requests) == 1:
                        parts = [{'functionCall':dict(name='ask_question', args=dict(questions=[dict(question='Which private fixture?', options=['One','Two'], is_multi_select=False)]))}]
                    if permission and len(requests) == 1:
                        parts = [{'functionCall':dict(name='run_command', args=dict(CommandLine=tool_command or 'printf fixture-approved > permission-proof.txt', toolSummary='Write private permission fixture', WaitMsBeforeAsync=5000))}]
                    response={'candidates':[{'content':{'role':'model','parts':parts},'finishReason':'STOP'}],'usageMetadata':{'promptTokenCount':20,'candidatesTokenCount':5,'totalTokenCount':25}}
                    self.send_response(200);self.send_header('Content-Type','text/event-stream');self.end_headers()
                    self.wfile.write(('data: '+json.dumps(response)+'\n\n').encode())

            proxy=http.server.ThreadingHTTPServer(('127.0.0.1',0),Proxy)
            thread=threading.Thread(target=proxy.serve_forever,daemon=True);thread.start()
            endpoint=root/'ingress.sock'
            listener=socket.socket(socket.AF_UNIX,socket.SOCK_STREAM);listener.bind(str(endpoint));listener.listen()
            listener.settimeout(.1)
            frames=[]
            pending={}
            pending_lock=threading.Lock()
            stopped=threading.Event()
            def receive():
                nonlocal sidecar
                while not stopped.is_set():
                    try: client,_=listener.accept()
                    except socket.timeout: continue
                    with client:
                        client.settimeout(5)
                        buffer=b''
                        while len(buffer)<4:
                            buffer+=client.recv(4-len(buffer))
                        count=struct.unpack('>I',buffer)[0];buffer=b''
                        while len(buffer)<count:
                            chunk=client.recv(count-len(buffer))
                            if not chunk: raise ValueError('truncated native frame')
                            buffer+=chunk
                        frame=json.loads(buffer)
                        frames.append(frame)
                        native_permission = frame['context'].get('CTRLX_NATIVE_TOOL_PERMISSION') == '1'
                        client.sendall(b'\x02' if native_permission and permission != 'off' else b'\x01')
                        payload=frame['payload']
                        with pending_lock:
                            if restart_question and payload['hookEventName']=='PostToolUse':
                                restarted=load(ROOT/'bin/sidecar','agy_native_restarted')
                                restarted.ENV.update(sidecar.ENV)
                                restarted.SETTINGS.update(sidecar.SETTINGS)
                                restarted.respond=respond
                                sidecar=restarted
                                self.assertEqual(sidecar.QUESTIONS,{})
                                continue  # The native PostToolUse was lost during restart.
                            if payload['hookEventName']=='PreInvocation':
                                pending.clear()
                            if payload['hookEventName']=='Stop':
                                sidecar.handle_translate_event(3,dict(pluginID='antigravity',context=frame['context'],payload=payload))
                                first_stop_checked.set()
                                if results[-1] is None:
                                    pending['stop']=frame
                            else:
                                sidecar.handle_translate_event(3,dict(pluginID='antigravity',context=frame['context'],payload=payload))
            receiver=threading.Thread(target=receive);receiver.start()
            env={'PATH':os.environ['PATH'],'HOME':str(root),'XDG_CONFIG_HOME':str(root/'.config'),'BROWSER':'false','GEMINI_API_KEY':'fixture-only','SSL_CERT_FILE':str(cert),'HTTPS_PROXY':f'http://127.0.0.1:{proxy.server_port}','ANTIGRAVITY_GEMINI_DIR':str(root/'.gemini'),'TMUX_PANE':'%98','AGY_CLI_DISABLE_AUTO_UPDATE':'1'}
            config=root/'.gemini/antigravity-cli';config.mkdir(parents=True)
            (config/'settings.json').write_text(json.dumps(dict(modelProvider='gemini',model='Fixture',customModelsConfig=dict(customModels=dict(fixture=dict(modelName='gemini-api://fixture',label='Fixture',toolFormatterType='TOOL_FORMATTER_TYPE_NONE',modelFeatures=dict(supportsThinking=False)))))))
            if permission:
                settings = json.loads((config/'settings.json').read_text())
                settings.update(agentMode='accept-edits', toolPermission='request-review')
                if permission in ('ask', 'deny'):
                    settings['permissions'] = {permission:['command(*)']}
                (config/'settings.json').write_text(json.dumps(settings))
            sidecar=load(ROOT/'bin/sidecar','agy_native_sidecar')
            results=[]
            def respond(i,r):
                results.append(r)
                if r and r.get('workflow',{}).get('kind') in ('stopCandidate','failed'):
                    completion_events.put(r)
            sidecar.respond=respond
            def poll():
                while not stopped.wait(.01):
                    with pending_lock:
                        frame=pending.get('stop')
                        if frame:
                            count=len(results)
                            sidecar.handle_translate_event(3,dict(pluginID='antigravity',context=frame['context'],payload=frame['payload']))
                            if len(results)>count and results[-1] is not None:
                                pending.clear()
            poller=threading.Thread(target=poll);poller.start()
            sidecar.SETTINGS['command_path']=AGY
            # Same resource contract as the Host: sidecar root in PluginEnv,
            # shared app skills published beside the authenticated ingress.
            sidecar.ENV['marketplaceSource']=str(ROOT)
            (root/'session-skills-root').write_text(str(ROOT.parents[1]/'plugin/ctrlx/skills'))
            sidecar.ENV['otlpReceiverEndpoint']=f'http://127.0.0.1:{proxy.server_port}'
            try:
                with patch.dict(os.environ,{**env,'CTRLX_PLUGIN_ROOT':str(ROOT),'CTRLX_INGRESS_SOCK':str(endpoint)},clear=True):
                    if upgrade:
                        legacy=root/'legacy-plugin'
                        (legacy/'scripts').mkdir(parents=True)
                        (legacy/'plugin.json').write_text(json.dumps(dict(name='ctrlx',version='0.1.1')))
                        shutil.copyfile(ROOT/'scripts/hook.py',legacy/'scripts/hook.py')
                        sidecar.cli({},['plugin','install',str(legacy)])
                        self.assertEqual(sidecar.installed_entry({})['version'],'0.1.1')
                    sidecar.handle_install(1,{})
                    sidecar.handle_install_status(2,{})
                    self.assertEqual(results[-1],{'installed':{'version':sidecar.VERSION}})
                if continue_count or inject or recover_error:
                    (root/'.agents').mkdir()
                    script=root/'fixture-hook.py'
                    script.write_text('import json,sys\np=json.load(sys.stdin)\n'
                                      + ('if p["hookEventName"]=="Stop" and p.get("terminationReason")=="NO_TOOL_CALL" and p.get("executionNum",0)<'+str(continue_count)+': print(json.dumps({"decision":"continue","reason":"Continue private fixture"}))\n' if continue_count else '')
                                      + ('if p["hookEventName"]=="Stop" and p.get("terminationReason")=="ERROR" and p.get("executionNum")==0 and p.get("lastUserInput")=="First private task": print(json.dumps({"decision":"continue","reason":"Recover private fixture error"}))\n' if recover_error else '')
                                      + ('if p["hookEventName"]=="PreInvocation": print(json.dumps({"injectSteps":[{"userMessage":"Injected private context"}]}))\n' if inject else ''))
                    hook=dict(type='command',command='python3 '+str(script),timeout=10)
                    (root/'.agents/hooks.json').write_text(json.dumps({'fixture':dict(enabled=True,**{'Stop':[hook],'PreInvocation':[hook]})}))
                def run(task, conversation=None):
                    args=[AGY,*standalone,'-p',task,'--output-format','json','--model','Fixture']
                    if conversation: args += ['--conversation',conversation]
                    process=subprocess.run(args,cwd=root,env=env,capture_output=True,text=True,timeout=45)
                    result=json.loads(process.stdout)
                    return process,result
                if continue_count or recover_error:
                    with concurrent.futures.ThreadPoolExecutor() as executor:
                        future=executor.submit(run,'First private task')
                        try:
                            self.assertTrue(continuing.wait(15),'Native hook did not continue')
                            self.assertTrue(first_stop_checked.wait(5),'Initial Stop was not verified')
                            self.assertTrue(completion_events.empty(),'An intermediate Stop completed the task')
                        finally:
                            release.set()
                        first,result=future.result(timeout=45)
                else:
                    first,result=run('First private task')
                self.assertEqual(first.returncode,0,first.stderr)
                for skill_name in ('file-links', 'swift-build', 'ctrlx-visual-explainer'):
                    skill=ROOT.parents[1]/'plugin/ctrlx/skills'/skill_name/'SKILL.md'
                    rule=skill.read_text().split('\n---\n',1)[1].strip()
                    # The real native loader must send the always-on rules to the
                    # model, without a skill invocation or a CtrlX prompt reminder.
                    self.assertIn(json.dumps(rule,ensure_ascii=False)[1:-1],json.dumps(request_bodies,ensure_ascii=False))
                conversation=result['conversation_id']
                first_answer='Same answer' if continue_count else 'Fixture answer '+str(2 if recover_error or question or permission else 1)
                if permission:
                    tool_results = [part['functionResponse'] for body in request_bodies
                                    for content in body.get('contents', []) for part in content.get('parts', [])
                                    if 'functionResponse' in part]
                    details = json.dumps(tool_results)[:2400]
                    self.assertEqual((root/'permission-proof.txt').exists(), permission == 'on',
                                     'Native command execution must follow YOLO and explicit ask/deny rules: '+permission+' '+details)
                    tool_frames = [f for f in frames if f['context'].get('CTRLX_NATIVE_TOOL_PERMISSION') == '1']
                    self.assertEqual(len(tool_frames), 1, details)
                    self.assertEqual(tool_frames[0]['payload']['toolCall']['name'], 'run_command')
                    if permission == 'on':
                        self.assertIn(first_answer,result['response'])
                        if tool_command:
                            identity = json.loads((root/'caller.json').read_text())
                            self.assertGreater(identity['pid'], 1)
                            self.assertTrue(identity['runtime'].startswith(str(identity['pid']) + '-'))
                            self.assertEqual(Path((root/'caller-executable.txt').read_text().strip()).name, 'agy')
                    return
                self.assertIn(first_answer,result['response'])
                first_completion=completion_events.get(timeout=5)
                self.assertEqual(first_completion['workflow']['kind'],'stopCandidate')
                self.assertEqual(first_completion['workflow']['text'],first_answer)
                second,result=run('Second private task',conversation)
                self.assertEqual(second.returncode,0,second.stderr)
                self.assertEqual(result['conversation_id'],conversation)
                second_answer='Same answer' if continue_count else 'Fixture answer '+str(3 if recover_error or question else 2)
                self.assertIn(second_answer,result['response'])
                second_completion=completion_events.get(timeout=5)
                self.assertEqual(second_completion['workflow']['text'],second_answer)
                catalog=subprocess.run([AGY,'models'],cwd=root,env=env,capture_output=True,text=True,timeout=15)
                self.assertEqual(catalog.returncode,0,catalog.stderr)
                self.assertIn('Fixture',catalog.stdout)
                mode['failed']=True
                failed,result=run('Failure private task',conversation)
                self.assertNotEqual(failed.returncode,0)
                self.assertIn('Private fixture error',result['error'])
                self.assertEqual(completion_events.get(timeout=5)['workflow']['kind'],'failed')
                sequences=[f['payload']['sourceSequence'] for f in frames]
                self.assertEqual(sequences,sorted(set(sequences)), 'Hook order must span separate Python processes')
                submitted=[f for f in frames if f['payload']['hookEventName']=='PreInvocation']
                self.assertEqual(list(dict.fromkeys(f['payload']['input'] for f in submitted)),['First private task','Second private task','Failure private task'])
                self.assertEqual(len({f['payload']['nativeTurnID'] for f in submitted}),3)
                stops=[f for f in frames if f['payload']['hookEventName']=='Stop']
                expected_reasons=['ERROR','NO_TOOL_CALL','NO_TOOL_CALL','ERROR'] if recover_error else ['NO_TOOL_CALL']*(2*(continue_count+1))+['ERROR']
                self.assertEqual([f['payload']['terminationReason'] for f in stops],expected_reasons)
                self.assertTrue(all(f['payload']['fullyIdle'] for f in stops))
                self.assertEqual(stops[1 if recover_error else 0]['payload']['answer'],first_answer)
                self.assertEqual(stops[-2]['payload']['answer'],second_answer)
                self.assertEqual(stops[-1]['payload']['answer'],'')
                self.assertEqual(len(telemetry),2*(continue_count+1)+(1 if question else 0))
                if question:
                    events = [r for r in results if r and r.get('notification',{}).get('isQuestion')]
                    self.assertEqual(len(events),1, [f['payload']['hookEventName'] for f in frames])
                    asked = events[0]
                    self.assertEqual(asked['notification']['body'],'Which private fixture?')
                    self.assertNotIn('state',asked)
                    if restart_question:
                        resumed = next(r for r in results[results.index(asked)+1:] if r and r.get('state') == {'working':{}})
                        self.assertTrue(resumed['allQuestionsResolved'])
                        self.assertNotIn('resolvedQuestionIDs',resumed)
                    else:
                        self.assertTrue(any(asked['notification']['questionID'] in r.get('resolvedQuestionIDs',[]) for r in results if r))
                    tool_frames = [f for f in frames if f['payload']['hookEventName'] in ('PreToolUse','PostToolUse')]
                    self.assertEqual([f['payload']['hookEventName'] for f in tool_frames],['PreToolUse','PostToolUse'])
                    self.assertEqual(tool_frames[0]['payload']['toolCall']['id'],tool_frames[1]['payload']['toolCall']['id'])
                attributes=telemetry[0]['resourceLogs'][0]['scopeLogs'][0]['logRecords'][0]['attributes']
                values={a['key']:a['value'] for a in attributes}
                self.assertEqual(values['session.id']['stringValue'],conversation)
                self.assertEqual(values['input_tokens']['intValue'],20)
                self.assertEqual(values['output_tokens']['intValue'],5)
                failures=[r for r in results if r and r.get('workflow',{}).get('kind')=='failed']
                self.assertEqual(len(failures),1)
                self.assertIn('Private fixture error',failures[0]['workflow']['text'])
                with patch.dict(os.environ,{**env,'CTRLX_PLUGIN_ROOT':str(ROOT),'CTRLX_INGRESS_SOCK':str(endpoint)},clear=True):
                    sidecar.handle_uninstall(4,{})
                    sidecar.handle_install_status(5,{})
                    self.assertEqual(results[-1],{'notInstalled':{}})
            finally:
                release.set()
                proxy.shutdown();proxy.server_close();thread.join()
                stopped.set();receiver.join(timeout=6);poller.join(timeout=6);listener.close()
                self.assertFalse(receiver.is_alive())
                self.assertFalse(poller.is_alive())


if __name__ == '__main__': unittest.main()
