"""Exercise the real sender, Collector and Loki using only synthetic statistics."""
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from threading import Thread
from urllib.parse import urlencode
from urllib.request import urlopen

PARENT = '11111111-1111-4111-8111-111111111111'
ABSENT = '22222222-2222-4222-8222-222222222222'
NAME = f'2026-01-01T00-00-00-000Z_{PARENT}'
TOP = f'/fixture/not-for-export/{NAME}.jsonl'
CHILD = f'/fixture/not-for-export/{NAME}/agent.jsonl'
ADVISOR = f'/fixture/not-for-export/{NAME}/advisors/advice.jsonl'
ORPHAN = f'/fixture/not-for-export/{ABSENT}/agent.jsonl'


def fixture(path, timestamp):
    with sqlite3.connect(path) as db:
        db.executescript('''
            CREATE TABLE messages(session_file TEXT NOT NULL, entry_id TEXT NOT NULL,
              timestamp INTEGER NOT NULL, agent_type TEXT NOT NULL, provider TEXT NOT NULL,
              model TEXT NOT NULL, input_tokens INTEGER NOT NULL, cache_read_tokens INTEGER NOT NULL,
              cache_write_tokens INTEGER NOT NULL, output_tokens INTEGER NOT NULL,
              total_tokens INTEGER NOT NULL, error_message TEXT, UNIQUE(session_file, entry_id));
            CREATE TABLE tool_calls(session_file TEXT NOT NULL, tool_call_id TEXT NOT NULL,
              timestamp INTEGER NOT NULL, agent_type TEXT NOT NULL, tool_name TEXT NOT NULL,
              provider TEXT NOT NULL, model TEXT NOT NULL, is_error INTEGER,
              UNIQUE(session_file, tool_call_id));
        ''')
        db.executemany('INSERT INTO messages VALUES (?,?,?,?,?,?,?,?,?,?,?,?)', [
            (TOP, 'response', timestamp, 'main', 'example', 'first', 10, 5, 2, 3, 20, None),
            (CHILD, 'response', timestamp + 1, 'subagent', '/private/path', 'sk-synthetic-secret',
             4, 5, 0, 1, 10, 'fixture-error-not-for-export'),
            (ADVISOR, 'response', timestamp + 2, 'advisor', 'example', 'next', 1, 0, 0, 1, 2, None),
            (ORPHAN, 'response', timestamp + 3, 'subagent', 'example', 'next', 0, 0, 0, 0, 0, None),
        ])
        db.execute('INSERT INTO tool_calls VALUES (?,?,?,?,?,?,?,?)',
                   (TOP, 'tool', timestamp + 4, 'main', 'read', 'example', 'first', 1))


def query(start, end=None):
    params = urlencode({'query': '{agent="omp"}', 'start': start * 1_000_000,
                        'end': time.time_ns() if end is None else end * 1_000_000,
                        'limit': 30})
    with urlopen(f'http://127.0.0.1:13100/loki/api/v1/query_range?{params}', timeout=2) as response:
        return json.load(response)['data']['result']


def events(streams):
    return [json.loads(line) for stream in streams for _, line, *_ in stream['values']]


def verify_health():
    dashboard = json.loads(Path('grafana/provisioning/dashboards/agent-comparison/telemetry-health.json').read_text())
    panels = {p['title']: p for p in dashboard['panels']}
    targets = {t['legendFormat']: t['expr'] for t in panels['Accepted / refused records']['targets']}
    expected = {'受理確認': 1, '拒否確認': 0, '再送試行': 1, '保存先の重複': -2,
                '期限外': 0, '遅延': 0, '状態': 1}
    now = time.time()

    def query_value(expr, start):
        expr = expr.replace('$__range', '5m').replace('${__from}', str(int(start * 1000)))
        params = urlencode({'query': expr})
        with urlopen(f'http://127.0.0.1:13090/api/v1/query?{params}', timeout=2) as response:
            data = json.load(response)
        assert data['status'] == 'success'
        return [float(row['value'][1]) for row in data['data']['result']
                if row['metric'].get('source', 'omp_local') == 'omp_local']

    last = panels['omp / 最終受信']['targets'][0]['expr']
    deadline = time.monotonic() + 17  # one scrape of the production Prometheus configuration
    while time.monotonic() < deadline:
        # The last send acknowledges an attribute revision, which is a resend
        # but not a second late delivery. Wait for its report to be scraped.
        if (query_value(targets['{{source}} 再送試行'], now - 300) == [1]
                and query_value(targets['{{source}} 遅延'], now - 300) == [0]):
            break
        time.sleep(0.4)
    for name, value in expected.items():
        expr = targets[f'{{{{source}}}} {name}']
        assert query_value(expr, now - 300) == [value], f'{name} must show the observed outcome'
        assert query_value(expr, now + 10) == [-1], f'{name} must not treat unobserved as zero'
    received, = query_value(last, now - 300)
    assert (now - 300) * 1000 < received <= time.time() * 1000
    assert query_value(last, now + 10) == [-1]
    print('OK: actual Health PromQL distinguishes observed counts, unmeasured storage duplication and no receipt')


