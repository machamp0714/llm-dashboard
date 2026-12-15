"""Assert the provisioned panel queries against a real isolated Loki."""
import json
import os
import subprocess
import sys
import time
from pathlib import Path
from urllib.parse import parse_qs, quote, urlencode, urlsplit
from urllib.request import Request, urlopen

DASHBOARDS = Path('grafana/provisioning/dashboards/agent-comparison')
PARENT = '11111111-1111-4111-8111-111111111111'
COLLISION = '11111111-2222-4111-8111-111111111111'
SOURCE = '00000000-0000-4000-8000-000000000001'
LOKI_URL = os.getenv('SESSION_TEST_LOKI_URL', 'http://127.0.0.1:13100')
QUERY_URL = os.getenv('SESSION_TEST_QUERY_URL')
OTLP_URL = os.getenv('SESSION_TEST_OTLP_URL', 'http://127.0.0.1:14318')


def put(events, when, legacy_tool_category=None):
    streams = {}
    for index, (agent, body) in enumerate(events):
        key = (agent, body.get('event_kind', 'token_usage'), body.get('client', 'cli'))
        streams.setdefault(key, []).append([str(when + index), json.dumps(body)])
    payload = {'streams': [{'stream': {'agent': agent, 'client': client, 'schema_version': '2' if agent == 'omp' else '1',
                                       'event_kind': kind,
                                       **({'tool_category': legacy_tool_category} if legacy_tool_category
                                          and kind == 'tool_activity' and agent != 'omp' else {})}, 'values': values}
                           for (agent, kind, client), values in streams.items()]}
    with urlopen(Request(f'{LOKI_URL}/loki/api/v1/push', data=json.dumps(payload).encode(),
                         headers={'Content-Type': 'application/json'}), timeout=4) as response:
        assert response.status == 204


def query(dashboard, title, start, end, *, target=0, **filters):
    root = json.loads((DASHBOARDS / f'{dashboard}.json').read_text())
    def panels(document):
        for panel in document.get('panels', []):
            yield panel
            yield from panels(panel)
    panel, = [p for p in panels(root) if p['title'] == title]
    expr = panel['targets'][target]['expr']
    for name in ('agent','client','workspace','provider','model','originator','session_source','source','session'):
        expr = expr.replace('${'+name+':percentencode}', filters.get(name, '' if name == 'session' else '.*'))
    if QUERY_URL:
        qs = urlencode(dict(query=expr, start=start, end=end, limit=5000))
        with urlopen(f'{QUERY_URL}/loki/api/v1/query_range?{qs}', timeout=10) as response:
            return [json.loads(line) for stream in json.load(response)['data']['result'] for _, line in stream['values']]
    command = ('import json,sys,urllib.parse,urllib.request; '
               'u="http://127.0.0.1:8080/loki/api/v1/query_range?"+urllib.parse.urlencode('
               'dict(query=sys.argv[1],start=sys.argv[2],end=sys.argv[3],limit=5000)); '
               'print(urllib.request.urlopen(u,timeout=10).read().decode())')
    result = subprocess.run(['docker','compose','-p','cc-telemetry-test','-f','tests/compose.yml','exec','-T','session-query-test',
                             'python3','-c',command,expr,str(start),str(end)],
                            capture_output=True, check=True, text=True)
    return [json.loads(line) for stream in json.loads(result.stdout)['data']['result'] for _, line in stream['values']]


