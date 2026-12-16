#!/usr/bin/env python3
"""Exercise the existing OTLP and Loki endpoints without dumping record values."""
import json
import os
import subprocess
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Thread
from urllib.parse import parse_qs, urlencode, urlsplit
from urllib.request import Request, urlopen


SOURCE = '4c543884-6c85-4463-a98e-b5c57e44d95d'
SESSION = '7b1870b0-5dec-4298-a3e7-f6bb2259aa4a'
LOKI = os.environ.get('OMP_TEST_LOKI', 'http://127.0.0.1:13100')
OTLP = os.environ.get('OMP_TEST_OTLP', 'http://127.0.0.1:14318')
METRICS = os.environ.get('OMP_TEST_METRICS', 'http://127.0.0.1:18890')
COLLECTOR_METRICS = os.environ.get('OMP_TEST_COLLECTOR_METRICS', 'http://127.0.0.1:18888')


def post(url, message):
    request = Request(url, json.dumps(message).encode(), {'Content-Type': 'application/json'})
    with urlopen(request, timeout=4) as response:
        assert response.status in (200, 204)


def text_attribute(key, value):
    return {'key': key, 'value': {'stringValue': value}}


def otlp_log(when, key, *, retry=False, **overrides):
    attrs = {'source_key': SOURCE, 'record_key': key, 'session_key': SESSION,
             'event_kind': 'tool_activity', 'agent_role': 'main', **overrides}
    attributes = [
        {'key': field, 'value': {'intValue': str(value)}} if type(value) is int else text_attribute(field, value)
        for field, value in attrs.items()
    ]
    attributes.append({'key': 'seq', 'value': {'intValue': '1'}})
    if retry:
        attributes.append({'key': 'delivery_retry', 'value': {'boolValue': True}})
    return {'timeUnixNano': str(when), 'attributes': attributes}


def send_logs(slot, records):
    post(f'{OTLP}/v1/logs', {'resourceLogs': [{
        'resource': {'attributes': [text_attribute('service.name', 'llm-dashboard.omp'),
                                    text_attribute('llmd.omp.slot', slot)]},
        'scopeLogs': [{'logRecords': records}],
    }]})


def verify_reporting_slots():
    now = str(time.time_ns())
    for slot, accepted in (('omp_local', '1'), ('omp_local_2', '3')):
        post(f'{OTLP}/v1/metrics', {'resourceMetrics': [{
            'resource': {'attributes': [text_attribute('service.name', 'llm-dashboard.omp'),
                                        text_attribute('llmd.omp.slot', slot)]},
            'scopeMetrics': [{'metrics': [
                {'name': 'omp_delivery_records', 'sum': {
                    'aggregationTemporality': 2, 'isMonotonic': True,
                    'dataPoints': [{
                        'attributes': [text_attribute('outcome', 'accepted')], 'timeUnixNano': now, 'asInt': accepted,
                    }],
                }},
            ]}],
        }]})
    samples = receiver_counts()
    assert 'omp_delivery_records_total{outcome="accepted",source="omp_local"} 1' in samples
    assert 'omp_delivery_records_total{outcome="accepted",source="omp_local_2"} 3' in samples
    print('OK: two configured senders retain distinct delivery totals')


def receiver_counts(endpoint=METRICS):
    with urlopen(f'{endpoint}/metrics', timeout=3) as response:
        return response.read().decode().splitlines()


def count(samples, slot, outcome, reason='none'):
    name = f'omp_receiver_records_total{{outcome="{outcome}",reason="{reason}",source="{slot}"}} '
    return next((float(sample.removeprefix(name)) for sample in samples if sample.startswith(name)), 0)


