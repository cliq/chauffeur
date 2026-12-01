#!/usr/bin/env python3
"""Antigravity CLI sessions through the real runtime against the signed-in account
(real model calls; use a cheap model). Antigravity keeps its sign-in in the keychain
and its settings and plugins under ~/.gemini, so this uses the real HOME: it installs
Chauffeur's plugin in ~/.gemini/config/plugins/chauffeur and removes it afterwards
unless it was there before. The runtime's data root is throwaway.

Checks, on session A (coordinated, launched with an initial task):
  - workspace trust is answered in the terminal, then the task is submitted
  - the model calls Chauffeur's discover tool and runs a shell command
  - status goes Running → Turn finished and the conversation UUID is adopted
  - a worker delegated to a new worktree starts without a trust prompt, reports a
    result, and Chauffeur wakes idle A by typing into its composer
  - mail from session B is announced at A's next prompt (PreInvocation reminder)
  - A resumes its recorded conversation after a stop

  swift build && Prototypes/antigravity_live_smoke.py [--model gemini-3.8-flash-low]
"""
import argparse, json, os, re, shutil, socket, sqlite3, struct, subprocess, sys, tempfile, time, urllib.request, uuid
from pathlib import Path

os.umask(0o077)
repo = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
parser.add_argument('--agy', default=str(Path.home() / '.local/bin/agy'))
parser.add_argument('--runtime', type=Path, default=repo / '.build/debug/ChauffeurRuntime')
parser.add_argument('--model', default='gemini-3.8-flash-low')
parser.add_argument('--timeout', type=int, default=300, help='seconds per turn')
parser.add_argument('--artifacts', type=Path, default=repo / '.local/antigravity-live-smoke')
options = parser.parse_args()
tmux = shutil.which('tmux')
assert tmux and os.access(options.agy, os.X_OK)
artifacts = options.artifacts.resolve(); artifacts.mkdir(parents=True, exist_ok=True)
plugin = Path.home() / '.gemini/config/plugins/chauffeur'
plugin_existed = plugin.exists()

def uid(): return str(uuid.uuid4()).upper()
def wait(probe, timeout=60, label='condition'):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            value = probe()
            if value: return value
        except (OSError, ValueError, AssertionError, KeyError, StopIteration, IndexError, TypeError): pass
        time.sleep(0.5)
    raise AssertionError('Timed out: ' + label)
def exact(s, n):
    b = bytearray()
    while len(b) < n:
        v = s.recv(n - len(b)); assert v, 'connection closed'; b.extend(v)
    return b

top = Path(tempfile.mkdtemp(prefix='chag-', dir='/tmp')).resolve()
root = top / 'Application Support' / 'Chauffeur'; root.mkdir(parents=True)
checkout = top / 'checkout'; checkout.mkdir()
subprocess.run(['git', '-C', str(checkout), 'init', '-q'], check=True)
(checkout / 'README.md').write_text('smoke\n')
subprocess.run(['git', '-C', str(checkout), 'add', 'README.md'], check=True)
subprocess.run(['git', '-C', str(checkout), '-c', 'user.name=Smoke', '-c', 'user.email=smoke@example.invalid', 'commit', '-qm', 'readme'], check=True)
environment = {k: v for k, v in os.environ.items() if not k.startswith(('CHAUFFEUR_', 'ANTIGRAVITY_', 'CLAUDE', 'TMUX'))}
log = open(artifacts / 'runtime.private.log', 'w')
runtime = subprocess.Popen([str(options.runtime.resolve(strict=True)), '--data-dir', str(root)], stdout=log, stderr=log, env=environment)
def call(method, params=None, timeout=30):
    with socket.socket(socket.AF_UNIX) as s:
        s.settimeout(timeout); s.connect(str(root / 'runtime/runtime.sock'))
        b = json.dumps({'id': uid(), 'version': 1, 'method': method, 'params': params or {}}).encode()
        s.sendall(struct.pack('!I', len(b)) + b)
        d = json.loads(exact(s, struct.unpack('!I', exact(s, 4))[0]))
        assert not d.get('error'), d.get('error')
        return d.get('result')
def tmux_run(*args): return subprocess.run([tmux, '-S', str(root / 'runtime/tmux.sock'), *args], capture_output=True, text=True)
def screen(s): return tmux_run('capture-pane', '-p', '-S', '-2000', '-t', s['id']).stdout
def current(s): return next(v for v in call('snapshot')['sessions'] if v['id'] == s['id'])
def keys(s, text):
    tmux_run('send-keys', '-t', s['id'], '-l', '--', text); time.sleep(0.8); tmux_run('send-keys', '-t', s['id'], 'Enter')
def trust(s):
    """Answers workspace trust as the user would; a folder trusted earlier opens the prompt directly."""
    view = wait(lambda: (lambda v: v if 'Do you trust the contents of this project?' in v or '? for shortcuts' in v else None)(screen(s)), timeout=60, label='trust prompt or composer')
    if 'Do you trust the contents of this project?' in view: tmux_run('send-keys', '-t', s['id'], 'Enter')
