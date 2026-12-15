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
    expected = {'omp 受理': 0, 'omp 拒否': 1, 'omp 重複': 0, 'omp 期限外': 0, 'omp 遅延': 0, 'omp 状態': 3}
    now = time.time()

    def query_value(expr, start):
        expr = expr.replace('$__range', '5m').replace('${__from}', str(int(start * 1000)))
        params = urlencode({'query': expr})
        with urlopen(f'http://127.0.0.1:13090/api/v1/query?{params}', timeout=2) as response:
            data = json.load(response)
        assert data['status'] == 'success'
        return [float(row['value'][1]) for row in data['data']['result']]

    last = panels['omp / 最終受信']['targets'][0]['expr']
    deadline = time.monotonic() + 17  # one scrape of the production Prometheus configuration
    while time.monotonic() < deadline:
        # Both of the final sends report a refusal. Wait for the scrape
        # of the last attempt, which no longer has an accepted candidate.
        if query_value(targets['omp 拒否'], now - 300) == [1] and query_value(targets['omp 受理'], now - 300) == [0]:
            break
        time.sleep(0.4)
    for name, value in expected.items():
        assert query_value(targets[name], now - 300) == [value], f'{name} must show the reported count'
        assert query_value(targets[name], now + 10) == [-1], f'{name} must not treat unobserved as zero'
    received, = query_value(last, now - 300)
    assert (now - 300) * 1000 < received <= time.time() * 1000
    assert query_value(last, now + 10) == [-1]
    print('OK: actual Health PromQL distinguishes observed zero, rejection, duplicate, expiry and no receipt')


