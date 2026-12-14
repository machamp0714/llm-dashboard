"""Assert the provisioned panel queries against a real isolated Loki."""
import json
import subprocess
import time
from pathlib import Path
from urllib.request import Request, urlopen

DASHBOARDS = Path('grafana/provisioning/dashboards/agent-comparison')
PARENT = '11111111-1111-4111-8111-111111111111'
COLLISION = '11111111-2222-4111-8111-111111111111'
SOURCE = '00000000-0000-4000-8000-000000000001'


def put(events, when):
    streams = {}
    for index, (agent, body) in enumerate(events):
        key = (agent, body.get('event_kind', 'token_usage'))
        streams.setdefault(key, []).append([str(when + index), json.dumps(body)])
    payload = {'streams': [{'stream': {'agent': agent, 'client': 'cli', 'schema_version': '2' if agent == 'omp' else '1',
                                       'event_kind': kind}, 'values': values}
                           for (agent, kind), values in streams.items()]}
    with urlopen(Request('http://127.0.0.1:13100/loki/api/v1/push', data=json.dumps(payload).encode(),
                         headers={'Content-Type': 'application/json'}), timeout=4) as response:
        assert response.status == 204


def query(dashboard, title, start, end, **filters):
    root = json.loads((DASHBOARDS / f'{dashboard}.json').read_text())
    def panels(document):
        for panel in document.get('panels', []):
            yield panel
            yield from panels(panel)
    panel, = [p for p in panels(root) if p['title'] == title]
    expr = panel['targets'][0]['expr']
    for name in ('agent','client','workspace','provider','model','originator','session_source','source','session'):
        expr = expr.replace('${'+name+':percentencode}', filters.get(name, '.*'))
    command = ('import json,sys,urllib.parse,urllib.request; '
               'u="http://127.0.0.1:8080/loki/api/v1/query_range?"+urllib.parse.urlencode('
               'dict(query=sys.argv[1],start=sys.argv[2],end=sys.argv[3],limit=5000)); '
               'print(urllib.request.urlopen(u,timeout=10).read().decode())')
    result = subprocess.run(['docker','compose','-f','tests/compose.yml','exec','-T','session-query-test',
                             'python3','-c',command,expr,str(start),str(end)],
                            capture_output=True, check=True, text=True)
    return [json.loads(line) for stream in json.loads(result.stdout)['data']['result'] for _, line in stream['values']]


def legacy(session, count, key):
    body = {'session_id': session, 'usage_scope': 'model_response', 'model': 'legacy',
            'event_id': key, 'logical_input_tokens': count + 2, 'output_tokens': 4}
    if session != 'missing':
        body['cached_input_tokens'] = 2
    return body


def omp(session, key, count, role='main', provider='example', model='new'):
    return {'session_key': session, 'source_key': SOURCE, 'record_key': f'{key:064x}',
            'record_digest': f'{key:064x}', 'seq': key, 'provider': provider, 'model': model,
            'agent_role': role, 'usage_state': 'observed', 'logical_input_tokens': count + 5,
            'cache_read_tokens': 5, 'output_tokens': 4}


def main():
    when = time.time_ns() - 4 * 24 * 60 * 60 * 10**9
    events = [('claude_code', legacy(f'cc-{i:02}', i + 10, f'c{i}')) for i in range(12)]
    events += [('codex', legacy('missing', 55, 'c_missing')), ('codex', legacy('cc-11', 21, 'codex_same'))]
    events += [('omp', omp(PARENT, 1, 45)), ('omp', omp(PARENT, 1, 45)),
               ('omp', omp(PARENT, 2, 15, 'subagent', 'other', 'second')),
               ('omp', omp(PARENT, 3, 5, 'advisor', 'unknown', 'unknown')),
               ('omp', omp(COLLISION, 4, 5)), ('omp', omp(None, 5, 100))]
    conflict = omp(COLLISION, 6, 20)
    events += [('omp', conflict), ('omp', dict(conflict, logical_input_tokens=45, record_digest='f'*64))]
    put(events, when)
    a, b = when - 1, when + 10_000
    dash = 'tokens-cache'
    bars = query(dash, '非キャッシュ入力の上位', a, b)
    rows = query(dash, '期間内のセッション', a, b)
    counts, = query(dash, '対象と集計の状態', a, b)
    assert len(bars) == 10 and len(rows) == 16
    assert [(r['agent'], r.get('session_key'), r['uncached']) for r in sorted(bars, key=lambda r: r['order'])][:3] == [
        ('omp', PARENT, 65), ('claude_code', 'cc-11', 21), ('codex', 'cc-11', 21)]
    assert counts['ranked_count'] == 14 and counts['missing_count'] == 2 and counts['unattributed'] == 1
    parent, = [r for r in rows if r.get('session_key') == PARENT]
    child, = [r for r in rows if r.get('session_key') == COLLISION]
    assert (parent['main'], parent['subagent'], parent['advisor']) == (45,15,5)
    assert parent['session'] != child['session'] and len(parent['session']) > 8
    assert child['missing_reason'] == '競合' and child['uncached'] is None
    assert all(r.get('session_key') not in ('missing', COLLISION) for r in bars)
    selected, = query(dash, '期間内のセッション', a, b, agent='omp', provider='other', model='second')
    assert (selected['session_key'], selected['responses'], selected['uncached'], selected['scope']) == (PARENT, 1, 15, '選択モデルの応答分')
    none, = query(dash, '対象と集計の状態', a-1_000_000_000, a-100_000_000)
    assert none['total_count'] == 0 and none['state'] == '対象0件'
    later = when + 1_000_000_000
    put([('claude_code', legacy(f'limited-{i}', i, f'limited-{i}')) for i in range(25)]
        + [('codex', legacy('available', 100, 'available'))], later)
    a, b = later - 1, later + 10_000
    partial, = query(dash, '対象と集計の状態', a, b)
    assert partial['total_count'] is None and partial['ranked_count'] is None and partial['missing_count'] is None
    assert 'ログ行数上限' in partial['state']
    assert query(dash, '非キャッシュ入力の上位', a, b) == []
    available = query(dash, '期間内のセッション', a, b)
    assert any(row['session_key'] == 'available' and row['scope'] == '取得分' for row in available)
    print('OK: actual session panel queries distinguish sources, deduplicate, rank, keep partial observations and filter responses')


if __name__ == '__main__':
    main()
