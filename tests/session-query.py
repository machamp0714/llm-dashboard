"""Assert the provisioned panel queries against a real isolated Loki."""
import hashlib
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


def query_data(path, **parameters):
    suffix = path + '?' + urlencode(parameters)
    if QUERY_URL:
        with urlopen(QUERY_URL + suffix, timeout=10) as response:
            return json.load(response)['data']
    command = ('import sys,urllib.request; '
               'print(urllib.request.urlopen("http://127.0.0.1:8080"+sys.argv[1],timeout=10).read().decode())')
    result = subprocess.run(['docker','compose','-p','cc-telemetry-test','-f','tests/compose.yml','exec','-T','session-query-test',
                             'python3','-c',command,suffix],
                            capture_output=True, check=True, text=True)
    return json.loads(result.stdout)['data']


def query(dashboard, title, start, end, *, target=0, snapshot=None, **filters):
    root = json.loads((DASHBOARDS / f'{dashboard}.json').read_text())
    def panels(document):
        for panel in document.get('panels', []):
            yield panel
            yield from panels(panel)
    panel, = [p for p in panels(root) if p['title'] == title]
    expr = panel['targets'][target]['expr']
    for name in ('agent','client','workspace','provider','model','originator','session_source','source','session','session_scope'):
        expr = expr.replace('${'+name+':percentencode}', filters.get(name, '' if name in ('session', 'session_scope') else '.*'))
    if '${llmd_snapshot:raw}' in expr:
        if snapshot is None:
            snapshot, = query_data('/snapshot/loki/api/v1/labels', start=start, end=end)
        expr = expr.replace('${llmd_snapshot:raw}', snapshot)
    streams = query_data('/loki/api/v1/query_range', query=expr, start=start, end=end, limit=5000)['result']
    return [json.loads(line) for stream in streams for _, line, *_ in stream['values']]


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


def confirmed_rate(rate, unknown=0):
    return f'{rate} / 成否不明 {unknown}件 / 完了か判別できない 0件 / 同一性未確認 0件 / 帰属競合 0件'