def token(s):
    env = subprocess.check_output(['/bin/ps', 'eww', '-o', 'command=', '-p', str(current(s)['processID'])], text=True)
    return re.search(r'CHAUFFEUR_SESSION_TOKEN=(\S+)', env).group(1)
def mcp(s, name, arguments):
    body = json.dumps({'jsonrpc': '2.0', 'id': 1, 'method': 'tools/call', 'params': {'name': name, 'arguments': arguments}}).encode()
    request = urllib.request.Request(call('status')['mcpEndpoint'], data=body, headers={'Authorization': 'Bearer ' + token(s), 'Content-Type': 'application/json', 'Accept': 'application/json, text/event-stream'})
    with urllib.request.urlopen(request, timeout=60) as response: return response.read().decode()
def turn(s, label, start=None):
    """Waits for Running, then Turn finished; returns the states seen."""
    seen = []
    def sample():
        state = current(s)['state']
        if not seen or seen[-1] != state: seen.append(state)
        return state == 'turnFinished' and 'running' in seen
    if start: start()
    wait(sample, timeout=options.timeout, label=label)
    return seen

result, checks, sessions = {}, {}, []
try:
    wait(lambda: call('status').get('mcpEndpoint'), label='runtime')
    now = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())
    set_id, preset, project_id, folder_id, group_id = [uid() for _ in range(5)]
    profile = str(Path.home() / '.gemini/antigravity-cli')
    call('savePresetSet', {'record': {'id': set_id, 'name': 'Live', 'agentSelection': 'custom', 'revision': 1, 'archived': False}})
    call('savePreset', {'record': {'id': preset, 'setID': set_id, 'name': 'Antigravity live', 'kind': 'antigravity', 'executable': options.agy, 'configurationDirectory': profile, 'arguments': ['--model', options.model], 'integration': 'unverified', 'archived': False}})
    call('saveProject', {'record': {'id': project_id, 'name': 'Live', 'presetSetID': set_id, 'folders': [{'id': folder_id, 'name': 'Checkout', 'selectedPath': str(checkout), 'canonicalPath': str(checkout), 'availability': 'available', 'registered': True}], 'groups': [{'id': group_id, 'name': 'Default', 'isDefault': True, 'archived': False, 'createdAt': now, 'updatedAt': now}], 'archived': False, 'createdAt': now, 'updatedAt': now, 'lastOpenedAt': now}})
    def launch(title, task=None):
        params = {'projectID': project_id, 'groupID': group_id, 'presetID': preset, 'folderID': folder_id, 'additionalFolderIDs': [], 'title': title, 'allowSharedCheckout': True, 'coordinationEnabled': True, 'retryKey': uid()}
        if task: params['task'] = task
        s = call('launch', params, timeout=90); sessions.append(s); return s

    # ---- A: initial task, trust, discover tool, shell command, status, identity.
    task = ('-Do exactly these steps, then stop. 1) Call the Chauffeur discover tool (no arguments). '
            '2) Run the shell command: echo "$(pwd)" > live.txt  3) Reply with the word DONE and the scope value from the discover result.')
    a = launch('A', task)
    states = turn(a, 'A first turn', start=lambda: trust(a))
    view = screen(a); (artifacts / 'a-first.private.txt').write_text(view)
    final = current(a)
    checks['firstTurn'] = {'states': states, 'conversation': final['nativeConversationID'], 'shellRan': (checkout / 'live.txt').exists(),
                           'discoverCalled': bool(re.search(r'Discover', view)), 'repliedDone': 'DONE' in view}
    assert re.fullmatch(r'[0-9a-fA-F-]{36}', final['nativeConversationID'] or ''), final['nativeConversationID']
    assert checks['firstTurn']['shellRan'] and checks['firstTurn']['discoverCalled'], checks['firstTurn']
    files = sorted(p.name for p in plugin.iterdir())
    assert files == ['hooks.json', 'mcp_config.json', 'plugin.json'], files

    # ---- A delegates (through its own credential) to a worker in a new worktree.
    before = {v['id'] for v in call('snapshot')['sessions']}
    mcp(a, 'chauffeur_delegate', {'task': 'Run the shell command: echo worker > worker.txt  Then call the Chauffeur discover tool to get your delegationID, '
                                          'and call the Chauffeur report_result tool with that delegationID, result WORKER-OK and any retryKey. Then stop.',
                                  'presetID': preset, 'folderID': folder_id, 'retryKey': uid()})
    w = wait(lambda: next(v for v in call('snapshot')['sessions'] if v['id'] not in before), timeout=90, label='worker launched')
    sessions.append(w)
    worker_states = turn(w, 'worker turn')
    worker_view = screen(w); (artifacts / 'worker.private.txt').write_text(worker_view)
    # The result wakes idle A: Chauffeur types a one-line reminder into its composer.
    woken = turn(a, 'A woken by the result')
    view = screen(a); (artifacts / 'a-woken.private.txt').write_text(view)
    worktree = Path(current(w)['launch']['workingDirectory'])
    checks['delegation'] = {'workerStates': worker_states, 'workerTrustPrompt': 'Do you trust' in worker_view, 'workerRan': (worktree / 'worker.txt').exists(),
                            'wakeTyped': 'new worker result' in view, 'resultRead': 'WORKER-OK' in view.split('new worker result')[-1], 'coordinatorStates': woken}
    assert not checks['delegation']['workerTrustPrompt'] and checks['delegation']['wakeTyped'], checks['delegation']

    # ---- B sends A mail while A is idle; A's next prompt is reminded once.
    b = launch('B'); trust(b)
    wait(lambda: current(b)['state'] in ('activityUnknown', 'turnFinished', 'running'), label='B live')
    mcp(b, 'chauffeur_send_message', {'recipientID': a['id'], 'body': 'The password is PELICAN.', 'retryKey': uid()})
    # A neutral prompt: only the injected reminder mentions the mail.
    states = turn(a, 'A reminded turn', start=lambda: keys(a, 'Say hello in one short sentence. Follow any Chauffeur notes you receive.'))
    view = screen(a); (artifacts / 'a-reminded.private.txt').write_text(view)
    hints = []
    for database in root.rglob('*'):
        if database.is_file() and database.read_bytes()[:16] == b'SQLite format 3\x00':
            with sqlite3.connect(database) as db:
                if db.execute("SELECT 1 FROM sqlite_master WHERE name='inbox_hints'").fetchone():
                    hints += [row[0] for row in db.execute('SELECT event FROM inbox_hints WHERE recipient_id=?', (a['id'],))]
    checks['reminder'] = {'states': states, 'hintEvents': hints, 'readInbox': 'ChauffeurInbox' in view.split('Chauffeur notes you receive.')[-1],
                          'quoted': 'PELICAN' in view.split('Chauffeur notes you receive.')[-1]}
    # The delegation's result wake claimed its own message earlier; whether the model quotes the mail is its choice.
    assert hints.count('UserPromptSubmit') == 1 and checks['reminder']['readInbox'], checks['reminder']

    # ---- Resume A's recorded conversation.
    conversation = current(a)['nativeConversationID']
    call('stop', {'sessionID': a['id'], 'force': False}, timeout=60)
    wait(lambda: current(a)['state'] in ('exited', 'interrupted'), timeout=60, label='A stopped')
    resumed = call('resume', {'sessionID': a['id']}, timeout=90)
    states = turn(a, 'A resumed turn', start=lambda: (wait(lambda: '? for shortcuts' in screen(a), timeout=60, label='resumed prompt'), keys(a, 'Reply with just OK.')))
    view = screen(a); (artifacts / 'a-resumed.private.txt').write_text(view)
    command = subprocess.check_output(['/bin/ps', 'ww', '-o', 'command=', '-p', str(current(a)['processID'])], text=True)
    checks['resume'] = {'states': states, 'sameConversation': current(a)['nativeConversationID'] == conversation,
                        'argument': f'--conversation={conversation.lower()}' in command, 'historyReplayed': 'DONE currentSession' in view}
    assert checks['resume']['sameConversation'] and checks['resume']['argument'], checks['resume']
    result['result'] = 'pass'
