"""Exercise Collector records and the retry panel against the isolated Loki."""
import json
import runpy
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


def send(service, *events):
    now = time.time_ns() - 1_000_000_000
    body = {'resourceLogs': [{
        'resource': {'attributes': log_attributes(**{'service.name': service})},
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

    send('codex_cli_rs',
         command('pattern', 'rg origin/main'),
         command('pattern-redirect', 'rg -n origin/main 2> /dev/null'),
         command('compound', 'ls\npython3 tools/run.py data/customers.csv'),
         command('in-place', "sed -i '' 's/old/new/g' src/app.ts"),
         command('bsd-edit', "sed -I '' 's/old/new/g' src/app.ts"),
         command('awk-edit', "awk -i inplace '{print}' src/app.ts"),
         command('sed-expression', "sed -n '/foo -i/p' src/app.ts"),
         command('sed-stdin', "sed -n '1p'"),
         command('jq-expression', "jq '.items[]'"),
         command('quoted', 'cat "src/main file.ts" 2> /dev/null'),
         command('quoted-output', 'cat src/app.py > "build log.txt"'),
         command('glob-option', "rg -g '*.py' needle src/app.py"),
         command('recursive', 'grep -rn needle ./src'),
         command('search-expression', 'grep -e needle src/main.py'),
         command('file-list', 'rg --files ./src'),
         command('fd-option', 'fd -e ts needle ./src'),
         command('dotfile', 'cat .gitignore'),
         command('dotfile-extension', 'cat .prettierrc.json'),
         command('versioned', 'cat docs/v1..v2.md'),
         command('git-range', 'cat origin/main..release.1'),
         command('child', 'cat /tmp/compat-workspace/src/app.ts', cwd='/tmp/parent-workspace'),
         command('home', 'ls Documents/taxes', workdir='/Users/compat-user'),
         command('account-volume', 'ls Documents/taxes', workdir='/System/Volumes/Data/Users/compat-user'),
         command('account-root', 'cat compat-user/notes.md', workdir='/mnt/c/Users'),
         command('mount-root', 'cat Users/compat-user/notes.md', workdir='/mnt/c'),
         tool('bad-json', 'exec_command', arguments='{"cmd":"ls","workdir":"/tmp/work",}'),
         {'event.name': 'codex.tool_result', 'session.id': f'{prefix}-code-mode', 'tool_name': 'exec',
          'call_id': 'code-mode', 'arguments': '{ const r = await tools.exec_command({"workdir":"/tmp/work"}); }'},
         tool('move', 'apply_patch', arguments='*** Begin Patch\n*** Update File: old.ts\n'
              '*** Move to: new.ts\n@@\n+{"workdir":"/tmp/not-the-workspace"}\n*** End Patch\n'))
    send('claude-code', *(tool(case, 'Read', tool_input=json.dumps({'file_path': path})) for case, path in (
        ('shallow', '/home/compat-user/file.md'),
        ('mounted-home', '/mnt/c/Users/compat-user/file.md'),
        ('volume-home', '/System/Volumes/Data/Users/compat-user/file.md'),
        ('project-path', '/Users/compat-user/.claude/projects/-Users-compat-user-repo/record.jsonl'),
        ('drive', 'C:/README.md'),
    )))
    expected = {
        'pattern': {'operation': 'search', 'file_path': None, 'search_pattern': None},
        'pattern-redirect': {'operation': 'search', 'file_path': None, 'search_pattern': None},
        'compound': {'file_path': None},
        'in-place': {'operation': 'execute', 'file_path': None},
        'bsd-edit': {'operation': 'execute', 'file_path': None},
        'awk-edit': {'operation': 'execute', 'file_path': None},
        'sed-expression': {'operation': 'read', 'file_path': 'src/app.ts'},
        'sed-stdin': {'file_path': None},
        'jq-expression': {'file_path': None},
        'quoted': {'file_path': 'src/main file.ts'},
        'quoted-output': {'file_path': 'src/app.py'},
        'glob-option': {'file_path': 'src/app.py'},
        'recursive': {'file_path': 'src'},
        'search-expression': {'file_path': 'src/main.py'},
        'file-list': {'file_path': 'src'},
        'fd-option': {'file_path': 'src'},
        'dotfile': {'file_path': '.gitignore'},
        'dotfile-extension': {'file_path': '.prettierrc.json'},
        'versioned': {'file_path': 'docs/v1..v2.md'},
        'git-range': {'file_path': None},
        'child': {'file_path': 'src/app.ts', 'workspace': 'compat-workspace', 'path_scope': 'workspace'},
        'home': {'workspace': None, 'file_path': None},
        'account-volume': {'workspace': None, 'file_path': None},
        'account-root': {'workspace': None, 'file_path': None},
        'mount-root': {'file_path': None, 'path_scope': 'unknown'},
        'bad-json': {'workspace': None, 'file_path': None, 'normalization_status': 'partial'},
        'code-mode': {'workspace': None, 'operation': 'execute'},
        'move': {'target_paths': ['old.ts', 'new.ts'], 'workspace': None, 'workspace_basis': 'unknown'},
        'shallow': {'file_path': None},
        'mounted-home': {'file_path': None},
        'volume-home': {'file_path': None},
        'project-path': {'file_path': None},
        'drive': {'file_path': 'README.md', 'path_scope': 'relative_tail'},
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

    def cases(service, event, scenarios):
        expected = {}
        events = []
        for label, attempts, version in scenarios:
            for i, attempt in enumerate(attempts):
                case = f'{label}-{i}'
                expected[case] = int(attempt)
                event_fields = {'event.name': event, 'session.id': f'{prefix}-{case}', 'event.id': case,
                                'model': f'{prefix}-{label}', 'attempt': attempt, 'duration_ms': '5'}
                if version is not None:
                    event_fields['app.version'] = version
                events.append(event_fields)
                if label == 'two' and attempt == '2':
                    events.append(event_fields)
        send(service, *events)
        rows = observe(start, prefix, expected)
        assert {case: rows[f'{prefix}-{case}']['attempt'] for case in expected} == expected

    known = [('first', ['0'], 0), ('one', ['0', '1'], 1), ('two', ['0', '1', '2'], 2)]
    cases('codex_cli_rs', 'codex.api_request', [(label, attempts, '0.149.0') for label, attempts, _ in known] +
          [('legacy', [3], None), ('unknown', ['0', '2'], None)])
    cases('claude-code', 'api_error', [('claude-known', ['3'], None), ('claude-zero', ['0', '3'], None)])

    # Before the new normalizer derives retry_count, stored legacy events
    # have no event_id_basis. They still use the original total-attempt schema.
    put = runpy.run_path('tests/session-query.py')['put']
    put([('codex', {'event_kind': 'error', 'source_event': 'codex.api_request', 'attempt': 4,
                    'session_id': f'{prefix}-stored-0', 'model': f'{prefix}-stored', 'event_id': uuid.uuid4().hex})],
        time.time_ns() - 1_000_000_000)
    observe(start, prefix, ['stored-0'])

    for label, _, count in known + [('legacy', [], 2), ('stored', [], 3)]:
        assert values(fleet['B'], label, 'codex') == [count], label
        assert values(selected['B'], label, 'codex') == [count], label
    assert values(fleet['B'], 'unknown', 'codex') == []
    assert values(fleet['A'], 'claude-known', 'claude') == [2]
    assert values(selected['A'], 'claude-known', 'claude') == [2]
    assert values(fleet['A'], 'claude-zero', 'claude') == []


if __name__ == '__main__':
    start = time.time_ns() - 30_000_000_000
    prefix = 'normalization-compat-' + uuid.uuid4().hex
    paths(start, prefix)
    retries(start, prefix)
    print('OK: command operands, private paths, record-local argument errors, and producer-specific retries')