def verify_acknowledgements():
    """Run the sender against the Collector's non-atomic HTTP acknowledgement contract."""
    now = time.time_ns() // 1_000_000 - 1_000
    day = 24*60*60*1000
    refused, future = now + 1, now + day
    log_requests = []
    sender_records = []
    reports = []
    resources = []
    failure = None
    report_failure = None

    class Receiver(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_POST(self):
            payload = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
            status, body = 200, b'{}'
            resource, = payload.values()
            resources.append((self.path, {
                attr['key']: attr['value']['stringValue'] for attr in resource[0]['resource']['attributes']
            }))
            if self.path == '/v1/logs':
                logs = resource[0]['scopeLogs'][0]['logRecords']
                timestamps = tuple(int(log['timeUnixNano']) // 1_000_000 for log in logs)
                log_requests.append(timestamps)
                sender_records.extend(logs)
                if failure == 'disconnect':
                    return
                if failure == 'unavailable':
                    status = 503
                elif failure == 'malformed':
                    body = b'{"partialSuccess":{"rejectedLogRecords":"99"}}'
                elif refused in timestamps:
                    if failure == 'partial':
                        body = b'{"partialSuccess":{"rejectedLogRecords":"1"}}'
                    elif failure == 'interrupt_split' and len(timestamps) == 1:
                        status = 503
                    else:
                        status, body = 400, b'{"code":3,"message":"synthetic-private-rejection-detail"}'
            elif self.path == '/v1/metrics':
                metrics = resource[0]['scopeMetrics'][0]['metrics']
                delivery = next(metric for metric in metrics if metric['name'] == 'omp_delivery_records')
                reports.append({point['attributes'][0]['value']['stringValue']: int(point['asInt'])
                                for point in delivery['gauge']['dataPoints']})
                if report_failure == 'unavailable':
                    status = 503
                elif report_failure == 'partial':
                    body = b'{"partialSuccess":{"rejectedDataPoints":"1"}}'
            else:
                status = 404
            self.send_response(status)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    with tempfile.TemporaryDirectory() as tmp, HTTPServer(('127.0.0.1', 0), Receiver) as server:
        work = Path(tmp)
        stats = work / 'stats.db'
        fixture(stats, now)
        with sqlite3.connect(stats) as db:
            db.execute('DELETE FROM messages WHERE session_file != ?', (TOP,))
            db.execute('DELETE FROM tool_calls')
            db.executemany('INSERT INTO messages VALUES (?,?,?,?,?,?,?,?,?,?,?,?)', [
                (TOP, 'refused', refused, 'main', 'example', 'first', 2, 0, 0, 1, 3, None),
                (TOP, 'future', future, 'main', 'example', 'first', 2, 0, 0, 1, 3, None),
            ])
        thread = Thread(target=server.serve_forever, kwargs={'poll_interval': 0.01}, daemon=True)
        thread.start()
        env = dict(os.environ, OMP_STATS_DB=str(stats), OMP_TELEMETRY_STATE=str(work / 'state.db'),
                   OMP_STATS_SYNC='true', OTLP_HTTP_PORT=str(server.server_port))

        env.pop('OMP_TELEMETRY_SLOT', None)

        def run(exit_code=1, **expected):
            log_requests.clear()
            sender_records.clear()
            reports.clear()
            resources.clear()
            result = subprocess.run([sys.executable, 'scripts/omp-send.py'], env=env,
                                    capture_output=True, text=True, timeout=2)
            counts = {key: int(value) for key, value in (word.split('=') for word in result.stdout.split())}
            actual = {key: counts.get(key) for key in expected}
            assert actual == expected, f'expected {expected}, got {actual}'
            assert result.returncode == exit_code and not result.stderr, 'sender must report outcomes without diagnostics'

        try:
            run(accepted=1, rejected=1, retransmitted=2, invalid_timestamp=0, expired=0, failed=0)
            assert log_requests == [(now, refused), (now,), (refused,)]
            assert all(attrs == {'service.name': 'llm-dashboard.omp', 'llmd.omp.slot': 'omp_local'}
                       for _, attrs in resources), 'both signals must use the default slot'
            assert reports[-1]['accepted'] == reports[-1]['rejected'] == 1
            assert reports[-1]['retransmitted'] == 2 and 'duplicate' not in reports[-1]

            env['OMP_TELEMETRY_SLOT'] = 'omp_local_8'
            run(accepted=0, rejected=1, retransmitted=1, failed=0)
            assert log_requests == [(refused,)], 'only the unacknowledged record may be resent'
            assert {path for path, _ in resources} == {'/v1/logs', '/v1/metrics'}
            assert all(attrs['llmd.omp.slot'] == 'omp_local_8' for _, attrs in resources)

            for invalid_slot in ('', 'omp_local_1', 'omp_local_9', 'omp_local_2\n'):
                env['OMP_TELEMETRY_SLOT'] = invalid_slot
                run(accepted=0, rejected=0, failed=1)
                assert not resources, 'an invalid slot must not send either signal'
            env['OMP_TELEMETRY_SLOT'] = 'omp_local_8'
            env['OMP_TELEMETRY_STATE'] = str(work / 'interrupted-state.db')
            failure = 'interrupt_split'
            run(accepted=1, rejected=0, retransmitted=2, failed=1)
            assert log_requests == [(now, refused), (now,), (refused,)] and not reports
            failure = None
            run(accepted=0, rejected=1, retransmitted=1, failed=0)
            assert log_requests == [(refused,)], 'an acknowledged subset must stay acknowledged after interruption'
            assert {k: reports[-1][k] for k in ('accepted', 'rejected', 'retransmitted')} == {
                'accepted': 1, 'rejected': 1, 'retransmitted': 3,
            }, 'completed outcomes must survive interruption of the rest of a split'

            env['OMP_TELEMETRY_STATE'] = str(work / 'uncertain-state.db')
            for attempt, failure in enumerate(('unavailable', 'disconnect', 'malformed')):
                run(accepted=0, rejected=0, retransmitted=2 if attempt else 0, failed=1)
                assert log_requests == [(now, refused)], 'unknown delivery must not trigger isolation'
                assert not reports, 'unknown delivery must not publish a completed report'
            failure = 'partial'
            run(accepted=1, rejected=1, retransmitted=4, failed=0)
            assert log_requests == [(now, refused), (now,), (refused,)]
            assert reports[-1]['retransmitted'] == 8, 'persisted retry evidence must survive unavailable delivery'

            expired = now - 31*day
            with sqlite3.connect(stats) as db:
                db.execute('DELETE FROM messages WHERE entry_id = ?', ('refused',))
                db.execute('UPDATE messages SET timestamp = ? WHERE entry_id = ?', (expired, 'response'))
                db.execute('UPDATE messages SET timestamp = ? WHERE entry_id = ?', (now + 2, 'future'))
                db.executemany('INSERT INTO messages VALUES (?,?,?,?,?,?,?,?,?,?,?,?)', [
                    (TOP, 'expired', expired, 'main', 'example', 'first', 2, 0, 0, 1, 3, None),
                    (TOP, '', now + 1, 'main', 'example', 'first', 2, 0, 0, 1, 3, None),
                    (TOP, 'invalid timestamp', 0, 'main', 'example', 'first', 2, 0, 0, 1, 3, None),
                ])
            report_failure = 'unavailable'
            run(accepted=1, rejected=0, retransmitted=0, expired=1, invalid_identity=1, invalid_timestamp=1, failed=1)
            assert log_requests == [(now + 2,)], 'a deferred key must stay eligible; a changed acknowledged key cannot expire'
            with sqlite3.connect(stats) as db:
                db.execute('DELETE FROM messages WHERE entry_id IN (?, ?, ?)', ('', 'expired', 'invalid timestamp'))
            report_failure = 'partial'
            run(accepted=0, expired=0, failed=1)
            assert not log_requests and reports[-1]['expired'] == 1 and reports[-1]['accepted'] == 1

            report_failure = None
            run(0, accepted=0, rejected=0, expired=0, failed=0)
            assert {k: reports[-1][k] for k in ('accepted', 'expired', 'invalid_identity', 'invalid_timestamp')} == {
                'accepted': 1, 'expired': 1, 'invalid_identity': 1, 'invalid_timestamp': 1,
            }, 'only an acknowledged report clears the saved counts'
            run(0, accepted=0, rejected=0, expired=0, failed=0)
            assert not any(reports[-1].values()), 'acknowledged counts must not be reported again'
            with sqlite3.connect(stats) as db:
                db.executemany('INSERT INTO messages VALUES (?,?,?,?,?,?,?,?,?,?,?,?)', [
                    (TOP, 'invalid output', now + 3, 'main', 'example', 'first', 2, 5, 0, -1, 7, None),
                    (TOP, 'invalid cache read', now + 4, 'main', 'example', 'first', 2, -1, 0, 3, 5, None),
                    (TOP, 'invalid independent values', now + 5, 'main', 'example', 'first', 2, -1, 0, -1, 2, None),
                ])
                db.executemany('INSERT INTO tool_calls VALUES (?,?,?,?,?,?,?,?)', [
                    (TOP, 'skill use', now + 6, 'main', 'skill', 'example', 'first', 0),
                    (TOP, 'mcp use', now + 7, 'main', 'mcp', 'example', 'first', 0),
                    (TOP, 'mcp tool use', now + 8, 'main', 'mcp__private_fixture_operation', 'example', 'first', 0),
                ])
            run(0, accepted=6, late=6, retransmitted=0, failed=0)
            attrs = [{a['key']: next(iter(a['value'].values())) for a in log['attributes']} for log in sender_records]
            token_fields = {'input_tokens', 'cache_read_tokens', 'cache_write_tokens', 'output_tokens',
                            'total_tokens', 'logical_input_tokens', 'uncached_input_tokens', 'usage_state'}
            assert [{k: row[k] for k in token_fields & row.keys()} for row in attrs[:3]] == [
                {'usage_state': 'invalid', 'cache_read_tokens': '5'},
                {'usage_state': 'invalid', 'output_tokens': '3'},
                {'usage_state': 'invalid'},
            ], 'invalid token sets retain only independently valid measurements'
            assert [(r['tool_category'], r['operation'], r['detection_source']) for r in attrs[3:]] == [
                ('skill', 'execute', 'tool_name'), ('mcp', 'execute', 'tool_name'), ('mcp', 'execute', 'tool_name'),
            ], 'skill and MCP must be classified without sending the original operation'
            assert 'private_fixture_operation' not in json.dumps(sender_records)
            with sqlite3.connect(stats) as db:
                db.execute('UPDATE messages SET output_tokens=4 WHERE entry_id = ?', ('invalid cache read',))
            run(0, accepted=1, late=0, retransmitted=1, failed=0)
            assert log_requests == [(now + 4,)], 'an attribute change to an acknowledged key is not newly late'
        finally:
            server.shutdown()
            thread.join()
    print('OK: bounded slots, delivery recovery, deferred timestamps and safe observation fields')


def main():
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        now = time.time_ns() // 1_000_000 - 1_000
        fixture(work / 'stats.db', now)
        day = 24*60*60*1000
        eight_days_ago = now - 8*day
        with sqlite3.connect(work / 'stats.db') as db:
            db.executemany('INSERT INTO messages VALUES (?,?,?,?,?,?,?,?,?,?,?,?)', [
                (TOP, 'eight days old', eight_days_ago, 'main', 'example', 'first', 2, 0, 0, 1, 3, None),
                (TOP, 'expired', now - 31*day, 'main', 'example', 'first', 2, 0, 0, 1, 3, None),
            ])
        environment = dict(os.environ, OMP_STATS_DB=str(work / 'stats.db'),
                           OMP_TELEMETRY_STATE=str(work / 'state.db'),
                           OMP_TELEMETRY_SLOT='omp_local', OTLP_HTTP_PORT='14318')
        failed = subprocess.run(['make', '--silent', 'omp-send'],
                                env=dict(environment, OMP_STATS_SYNC='false'),
                                capture_output=True, text=True)
        assert failed.returncode != 0 and 'sync_failed=1' in failed.stdout, 'sync failure must stop the sender'
        assert not events(query(now)), 'failed sync must not write observations'
        for accepted, expired, dropped in ((6, 1, 1), (0, 0, 0)):
            sent = subprocess.run(['make', '--silent', 'omp-send'],
                                  env=dict(environment, OMP_STATS_SYNC='true'),
                                  capture_output=True, text=True)
            expected = (f'accepted={accepted}', f'expired={expired}', f'dropped_fields={dropped}', 'retransmitted=0')
            assert sent.returncode == 0 and all(value in sent.stdout for value in expected), 'idle scans are not deliveries'
        old = events(query(eight_days_ago - 1, eight_days_ago + 1))
        assert len(old) == 1 and old[0]['logical_input_tokens'] == 2, 'late record must be stored at its occurrence'
        assert not events(query(now - 32*day, now - 30*day)), 'expired observations must not be stored'
        with urlopen('http://127.0.0.1:18890/metrics', timeout=2) as response:
            metrics = response.read().decode()
        for outcome in ('accepted', 'retransmitted', 'rejected', 'expired', 'late'):
            assert f'omp_delivery_records{{outcome="{outcome}",source="omp_local"}} 0' in metrics, f'incorrect {outcome} receipt metric'
        assert 'omp_delivery_records{outcome="duplicate",source="omp_local"}' not in metrics
        assert 'omp_delivery_last_received_seconds{source="omp_local"}' in metrics, 'no last report receipt time'
        streams = query(now)
        for _ in range(8):
            if len(events(streams)) >= 5:
                break
            time.sleep(0.25)
            streams = query(now)
        assert all(set(s['stream']) <= {'agent','client','event_kind','schema_version','tool_category','success'} for s in streams), 'unexpected stream labels'
        allowed = {'agent','client','event_kind','schema_version','source_key','record_key','record_digest','session_key',
                   'seq','agent_role','attribution','provider','model','usage_state','input_tokens',
                   'cache_read_tokens','cache_write_tokens','output_tokens','total_tokens',
                   'logical_input_tokens','uncached_input_tokens','tool_category','operation',
                   'detection_source','success','outcome_state','observed_at'}
        records = {}
        for event in events(streams):
            assert event.keys() <= allowed, 'stored record has fields outside the schema'
            assert not any(marker in json.dumps(event) for marker in ('not-for-export','/private/path','sk-synthetic-secret')), 'private value escaped'
            event.pop('observed_at', None)
            records.setdefault(event['record_key'], event)
            assert records[event['record_key']] == event, 'retry changed event identity or values'
        assert len(records) == 5, 'retry must not add logical events'
        parent = [e for e in records.values() if e.get('session_key') == PARENT]
        assert sorted(e['seq'] for e in [*parent, *old]) == [2, 3, 4, 5, 6], 'sequence must also account for expired observations'
        roles = {e['agent_role']: e for e in parent if e['event_kind'] == 'token_usage'}
        assert {role: e['logical_input_tokens'] for role, e in roles.items()} == {'main':17,'subagent':9,'advisor':1}
        assert (roles['subagent']['provider'], roles['subagent']['model']) == ('unknown','unknown')
        orphan, = (e for e in records.values() if 'session_key' not in e)
        assert orphan['attribution'] == 'unknown' and orphan['usage_state'] == 'unknown'
        tool, = (e for e in parent if e['event_kind'] == 'tool_activity')
        assert (tool['operation'], tool['detection_source'], tool['success']) == ('read','tool_name',False)
        with sqlite3.connect(work / 'stats.db') as db:
            db.execute('UPDATE messages SET input_tokens=11, total_tokens=21 WHERE session_file=?', (TOP,))
        changed = subprocess.run(['make', '--silent', 'omp-send'], env=dict(environment, OMP_STATS_SYNC='true'),
                                 capture_output=True, text=True)
        assert changed.returncode == 0, 'sender did not deliver conflicting observation'
        record_key = roles['main']['record_key']
        conflicting = [e for e in events(query(now)) if e['record_key'] == record_key]
        assert len({e['record_digest'] for e in conflicting}) == 2, 'stored copies must expose one key with two distinct values'

        with sqlite3.connect(work / 'stats.db') as db:
            db.execute('INSERT INTO messages VALUES (?,?,?,?,?,?,?,?,?,?,?,?)',
                       (TOP, 'invalid totals', now + 500, 'main', 'example', 'first', 11, 7, 0, 3, 1, None))
            db.executemany('INSERT INTO tool_calls VALUES (?,?,?,?,?,?,?,?)', [
                (TOP, 'edit alias', now + 501, 'main', 'edit', 'example', 'first', 0),
                (TOP, 'skill use', now + 502, 'main', 'skill', 'example', 'first', 0),
                (TOP, 'mcp use', now + 503, 'main', 'mcp__private_fixture_operation', 'example', 'first', 0),
            ])
        observed = subprocess.run(['make', '--silent', 'omp-send'],
                                  env=dict(environment, OMP_STATS_SYNC='true'), capture_output=True, text=True)
        assert observed.returncode == 0
        independent = events(query(now + 500, now + 504))
        tools = {(e['tool_category'], e['operation'], e['detection_source'])
                 for e in independent if e['event_kind'] == 'tool_activity'}
        changed_tokens, = (event for event in independent if event['event_kind'] == 'token_usage')
        assert tools == {('edit', 'write', 'tool_name'), ('skill', 'execute', 'tool_name'), ('mcp', 'execute', 'tool_name')}
        assert 'private_fixture_operation' not in json.dumps(independent)
        assert (changed_tokens['usage_state'], changed_tokens['cache_read_tokens'], changed_tokens['output_tokens']) == ('invalid', 7, 3)
        assert not changed_tokens.keys() & {'logical_input_tokens', 'uncached_input_tokens', 'input_tokens', 'total_tokens'}

        late, future = now - 12*day, now + day
        with sqlite3.connect(work / 'stats.db') as db:
            db.executemany('INSERT INTO messages VALUES (?,?,?,?,?,?,?,?,?,?,?,?)', [
                (TOP, 'discovered late', late, 'main', 'example', 'first', 2, 0, 0, 1, 3, None),
                (TOP, 'outside future grace', future, 'main', 'example', 'first', 2, 0, 0, 1, 3, None),
            ])
        for revision in (False, True):
            if revision:
                with sqlite3.connect(work / 'stats.db') as db:
                    db.execute('UPDATE messages SET output_tokens=2, total_tokens=4 WHERE timestamp = ?', (late,))
            delivery = subprocess.run(['make', '--silent', 'omp-send'], env=dict(environment, OMP_STATS_SYNC='true'),
                                      capture_output=True, text=True)
            assert delivery.returncode == 0, 'a future record must not be offered to the Collector'
            with urlopen('http://127.0.0.1:18890/metrics', timeout=2) as response:
                metrics = response.read().decode()
            for outcome, value in {'accepted': 1, 'rejected': 0, 'expired': 0, 'retransmitted': int(revision),
                                   'late': int(not revision)}.items():
                assert f'omp_delivery_records{{outcome="{outcome}",source="omp_local"}} {value}' in metrics, f'incorrect {outcome} receipt metric'
            if revision:
                assert 'omp_receiver_records_total{outcome="retransmitted",reason="none",source="omp_local"}' in metrics
            persisted = events(query(late - 1, late + 1))
            assert len({e['record_key'] for e in persisted}) == 1
            assert len({e['record_digest'] for e in persisted}) == 1 + revision
            assert not events(query(future - 1, future + 1)), 'the future record must not advance the stored timeline'
        print('OK: omp synchronization, unique observations, conflicts, privacy, backfill and delivery metrics')


if __name__ == '__main__':
    if '--acknowledgements-only' in sys.argv:
        verify_acknowledgements()
    else:
        if '--health-only' not in sys.argv:
            verify_acknowledgements()
            main()
        if '--health' in sys.argv or '--health-only' in sys.argv:
            verify_health()