except BaseException as error:
    result.update({'error': f'{type(error).__name__}: {error}', 'result': 'fail'})
    for s in sessions:
        try: (artifacts / f'{s["title"]}-failure.private.txt').write_text(screen(s))
        except Exception: pass
finally:
    result['checks'] = checks
    try:
        for s in call('snapshot')['sessions']:
            if s['state'] not in ('exited', 'failed', 'interrupted'): call('stop', {'sessionID': s['id'], 'force': True})
    except Exception: pass
    runtime.terminate()
    try: runtime.wait(timeout=5)
    except subprocess.TimeoutExpired: runtime.kill()
    tmux_run('kill-server'); log.close()
    if not plugin_existed: shutil.rmtree(plugin, ignore_errors=True)
    # Answering the trust prompt saved the throwaway checkout in the user's settings.
    settings = Path.home() / '.gemini/antigravity-cli/settings.json'
    try:
        saved = json.loads(settings.read_text())
        kept = [w for w in saved.get('trustedWorkspaces', []) if not w.startswith((str(top), '/private' + str(top)))]
        if kept != saved.get('trustedWorkspaces', []):
            if kept: saved['trustedWorkspaces'] = kept
            else: saved.pop('trustedWorkspaces', None)
            settings.write_text(json.dumps(saved, indent=2) + '\n')
    except (OSError, ValueError): pass
    shutil.rmtree(top, ignore_errors=True)
    (artifacts / 'summary.json').write_text(json.dumps(result, indent=2))
    print(json.dumps(result, indent=2))
sys.exit(0 if result.get('result') == 'pass' else 1)