def legacy(session, count, key):
    body = {'session_id': session, 'usage_scope': 'model_response', 'model': 'legacy', 'normalization_status': 'complete',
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
    direct_coverage, = query(tools, 'Reference Coverage Ratio', a, b, agent='codex')
    direct_reread, = query(tools, 'Reread Count / Ratio', a, b, agent='codex')
    assert direct_coverage['value_codex'] == '33.3%' and direct_reread['value_codex'] == '不明'
    rates, = query('autonomy-reliability', 'ツール失敗率', a, b, agent='codex')
    assert rates['value_codex'] == '0.0% / 成否不明 0件'

def query_boundaries(when):
    tokens, tools = 'tokens-cache', 'investigation-editing'
    session = '00000000-0000-4000-8000-000000000030'
    other = '00000000-0000-4000-8000-000000000031'
    foreign = '00000000-0000-4000-8000-000000000032'
    selected = omp(session, 100, 700, model='picked[1m]')
    noise = [('omp', omp(session, n, 1, model='unselected')) for n in range(101, 130)]
    put(noise + [('omp', selected), ('omp', dict(selected, source_key=foreign, model='unselected')),
                  ('omp', dict(selected, session_key=other, record_key=f'{130:064x}', model='unselected'))], when)
    a, b = when - 1, when + 200
    row, = query(tokens, '期間内のセッション', a, b, agent='omp', source=SOURCE, model='picked%5B1m%5D')
    assert (row['session_key'], row['uncached'], row['responses'], row['complete']) == (session, 700, 1, True)
    options = [f'not-used-{i}' for i in range(33)] + ['picked[1m]']
    row, = query(tokens, '期間内のセッション', a, b, agent='omp', source=SOURCE,
                 model=quote('{' + ','.join(options) + '}', safe=''))
    assert parse_qs(urlsplit(row['action_url']).query)['var-model'] == options
    counts, = query(tokens, '対象と集計の状態', a, b, agent='omp', model='does-not-match')
    assert counts['state'] == '条件の不一致' and counts['total_count'] == 0
    for filters in ({'model': 'absent'}, {'provider': 'absent'}, {'source': foreign}, {'workspace': 'absent'},
                    {'session': 'absent'}, {'client': 'absent'}):
        status, = query(tools, 'Reference Events', a, b, agent='omp', **filters)
        assert status['value_omp'] == '未受信', 'token activity alone is not evidence that tools arrived'

    put([('omp', dict(selected, model='other', session_key=other, record_digest='a'*64)),
         ('omp', dict(omp(session, 132, 0, model='other'), client='other-cli', event_kind='tool_activity',
                      seq=100, operation='read', success=True))], when + 300)
    row, = query(tokens, '期間内のセッション', a, when + 500, agent='omp', client='cli', model='picked%5B1m%5D')
    assert row['session_key'] == session and row['responses'] == 1 and row['uncached'] is None
    assert row['missing_reason'] == '競合'
    for filters in ({'model': 'absent'}, {'provider': 'absent'}, {'source': foreign}, {'workspace': 'absent'},
                    {'session': 'absent'}, {'client': 'absent'}):
        status, = query(tools, 'Reference Events', a, when + 500, agent='omp', **filters)
        assert status['value_omp'] == '条件の不一致'

    t = when + 1_000
    legacy_tool = {'event_kind': 'tool_activity', 'operation': 'search', 'success': True, 'session_id': 'observed-tool'}
    lifecycle = dict(omp(session, 150, 0, model='tool-only'), event_kind='tool_activity', operation='read',
                     outcome_state='unknown')
    roles = omp(session, 151, 12)
    invalid = dict(omp(foreign, 152, 10), usage_state='invalid', logical_input_tokens=None)
    put([('omp', roles), ('omp', dict(roles, agent_role='advisor', record_digest='b'*64)), ('omp', invalid),
         ('omp', omp(other, 153, 4, provider='unknown')), ('codex', legacy('legacy-known', 1, 'native')),
         ('codex', dict(legacy('legacy-inferred', 30, 'inferred'), normalization_status='partial')),
         ('codex', dict(legacy_tool, event_id='search')),
         ('claude_code', dict(legacy_tool, event_id='launch', operation='execute', success=None,
                              source_event='claude_code.skill_activated'))], t)
    put([('omp', lifecycle)], t + 10)
    put([('omp', dict(lifecycle, success=False, outcome_state='observed', record_digest='d'*64))], t + 10)
    row, = query(tokens, '期間内のセッション', t, t + 20, agent='omp', session=session)
    assert row['uncached'] == 12 and not row['complete'] and '競合' in row['missing_reason']
    assert all(row.get(role) is None for role in ('main', 'subagent', 'advisor'))
    invalid_row, = query(tokens, '期間内のセッション', t, t + 20, agent='omp', session=foreign)
    assert (invalid_row['logical'], invalid_row['cached'], invalid_row['uncached'], invalid_row['output']) == (None, 5, None, 4)
    inferred, = [r for r in query(tokens, '期間内のセッション', t, t+20, agent='codex')
                 if r['session_key'] == 'legacy-inferred']
    assert not inferred['complete'] and inferred['uncached'] == 30
    assert all(r['session_key'] != 'legacy-inferred' for r in query(tokens, '非キャッシュ入力の上位', t, t+20))
    only_unknown, = query(tokens, '期間内のセッション', t, t + 20, provider='unknown')
    assert only_unknown['agent'] == 'omp'
    rates, = query('autonomy-reliability', 'ツール失敗率', t, t + 20)
    assert rates['value_omp'] == '100.0% / 成否不明 0件' and rates['value_codex'] == '0.0% / 成否不明 0件'
    assert not query(tools, 'ツール実行順序', t, t + 20, agent='claude_code')
    unsupported, = query(tools, 'Unique Files Lower Bound', t, t + 20, agent='omp', target=1)
    assert unsupported['value_omp'] == '取得非対応'
    put([('omp', dict(lifecycle, success=False, outcome_state='observed', record_digest='d'*64))], t + 30)
    rates, = query('autonomy-reliability', 'ツール失敗率', t, t + 40)
    assert rates['value_omp'] == '取得分・不明' and rates['value_codex'] == '0.0% / 成否不明 0件'
    period = 30 * 86_400 * 10**9
    end = (time.time_ns() // 1_000_000) * 1_000_000
    current, = query(tokens, '対象と集計の状態', end - period, end, provider='unknown', session=other)
    historical, = query(tokens, '対象と集計の状態', end - period - 60*10**9, end - 60*10**9,
                        provider='unknown', session=other)
    assert current['total_count'] == 1 and '保持期間外' not in current['state'], current
    assert historical['total_count'] is None and '保持期間外' in historical['state'], historical
    put([('codex', dict(legacy_tool, event_id=f'limit-{i}')) for i in range(25)] +
        [('omp', dict(lifecycle, success=False, outcome_state='observed'))], t + 100)
    rates, = query('autonomy-reliability', 'ツール失敗率', t + 100, t + 200)
    assert rates['value_omp'] == '100.0% / 成否不明 0件' and rates['value_codex'] == '取得分・不明'
    candidates = [omp(other, key, 1, model='bounded') for key in range(200, 220)]
    put([('omp', event) for event in candidates] + [
        ('omp', dict(event, model='another-model', record_digest='e'*64)) for event in candidates[:6]
    ], t + 300)
    budget, = query(tokens, '対象と集計の状態', t + 300, t + 400, agent='omp', model='bounded')
    assert budget['total_count'] is None and '衝突の照合' in budget['state']
    assert len(query(tokens, '期間内のセッション', t + 300, t + 400, agent='omp', model='bounded')) == 1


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
    breakdown = query(dash, '提供元・モデル別の応答', a, b, agent='omp', source=SOURCE, session=PARENT)
    assert {(r['session_key'], r['provider'], r['model'], r['uncached']) for r in breakdown} == {
        (PARENT, 'example', 'new', 45), (PARENT, 'other', 'second', 15), (PARENT, 'unknown', 'unknown', 5),
    }
    none, = query(dash, '対象と集計の状態', a-1_000_000_000, a-100_000_000)
    assert none['total_count'] == 0 and none['state'] == '未受信' and none['table_summary'] == '表：対象0件'
    later = when + 1_000_000_000
    put([('claude_code', legacy(f'limited-{i}', i, f'limited-{i}')) for i in range(25)]
        + [('codex', legacy('available', 100, 'available'))], later)
    a, b = later - 1, later + 10_000
    partial, = query(dash, '対象と集計の状態', a, b)
    assert all(partial[field] is None for field in ('total_count', 'ranked_count', 'missing_count', 'unattributed'))
    assert 'ログ行数上限' in partial['state']
    assert query(dash, '非キャッシュ入力の上位', a, b) == []
    available = query(dash, '期間内のセッション', a, b)
    assert any(row['session_key'] == 'available' and row['scope'] == '取得分' for row in available)
    tool_tests(when + 2_000_000_000)
    verified_query_findings(when + 3_000_000_000)
    query_boundaries(when + 4_000_000_000)
    print('OK: actual session panel queries distinguish sources, deduplicate, rank, keep partial observations and filter responses')


def verify_legacy_reference_panels():
    end = time.time_ns()
    expected = {
        'Reference Events': {'value_claude_code':'3','value_codex':'1'},
        'Reference Coverage Ratio': {'value_claude_code':'100.0%','value_codex':'100.0%'},
        'Reread Count / Ratio': {'value_claude_code':'不明'},
    }
    for panel, fields in expected.items():
        result, = query('investigation-editing', panel, end - 5*60*10**9, end, workspace='behavior-bench')
        assert all(result.get(key) == value for key,value in fields.items()), f'{panel} did not preserve legacy observations'


def collector_identity():
    """Use actual Collector normalization, rather than supplying its evidence fields."""
    when = time.time_ns() - 2 * 86_400 * 10**9
    response_fields = {
        'claude-code': ('api_request', {'input_tokens': 100, 'cache_read_tokens': 60, 'cache_creation_tokens': 20, 'output_tokens': 30}),
        'codex': ('codex.sse_event:response.completed', {'input_token_count': 100, 'cached_token_count': 60, 'output_token_count': 30}),
    }
    def attributes(values):
        return [{'key': key, 'value': {'intValue' if isinstance(value, int) else 'stringValue': str(value)}}
                for key, value in values.items()]

    resources = []
    for service, (event_name, tokens) in response_fields.items():
        log_records = []
        for basis in ('native', 'inferred'):
            fields = dict(tokens, **{'event.name': event_name, 'session.id': f'{service}-{basis}',
                                    'model': 'legacy-identity-probe'})
            if basis == 'native':
                fields['event.id'] = service + '-identity'
            log_records.append({'timeUnixNano': str(when), 'body': {'stringValue': 'fixture response'},
                                'attributes': attributes(fields)})
        resources.append({'resource': {'attributes': attributes({'service.name': service})},
                          'scopeLogs': [{'scope': {'name': f'{service}-fixture'}, 'logRecords': log_records}]})
    payload = json.dumps({'resourceLogs': resources}).encode()
    with urlopen(Request(f'{OTLP_URL}/v1/logs', data=payload, headers={'Content-Type': 'application/json'}),
                 timeout=4) as response:
        assert response.status == 200

    dash, model = 'tokens-cache', 'legacy-identity-probe'
    deadline = time.monotonic() + 10  # The legacy OTLP pipeline flushes on a five-second batch interval.
    while True:
        table = query(dash, '期間内のセッション', when - 1, when + 1, model=model)
        if len(table) == 4 or time.monotonic() >= deadline:
            break
        time.sleep(.2)
    assert {row['session_key']: (row['uncached'], row['complete']) for row in table} == {
        'claude-code-native': (120, True), 'claude-code-inferred': (120, False),
        'codex-native': (40, True), 'codex-inferred': (40, False),
    }
    ranked = query(dash, '非キャッシュ入力の上位', when - 1, when + 1, model=model)
    assert {row['session_key'] for row in ranked} == {'claude-code-native', 'codex-native'}
    print('OK: actual Collector fallback hashes are displayed but excluded from the ranking')


if __name__ == '__main__':
    if sys.argv[1:] == ['--legacy-reference']:
        verify_legacy_reference_panels()
    elif sys.argv[1:] == ['--collector-identity']:
        collector_identity()
    elif sys.argv[1:] == ['--query-boundaries']:
        query_boundaries(time.time_ns() - 4 * 86_400 * 10**9)
    else:
        main()
        collector_identity()