def verify_receiver():
    def accepted(samples, slot):
        label = f'exporter="otlphttp/loki_{slot}"'
        return next((float(sample.split()[-1]) for sample in samples
                     if sample.startswith('otelcol_exporter_sent_log_records{') and label in sample), 0)

    now = time.time_ns() - 1_000_000_000
    slot = 'omp_local_2'
    before = receiver_counts()
    accepted_before = receiver_counts(COLLECTOR_METRICS)
    send_logs(slot, [otlp_log(now, '6' * 64),
                     otlp_log(now + 1, 'not-a-record-key', retry=True),
                     otlp_log(now + 2, '7' * 64, event_kind='unregistered_kind'),
                     otlp_log(0, '8' * 64)])
    send_logs(slot, [otlp_log(now, '6' * 64, retry=True)])
    send_logs('omp_local', [otlp_log(now + 3, 'not-a-record-key')])
    samples = receiver_counts()
    for reason in ('key', 'kind', 'timestamp'):
        assert count(samples, slot, 'invalid', reason) - count(before, slot, 'invalid', reason) == 1, f'wrong receiver count for {reason}'
        assert count(samples, 'omp_local', 'invalid', reason) - count(before, 'omp_local', 'invalid', reason) == (reason == 'key')
    assert count(samples, slot, 'retransmitted') - count(before, slot, 'retransmitted') == 1, 'an invalid retry is not a valid receipt'
    accepted_after = receiver_counts(COLLECTOR_METRICS)
    assert accepted(accepted_after, slot) - accepted(accepted_before, slot) == 2, 'both successful sends count as events'
    assert accepted(accepted_after, 'omp_local') == accepted(accepted_before, 'omp_local'), 'a validation failure is not an event'
    send_logs(slot, [otlp_log(now, '6' * 64, retry=True),
                     otlp_log(now, '6' * 64, retry=True),
                     otlp_log(now + 2, '7' * 64, event_kind='unregistered_kind')])
    samples = receiver_counts()
    assert count(samples, slot, 'retransmitted') - count(before, slot, 'retransmitted') == 3, \
        'a second request must add both valid retransmissions to the first'
    assert count(samples, slot, 'invalid', 'kind') - count(before, slot, 'invalid', 'kind') == 2, \
        'reasoned rejects must accumulate across requests'
    assert accepted(receiver_counts(COLLECTOR_METRICS), slot) - accepted(accepted_before, slot) == 4, \
        'marked arrivals must not count twice as successful sends'
    assert not any(SOURCE in sample or 'unregistered_kind' in sample for sample in samples), 'receipt metrics must not expose raw values'
    query = urlencode({'query': '{agent="omp",schema_version="2"}', 'start': now, 'end': now + 4})
    with urlopen(f'{LOKI}/loki/api/v1/query_range?{query}', timeout=3) as response:
        streams = json.load(response)['data']['result']
    records = [json.loads(line) for stream in streams for _, line in stream['values']]
    assert {record['record_key'] for record in records} == {'6' * 64}, 'receiver must store only valid records'
    assert all('delivery_retry' not in record for record in records), 'delivery metadata must not enter saved events'
    print('OK: receiver counts valid retransmissions and rejection reasons by registered slot without storing delivery metadata')


def verify_independent_tokens():
    now = time.time_ns() - 1_000_000_000
    cases = [
        ('observed', (11, 5, 0, 8, 1), ('invalid', 5, 8)),
        ('invalid', (11, 5, 0, 8, 1), ('invalid', 5, 8)),
        ('observed', (11, 0, 0, 8, 1), ('invalid', 0, 8)),
        ('observed', (11, 5, 0, 0, 1), ('invalid', 5, 0)),
        ('observed', (11, -1, 0, -1, 1), ('invalid', None, None)),
        ('unknown', (0, 0, 0, 0, 0), ('unknown', None, None)),
        ('observed', (0, 0, 0, 0, 0), ('unknown', None, None)),
        ('observed', (2**53 + 1, 5, 4, 7, 2**53 + 17), ('observed', 5, 7)),
        ('observed', (2**63 - 1, 2**63 - 1, 0, 4, 2), ('invalid', 2**63 - 1, 4)),
    ]
    fields = ('input_tokens', 'cache_read_tokens', 'cache_write_tokens', 'output_tokens', 'total_tokens')
    send_logs('omp_local_3', [
        otlp_log(now + i, f'{i+1}' * 64, event_kind='token_usage', usage_state=claim, **dict(zip(fields, tokens)))
        for i, (claim, tokens, _) in enumerate(cases)
    ])
    query = urlencode({'query': '{agent="omp",event_kind="token_usage"}', 'start': now, 'end': now + len(cases)})
    with urlopen(f'{LOKI}/loki/api/v1/query_range?{query}', timeout=3) as response:
        streams = json.load(response)['data']['result']
    records = {int(ts) - now: json.loads(line) for stream in streams for ts, line, *_ in stream['values']}
    assert len(records) == len(cases), 'receiver must retain every token observation'
    for i, (_, tokens, expected) in enumerate(cases):
        row = records[i]
        assert (row['usage_state'], row.get('cache_read_tokens'), row.get('output_tokens')) == expected, \
            f'incorrect independent measurements in case {i+1}'
        if expected[0] == 'observed':
            assert row['logical_input_tokens'] == tokens[-1] - tokens[-2] and row['total_tokens'] == tokens[-1]
        else:
            assert not row.keys() & {'input_tokens', 'logical_input_tokens', 'uncached_input_tokens', 'total_tokens'}, \
                'an invalid or unknown aggregate must not acquire input or total values'
    print('OK: the receiver retains independent read/output evidence without turning unknown usage into zero')


def verify_backfill_near_future():
    now = time.time_ns()
    minute = 60 * 10**9
    oldest = now - (30 * 24 * 60 - 2) * minute
    for when, message in [(now + 9 * minute, 'newest'), (oldest, 'in-window backfill')]:
        post(f'{LOKI}/loki/api/v1/push', {'streams': [{
            'stream': {'backfill_fixture': 'true'}, 'values': [[str(when), message]],
        }]})
    query = urlencode({'query': '{backfill_fixture="true"}', 'start': oldest, 'end': oldest + 1})
    with urlopen(f'{LOKI}/loki/api/v1/query_range?{query}', timeout=3) as response:
        streams = json.load(response)['data']['result']
    assert [line for stream in streams for _, line in stream['values']] == ['in-window backfill']
    print('OK: the near-future allowance cannot shorten the 30-day backfill window')