def tool_tests(when):
    a, b = when - 1, when + 10_000
    dash = 'investigation-editing'
    path = 'workspace/example.txt'
    old = {'event_kind':'tool_activity', 'session_id':PARENT, 'model':'legacy', 'operation':'read',
           'source_event':'codex.tool_result:read_file', 'normalization_status':'complete',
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
    assert data['value_codex'] == confirmed_rate('50.0%（失敗 1／分母 2）', 1)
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
    read = {'event_kind': 'tool_activity', 'operation': 'read', 'success': True, 'model': 'legacy',
            'source_event': 'codex.tool_result', 'normalization_status': 'complete'}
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
        ('omp', omp(formerly_orphaned, 53, 20)),
    ], when, legacy_tool_category='file')
    put([('omp', dict(accepted, record_digest='f'*64, output_tokens=17))], when + 11)
    put([('omp', provisional)], when + 20)
    # The sender keeps the event timestamp when it discovers the parent.
    put([('omp', dict(promoted, attribution='observed'))], when + 20)
    a, b = when - 1, when + 10_000
    tokens = 'tokens-cache'
    tools = 'investigation-editing'
    rows = {r['session_key']: r for r in query(tokens, '期間内のセッション', a, b)}
    assert rows[selected]['cache_ratio'] is None and rows[selected]['coverage'] == .5
    assert rows[selected]['first_seen'] == when // 1_000_000
    assert rows[selected]['last_seen'] == (when + 2) // 1_000_000
    assert rows[selected]['time_observed'] == 3
    assert rows['observed-input']['uncached'] == 12 and not rows['observed-input']['complete']
    assert rows['derived-identity']['identity_unconfirmed'] == 1 and rows['derived-identity']['uncached'] is None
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
    assert rates['value_codex'] == confirmed_rate('0.0%（失敗 0／分母 5）')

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
    assert row['session_key'] == session and row['responses'] is None and row['uncached'] is None
    assert (row['time_conflicts'], row['membership_unknown'], row['attribution_conflicts']) == (1, 1, 1)
    for filters in ({'model': 'absent'}, {'provider': 'absent'}, {'source': foreign}, {'workspace': 'absent'},
                    {'session': 'absent'}, {'client': 'absent'}):
        status, = query(tools, 'Reference Events', a, when + 500, agent='omp', **filters)
        assert status['value_omp'] == '条件の不一致'

    t = when + 1_000
    legacy_tool = {'event_kind': 'tool_activity', 'operation': 'search', 'success': True, 'session_id': 'observed-tool',
                   'source_event': 'codex.tool_result:search', 'normalization_status': 'complete'}
    lifecycle = dict(omp(session, 150, 0, model='tool-only'), event_kind='tool_activity', operation='read',
                     outcome_state='unknown')
    roles = omp(session, 151, 12)
    invalid = dict(omp(foreign, 152, 10), usage_state='invalid', logical_input_tokens=None)
    put([('omp', roles), ('omp', invalid),
         ('omp', omp(other, 153, 4, provider='unknown')), ('codex', legacy('legacy-known', 1, 'native')),
         ('codex', dict(legacy('legacy-inferred', 30, 'inferred'), normalization_status='partial')),
         ('codex', dict(legacy_tool, event_id='search')),
         ('claude_code', dict(legacy_tool, event_id='launch', operation='execute', success=None,
                              source_event='claude_code.skill_activated'))], t)
    put([('omp', dict(roles, agent_role='advisor', record_digest='b'*64))], t)
    put([('omp', lifecycle)], t + 10)
    put([('omp', dict(lifecycle, success=False, outcome_state='observed', record_digest='d'*64))], t + 10)
    row, = query(tokens, '期間内のセッション', t, t + 20, agent='omp', session=session)
    assert row['uncached'] == 12 and not row['complete'] and '競合' in row['missing_reason']
    assert all(row.get(role) is None for role in ('main', 'subagent', 'advisor'))
    invalid_row, = query(tokens, '期間内のセッション', t, t + 20, agent='omp', session=foreign)
    assert (invalid_row['logical'], invalid_row['cached'], invalid_row['uncached'], invalid_row['output']) == (None, 5, None, 4)
    inferred, = [r for r in query(tokens, '期間内のセッション', t, t+20, agent='codex')
                 if r['session_key'] == 'legacy-inferred']
    assert not inferred['complete'] and inferred['uncached'] is None and inferred['reference_count'] == 1
    assert all(r['session_key'] != 'legacy-inferred' for r in query(tokens, '非キャッシュ入力の上位', t, t+20))
    only_unknown, = query(tokens, '期間内のセッション', t, t + 20, provider='unknown')
    assert only_unknown['agent'] == 'omp'
    rates, = query('autonomy-reliability', 'ツール失敗率', t, t + 20)
    assert rates['value_omp'] == confirmed_rate('100.0%（失敗 1／分母 1）')
    assert rates['value_codex'] == confirmed_rate('0.0%（失敗 0／分母 1）')
    assert not query(tools, 'ツール実行順序', t, t + 20, agent='claude_code')
    unsupported, = query(tools, 'Unique Files Lower Bound', t, t + 20, agent='omp', target=1)
    assert unsupported['value_omp'] == '取得非対応'
    put([('omp', dict(lifecycle, success=False, outcome_state='observed', record_digest='d'*64))], t + 30)
    rates, = query('autonomy-reliability', 'ツール失敗率', t, t + 40)
    assert rates['value_omp'] == confirmed_rate('100.0%（失敗 1／分母 1）') + ' / 発生時刻の競合 1件'
    only, = query(tools, 'ツール実行順序', t, t + 40, agent='omp')
    assert only['time'] is None and only['outcome'] == '失敗'
    assert rates['value_codex'] == confirmed_rate('0.0%（失敗 0／分母 1）')
    period = 30 * 86_400 * 10**9
    end = (time.time_ns() // 1_000_000) * 1_000_000
    current, = query(tokens, '対象と集計の状態', end - period, end, provider='unknown', session=other)
    historical, = query(tokens, '対象と集計の状態', end - period - 60*10**9, end - 60*10**9,
                        provider='unknown', session=other)
    assert current['total_count'] == 1 and '保持期間外' not in current['state'], current
    assert historical['total_count'] is None and '保持期間外' in historical['state'], historical
    independent_tool = dict(omp(session, 155, 0), event_kind='tool_activity', operation='read', success=False)
    put([('codex', dict(legacy_tool, event_id=f'limit-{i}')) for i in range(25)] +
        [('omp', independent_tool)], t + 100)
    rates, = query('autonomy-reliability', 'ツール失敗率', t + 100, t + 200)
    assert rates['value_omp'] == confirmed_rate('100.0%（失敗 1／分母 1）') and rates['value_codex'] == '取得分・不明'
    candidates = [omp(other, key, 1, model='bounded') for key in range(200, 220)]
    put([('omp', event) for event in candidates] + [
        ('omp', dict(event, model='another-model', record_digest='e'*64)) for event in candidates[:6]
    ], t + 300)
    budget, = query(tokens, '対象と集計の状態', t + 300, t + 400, agent='omp', model='bounded')
    assert budget['total_count'] is None and '衝突の照合' in budget['state']
    row, = query(tokens, '期間内のセッション', t + 300, t + 400, agent='omp', model='bounded')
    assert (row['responses'], row['logical'], row['uncached'], row['output']) == (None, None, None, None)
    assert '未照合 20件' in row['missing_reason']


def main():
    when = time.time_ns() - 4 * 24 * 60 * 60 * 10**9
    events = [('claude_code', legacy(f'cc-{i:02}', i + 10, f'c{i}')) for i in range(12)]
    events += [('codex', legacy('missing', 55, 'c_missing')), ('codex', legacy('cc-11', 21, 'codex_same'))]
    retry_stamp = when + len(events)
    events += [('omp', omp(PARENT, 1, 45)),
               ('omp', omp(PARENT, 2, 15, 'subagent', 'other', 'second')),
               ('omp', omp(PARENT, 3, 5, 'advisor', 'unknown', 'unknown')),
               ('omp', omp(COLLISION, 4, 5)), ('omp', omp(None, 5, 100))]
    conflict = omp(COLLISION, 6, 20)
    conflict_stamp = when + len(events)
    events.append(('omp', conflict))
    put(events, when)
    put([('omp', omp(PARENT, 1, 45))], retry_stamp)
    put([('omp', dict(conflict, logical_input_tokens=45, record_digest='f'*64))], conflict_stamp)
    a, b = when - 1, when + 10_000
    dash = 'tokens-cache'
    bars = query(dash, '非キャッシュ入力の上位', a, b)
    rows = query(dash, '期間内のセッション', a, b)
    counts, = query(dash, '対象と集計の状態', a, b)
    assert len(bars) == 10 and len(rows) == 16, (counts, len(bars), len(rows))
    assert [(r['agent'], r['session_key'], r['uncached']) for r in sorted(bars, key=lambda r: r['order'])] == [
        ('omp', PARENT, 65), ('claude_code', 'cc-11', 21), ('codex', 'cc-11', 21),
        ('claude_code', 'cc-10', 20), ('claude_code', 'cc-09', 19), ('claude_code', 'cc-08', 18),
        ('claude_code', 'cc-07', 17), ('claude_code', 'cc-06', 16), ('claude_code', 'cc-05', 15),
        ('claude_code', 'cc-04', 14),
    ]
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
    assert (child['missing_reason'], child['uncached'], child['uncached_observed']) == ('競合、入力欠損', 5, 1)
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
    assert all(partial[field] is None for field in ('total_count', 'ranked_count', 'missing_count', 'unverified_count', 'unattributed'))
    assert '対象不明' in partial['table_summary'] and '取得分' in partial['bar_summary']
    assert 'ログ行数上限' in partial['state']
    assert query(dash, '非キャッシュ入力の上位', a, b) == []
    available = query(dash, '期間内のセッション', a, b)
    assert any(row['session_key'] == 'available' and row['scope'] == '取得分' for row in available)
    tool_tests(when + 2_000_000_000)
    verified_query_findings(when + 3_000_000_000)
    query_boundaries(when + 4_000_000_000)
    observed_facts(when + 5_000_000_000)
    print('OK: actual session panel queries distinguish sources, deduplicate, rank, keep partial observations and filter responses')


def observed_facts(when):
    def event(*args, **kwargs):
        return dict(omp(*args, **kwargs), source_key=f'00000000-0000-4000-8000-{when & 0xffffffffffff:012x}')
    ns = 1_000_000
    start, end = when - 1, when + 80 * ns
    tokens = 'tokens-cache'
    table = '期間内のセッション'
    bounds = 'd1000000-0000-4000-8000-000000000001'
    scoped = 'd0600000-0000-4000-8000-000000000001'
    history = 'd1400000-0000-4000-8000-000000000001'
    life = 'd0300000-0000-4000-8000-000000000001'
    legacy_tool = {'event_kind': 'tool_activity', 'session_id': 'old-tool', 'operation': 'execute',
                   'normalization_status': 'complete'}
    tool = dict(event(bounds, 701, 0), event_kind='tool_activity', operation='read', success=True)
    b = event(bounds, 704, 100)
    a = {k: v for k, v in event(bounds, 703, 120).items() if k != 'output_tokens'}
    put([('omp', tool)], when)
    put([('omp', a), ('omp', b), ('omp', event(bounds, 705, 500, model='other-model'))], when + 10 * ns)
    put([('omp', dict(tool, record_key='2' * 64, record_digest='6' * 64, seq=702))], when + 50 * ns)
    counts, = query(tokens, table, start, end, agent='omp', session=bounds, model='new')
    assert (counts['logical'], counts['logical_observed'], counts['cached_observed'], counts['uncached'],
            counts['uncached_observed'], counts['output'], counts['output_observed']) == (230, 2, 2, 220, 2, 4, 1)
    assert (counts['first_seen'], counts['last_seen'], counts['time_observed']) == (
        when // ns, (when + 50 * ns) // ns, 5)

    at = when + 60 * ns
    resolved = dict(event(life, 710, 0, role='subagent'), event_kind='tool_activity', operation='write',
                    outcome_state='unknown', attribution='observed')
    pending = dict(resolved, session_key=None, attribution='unknown', seq=1, record_digest='4' * 64)
    finished = dict(pending, outcome_state='observed', success=False, record_digest='5' * 64)
    for observation in (pending, resolved, finished):
        put([('omp', observation)], at)
    timeline = query('investigation-editing', 'ツール実行順序', at, at + 1, agent='omp', session=life)
    assert [(r['operation'], r['outcome']) for r in timeline] == [('write', '失敗')]

    selection = dict(event(scoped, 720, 42, model='alpha'), workspace='left')
    put([('omp', selection)], at)
    put([('omp', dict(selection, model='beta', record_digest='7' * 64))], at)
    row, = query(tokens, table, at, at + 1, agent='omp', model='alpha')
    assert (row['responses'], row['uncached'], row['membership_unknown'], row['complete']) == (None, None, 1, False)
    row, = query(tokens, table, at, at + 1, agent='omp', model='alpha,beta')
    assert (row['responses'], row['uncached'], row['membership_unknown'], row['complete']) == (None, None, 1, False)
    put([('omp', dict(selection, workspace='right', record_digest='3' * 64))], at + ns)
    row, = query(tokens, table, at, at + 2 * ns, agent='omp', workspace='left')
    assert (row['responses'], row['uncached'], row['complete']) == (None, None, False)

    old = event(history, 730, 31)
    day = 86_400 * 10**9
    put([('omp', old)], at - day)
    put([('omp', dict(old, logical_input_tokens=50, record_digest='2' * 64))], at)
    for stamp in (at - day, at):
        row, = query(tokens, table, stamp, stamp + 1, agent='omp', session=history)
        assert (row['responses'], row['uncached'], row['complete'], row['time_conflicts']) == (None, None, False, 1)
        assert not query(tokens, '非キャッシュ入力の上位', stamp, stamp + 1, agent='omp', session=history)

    put([('codex', dict(legacy('identity-unproven', 90, 'd02-a'), normalization_status='partial')),
         ('codex', legacy('rankable-smaller', 3, 'd15-b')),
         ('codex', legacy('missing', 55, 'd15-c')),
         ('codex', dict(legacy_tool, event_id='decision', source_event='codex.tool_decision')),
         ('codex', dict(legacy_tool, event_id='complete', source_event='codex.tool_result', success=True))], at)
    rows = query(tokens, table, at, at + ns, agent='codex')
    assert {r['session_key']:r['missing_reason'] for r in rows} == {
        'identity-unproven': '同一性未確認 1件', 'rankable-smaller': 'なし', 'missing': '入力欠損'}
    assert [r['session_key'] for r in query(tokens, '非キャッシュ入力の上位', at, at + ns, agent='codex')] == ['rankable-smaller']
    rate, = query('autonomy-reliability', 'ツール失敗率', at, at + ns, agent='codex')
    assert rate['value_codex'] == confirmed_rate('0.0%（失敗 0／分母 1）')


def model_conflict_fixture(selected):
    at = time.time_ns() - 900 * 10**9
    bounds = (at, at + 4)
    session = 'e1c00000-0000-4000-8000-000000000001'
    source = f'00000000-0000-4000-8000-{at & 0xffffffffffff:012x}'
    alpha = dict(omp(session, 1, 500, model='alpha'), source_key=source)
    put([('omp', alpha)], at)
    put([('omp', dict(alpha, model='beta', record_digest='b'*64))], at)
    put([('omp', dict(omp(session, 2, 40, model='gamma'), source_key=source))], at + 1)
    return bounds, dict(agent='omp', source=source, session=session, model=selected)


def selected_model_membership():
    bounds, filters = model_conflict_fixture('gamma')
    row, = query('tokens-cache', '期間内のセッション', *bounds, **filters)
    assert (row['responses'], row['uncached'], row['membership_unknown'], row['rate_scope']) == (
        1, 40, 1, '所属不明 1件を除く'), row


def selected_session_has_only_unknown_model_membership():
    dash = 'tokens-cache'
    (at, _), filters = model_conflict_fixture('gamma')
    bounds = (at, at + 1)  # The selected session's confirmed gamma response is outside the window.
    other = dict(omp('other-session', 3, 30, model='gamma'), source_key=filters['source'])
    put([('omp', other)], at)

    row, = query(dash, '期間内のセッション', *bounds, **filters)
    assert row['session_key'] == filters['session'] and row['scope'] == '参考', row
    assert (row['membership_unknown'], row['reference_count'], row['missing_reason']) == (
        1, 1, '所属不明 1件'), row
    assert all(row[field] is None for field in ('uncached', 'responses', 'cache_ratio', 'coverage')), row

    reference, = query(dash, '提供元・モデル別の応答', *bounds, **filters)
    assert (reference['scope'], reference['reference_count'], reference['missing_reason']) == (
        '参考', 1, '所属不明 1件'), reference
    assert not query(dash, '非キャッシュ入力の上位', *bounds, **filters)
    counts, = query(dash, '対象と集計の状態', *bounds, **filters)
    assert (counts['total_count'], counts['ranked_count']) == (1, 0), counts


def model_rank_excludes_unattributed():
    dash = 'tokens-cache'
    bounds, filters = model_conflict_fixture('alpha,gamma')
    snapshot, = query_data('/snapshot/loki/api/v1/labels', start=bounds[0], end=bounds[1])
    row, = query(dash, '期間内のセッション', *bounds, snapshot=snapshot, **filters)
    assert (row['coverage'], row['responses'], row['membership_unknown'], row['rate_scope']) == (
        1, 1, 1, '所属不明 1件を除く'), row
    bars = query(dash, '非キャッシュ入力の上位', *bounds, snapshot=snapshot, **filters)
    counts, = query(dash, '対象と集計の状態', *bounds, snapshot=snapshot, **filters)
    assert [bar['uncached'] for bar in bars] == [40], bars
    assert (counts['ranked_count'], counts['missing_count']) == (1, 0), counts


def capped_span_keeps_verified_model_values():
    dash = 'tokens-cache'
    bounds, filters = model_conflict_fixture('gamma')
    at, end = bounds
    tools = [dict(omp(filters['session'], key, 0, model='delta'), source_key=filters['source'],
                  event_kind='tool_activity') for key in range(3, 29)]
    put([('omp', tool) for tool in tools], end)

    complete, = query(dash, '期間内のセッション', *bounds, **filters)
    assert (complete['reference_count'], complete['membership_unknown'], complete['rate_scope']) == (
        1, 1, '所属不明 1件を除く'), complete

    capped = (at, end + len(tools))
    snapshot, = query_data('/snapshot/loki/api/v1/labels', start=capped[0], end=capped[1])
    row, = query(dash, '期間内のセッション', *capped, snapshot=snapshot, **filters)
    model, = query(dash, '提供元・モデル別の応答', *capped, snapshot=snapshot, **filters)
    for result in (row, model):
        assert (result['responses'], result['uncached'], result['output'], result['cache_ratio'],
                result['coverage']) == (1, 40, 4, 1 / 9, 1), result
        assert result['reference_count'] is None and result['membership_unknown'] is None, result
        assert '所属の照合：取得分' in result['missing_reason'], result
    bar, = query(dash, '非キャッシュ入力の上位', *capped, snapshot=snapshot, **filters)
    assert bar['uncached'] == 40, bar


def partial_token_fixture():
    at = time.time_ns() - 910 * 10**9
    source = f'00000000-0000-4000-8000-{at & 0xffffffffffff:012x}'
    session = 'verified-response'
    observed = dict(omp(session, 1, 40), source_key=source, logical_input_tokens=60, cache_read_tokens=20)
    put([('codex', legacy(f'unreconciled-{i}', i, f'{at}-{i}')) for i in range(25)] + [('omp', observed)], at)
    return (at, at + 30), session


def partial_counts_status():
    bounds, _ = partial_token_fixture()
    dash = 'tokens-cache'
    counts, = query(dash, '対象と集計の状態', *bounds)
    assert 'ログ行数上限' in counts['state'] and '取得分' in counts['bar_summary'], counts
    assert '全体順位は不明' in counts['bar_summary'] and '内訳欠損は不明' in counts['bar_summary'], counts
    assert '対象不明' in counts['table_summary'], counts
    assert not query(dash, '非キャッシュ入力の上位', *bounds)


def partial_keeps_verified_values():
    bounds, session = partial_token_fixture()
    dash = 'tokens-cache'
    rows = query(dash, '期間内のセッション', *bounds)
    verified, = [row for row in rows if row['session_key'] == session]
    assert (verified['scope'], verified['responses'], verified['logical'], verified['uncached'], verified['output']) == (
        '取得分', 1, 60, 40, 4), verified
    unreconciled = [row for row in rows if row['agent'] == 'codex']
    assert unreconciled and all(
        row['responses'] is None and row['uncached'] is None and '未照合' in row['missing_reason']
        for row in unreconciled), unreconciled


def tool_model_conflict():
    at = time.time_ns() - 920 * 10**9
    session = 'tool-model-scope'
    source = f'00000000-0000-4000-8000-{at & 0xffffffffffff:012x}'
    tool = dict(omp(session, 1, 0, model='alpha'), source_key=source,
                event_kind='tool_activity', operation='read', success=False)
    put([('omp', tool)], at)
    put([('omp', dict(tool, model='beta', record_digest='b'*64))], at)
    bounds = (at, at + 1)
    filters = dict(agent='omp', source=source, session=session)
    dash, title = 'investigation-editing', 'ツール失敗率と成否不明'
    all_models, = query(dash, title, *bounds, **filters)
    assert all_models['value_omp'] == confirmed_rate('100.0%（失敗 1／分母 1）'), all_models
    for model in ('alpha', 'beta', 'gamma', 'alpha,beta'):
        selected, = query(dash, title, *bounds, model=model, **filters)
        assert '失敗 1' not in selected['value_omp'], (model, selected)
        assert not query(dash, 'ツール実行順序', *bounds, model=model, **filters), model


def legacy_read_fixture(at):
    return dict(event_kind='tool_activity', session_id=f'legacy-read-{at}', event_id=f'read-{at}',
                source_event='codex.tool_result:read_file', operation='read', success=True,
                normalization_status='complete', file_path='safe/read.txt', workspace='repo',
                workspace_basis='repo', reference_confidence='exact')


def partial_colliding_keys():
    at = time.time_ns() - 930 * 10**9
    read = legacy_read_fixture(at)
    partial = dict(read, normalization_status='partial', event_id_basis='derived', event_id=f'guess-{at}',
                   reference_confidence='unknown')
    put([('codex', read), ('codex', dict(partial, success=False)), ('codex', partial)], at)
    dash, bounds = 'investigation-editing', (at, at + 3)
    filters = dict(agent='codex', session=read['session_id'])
    failure, = query(dash, 'ツール失敗率と成否不明', *bounds, **filters)
    assert failure['value_codex'] == confirmed_rate('0.0%（失敗 0／分母 1）').replace(
        '同一性未確認 0件', '同一性未確認 2件'), failure
    coverage, = query(dash, 'Reference Coverage Ratio', *bounds, **filters)
    only, = query(dash, 'ツール実行順序', *bounds, **filters)
    assert coverage['value_codex'] == '100.0%' and only['outcome'] == '成功', (coverage, only)


def partial_does_not_extend_span():
    at = time.time_ns() - 940 * 10**9
    later = at + 60 * 10**9
    read = legacy_read_fixture(at)
    put([('codex', dict(read, event_id=f'guess-{at}', normalization_status='partial',
                        event_id_basis='derived', event_timestamp=at))], at)
    put([('codex', dict(read, event_timestamp=later))], later)
    span, = query('investigation-editing', '最初と最後の観測時刻', at, later + 1,
                  agent='codex', session=read['session_id'])
    assert (span['first_seen'], span['last_seen'], span['time_observed']) == (
        later // 1_000_000, later // 1_000_000, 1), span


def unset_old_timestamp():
    at = time.time_ns() - 950 * 10**9
    read = legacy_read_fixture(at)
    put([('codex', dict(read, event_timestamp=0))], at)
    dash, filters = 'investigation-editing', dict(agent='codex', session=read['session_id'])
    only, = query(dash, 'ツール実行順序', at, at + 1, **filters)
    span, = query(dash, '最初と最後の観測時刻', at, at + 1, **filters)
    assert (only['time'], span['first_seen'], span['last_seen']) == (at // 1_000_000,) * 3, (only, span)


def complete_before_partial():
    at = time.time_ns() - 960 * 10**9
    complete = dict(legacy('complete-keys-unconfirmed', 200, f'key-unknown-{at}'), normalization_status='partial')
    part = [legacy('larger-part', 500, f'part-observed-{at}'),
            dict(legacy('larger-part', 40, f'part-missing-{at}'), cached_input_tokens=None)]
    put([('codex', row) for row in [complete, *part]], at)
    dash = 'tokens-cache'
    rows = sorted(query(dash, '期間内のセッション', at, at + 3, agent='codex'), key=lambda row: row['order'])
    assert [(row['session_key'], row['uncached']) for row in rows] == [
        ('complete-keys-unconfirmed', None), ('larger-part', 500)], rows
    assert not query(dash, '非キャッシュ入力の上位', at, at + 3, agent='codex')


def top_ten_full_session_tie():
    at = time.time_ns() - 970 * 10**9
    source = f'00000000-0000-4000-8000-{at & 0xffffffffffff:012x}'
    ninth_then_tie = [('codex', legacy(f'larger-{i}', 60 + i, f'larger-{at}-{i}')) for i in range(9)]
    tied = [('codex', legacy('tied-codex', 40, f'tied-{at}')),
            ('omp', dict(omp('tied-omp', 1, 40), source_key=source))]
    put(ninth_then_tie + tied, at)
    bars = sorted(query('tokens-cache', '非キャッシュ入力の上位', at, at + 11), key=lambda row: row['order'])
    assert len(bars) == 10 and (bars[-1]['source'], bars[-1]['session_key']) == (source, 'tied-omp'), bars


def scoped_empty_is_filter_mismatch():
    at = time.time_ns() - 980 * 10**9
    source = f'00000000-0000-4000-8000-{at & 0xffffffffffff:012x}'
    session = 'scope-link-session'
    dash, bounds = 'tokens-cache', (at, at + 2)
    put([('omp', dict(omp(session, 1, 40), source_key=source)),
         ('codex', legacy('other-visible-session', 5, f'other-session-{at}'))], at)
    row, = query(dash, '期間内のセッション', *bounds, agent='omp')
    url = parse_qs(urlsplit(row['model_url']).query)
    linked = {name[4:]: quote(values[0], safe='') for name, values in url.items() if name.startswith('var-')}
    for field in ('agent', 'source'):
        visible = dict(session=linked['session'], **{field: 'codex'})
        plain, = query(dash, '対象と集計の状態', *bounds, **visible)
        scoped, = query(dash, '対象と集計の状態', *bounds, **visible, session_scope=linked['session_scope'])
        assert (plain['state'], plain['table_summary']) == ('条件の不一致', '表：対象0件'), plain
        assert scoped == plain and scoped['session_filter'] == 'セッションで絞り込み中', scoped


FINDINGS = {
    'third-model-membership': selected_model_membership,
    'selected-session-unknown-model-membership': selected_session_has_only_unknown_model_membership,
    'capped-span-keeps-verified-model-values': capped_span_keeps_verified_model_values,
    'partial-counts-status': partial_counts_status,
    'tool-model-conflict': tool_model_conflict,
    'complete-before-partial': complete_before_partial,
    'model-rank-excludes-unattributed': model_rank_excludes_unattributed,
    'partial-keeps-verified-values': partial_keeps_verified_values,
    'partial-does-not-extend-span': partial_does_not_extend_span,
    'partial-colliding-keys': partial_colliding_keys,
    'unset-old-timestamp': unset_old_timestamp,
    'top-ten-full-session-tie': top_ten_full_session_tie,
    'scoped-empty-is-filter-mismatch': scoped_empty_is_filter_mismatch,
}


def review_findings(names):
    for name in names:
        FINDINGS[name]()
        print(f'OK: {name}')


def measurement_boundaries():
    now = time.time_ns()
    day, second = 86_400 * 10**9, 10**9
    recent, early = now - 400 * second, now - 29 * day
    dash, title = 'tokens-cache', '期間内のセッション'
    session = 'e1a00000-0000-4000-8000-000000000001'
    record = omp(session, 901, 11, model='bounds')
    put([('omp', record)], early)
    put([('omp', dict(record, logical_input_tokens=18, record_digest='e'*64))], recent)
    for end in (now, now + 3 * day):
        row, = query(dash, title, recent - second, end, agent='omp', model='bounds')
        assert (row['time_conflicts'], row['uncached'], row['responses']) == (1, None, None)
        assert not query(dash, '非キャッシュ入力の上位', recent - second, end, agent='omp', model='bounds')
        assert '正しい日は未計測' in row['missing_reason']

    for offset in (-day, 0):
        at = recent + offset
        evt = dict(legacy('two-occurrence-days', 40, 'same-legacy-record'), event_timestamp=at)
        put([('codex', evt)], at)
    for at in (recent - day, recent):
        row, = query(dash, title, at - 1, at + 1, agent='codex', session='two-occurrence-days')
        assert (row['time_conflicts'], row['uncached'], row['reference_count']) == (1, None, 1)

    partial = dict(legacy('unverified-response', 44, 'unverified-native-looking'),
                   normalization_status='partial', event_id_basis='native')
    put([('codex', partial)], recent + 1)
    row, = query(dash, title, recent, recent + 10, agent='codex', session='unverified-response')
    assert (row['responses'], row['uncached'], row['reference_count'], row['identity_unconfirmed']) == (None, None, 1, 1)

    chosen = 'e1b00000-0000-4000-8000-000000000001'
    at = recent + second
    two_models = omp(chosen, 911, 19, model='alpha')
    put([('omp', two_models)], at)
    put([('omp', dict(two_models, model='beta', record_digest='7'*64))], at)
    put([('omp', omp(chosen, 912, 7, model='alpha'))], at)
    row, = query(dash, title, at - 1, at + 1, agent='omp', session=chosen)
    assert (row['responses'], row['uncached']) == (2, 26)
    for selected in ('alpha', 'alpha,beta'):
        row, = query(dash, title, at - 1, at + 1, agent='omp', session=chosen, model=selected)
        assert (row['responses'], row['uncached'], row['membership_unknown'], row['coverage']) == (1, 7, 1, 1)
        assert row['rate_scope'] == '所属不明 1件を除く'
    row, = query(dash, title, at - 1, at + 1, agent='omp', session=chosen, model='beta')
    assert (row['responses'], row['uncached'], row['membership_unknown'], row['coverage']) == (None, None, 1, None)
    print('OK: bounded session queries separate reference evidence, full retention, and model membership')


def completion_boundaries():
    t = time.time_ns() - 600 * 10**9
    session = 'bounded-tools'
    action = 'investigation-editing'
    base = {'event_kind': 'tool_activity', 'session_id': session, 'normalization_status': 'complete',
            'source_event': 'codex.tool_result:read_file', 'operation': 'read', 'tool_category': 'file'}
    put([('codex', dict(base, event_id='yes', success=True)),
         ('codex', dict(base, event_id='partial', success=False, normalization_status='partial')),
         ('codex', dict(base, event_id='inject', source_event='codex.skill.injected', success=False)),
         ('codex', dict(base, event_id='spawn', source_event='codex.multi_agent.spawn', success=False)),
         ('codex', dict(base, event_id='decision', source_event='codex:tool_decision', success=False)),
         ('codex', dict(base, event_id='unclear', source_event='unexpected_event', success=False))], t)
    for ok in (True, False):
        put([('codex', dict(base, event_id='outcome', event_timestamp=t + 6, success=ok))], t + 6)
    for name in ('file', 'search'):
        put([('codex', dict(base, event_id='category', event_timestamp=t + 7,
                            tool_category=name, success=False))], t + 7)
    result = query(action, 'ツール実行順序', t, t + 8, agent='codex', session=session)
    assert {(row['category'], row['outcome']) for row in result} == {('file', '成功'), ('file', '不明'), ('unknown', '失敗')}
    failure, = query(action, 'ツール失敗率と成否不明', t, t + 8, agent='codex', session=session)
    assert failure['value_codex'] == ('50.0%（失敗 1／分母 2） / 成否不明 1件 / 完了か判別できない 1件 / 同一性未確認 1件'
                                     ' / 帰属競合 0件')
    print('OK: known completions are independent of ambiguous fields, non-completions and unverified keys')

    ns = 1_000_000
    t -= 600 * 10**9
    session = 'all-saved-records'
    foreign = 'another-parent'
    public = {'session_id': session, 'normalization_status': 'complete'}
    for offset, kind, key in ((1, 'error', 'wrong-first'), (2, 'session_start', 'start'),
                              (3, 'approval', 'approval'), (5, 'error', 'end'), (6, 'session_start', 'wrong-last')):
        body = dict(public, event_kind=kind, event_id=key, event_timestamp=t + offset * ns)
        put([('codex', body)], t + offset * ns)
        if key.startswith('wrong-'):
            put([('codex', dict(body, session_id=foreign))], t - ns)
    put([('codex', legacy(session, 7, 'response'))], t + 4 * ns)
    for dashboard, title in ((action, '最初と最後の観測時刻'), ('tokens-cache', '期間内のセッション')):
        span, = query(dashboard, title, t, t + 7 * ns, agent='codex', source='codex', session=session)
        assert (span['first_seen'], span['last_seen'], span['time_observed'], span['span_attribution_conflicts'],
                span['terminal_times']) == (t // ns + 2, t // ns + 5, 4, 2, '未計測'), span
    print('OK: both session displays exclude ambiguous parents and include legacy start, approval and error events')


def ranking_boundaries():
    t = time.time_ns() - 1800 * 10**9
    first_source = 'a1234567-1111-4000-8000-000000000001'
    second_source = 'a1234567-1111-4000-8000-000000000002'
    session = 'b1234567-1111-4000-8000-000000000001'
    put([('omp', dict(omp(session, 1, 7), source_key=first_source)),
         ('omp', dict(omp(session, 1, 5), source_key=second_source)),
         ('codex', legacy('larger-proven-part', 500, 'part-complete')),
         ('codex', dict(legacy('larger-proven-part', 7, 'part-missing'), cached_input_tokens=None)),
         ('codex', dict(legacy('not-proven', 200, 'keys-not-proven'), normalization_status='partial')),
         ('codex', dict(legacy('missing', 20, 'both-not-proven'), normalization_status='partial'))], t)
    dash = 'tokens-cache'
    a, b = t, t + 10
    total, = query(dash, '対象と集計の状態', a, b)
    assert total['bar_summary'] == '棒：表示2／順位対象2、内訳欠損2、順位対象外（キー未確認）1', total
    assert total['table_summary'] == '表：対象5'
    rows = sorted(query(dash, '期間内のセッション', a, b), key=lambda row: row['order'])
    assert [(row['session_key'], row['uncached']) for row in rows[2:]] == [
        ('not-proven', None), ('larger-proven-part', 500), ('missing', None)]
    assert len({(row['source_display'], row['session']) for row in rows[:2]}) == 2
    assert all(len(row['source_display']) > 8 and row['source'].startswith(row['source_display']) for row in rows[:2])
    for row in rows[:2]:
        params = parse_qs(urlsplit(row['action_url']).query)
        assert params['var-source'] == [row['source']] and params['var-session'] == [session]
    both = next(row for row in rows if row['session_key'] == 'missing')
    assert '入力欠損' in both['missing_reason'] and '同一性未確認' in both['missing_reason']
    detail_url = parse_qs(urlsplit(rows[0]['model_url']).query)
    from_detail = {name[4:]: quote(values[0], safe='') for name, values in detail_url.items() if name.startswith('var-')}
    counts, = query(dash, '対象と集計の状態', a, b, **from_detail)
    assert counts['table_summary'] == '表：対象1' and counts['session_filter'] == 'セッションで絞り込み中'
    counts_after_clear, = query(dash, '対象と集計の状態', a, b, **dict(from_detail, session=''))
    assert counts_after_clear == total, (counts_after_clear, total)
    print('OK: table and bars partition the results, model detail selects the full pair, clearing the session restores the whole list')


def large_audit():
    # Use the production row limit: the fixture fits the scan budget but not one LogQL expression.
    stamp = time.time_ns() - 100 * 10**9
    session = 'd0100000-0000-4000-8000-000000000001'
    source = f'00000000-0000-4000-8000-{stamp & 0xffffffffffff:012x}'
    keys = [hashlib.sha256(f'{stamp}/{i}'.encode()).hexdigest() for i in range(2200)]
    records = [('omp', dict(omp(session, i, 2), source_key=source, record_key=key, record_digest=key))
               for i, key in enumerate(keys, start=1)]
    put(records, stamp)
    counts, = query('tokens-cache', '対象と集計の状態', stamp, stamp + 10_000, agent='omp', source=source, session=session)
    bars = query('tokens-cache', '非キャッシュ入力の上位', stamp, stamp + 10_000, agent='omp', source=source, session=session)
    assert (counts['total_count'], counts['ranked_count'], [(r['session_key'], r['uncached']) for r in bars]) == (
        1, 1, [(session, 4400)]), counts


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
        'claude-code-native': (120, True), 'claude-code-inferred': (None, False),
        'codex-native': (40, True), 'codex-inferred': (None, False),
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
    elif sys.argv[1:] == ['--observed-facts']:
        observed_facts(time.time_ns() - 4 * 86_400 * 10**9)
    elif sys.argv[1:] == ['--large-audit']:
        large_audit()
    elif sys.argv[1:2] == ['--review-findings']:
        review_findings(sys.argv[2:] or FINDINGS)
    elif sys.argv[1:] == ['--measurement-boundaries']:
        measurement_boundaries()
    elif sys.argv[1:] == ['--completion-boundaries']:
        completion_boundaries()
    elif sys.argv[1:] == ['--ranking-boundaries']:
        ranking_boundaries()
    else:
        main()
        collector_identity()
        review_findings(FINDINGS)
        measurement_boundaries()
        completion_boundaries()
        ranking_boundaries()
