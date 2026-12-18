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
    return [{'key': key, 'value': {'stringValue': value}} for key, value in fields.items()]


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
         command('quoted', 'cat "src/main file.ts" 2> /dev/null'),
         command('dotfile', 'cat .prettierrc.json'),
         command('versioned', 'cat docs/v1..v2.md'),
         command('child', 'cat /tmp/compat-workspace/src/app.ts', cwd='/tmp/parent-workspace'),
         command('home', 'ls Documents/taxes', workdir='/Users/compat-user'),
         tool('move', 'apply_patch', arguments='*** Begin Patch\n*** Update File: old.ts\n'
              '*** Move to: new.ts\n@@\n+{"workdir":"/tmp/not-the-workspace"}\n*** End Patch\n'))
    send('claude-code', *(tool(case, 'Read', tool_input=json.dumps({'file_path': path})) for case, path in (
        ('shallow', '/home/compat-user/file.md'),
        ('project-path', '/Users/compat-user/.claude/projects/-Users-compat-user-repo/record.jsonl'),
        ('drive', 'C:/README.md'),
    )))
    expected = {
        'pattern': {'operation': 'search', 'file_path': None, 'search_pattern': None},
        'pattern-redirect': {'operation': 'search', 'file_path': None, 'search_pattern': None},
        'compound': {'file_path': None},
        'in-place': {'operation': 'execute', 'file_path': None},
        'quoted': {'file_path': 'src/main file.ts'},
        'dotfile': {'file_path': '.prettierrc.json'},
        'versioned': {'file_path': 'docs/v1..v2.md'},
        'child': {'file_path': 'src/app.ts', 'workspace': 'compat-workspace', 'path_scope': 'workspace'},
        'home': {'workspace': None},
        'move': {'target_paths': ['old.ts', 'new.ts'], 'workspace': None, 'workspace_basis': 'unknown'},
        'shallow': {'file_path': None},
        'project-path': {'file_path': None},
        'drive': {'file_path': 'README.md', 'path_scope': 'relative_tail'},
    }
    rows = observe(start, prefix, expected)
    for case, fields in expected.items():
        body = rows[f'{prefix}-{case}']
        assert all(body.get(key) == value for key, value in fields.items()), (case, fields, body)


def retries(start, prefix):
    panels = json.loads(Path('grafana/provisioning/dashboards/agent-comparison/autonomy-reliability.json').read_text())['panels']
    panel, = (panel for panel in panels if panel['title'] == '再試行')
    expr, = (target['expr'] for target in panel['targets'] if target['refId'] == 'B')
    for name in ('agent', 'client', 'workspace', 'originator', 'session_source'):
        expr = expr.replace(f'${name}', '.*')
    expr = expr.replace('$model', prefix).replace('$__range', '2m')

    def request(case, attempt):
        send('codex_cli_rs', {
            'event.name': 'codex.api_request', 'session.id': f'{prefix}-{case}',
            'model': prefix, 'attempt': attempt, 'success': 'true', 'duration_ms': '5',
        })
        row = observe(start, prefix, [case])[f'{prefix}-{case}']
        assert row['attempt'] == int(attempt), row
        return [float(item['value'][1]) for item in loki('query', query=expr, time=time.time_ns())]

    assert request('unmeasured-retries', '0') == []
    assert request('retry-observed', '2') == [1]


if __name__ == '__main__':
    start = time.time_ns() - 30_000_000_000
    prefix = 'normalization-compat-' + uuid.uuid4().hex
    paths(start, prefix)
    retries(start, prefix)
    print('OK: schema paths preserve privacy, tool workdir, and actual references; attempt=0 is not a retry')
