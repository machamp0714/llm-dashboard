"""Exercise Collector records and the retry panel against the isolated Loki."""
import json
import time
import uuid
from pathlib import Path
from urllib.parse import urlencode
from urllib.request import Request, urlopen


LOKI = 'http://127.0.0.1:13100'
OTLP = 'http://127.0.0.1:14318/v1/logs'


def log_attributes(**fields):
    return [{'key': key, 'value': {('intValue' if type(value) is int else 'stringValue'): str(value)}}
            for key, value in fields.items()]


def send(service, *events, resource=None):
    now = time.time_ns() - 1_000_000_000
    body = {'resourceLogs': [{
        'resource': {'attributes': log_attributes(**{'service.name': service, **(resource or {})})},
        'scopeLogs': [{'logRecords': [{
            'timeUnixNano': str(now + i), 'attributes': log_attributes(**event),
        } for i, event in enumerate(events)]}],
    }]}
    request = Request(OTLP, data=json.dumps(body).encode(), headers={'Content-Type': 'application/json'})
    with urlopen(request, timeout=5) as response:
        assert response.status == 200


def loki(path, **parameters):
    with urlopen(f'{LOKI}/loki/api/v1/{path}?{urlencode(parameters)}', timeout=5) as response:
        return json.load(response)['data']['result']


def observe(start, prefix, expected):
    query = '{schema_version="1"} | json | session_id=~"' + prefix + '-.*"'
    deadline = time.monotonic() + 15
    while True:
        streams = loki('query_range', query=query, start=start, limit=100)
        rows = {body['session_id']: body for stream in streams for _, line, *_ in stream['values']
                for body in [json.loads(line)]}
        if all(f'{prefix}-{case}' in rows for case in expected):
            return rows
        assert time.monotonic() < deadline, ('missing records', expected, list(rows))
        time.sleep(0.25)


