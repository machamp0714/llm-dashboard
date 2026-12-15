"""Check the session projections through the Loki HTTP interface on an isolated stack.

Pass the direct session proxy URL; or, when using Grafana's datasource proxy,
pass its /api/datasources/proxy/uid/loki-session URL followed by its
/api/datasources/proxy/uid/loki-session-refresh URL. SESSION_TEST_LOKI_URL can
override the isolated Loki URL (default http://127.0.0.1:13100).
"""
import json
import os
import sys
import time
from urllib.error import HTTPError
from urllib.parse import urlencode
from urllib.request import Request, urlopen
from uuid import uuid4


def get(base, path, **parameters):
    try:
        with urlopen(f'{base}/loki/api/v1/{path}?{urlencode(parameters)}', timeout=10) as response:
            return response.status, json.load(response)['data']
    except HTTPError as error:
        return error.code, None


def test_snapshot(proxy, refresh_proxy, loki):
    end = (time.time_ns() // 1_000_000 - 1000) * 1_000_000
    start = end - 60 * 10**9
    source = str(uuid4())
    session = str(uuid4())
    filters = f'agent="omp", source="{source}", session="{session}"'
    bounds = dict(start=start, end=end)

    def push(seq, uncached):
        event = dict(source_key=source, session_key=session, record_key=f'{seq:064x}',
                     record_digest=f'{seq:064x}', seq=seq, agent_role='main', usage_state='observed',
                     provider='snapshot-provider', model='snapshot-model', output_tokens=1)
        if uncached is None:
            event['logical_input_tokens'] = 10
        else:
            event.update(logical_input_tokens=uncached + 5, cache_read_tokens=5)
        body = {'streams': [{'stream': {'agent': 'omp', 'client': 'cli', 'schema_version': '2',
                                        'event_kind': 'token_usage'},
                             'values': [[str(start + seq), json.dumps(event)]]}]}
        request = Request(f'{loki}/loki/api/v1/push', json.dumps(body).encode(),
                          {'Content-Type': 'application/json'})
        with urlopen(request, timeout=4) as response:
            assert response.status == 204

    def admit():
        status, values = get(refresh_proxy, 'labels', **bounds)
        assert status == 200 and len(values) == 1, f'Snapshot admission returned HTTP {status}'
        return values[0]

    def lookup(key, view, conditions=filters, **window):
        query = f'{{llm_dashboard_view="session_{view}"}} | label_format snapshot="{key}", {conditions}'
        return get(proxy, 'query_range', query=query, **(bounds | window), limit=5000)

    def rows(key, view):
        status, data = lookup(key, view)
        assert status == 200, f'{view} returned HTTP {status}'
        return [json.loads(row) for result in data['result'] for _, row in result['values']]

    push(1, 20)
    original = admit()
    bar, = rows(original, 'bars')
    assert (bar['session_key'], bar['uncached']) == (session, 20)

    push(2, 30)
    push(3, None)
    fresh = admit()
    table, = rows(fresh, 'table')
    counts, = rows(fresh, 'counts')
    model, = rows(fresh, 'models')
    assert (table['session_key'], table['uncached'], table['responses']) == (session, 50, 3)
    assert (counts['total_count'], counts['ranked_count'], counts['missing_count']) == (1, 0, 1)
    assert not rows(fresh, 'bars') and model['uncached'] == 50
    time.sleep(2.1)  # The original lookup must outlive the former two-second sharing window.
    table, = rows(original, 'table')
    counts, = rows(original, 'counts')
    model, = rows(original, 'models')
    assert (table['session_key'], table['uncached'], table['responses']) == (session, 20, 1)
    assert (counts['total_count'], counts['ranked_count'], counts['missing_count']) == (1, 1, 0)
    assert (model['provider'], model['model'], model['uncached']) == ('snapshot-provider', 'snapshot-model', 20)
    assert lookup(original, 'table', end=end - 1)[0] == 409
    assert lookup(original, 'table', conditions=filters + ', model="elsewhere"')[0] == 409

    # An unissued key and a key displaced by other dashboard loads must both fail closed.
    assert lookup(uuid4().hex + '0' * 16, 'table')[0] == 410
    for _ in range(32):
        admit()
    assert lookup(original, 'table')[0] == 410


if __name__ == '__main__':
    proxy = sys.argv[1]
    refresh_proxy = sys.argv[2] if len(sys.argv) > 2 else f'{proxy}/snapshot'
    test_snapshot(proxy, refresh_proxy, os.environ.get('SESSION_TEST_LOKI_URL', 'http://127.0.0.1:13100'))
    print('Session snapshot HTTP: OK')
