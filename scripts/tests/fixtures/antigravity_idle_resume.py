"""Private native identity fixture; no personal login, installed plugin or live pane.

The Swift opt-in test reads the child PID, verifies idle Resume, then asks for
/new and verifies that discovery follows the current session rather than argv.
"""
import fcntl
import json
import os
from pathlib import Path
import pty
import select
import shutil
import struct
import subprocess
import sys
import tempfile
import termios
import time


def wait_for(fd, markers):
    end = time.monotonic() + 20
    output = b''
    while time.monotonic() < end:
        if select.select([fd], [], [], .1)[0]:
            data = os.read(fd, 65536)
            if not data:
                raise RuntimeError('Native terminal exited')
            output = (output + data)[-65536:]
            for marker in markers:
                if marker in output:
                    return marker
    raise TimeoutError('Native terminal did not reach the expected prompt')


def next_command():
    if not select.select([sys.stdin], [], [], 30)[0]:
        raise TimeoutError('Identity test did not return control')
    return sys.stdin.readline().strip()


with tempfile.TemporaryDirectory(prefix='ctrlx-agy-native-identity-') as directory:
    root = Path(directory).resolve()
    config = root / '.gemini/antigravity-cli'
    config.mkdir(parents=True)
    (config / 'settings.json').write_text(json.dumps({
        'onboardingComplete': True, 'modelProvider': 'gemini', 'model': 'Fixture',
        'customModelsConfig': {'customModels': {'fixture': {
            'modelName': 'gemini-api://fixture', 'label': 'Fixture',
            'toolFormatterType': 'TOOL_FORMATTER_TYPE_NONE', 'modelFeatures': {'supportsThinking': False},
        }}},
    }))
    # An intentionally unavailable provider seeds only a local error transcript.
    # All outbound requests point to a closed loopback port.
    env = dict(PATH=os.environ['PATH'], HOME=str(root), XDG_CONFIG_HOME=str(root / '.config'),
               ANTIGRAVITY_GEMINI_DIR=str(root / '.gemini'), GEMINI_API_KEY='private-fixture-only',
               AGY_ADC_AUTH='false', TERM='xterm-256color', HTTPS_PROXY='http://127.0.0.1:1',
               HTTP_PROXY='http://127.0.0.1:1', ALL_PROXY='http://127.0.0.1:1', NO_PROXY='')
    agy = shutil.which('agy')
    if not agy:
        raise RuntimeError('agy is not installed')
    settings = '{"modelProvider":"gemini","altScreenMode":"never"}'
    subprocess.run([agy, '--settings', settings, '-p', 'Private offline identity fixture', '--output-format', 'json'],
                   cwd=root, env=env, capture_output=True, timeout=20)
    ids = [p.stem for p in (config / 'conversations').glob('*.db')]
    if len(ids) != 1:
        raise RuntimeError('The private native history was not created')
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 40, 140, 0, 0))
    process = subprocess.Popen([agy, '--settings', settings, '--conversation', ids[0]],
                               cwd=root, env=env, stdin=slave, stdout=slave, stderr=slave, start_new_session=True)
    os.close(slave)
    try:
        trust, ready = b'Do you trust the contents of this project?', b'? for shortcuts'
        if wait_for(master, [trust, ready]) == trust:
            os.write(master, b'\r')  # Trust this disposable fixture directory only.
            wait_for(master, [ready])
        print(json.dumps(dict(pid=str(process.pid), root=str(root / '.gemini'), sessionID=ids[0])), flush=True)
        if next_command() != 'new':
            raise RuntimeError('Unexpected fixture command')
        os.write(master, b'/new\r')
        wait_for(master, [ready])
        print('{"switched":true}', flush=True)
        next_command()
    finally:
        process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
        os.close(master)
