#!/usr/bin/env python3
"""Exercise the existing OTLP and Loki endpoints without dumping record values."""
import json
import subprocess
import time
from urllib.parse import urlencode
from urllib.request import Request, urlopen


SOURCE = '4c543884-6c85-4463-a98e-b5c57e44d95d'
SESSION = '7b1870b0-5dec-4298-a3e7-f6bb2259aa4a'
LOKI = 'http://127.0.0.1:13100'


def post(url, message):
    request = Request(url, json.dumps(message).encode(), {'Content-Type': 'application/json'})
    with urlopen(request, timeout=4) as response:
        assert response.status in (200, 204)


def text_attribute(key, value):
    return {'key': key, 'value': {'stringValue': value}}


def otlp_log(when, key, *, retry=False, **overrides):
    attrs = {'source_key': SOURCE, 'record_key': key, 'session_key': SESSION,
             'event_kind': 'tool_activity', 'agent_role': 'main', **overrides}
    attributes = [text_attribute(field, value) for field, value in attrs.items()]
    attributes.append({'key': 'seq', 'value': {'intValue': '1'}})
    if retry:
        attributes.append({'key': 'delivery_retry', 'value': {'boolValue': True}})
    return {'timeUnixNano': str(when), 'attributes': attributes}


def send_logs(slot, records):
    post('http://127.0.0.1:14318/v1/logs', {'resourceLogs': [{
        'resource': {'attributes': [text_attribute('service.name', 'llm-dashboard.omp'),
                                    text_attribute('llmd.omp.slot', slot)]},
        'scopeLogs': [{'logRecords': records}],
    }]})


def verify_reporting_slots():
    now = str(time.time_ns())
    for slot, accepted in (('omp_local', '1'), ('omp_local_2', '3')):
        post('http://127.0.0.1:14318/v1/metrics', {'resourceMetrics': [{
            'resource': {'attributes': [text_attribute('service.name', 'llm-dashboard.omp'),
                                        text_attribute('llmd.omp.slot', slot)]},
            'scopeMetrics': [{'metrics': [
                {'name': 'omp_delivery_records', 'gauge': {'dataPoints': [{
                    'attributes': [text_attribute('outcome', 'accepted')], 'timeUnixNano': now, 'asInt': accepted,
                }]}},
            ]}],
        }]})
    samples = receiver_counts()
    assert 'omp_delivery_records{outcome="accepted",source="omp_local"} 1' in samples
    assert 'omp_delivery_records{outcome="accepted",source="omp_local_2"} 3' in samples
    print('OK: two configured senders retain distinct receipt gauge values')


def receiver_counts():
    with urlopen('http://127.0.0.1:18890/metrics', timeout=3) as response:
        return response.read().decode().splitlines()


def count(samples, slot, outcome, reason='none'):
    name = f'omp_receiver_records_total{{outcome="{outcome}",reason="{reason}",source="{slot}"}} '
    return next((float(sample.removeprefix(name)) for sample in samples if sample.startswith(name)), 0)


def verify_receiver():
    now = time.time_ns() - 1_000_000_000
    slot = 'omp_local_2'
    before = receiver_counts()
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
    assert not any(SOURCE in sample or 'unregistered_kind' in sample for sample in samples), 'receipt metrics must not expose raw values'
    query = urlencode({'query': '{agent="omp",schema_version="2"}', 'start': now, 'end': now + 4})
    with urlopen(f'{LOKI}/loki/api/v1/query_range?{query}', timeout=3) as response:
        streams = json.load(response)['data']['result']
    records = [json.loads(line) for stream in streams for _, line in stream['values']]
    assert {record['record_key'] for record in records} == {'6' * 64}, 'receiver must store only valid records'
    assert all('delivery_retry' not in record for record in records), 'delivery metadata must not enter saved events'
    print('OK: receiver counts valid retransmissions and rejection reasons by registered slot without storing delivery metadata')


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
    before = subprocess.run(probe, capture_output=True, text=True, timeout=10)
    assert before.returncode == 0 and '値=0件' in before.stdout, 'historical operation categories are not private data'

    save_rows(when + 5, [dict(event, session_key='a_filename.ext'),
                         dict(event, operation='rename'), dict(event, operation='/private/example')])
    after = subprocess.run(probe, capture_output=True, text=True, timeout=10)
    assert after.returncode == 1 and '形式=0件、値=3件' in after.stdout, 'unapproved values must still fail the privacy audit'
    assert not any(value in after.stdout + after.stderr for value in ('a_filename.ext', 'rename', '/private/example')), \
        'privacy diagnostics must not print rejected values'
    print('OK: stored values are audited for each allowed key without printing rejected data')


if __name__ == '__main__':
    verify_reporting_slots()
    verify_receiver()
    verify_backfill_near_future()
    verify_saved_values()