def paths(start, prefix):
    def tool(case, name, **fields):
        event = 'codex.tool_result' if name in ('exec_command', 'apply_patch') else 'tool_result'
        return {'event.name': event, 'session.id': f'{prefix}-{case}', 'tool_name': name,
                'call_id': case, 'success': 'true', 'duration_ms': '5', **fields}

    def command(case, cmd, workdir='/tmp/compat-workspace', **fields):
        return tool(case, 'exec_command', arguments=json.dumps({'cmd': cmd, 'workdir': workdir}), **fields)

    def patch(case, headers, **fields):
        return tool(case, 'apply_patch', arguments=f'*** Begin Patch\n{headers}\n*** End Patch\n', **fields)

    patch_paths = [f'src/path-{i}.ts' for i in range(21)]
    patch_headers = '\n'.join(f'*** Update File: {path}' for path in patch_paths)
    send('codex_cli_rs',
         command('structured-search', 'rg -n needle ./src'),
         tool('legacy-search', 'exec_command', **{'tool.command': 'rg -n needle ./src'}),
         command('child', 'git status', cwd='/tmp/parent-workspace'),
         command('home', 'ls Documents/taxes', workdir='/Users/compat-user'),
         command('account-volume', 'ls Documents/taxes', workdir='/System/Volumes/Data/Users/compat-user'),
         command('account-root', 'git status', workdir='/mnt/c/Users'),
         tool('bad-json', 'exec_command', arguments='{"cmd":"ls","workdir":"/tmp/work",}'),
         {'event.name': 'codex.tool_result', 'session.id': f'{prefix}-code-mode', 'tool_name': 'exec',
          'call_id': 'code-mode', 'arguments': '{ const r = await tools.exec_command({"workdir":"/tmp/work"}); }'},
         patch('move', '*** Update File: docs/release notes.md\n*** Move to: docs/new notes.md\n@@'
               '\n+{"workdir":"/tmp/not-the-workspace"}'),
         patch('account-patch', '*** Update File: Users/compat-user/notes.md\n@@\n+example',
               cwd='/mnt/c'),
         patch('account-move', '*** Update File: src/index.ts\n*** Move to: home/compat-user/notes.md',
               cwd='/System/Volumes/Data'),
         patch('ordinary-users-patch', '*** Update File: src/users/index.ts\n@@\n+example',
               **{'repo.root': '/work/project'}),
         patch('absolute-patch', '*** Update File: /work/project/users/tokenizer notes.md\n'
               '*** Move to: /work/project/home/new notes.md\n@@\n+new\rline', cwd='/work/project'),
         patch('external-patch', '*** Update File: /work/project-other/docs/notes.md', cwd='/work/project'),
         patch('parent-mount', '*** Update File: src/index.ts\n*** Move to: c/Users/compat-user/notes.md',
               cwd='/mnt'),
         patch('alternate-home', '*** Update File: notes.md', **{'repo.root': '/var/home/compat-user'}),
         patch('capped-patch', patch_headers),
         patch('late-account', patch_headers + '\n*** Move to: ./home/compat-user/notes.md', cwd='/mnt/c'),
         patch('malformed-patch', '*** Update File: src/index.ts\n*** Move to:  docs/leading space.md'))
    send('claude-code', *(tool(case, 'Read', tool_input=json.dumps({'file_path': path}), **fields)
                          for case, path, fields in (
        ('shallow', '/home/compat-user/file.md', {}),
        ('mounted-home', '/mnt/c/Users/compat-user/file.md', {}),
        ('volume-home', '/System/Volumes/Data/Users/compat-user/file.md', {}),
        ('project-path', '/Users/compat-user/.claude/projects/-Users-compat-user-repo/record.jsonl', {}),
        ('drive', 'C:/README.md', {}),
        ('account-read', '/mnt/c/Users/compat-user/notes.md', {'cwd': '/mnt/c'}),
        ('account-read-relative', './Users/compat-user/notes.md', {'cwd': '/mnt/c'}),
        ('ordinary-users-read', '/work/project/src/users/index.ts', {'repo.root': '/work/project'}),
        ('ordinary-users-cwd', '/work/project/src/users/index.ts', {'cwd': '/work/project/src/users'}),
        ('ordinary-home-dir', '/work/project/home/index.ts', {'cwd': '/work/project'}),
        ('ordinary-root-read', '/work/packages/root/module/index.ts', {'repo.root': '/work/packages/root/module'}),
        ('root-project', '/root/project/index.ts', {'cwd': '/root/project'}),
        ('parent-mount-read', '/System/Volumes/Data/Users/compat-user/notes.md', {'cwd': '/System/Volumes'}),
        ('alternate-volume', '/Volumes/Local Disk/Users/compat-user/notes.md',
         {'repo.root': '/Volumes/Local Disk/Users/compat-user'}),
        ('encoded-home', '/tmp/-Users-compat-user-project/scratch.md', {}),
    )))
    send('claude-code',
         tool('before-slash', 'Read', **{'tool.path': 'src/before.ts'}),
         tool('trailing-slash', 'Grep', cwd='/work/project',
              tool_input=json.dumps({'path': '/work/project/', 'pattern': 'needle'})),
         tool('after-slash', 'Read', **{'tool.path': 'src/after.ts'}))
    expected = {
        'structured-search': {'operation': 'search', 'file_path': None, 'search_pattern': None},
        'legacy-search': {'operation': 'search', 'file_path': 'src', 'search_pattern': None},
        'child': {'file_path': None, 'workspace': 'compat-workspace', 'workspace_basis': 'cwd'},
        'home': {'workspace': None, 'file_path': None},
        'account-volume': {'workspace': None, 'file_path': None},
        'account-root': {'workspace': None, 'file_path': None},
        'bad-json': {'workspace': None, 'file_path': None, 'normalization_status': 'partial'},
        'code-mode': {'workspace': None, 'operation': 'execute'},
        'move': {'target_paths': ['docs/release notes.md', 'docs/new notes.md'], 'workspace': None,
                 'workspace_basis': 'unknown'},
        'account-patch': {'target_paths': None, 'normalization_status': 'partial'},
        'account-move': {'target_paths': None, 'normalization_status': 'partial'},
        'ordinary-users-patch': {'target_paths': ['src/users/index.ts'], 'workspace': 'project'},
        'absolute-patch': {'target_paths': ['users/tokenizer notes.md', 'home/new notes.md']},
        'external-patch': {'target_paths': None, 'normalization_status': 'partial'},
        'parent-mount': {'target_paths': None, 'normalization_status': 'partial'},
        'alternate-home': {'workspace': None, 'target_paths': None},
        'capped-patch': {'target_paths': patch_paths[:20], 'targets_truncated': True, 'normalization_status': 'partial'},
        'late-account': {'target_paths': None, 'normalization_status': 'partial'},
        'malformed-patch': {'target_paths': None, 'normalization_status': 'partial'},
        'shallow': {'file_path': None},
        'mounted-home': {'file_path': None},
        'volume-home': {'file_path': None},
        'project-path': {'file_path': None},
        'drive': {'file_path': 'README.md', 'path_scope': 'relative_tail'},
        'account-read': {'file_path': None, 'path_scope': 'unknown'},
        'account-read-relative': {'file_path': None, 'path_scope': 'unknown'},
        'ordinary-users-read': {'file_path': 'src/users/index.ts', 'path_scope': 'workspace'},
        'ordinary-users-cwd': {'file_path': 'index.ts', 'workspace': 'users', 'path_scope': 'workspace'},
        'ordinary-home-dir': {'file_path': 'home/index.ts', 'path_scope': 'workspace'},
        'ordinary-root-read': {'file_path': 'index.ts', 'workspace': 'module', 'path_scope': 'workspace'},
        'root-project': {'file_path': 'index.ts', 'workspace': 'project'},
        'parent-mount-read': {'file_path': None, 'path_scope': 'unknown'},
        'alternate-volume': {'file_path': None, 'workspace': None},
        'encoded-home': {'file_path': None},
        'before-slash': {'file_path': 'src/before.ts'},
        'trailing-slash': {'file_path': '.', 'workspace': 'project', 'path_scope': 'workspace'},
        'after-slash': {'file_path': 'src/after.ts'},
    }
    rows = observe(start, prefix, expected)
    for case, fields in expected.items():
        body = rows[f'{prefix}-{case}']
        assert all(body.get(key) == value for key, value in fields.items()), (case, fields, body)