def verify_acknowledgements():
    """Run the sender against the Collector's non-atomic HTTP acknowledgement contract."""
    now = time.time_ns() // 1_000_000 - 1_000
    future = now + 24*60*60*1000
    log_requests = []
    reports = []
    failure = None

    class Receiver(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_POST(self):
            payload = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
            status, body = 200, b'{}'
            if self.path == '/v1/logs':
                logs = payload['resourceLogs'][0]['scopeLogs'][0]['logRecords']
                timestamps = tuple(int(log['timeUnixNano']) // 1_000_000 for log in logs)
                log_requests.append(timestamps)
                if failure == 'disconnect':
                    return
                if failure == 'unavailable':
                    status = 503
                elif future in timestamps:
                    status, body = 400, b'{"code":3,"message":"synthetic-private-rejection-detail"}'
            elif self.path == '/v1/metrics':
                metrics = payload['resourceMetrics'][0]['scopeMetrics'][0]['metrics']
                delivery = next(metric for metric in metrics if metric['name'] == 'omp_delivery_records')
                reports.append({point['attributes'][0]['value']['stringValue']: int(point['asInt'])
                                for point in delivery['gauge']['dataPoints']})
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
            db.execute('INSERT INTO messages VALUES (?,?,?,?,?,?,?,?,?,?,?,?)',
                       (TOP, 'future', future, 'main', 'example', 'first', 2, 0, 0, 1, 3, None))
        thread = Thread(target=server.serve_forever, kwargs={'poll_interval': 0.01}, daemon=True)
        thread.start()
        env = dict(os.environ, OMP_STATS_DB=str(stats), OMP_TELEMETRY_STATE=str(work / 'state.db'),
                   OMP_STATS_SYNC='true', OTLP_HTTP_PORT=str(server.server_port))

        def run(**expected):
            result = subprocess.run([sys.executable, 'scripts/omp-send.py'], env=env,
                                    capture_output=True, text=True, timeout=2)
            counts = {key: int(value) for key, value in (word.split('=') for word in result.stdout.split())}
            assert result.returncode == 1 and not result.stderr, 'sender must report failed delivery without diagnostics'
            actual = {key: counts[key] for key in expected}
            assert actual == expected, f'expected {expected}, got {actual}'

        try:
            run(accepted=1, rejected=1, duplicate=0, failed=0)
            assert {key: reports[-1][key] for key in ('accepted', 'rejected')} == {'accepted': 1, 'rejected': 1}
            log_requests.clear()
            run(accepted=0, rejected=1, duplicate=0, failed=0)
            assert log_requests == [(future,)], 'only the unacknowledged record may be resent'
            reports.clear()
            env['OMP_TELEMETRY_STATE'] = str(work / 'uncertain-state.db')
            for failure in ('unavailable', 'disconnect'):
                log_requests.clear()
                run(accepted=0, rejected=0, duplicate=0, failed=1)
                assert log_requests == [(now, future)], 'unknown delivery must not trigger isolation'
                assert not reports, 'unknown delivery must not publish a completed report'
            failure = None
            run(accepted=1, rejected=1, duplicate=0, failed=0)
            with sqlite3.connect(stats) as db:
                db.execute('INSERT INTO messages VALUES (?,?,?,?,?,?,?,?,?,?,?,?)',
                           (TOP, '', now + 1, 'main', 'example', 'first', 2, 0, 0, 1, 3, None))
            log_requests.clear()
            run(accepted=0, rejected=1, invalid_identity=1, failed=0)
            assert log_requests == [(future,)], 'source validation failures are not server rejections'
            with sqlite3.connect(stats) as db:
                db.execute('DELETE FROM messages WHERE entry_id = ?', ('',))
                db.execute('UPDATE messages SET timestamp = ? WHERE timestamp = ?',
                           (now - 31*24*60*60*1_000, now))
            log_requests.clear()
            run(accepted=0, rejected=1, expired=0, failed=0)
            assert log_requests == [(future,)], 'a changed record must not expire after it was accepted'
        finally:
            server.shutdown()
            thread.join()
    print('OK: mixed delivery is distinguished from unavailable or disconnected delivery')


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
                           OTLP_HTTP_PORT='14318')
        failed = subprocess.run(['make', '--silent', 'omp-send'],
                                env=dict(environment, OMP_STATS_SYNC='false'),
                                capture_output=True, text=True)
        assert failed.returncode != 0 and 'sync_failed=1' in failed.stdout, 'sync failure must stop the sender'
        assert not events(query(now)), 'failed sync must not write observations'
        for accepted, expired, dropped in ((6, 1, 1), (0, 0, 0)):
            sent = subprocess.run(['make', '--silent', 'omp-send'],
                                  env=dict(environment, OMP_STATS_SYNC='true'),
                                  capture_output=True, text=True)
            expected = (f'accepted={accepted}', f'expired={expired}', f'dropped_fields={dropped}', 'duplicate=0')
            assert sent.returncode == 0 and all(value in sent.stdout for value in expected), 'idle scans are not deliveries'
        old = events(query(eight_days_ago - 1, eight_days_ago + 1))
        assert len(old) == 1 and old[0]['logical_input_tokens'] == 2, 'late record must be stored at its occurrence'
        assert not events(query(now - 32*day, now - 30*day)), 'expired observations must not be stored'
        with urlopen('http://127.0.0.1:18890/metrics', timeout=2) as response:
            metrics = response.read().decode()
        for outcome, value in {'accepted': 0, 'duplicate': 0, 'rejected': 0, 'expired': 0, 'late': 0}.items():
            assert f'omp_delivery_records{{outcome="{outcome}",source="omp_local"}} {value}' in metrics, f'incorrect {outcome} receipt metric'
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
                       (TOP, 'invalid totals', now + 1_000, 'main', 'example', 'first', 11, 0, 0, 3, 1, None))
            db.execute('INSERT INTO tool_calls VALUES (?,?,?,?,?,?,?,?)',
                       (TOP, 'edit alias', now + 1_001, 'main', 'edit', 'example', 'first', 0))
        observed = subprocess.run(['make', '--silent', 'omp-send'],
                                  env=dict(environment, OMP_STATS_SYNC='true'), capture_output=True, text=True)
        assert observed.returncode == 0
        independent = events(query(now + 1_000, now + 1_002))
        changed_tool, = (event for event in independent if event['event_kind'] == 'tool_activity')
        changed_tokens, = (event for event in independent if event['event_kind'] == 'token_usage')
        assert (changed_tool['operation'], changed_tool['tool_category']) == ('write', 'edit')
        assert changed_tokens['usage_state'] == 'invalid' and changed_tokens['output_tokens'] == 3
        assert 'logical_input_tokens' not in changed_tokens, 'inconsistent totals must not certify logical input'

        late, future = now - 12*day, now + day
        with sqlite3.connect(work / 'stats.db') as db:
            db.executemany('INSERT INTO messages VALUES (?,?,?,?,?,?,?,?,?,?,?,?)', [
                (TOP, 'discovered late', late, 'main', 'example', 'first', 2, 0, 0, 1, 3, None),
                (TOP, 'outside future grace', future, 'main', 'example', 'first', 2, 0, 0, 1, 3, None),
            ])
        for accepted in (1, 0):
            delivery = subprocess.run(['make', '--silent', 'omp-send'], env=dict(environment, OMP_STATS_SYNC='true'),
                                      capture_output=True, text=True)
            assert delivery.returncode != 0 and 'rejected=1' in delivery.stdout, 'only one record was refused'
            with urlopen('http://127.0.0.1:18890/metrics', timeout=2) as response:
                metrics = response.read().decode()
            for outcome, value in {'accepted': accepted, 'rejected': 1, 'duplicate': 0, 'late': accepted}.items():
                assert f'omp_delivery_records{{outcome="{outcome}",source="omp_local"}} {value}' in metrics, f'incorrect {outcome} receipt metric'
            persisted = {(e['record_key'], e['record_digest']) for e in events(query(late - 1, late + 1))}
            assert len(persisted) == 1, 'the valid record must be stored as one logical observation'
            assert not events(query(future - 1, future + 1)), 'the refused record must not be stored'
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
