"""Assert the provisioned panel queries against a real isolated Loki."""
import json
import subprocess
import sys
import time
from pathlib import Path
from urllib.parse import parse_qs, quote, urlsplit
from urllib.request import Request, urlopen

DASHBOARDS = Path('grafana/provisioning/dashboards/agent-comparison')
PARENT = '11111111-1111-4111-8111-111111111111'
COLLISION = '11111111-2222-4111-8111-111111111111'
SOURCE = '00000000-0000-4000-8000-000000000001'


def put(events, when, legacy_tool_category=None):
    streams = {}
    for index, (agent, body) in enumerate(events):
        key = (agent, body.get('event_kind', 'token_usage'))
        streams.setdefault(key, []).append([str(when + index), json.dumps(body)])
    payload = {'streams': [{'stream': {'agent': agent, 'client': 'cli', 'schema_version': '2' if agent == 'omp' else '1',
                                       'event_kind': kind,
                                       **({'tool_category': legacy_tool_category} if legacy_tool_category
                                          and kind == 'tool_activity' and agent != 'omp' else {})}, 'values': values}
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
        expr = expr.replace('${'+name+':percentencode}', filters.get(name, '' if name == 'session' else '.*'))
    command = ('import json,sys,urllib.parse,urllib.request; '
               'u="http://127.0.0.1:8080/loki/api/v1/query_range?"+urllib.parse.urlencode('
               'dict(query=sys.argv[1],start=sys.argv[2],end=sys.argv[3],limit=5000)); '
               'print(urllib.request.urlopen(u,timeout=10).read().decode())')
    result = subprocess.run(['docker','compose','-p','cc-telemetry-test','-f','tests/compose.yml','exec','-T','session-query-test',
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


def tool_tests(when):
    a, b = when - 1, when + 10_000
    dash = 'investigation-editing'
    path = 'workspace/example.txt'
    old = {'event_kind':'tool_activity', 'session_id':PARENT, 'model':'legacy', 'operation':'read',
           'file_path':path, 'workspace':'fixture', 'workspace_basis':'repo',
           'reference_confidence':'exact', 'detection_source':'dedicated_tool'}
    observed = dict(omp(PARENT, 21, 0), event_kind='tool_activity', operation='read',
                    detection_source='tool_name', success=False)
    unknown = dict(omp(PARENT, 22, 0), event_kind='tool_activity', operation='unknown')
    missing_model = dict(omp(PARENT, 23, 0, model='unknown'), event_kind='tool_activity',
                         operation='read', detection_source='tool_name')
    separate = dict(omp(PARENT, 24, 0), source_key='00000000-0000-4000-8000-000000000002',
                    event_kind='tool_activity', operation='edit', success=True)
    events = [('codex', dict(old, event_id='read-1', success=True)), ('codex', dict(old, event_id='read-2')),
              ('codex', dict(old, event_id='read-3', file_path='other/example.txt', success=False)),
              ('omp', observed), ('omp', unknown), ('omp', missing_model), ('omp', separate)]
    put(events, when)
    tools = query(dash, 'ツール実行順序', a, b, agent='%7Bomp%7D', session=PARENT, source=SOURCE)
    assert [r['operation'] for r in sorted(tools, key=lambda r: r['order'])] == ['read','unknown','read']
    assert {r['outcome'] for r in tools} == {'不明','失敗'}
    assert sum(r['operation'] == 'read' for r in query(dash, 'ツール実行順序', a, b, agent='omp',
              session=PARENT, source=SOURCE, model='new')) == 1
    assert len(query(dash, 'ツール実行順序', a, b)) == 7
    data, = query(dash, 'Reread Count / Ratio', a, b, agent='omp', session=PARENT, source=SOURCE)
    assert data['value_omp'] == '取得非対応'
    data, = query(dash, 'Reread Count / Ratio', a, b, agent='codex', session=PARENT, source='codex')
    assert data['value_codex'] == '不明', 'the same root basename and relative path do not prove file identity'
    coverage, = query(dash, 'Reference Coverage Ratio', a, b, agent='codex', session=PARENT, source='codex')
    count, = query(dash, 'Reference Events', a, b, agent='codex', session=PARENT, source='codex')
    assert coverage['value_codex'] == '100.0%' and count['value_codex'] == '3'
    data, = query(dash, 'ツール失敗率と成否不明', a, b, agent='codex', session=PARENT, source='codex')
    assert data['value_codex'] == '50.0% / 成否不明 1件'
    assert all(path not in json.dumps(r) and 'file_path' not in r for r in tools)

def verified_query_findings(when):
    selected = 'phase,2'
    coverage_session = 'coverage-fixture'
    cross_kind = '00000000-0000-4000-8000-000000000005'
    independent = '00000000-0000-4000-8000-000000000006'
    accepted = omp(independent, 52, 10)
    formerly_orphaned = '00000000-0000-4000-8000-000000000007'
    promoted = omp(formerly_orphaned, 54, 15, role='subagent')
    provisional = dict(promoted, session_key=None, seq=1, record_digest='c'*64, attribution='unknown')
    read = {'event_kind': 'tool_activity', 'operation': 'read', 'success': True, 'model': 'legacy'}
    put([
        ('codex', legacy(selected, 10, 'punctuation')),
        ('codex', dict(legacy(selected, 10, 'missing-cache'), cached_input_tokens=None)),
        ('codex', dict(read, session_id=selected, event_id='opaque-key')),
        ('codex', dict(read, session_id='phase', event_id='other-key', operation='write')),
        ('codex', dict(read, session_id=coverage_session, event_id='read-known',
                      file_path='safe/target', workspace='repo', workspace_basis='repo', reference_confidence='exact')),
        ('codex', dict(read, session_id=coverage_session, event_id='read-no-root',
                      file_path='safe/target', workspace_basis='unknown', reference_confidence='exact')),
        ('codex', dict(read, session_id=coverage_session, event_id='unknown-search', operation='search')),
        ('claude_code', dict(legacy('observed-input', 10, 'without-cache'), logical_input_tokens=None,
                             cached_input_tokens=None, uncached_input_tokens=12)),
        ('claude_code', dict(legacy('derived-identity', 30, 'derived-one'), event_id_basis='derived')),
        ('omp', omp(cross_kind, 50, 15)),
        ('omp', dict(omp(cross_kind, 51, 0), event_kind='tool_activity', seq=50, operation='read')),
        ('omp', accepted),
        ('omp', dict(accepted, record_digest='f'*64, output_tokens=17)),
        ('omp', omp(formerly_orphaned, 53, 20)),
    ], when, legacy_tool_category='file')
    put([('omp', provisional)], when + 20)
    # The sender keeps the event timestamp when it discovers the parent.
    put([('omp', dict(promoted, attribution='observed'))], when + 20)
    a, b = when - 1, when + 10_000
    tokens = 'tokens-cache'
    tools = 'investigation-editing'
    rows = {r['session_key']: r for r in query(tokens, '期間内のセッション', a, b)}
    assert rows[selected]['cache_ratio'] is None and rows[selected]['coverage'] == .5
    assert rows[selected]['first_seen'] == when // 1_000_000
    assert rows[selected]['last_seen'] == (when + 1) // 1_000_000
    assert rows['observed-input']['uncached'] == 12 and not rows['observed-input']['complete']
    assert rows['derived-identity']['missing_reason'] == '推定した記録キー'
    assert all(row['session_key'] != 'derived-identity' for row in query(tokens, '非キャッシュ入力の上位', a, b))
    assert rows[cross_kind]['missing_reason'] == '競合' and not rows[cross_kind]['complete']
    assert rows[independent]['output'] is None and rows[independent]['uncached'] == 10
    promoted_row = rows[formerly_orphaned]
    assert (promoted_row['responses'], promoted_row['uncached'], promoted_row['subagent']) == (2, 35, 15)
    assert [(r['operation'], r['category'], r['outcome']) for r in query(tools, 'ツール実行順序', a, b,
            agent='codex', session=quote(selected, safe=''))] == [('read', 'file', '成功')]
    status, = query(tools, 'Reference Events', a, b, agent='codex', session=quote(selected, safe=''), model='not-used')
    assert status['value_codex'] == '条件の不一致'
    coverage, = query(tools, 'Reference Coverage Ratio', a, b, agent='codex', session=coverage_session)
    assert coverage['value_codex'] == '50.0%', 'only safely identified reads count; search is not a read'
    rates, = query('autonomy-reliability', 'ツール失敗率', a, b, agent='codex')
    assert rates['value_codex'] == '0.0% / 成否不明 0件'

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
    link = urlsplit(parent['action_url'])
    assert link.path == '/d/agent-comparison-investigation-editing'
    values = parse_qs(link.query)
    assert values['from'] == [str(a // 1_000_000)] and values['to'] == [str(b // 1_000_000)]
    assert values['var-agent'] == ['omp'] and values['var-source'] == [SOURCE] and values['var-session'] == [PARENT]
    assert child['missing_reason'] == '競合' and child['uncached'] is None
    assert all(r.get('session_key') not in ('missing', COLLISION) for r in bars)
    selected, = query(dash, '期間内のセッション', a, b, agent='omp', provider='other', model='second')
    assert (selected['session_key'], selected['responses'], selected['uncached'], selected['scope']) == (PARENT, 1, 15, '選択モデルの応答分')
    multiple, = query(dash, '期間内のセッション', a, b, agent='%7Bomp%7D', provider='%7Bother%2Cunknown%7D')
    assert (multiple['session_key'], multiple['responses'], multiple['uncached']) == (PARENT, 2, 20)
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
    tool_tests(when + 2_000_000_000)
    verified_query_findings(when + 3_000_000_000)
    print('OK: actual session panel queries distinguish sources, deduplicate, rank, keep partial observations and filter responses')


def verify_legacy_reference_panels():
    end = time.time_ns()
    expected = {
        'Reference Events': {'value_claude_code':'3','value_codex':'1'},
        'Reference Coverage Ratio': {'value_claude_code':'100.0%','value_codex':'100.0%'},
        'Reread Count / Ratio': {'value_claude_code':'1件（下限）'},
    }
    for panel, fields in expected.items():
        result, = query('investigation-editing', panel, end - 5*60*10**9, end, workspace='behavior-bench')
        assert all(result.get(key) == value for key,value in fields.items()), f'{panel} did not preserve legacy observations'


if __name__ == '__main__':
    if sys.argv[1:] == ['--legacy-reference']:
        verify_legacy_reference_panels()
    else:
        main()