def verify_saved_values():
    probe = ['bash', 'scripts/omp-privacy.sh', LOKI]
    when = time.time_ns() - 1_000_000_000
    event = {'agent': 'omp', 'client': 'cli', 'event_kind': 'tool_activity', 'schema_version': '2',
             'source_key': SOURCE, 'record_key': '9' * 64, 'record_digest': 'a' * 64, 'session_key': SESSION,
             'seq': 1, 'agent_role': 'main', 'attribution': 'observed', 'provider': 'example', 'model': 'new',
             'operation': 'read', 'tool_category': 'file', 'detection_source': 'tool_name', 'success': True,
             'outcome_state': 'observed', 'observed_at': when // 1_000_000}
    def save_rows(start, rows):
        post(f'{LOKI}/loki/api/v1/push', {'streams': [{
            'stream': {'agent': 'omp', 'schema_version': '2', 'event_kind': 'tool_activity', 'client': 'cli'},
            'values': [[str(start + i), json.dumps(row)] for i, row in enumerate(rows)],
        }]})

    save_rows(when, [dict(event, operation=name) for name in ('edit', 'grep', 'glob', 'delegate', 'lsp')])
    send_logs('omp_local_3', [otlp_log(when + 5, 'b' * 64, model='desk-telemetry'),
                            otlp_log(when + 6, 'c' * 64, provider='bad+name', model='bad[1m]',
                                     event_kind='token_usage', usage_state='observed', input_tokens=3,
                                     cache_read_tokens=2, cache_write_tokens=1, output_tokens=4, total_tokens=10)])
    query = urlencode({'query': '{agent="omp",event_kind="tool_activity"}', 'start': when + 5, 'end': when + 6})
    with urlopen(f'{LOKI}/loki/api/v1/query_range?{query}', timeout=3) as response:
        streams = json.load(response)['data']['result']
    models = [json.loads(line)['model'] for stream in streams for _, line, *_ in stream['values']]
    assert models == ['desk-telemetry'], 'Collector must preserve the allowed model name'
    query = urlencode({'query': '{agent="omp",event_kind="token_usage"}', 'start': when + 6, 'end': when + 7})
    with urlopen(f'{LOKI}/loki/api/v1/query_range?{query}', timeout=3) as response:
        streams = json.load(response)['data']['result']
    response, = (json.loads(line) for stream in streams for _, line, *_ in stream['values'])
    assert (response['provider'], response['model'], response['total_tokens']) == ('unknown', 'unknown', 10)
    before = subprocess.run(probe, capture_output=True, text=True, timeout=35)
    assert before.returncode == 0 and '値=0件' in before.stdout and '未監査=0区間' in before.stdout, \
        'historical operations and valid models must pass the complete audit'

    credential = 'example.sk-' + 'a' * 12
    save_rows(when + 6, [dict(event, session_key='a_filename.ext'), dict(event, operation='rename'),
                         dict(event, operation='/private/example'), dict(event, model=credential)])
    after = subprocess.run(probe, capture_output=True, text=True, timeout=35)
    assert after.returncode == 1 and '形式=0件、値=4件' in after.stdout, 'unapproved values must still fail the privacy audit'
    assert not any(value in after.stdout + after.stderr for value in ('a_filename.ext', 'rename', '/private/example', credential)), \
        'privacy diagnostics must not print rejected values'
    class MissingInterval(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            params = parse_qs(urlsplit(self.path).query)
            seconds = int(params['time'][0]) // 1_000_000_000
            age = when // 1_000_000_000 - seconds
            if 4.5 * 86400 < age < 5.5 * 86400:
                self.send_response(503)
                self.end_headers()
                return
            with urlopen(LOKI + self.path, timeout=3) as upstream:
                data = upstream.read()
            self.send_response(200)
            self.end_headers()
            self.wfile.write(data)

    with ThreadingHTTPServer(('127.0.0.1', 0), MissingInterval) as proxy:
        thread = Thread(target=proxy.serve_forever)
        thread.start()
        try:
            incomplete = subprocess.run([*probe[:2], f'http://127.0.0.1:{proxy.server_port}'],
                                        capture_output=True, text=True, timeout=35)
        finally:
            proxy.shutdown()
            thread.join()
    assert incomplete.returncode != 0 and '未監査=1区間' in incomplete.stdout and '件数不明' in incomplete.stdout
    assert '値=4件' in incomplete.stdout, 'reliable counts from the other intervals must not be discarded'
    print('OK: privacy audit covers 30 days, preserves valid observations, and fails closed on an unavailable interval')


if __name__ == '__main__':
    if '--receiver-only' in sys.argv:
        verify_receiver()
    elif '--tokens-only' in sys.argv:
        verify_independent_tokens()
    elif '--privacy-only' in sys.argv:
        verify_saved_values()
    else:
        verify_reporting_slots()
        verify_receiver()
        verify_independent_tokens()
        verify_backfill_near_future()
        verify_saved_values()