def retries(start, prefix):
    def retry_panel(file, title):
        panels = json.loads(Path(f'grafana/provisioning/dashboards/agent-comparison/{file}.json').read_text())['panels']
        panel, = (panel for panel in panels if panel['title'] == title)
        return {target['refId']: target['expr'] for target in panel['targets']}

    fleet = retry_panel('autonomy-reliability', '再試行')
    selected = retry_panel('session-comparison', 'Retries')

    def values(expr, label, agent):
        model = f'{prefix}-{label}'
        for name in ('agent', 'client', 'workspace', 'originator', 'session_source'):
            expr = expr.replace(f'${name}', '.*')
        expr = expr.replace('$model', model).replace('$__range', '2m')
        expr = expr.replace('${' + agent + '_session_id:regex}', model + '-.*')
        expr = expr.replace('${' + agent + '_session_fallback:regex}', 'a^')
        return [float(item['value'][1]) for item in loki('query', query=expr, time=time.time_ns())]

    # Legacy Codex behavior fixture: one failed attempt pair followed by success.
    # The resource marker is the one added by the existing privacy fixture.
    send('codex_cli_rs', *(
        {'event.name': 'codex.api_request', 'session.id': f'{prefix}-legacy-{i}', 'event.id': f'legacy-{i}',
         'model': f'{prefix}-legacy', 'attempt': attempt, 'success': str(i == 1).lower()}
        for i, attempt in enumerate((2, 1))
    ), resource={'service.version': 'RESOURCE_ATTRIBUTE_SHOULD_NOT_SURVIVE'})
    send('codex_cli_rs', {
        'event.name': 'codex.api_request', 'session.id': f'{prefix}-modern-0',
        'event.id': 'initial', 'model': f'{prefix}-modern', 'attempt': '0',
    }, resource={'service.version': '0.149.0'})
    rows = observe(start, prefix, ['legacy-0', 'legacy-1', 'modern-0'])
    assert values(fleet['B'], 'legacy', 'codex') == [1]
    assert values(selected['B'], 'legacy', 'codex') == [1]
    assert rows[f'{prefix}-modern-0']['attempt'] == 0
    assert values(fleet['B'], 'modern', 'codex') == []
    assert values(selected['B'], 'modern', 'codex') == []
    for case in ('legacy-0', 'legacy-1', 'modern-0'):
        assert 'app_version' not in rows[f'{prefix}-{case}']


if __name__ == '__main__':
    start = time.time_ns() - 30_000_000_000
    prefix = 'normalization-compat-' + uuid.uuid4().hex
    paths(start, prefix)
    retries(start, prefix)
    print('OK: legacy references and retries, safe path projection, and isolated argument errors')
