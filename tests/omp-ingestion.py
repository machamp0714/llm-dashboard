"""Exercise the real sender, Collector and Loki using only synthetic statistics."""
import json
import os
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from threading import Thread
from urllib.error import HTTPError
from urllib.parse import urlencode, urlsplit
from urllib.request import Request, urlopen

LOKI = os.environ.get('OMP_TEST_LOKI', 'http://127.0.0.1:13100')
OTLP = os.environ.get('OMP_TEST_OTLP', 'http://127.0.0.1:14318')
METRICS = os.environ.get('OMP_TEST_METRICS', 'http://127.0.0.1:18890')
LEGACY_METRICS = os.environ.get('OMP_TEST_LEGACY_METRICS', 'http://127.0.0.1:18889')
PROMETHEUS = os.environ.get('OMP_TEST_PROMETHEUS', 'http://127.0.0.1:13090')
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
            (CHILD, 'response', timestamp + 1, 'subagent', 'invalid+provider', 'invalid[1m]',
             4, 5, 0, 1, 10, 'fixture-error-not-for-export'),
            (ADVISOR, 'response', timestamp + 2, 'advisor', 'example.sk', 'x' * 128, 1, 0, 0, 1, 2, None),
            (ORPHAN, 'response', timestamp + 3, 'subagent', 'example', 'next', 0, 0, 0, 0, 0, None),
        ])
        db.execute('INSERT INTO tool_calls VALUES (?,?,?,?,?,?,?,?)',
                   (TOP, 'tool', timestamp + 4, 'main', 'read', 'example', 'first', 1))


def query(start, end=None):
    params = urlencode({'query': '{agent="omp"}', 'start': start * 1_000_000,
                        'end': time.time_ns() if end is None else end * 1_000_000,
                        'limit': 30})
    with urlopen(f'{LOKI}/loki/api/v1/query_range?{params}', timeout=2) as response:
        return json.load(response)['data']['result']


def events(streams):
    return [json.loads(line) for stream in streams for _, line, *_ in stream['values']]


def health_dashboard():
    return json.loads(Path(os.environ.get(
        'TELEMETRY_HEALTH_DASHBOARD_PATH',
        'grafana/provisioning/dashboards/agent-comparison/telemetry-health.json',
    )).read_text())


def reception_rows(start_ms, end_ms):
    panel, = (p for p in health_dashboard()['panels'] if p['title'] == '観測元ごとの受信状態')
    expr = panel['targets'][0]['expr']
    suffix = '/loki/api/v1/query_range?' + urlencode({
        'query': expr, 'start': start_ms * 1_000_000, 'end': end_ms * 1_000_000,
    })
    if endpoint := os.environ.get('OMP_TEST_SESSION_QUERY'):
        with urlopen(endpoint + suffix, timeout=10) as response:
            data = json.load(response)
    else:
        command = ('import sys,urllib.request; '
                   'print(urllib.request.urlopen("http://127.0.0.1:8080"+sys.argv[1],timeout=10).read().decode())')
        result = subprocess.run(['docker', 'compose', '-p', 'cc-telemetry-test', '-f', 'tests/compose.yml',
                                 'exec', '-T', 'session-query-test', 'python3', '-c', command, suffix],
                                capture_output=True, check=True, text=True, timeout=12)
        data = json.loads(result.stdout)
    return {row['source']: row for row in events(data['data']['result'])}


def print_health_gap_fixture(start_seconds):
    """OpenMetrics input for promtool; skips two scrapes without waiting on wall time."""
    times = (0, 15, 60, 75, 90)
    job = 'job="otel-collector-internal"'
    for window, source, epochs in ((0, 'omp_local', ('initial', 'initial')),
                                   (120, 'omp_local_2', ('restarted', 'restarted-again'))):
        for i, (offset, count) in enumerate(zip(times, (10, 10, 14, 14, 14))):
            when = start_seconds + window + offset
            instance = epochs[i >= 2]
            print(f'up{{{job}}} 1 {when}')
            print(f'target_info{{{job},service_instance_id="{instance}"}} 1 {when}')
            print(f'omp_loki_sent_log_records_total{{{job},source="{source}"}} {count} {when}')
    for offset in times[:2]:
        when = start_seconds + offset
        print(f'omp_loki_sent_log_records_total{{{job},source="omp_local_3"}} 8 {when}')
        print(f'up{{job="omp-delivery"}} 1 {when}')
    for offset, count in ((75, 7), (90, 8)):
        print(f'omp_loki_sent_log_records_total{{{job},source="omp_local_4"}} {count} {start_seconds + offset}')
    for offset, count in zip(times, (7, 9, 9, 9, 9)):
        print(f'omp_loki_sent_log_records_total{{{job},source="omp_local_5"}} {count} {start_seconds + offset}')
    idle = 'job="omp-delivery",source="omp_local_3"'
    print(f'omp_delivery_last_report_seconds{{{idle}}} {start_seconds + 15} {start_seconds + 15}')
    print(f'omp_delivery_last_report_status{{{idle}}} 0 {start_seconds + 15}')
    for offset in times[2:]:
        print(f'up{{job="omp-delivery"}} 0 {start_seconds + offset}')
    for source, count in (('omp_local', 4), ('omp_local_7', 0)):
        labels = f'job="omp-delivery",source="{source}",outcome="retransmitted",reason="none"'
        print(f'omp_receiver_records_total{{{labels}}} {count} {start_seconds + 15}')
    print('# EOF')


def verify_health_gaps(start_seconds, finding):
    start = start_seconds * 1000
    gap = '判定不能（監視の欠落あり）'
    if finding == 'SP08':
        row = reception_rows(start, start + 15_000)['omp_local_3']
        assert (row['received'], row['state'], row['last_report']) == (0, '利用なし', start + 15_000)
        row = reception_rows(start, start + 90_000)['omp_local_3']
        assert (row['received'], row['state'], row['last_reception'], row['last_report']) == (
            None, gap, -1, start + 15_000), 'a prior idle report cannot fill a trailing 75-second gap'
        print('OK: a trailing gap leaves reception indeterminate and preserves the separate successful report')
        before_restart = reception_rows(start + 75_000, start + 90_000)['omp_local_4']
        assert (before_restart['received'], before_restart['state'], before_restart['last_reception']) == (
            1, '受信あり', start + 90_000)
        # The Collector starts a new epoch at 120s, before this slot has a counter again.
        restart_only = reception_rows(start + 90_001, start + 120_000)['omp_local_4']
        assert (restart_only['received'], restart_only['state'], restart_only['last_reception']) == (
            None, gap, -1), 'a scraped restart without a new slot counter cannot prove zero arrivals'
        spanning_restart = reception_rows(start + 75_000, start + 120_000)['omp_local_4']
        assert (spanning_restart['received'], spanning_restart['scope'], spanning_restart['state'],
                spanning_restart['last_reception']) == (
            1, '観測分', gap, -1), 'a restart invalidates the latest reception but not the observed increase'
        print('OK: a restart without a slot counter breaks coverage and retains only the observed count')
    elif finding == 'SP13':
        rows = reception_rows(start, start + 90_000)
        same = rows['omp_local']
        assert (same['received'], same['scope'], same['state'], same['last_reception']) == (
            4, '観測分', gap, -1), 'the same epoch proves four arrivals, but not their receipt time'
        reset = reception_rows(start + 120_000, start + 210_000)['omp_local_2']
        assert (reset['received'], reset['state'], reset['last_reception']) == (
            None, gap, -1), 'different counter epochs cannot prove an increase'
        crossing = reception_rows(start + 30_000, start + 90_000)['omp_local']
        assert (crossing['received'], crossing['state']) == (
            None, gap), 'a gap crossing the period start cannot prove an in-period count'
        print('OK: a same-epoch gap preserves four observed arrivals without guessing their time or counting a reset')
        unchanged = rows['omp_local_5']
        assert (unchanged['received'], unchanged['scope'], unchanged['state'], unchanged['last_reception']) == (
            2, '観測分', gap, start + 15_000), 'a bracketed gap with the same total cannot conceal a later arrival'
        print('OK: equal same-epoch totals across a gap preserve the observed reception time, not coverage')
    elif finding == 'Q14-R2':
        panel, = (p for p in health_dashboard()['panels'] if p['title'] == 'Accepted / refused records')
        marked, = (t['expr'] for t in panel['targets'] if '再送の到着（参考）' in t['legendFormat'])

        def marked_arrivals(offset):
            params = urlencode({'query': marked.replace('$__range', '30s'), 'time': start_seconds + offset})
            with urlopen(f'{PROMETHEUS}/api/v1/query?{params}', timeout=2) as response:
                return {row['metric']['source']: float(row['value'][1]) for row in json.load(response)['data']['result']}

        observed = marked_arrivals(15)
        assert observed.get('omp_local') == 4 and observed.get('omp_local_7') == 0
        assert marked_arrivals(90) == {}, 'Loki successes alone cannot prove zero marked arrivals during an outage'
        print('OK: marked arrivals show observed values but not zeros inferred from the independent Loki counter')
    else:
        raise ValueError(f'unknown Health finding: {finding}')


def verify_reception_time():
    slot, peer = 'omp_local_5', 'omp_local_4'
    when = time.time_ns() // 1_000_000 - 1_000

    def send_legacy(stamp, event_id):
        payload = json.loads(Path('tests/fixtures/claude-logs.json').read_text())
        scope = payload['resourceLogs'][0]['scopeLogs'][0]
        log = scope['logRecords'][0]
        log['timeUnixNano'] = str(stamp * 1_000_000)
        next(attr for attr in log['attributes'] if attr['key'] == 'event.id')['value']['stringValue'] = event_id
        scope['logRecords'] = [log]
        with urlopen(Request(f'{OTLP}/v1/logs', json.dumps(payload).encode(),
                             {'Content-Type': 'application/json'}), timeout=4) as response:
            assert response.status == 200

    def legacy_scrape(after, previous=None):
        params = urlencode({'query': 'agent_telemetry_reception_total{agent="claude_code"}[2m]'})
        deadline = time.monotonic() + 22  # one five-second log batch and one 15-second scrape
        while time.monotonic() < deadline:
            with urlopen(f'{PROMETHEUS}/api/v1/query?{params}', timeout=2) as response:
                series = json.load(response)['data']['result']
            if series:
                stamp, value = series[0]['values'][-1]
                stamp, value = round(stamp * 1000), int(value)
                if stamp >= after and (previous is None or value > previous):
                    return stamp, value
            time.sleep(0.3)
        raise AssertionError('the legacy receiver counter did not reach the isolated Prometheus scrape')

    def wait_for_scrape(counter, report_after=0, scrape_after=0):
        selector = (f'{{source=~"{slot}|{peer}",'
                    '__name__=~"omp_loki_sent_log_records_total|omp_delivery_last_report_seconds"}[2m]')
        params = urlencode({'query': selector})
        deadline = time.monotonic() + 18
        while time.monotonic() < deadline:
            with urlopen(f'{PROMETHEUS}/api/v1/query?{params}', timeout=2) as response:
                metrics = {(row['metric']['__name__'], row['metric']['source']): row['values']
                           for row in json.load(response)['data']['result']}
            report = metrics.get(('omp_delivery_last_report_seconds', slot), ())
            events_ = metrics.get(('omp_loki_sent_log_records_total', slot), ())
            other = metrics.get(('omp_loki_sent_log_records_total', peer), ())
            if report and events_ and other:
                report_stamp, value = report[-1]
                success_stamp, count = events_[-1]
                if float(value) > report_after and success_stamp >= scrape_after and int(count) == counter:
                    return events_, round(float(value) * 1000), round(max(success_stamp, report_stamp, other[-1][0]) * 1000)
            time.sleep(0.3)
        raise AssertionError('the expected event total and report did not reach an isolated Prometheus scrape')

    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory)
        stats = work / 'stats.db'
        fixture(stats, when)
        env = dict(os.environ, OMP_STATS_DB=str(stats), OMP_TELEMETRY_STATE=str(work / 'state.db'),
                   OMP_TELEMETRY_SLOT=slot, OMP_STATS_SYNC='true', OTLP_HTTP_PORT=str(urlsplit(OTLP).port))

        def run(accepted, *, source=slot, failed=False):
            sender_env = env if source == slot else dict(env, OMP_TELEMETRY_SLOT=source,
                                                        OMP_TELEMETRY_STATE=str(work / 'peer-state.db'))
            result = subprocess.run([sys.executable, 'scripts/omp-send.py'], env=sender_env,
                                    capture_output=True, text=True, timeout=10)
            assert result.returncode == int(failed)
            assert f'accepted={accepted}' in result.stdout.split(), 'unexpected receipt fixture delivery'

        with urlopen(f'{LEGACY_METRICS}/metrics', timeout=2) as response:
            prefix = 'agent_telemetry_reception_total{agent="claude_code"} '
            previous_legacy_total = next((int(line.removeprefix(prefix)) for line in response.read().decode().splitlines()
                                          if line.startswith(prefix)), None)
        initial_legacy_stamp = time.time_ns() // 1_000_000
        send_legacy(initial_legacy_stamp, 'health-legacy-first')
        legacy_first, legacy_before = legacy_scrape(initial_legacy_stamp, previous_legacy_total)
        run(5)
        run(5, source=peer)
        _, first_report, first_end = wait_for_scrape(5)
        observed = reception_rows(when, first_end + 1)[slot]
        assert observed['last_reception'] == -1, 'the first nonzero value is not an observed increase'
        assert observed['last_report'] == first_report

        with sqlite3.connect(stats) as db:
            db.execute('INSERT INTO messages VALUES (?,?,?,?,?,?,?,?,?,?,?,?)',
                       (TOP, 'later event', when + 5, 'main', 'example', 'first', 2, 0, 0, 1, 3, None))
        second_legacy_stamp = time.time_ns() // 1_000_000
        send_legacy(second_legacy_stamp, 'health-legacy-second')
        run(1)
        samples, second_report, second_end = wait_for_scrape(6, first_report / 1000)
        (previous, baseline), (stamp, _) = samples[-2:]
        second = round(stamp * 1000)
        assert int(baseline) == 5 and 14.5 <= stamp - previous <= 15.5, 'the isolated stack must scrape every 15 seconds'
        assert reception_rows(when, second_end + 1)[slot]['last_reception'] == second, \
            'last reception must be the native timestamp of the scrape that observed the increase'
        unchanged = reception_rows(first_end + 1, second_end + 1)[peer]
        assert (unchanged['received'], unchanged['last_reception']) == (0, -1), \
            'a successful delivery cannot advance another source'

        run(0)
        samples, third_report, third_end = wait_for_scrape(6, second_report / 1000, second / 1000 + 0.001)
        third = round(samples[-1][0] * 1000)
        observed = reception_rows(when, third_end + 1)[slot]
        assert third > second and observed['last_report'] == third_report > second_report
        assert observed['last_reception'] == second, 'a later report-only scrape cannot change the reception time'
        idle = reception_rows(max(second, second_report) + 1, third_end + 1)[slot]
        assert idle['state'] == '利用なし' and idle['received'] == 0, 'complete monitoring preserves a successful idle report'
        quiet_start = max(third, third_report) + 1
        quiet = reception_rows(quiet_start, quiet_start + 4)[slot]
        assert quiet['state'] == '未受信' and quiet['received'] == 0, 'a verified quiet range is unreceived, not idle'
        legacy_second, _ = legacy_scrape(second_legacy_stamp, legacy_before)
        legacy = reception_rows(legacy_first + 1, legacy_second + 1)['claude_code']
        assert legacy['received'] == 1 and legacy['last_log'] == second_legacy_stamp
        missing = reception_rows(when, third_end + 31_000)[slot]
        assert missing['last_reception'] == -1, 'a monitoring gap makes the latest reception indeterminate'
        assert missing['received'] == 1 and missing['scope'] == '観測分'

        with sqlite3.connect(stats) as db:
            db.execute('INSERT INTO messages VALUES (?,?,?,?,?,?,?,?,?,?,?,?)',
                       (TOP, 'not accepted while offline', when + 6, 'main', 'example', 'first', 2, 0, 0, 1, 3, None))

        def delivered():
            with sqlite3.connect(env['OMP_TELEMETRY_STATE']) as db:
                return db.execute('SELECT count(*) FROM delivered').fetchone()[0]

        compose = ['docker', 'compose', '-p', 'cc-telemetry-test', '-f', 'tests/compose.yml']
        acknowledged = delivered()
        subprocess.run([*compose, 'stop', 'loki-test'], check=True, capture_output=True, timeout=10)
        try:
            run(0, failed=True)
            failed_at = time.time_ns() // 1_000_000
            assert delivered() == acknowledged
            params = urlencode({'query': 'up{job="otel-collector-internal"}[1m]'})
            deadline = time.monotonic() + 18
            while time.monotonic() < deadline:
                with urlopen(f'{PROMETHEUS}/api/v1/query?{params}', timeout=2) as response:
                    series = json.load(response)['data']['result']
                if series and (stamp := round(series[0]['values'][-1][0] * 1000)) >= failed_at:
                    break
                time.sleep(0.3)
            else:
                raise AssertionError('Prometheus did not scrape after the failed isolated delivery')
            rows = reception_rows(when, stamp + 1)
            assert (rows[slot]['received'], rows[slot]['last_reception']) == (1, second), \
                'a delivery with zero accepted records must not advance last reception'
            assert rows[peer]['last_reception'] == -1, 'the other source must stay unchanged'
        finally:
            subprocess.run([*compose, 'start', 'loki-test'], check=True, capture_output=True, timeout=28)
    print('OK: Health advances only the successful source at the native 15-second scrape; reports and zero-accepted failure do not advance it')


def verify_health():
    dashboard = health_dashboard()
    panels = {p['title']: p for p in dashboard['panels']}
    targets = {t['refId']: t['expr'] for t in panels['Accepted / refused records']['targets']}
    active, inactive = 'omp_local_6', 'omp_local_7'

    def query_value(expr, start, end=None, *, reason=None):
        end = time.time() if end is None else end
        expr = expr.replace('$__range', f'{int((end - start) * 1000)}ms').replace('${__from}', str(int(start * 1000)))
        params = urlencode({'query': expr, 'time': end})
        with urlopen(f'{PROMETHEUS}/api/v1/query?{params}', timeout=2) as response:
            return {row['metric'].get('source'): float(row['value'][1]) for row in json.load(response)['data']['result']
                    if reason is None or row['metric'].get('reason') == reason}

    ready_by = time.monotonic() + 22
    while query_value('up{job="omp-delivery"}', 0).get(None) != 1:
        assert time.monotonic() < ready_by, 'the isolated omp scrape target did not start'
        time.sleep(0.3)

    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        now = time.time_ns() // 1_000_000 - 1_000
        stats = work / 'health-stats.db'
        state = work / 'health-state.db'
        fixture(stats, now)
        with sqlite3.connect(stats) as db:
            db.execute('DELETE FROM messages')
            db.execute('DELETE FROM tool_calls')

        def run(slot, ledger, *, exit_code=0, port=urlsplit(OTLP).port, **expected):
            env = dict(os.environ, OMP_STATS_DB=str(stats), OMP_TELEMETRY_STATE=str(ledger),
                       OMP_TELEMETRY_SLOT=slot, OMP_STATS_SYNC='true', OTLP_HTTP_PORT=str(port))
            result = subprocess.run([sys.executable, 'scripts/omp-send.py'], env=env,
                                    capture_output=True, text=True, timeout=4)
            counts = dict(word.split('=') for word in result.stdout.split())
            assert result.returncode == exit_code and not result.stderr
            assert {key: int(counts[key]) for key in expected} == expected, 'unexpected Health fixture delivery'

        run(inactive, work / 'inactive.db', accepted=0, expired=0)
        start = time.time() + 0.001
        with sqlite3.connect(stats) as db:
            db.executemany('INSERT INTO messages VALUES (?,?,?,?,?,?,?,?,?,?,?,?)', [
                (TOP, 'health response', now, 'main', 'example', 'first', 2, 0, 0, 1, 3, None),
                (TOP, 'health expired', now - 31*24*60*60*1000, 'main', 'example', 'first', 2, 0, 0, 1, 3, None),
                (b'invalid health identity', 'invalid', now, 'main', 'example', 'first', 2, 0, 0, 1, 3, None),
            ])
        with sqlite3.connect(state) as db:
            db.execute('CREATE TABLE unreported(outcome TEXT PRIMARY KEY, count INTEGER NOT NULL)')
            db.execute("INSERT INTO unreported VALUES ('rejected', 2)")

        class LostAcknowledgement(BaseHTTPRequestHandler):
            def do_POST(self):
                body = self.rfile.read(int(self.headers['Content-Length']))
                with urlopen(Request(f'{OTLP}/v1/logs', body, {'Content-Type': 'application/json'}),
                             timeout=3) as response:
                    assert response.status == 200
                # End the connection after the isolated Collector accepts the request.
                # The sender must learn this only as a completed write without an acknowledgement.

        with HTTPServer(('127.0.0.1', 0), LostAcknowledgement) as relay:
            relay.timeout = 4
            thread = Thread(target=relay.handle_request)
            thread.start()
            try:
                run(active, state, exit_code=1, port=relay.server_port, accepted=0,
                    expired=1, invalid_identity=1, failed=1)
            finally:
                thread.join()
        with sqlite3.connect(stats) as db:
            db.execute("DELETE FROM messages WHERE entry_id = 'invalid'")
        run(active, state, accepted=1, retransmitted=1)
        with sqlite3.connect(stats) as db:
            db.execute('UPDATE messages SET output_tokens=2, total_tokens=4 WHERE entry_id=?', ('health response',))
        run(active, state, accepted=1, retransmitted=0)
        before_idle = time.time_ns() // 1_000_000
        run(active, state, accepted=0, expired=0, retransmitted=0)

        def attr(key, value):
            return {'key': key, 'value': value}

        def receipt(key, *, kind='tool_activity'):
            return {'timeUnixNano': str(now * 1_000_000 + 1), 'attributes': [
                attr('source_key', {'stringValue': PARENT}), attr('record_key', {'stringValue': key}),
                attr('agent_role', {'stringValue': 'main'}), attr('event_kind', {'stringValue': kind}),
                attr('seq', {'intValue': '1'}), attr('delivery_retry', {'boolValue': True}),
            ]}

        # The real Collector classifies these independently of the sender's report.
        wire = {'resourceLogs': [{
            'resource': {'attributes': [attr('service.name', {'stringValue': 'llm-dashboard.omp'}),
                                        attr('llmd.omp.slot', {'stringValue': active})]},
            'scopeLogs': [{'logRecords': [receipt('d' * 64, kind='invalid')]}],
        }]}
        with urlopen(Request(f'{OTLP}/v1/logs', json.dumps(wire).encode(),
                             {'Content-Type': 'application/json'}), timeout=4) as response:
            assert response.status == 200

        report_time = str(time.time_ns())
        reports = {'resourceMetrics': [{
            'resource': {'attributes': [attr('service.name', {'stringValue': 'llm-dashboard.omp'}),
                                        attr('llmd.omp.slot', {'stringValue': source})]},
            'scopeMetrics': [{'metrics': [
                {'name': name, 'gauge': {'dataPoints': [{'timeUnixNano': report_time, 'asInt': value}]}}
                for name, value in (('omp_delivery_last_report_seconds', '0'), ('omp_delivery_last_report_status', status))
            ]}],
        } for source, status in (('omp_local_3', '2'), ('omp_local_4', '3'))]}
        with urlopen(Request(f'{OTLP}/v1/metrics', json.dumps(reports).encode(),
                             {'Content-Type': 'application/json'}), timeout=4) as response:
            assert response.status == 200

    deadline = time.monotonic() + 17  # one scrape of the production Prometheus configuration
    while time.monotonic() < deadline:
        end = time.time()
        if query_value(targets['M'], start, end).get(active) == 1:
            received = reception_rows(round(start * 1000), round(end * 1000))
            if (received.get(active, {}).get('last_report', 0) >= before_idle
                    and received.get('omp_local_3', {}).get('state') == '期限外'
                    and received.get('omp_local_4', {}).get('state') == '送ったが拒否された'):
                break
        time.sleep(0.3)
    else:
        raise AssertionError('the idle report and the receiver retransmissions must both reach Prometheus')

    assert received[inactive]['last_report'] < 0, 'a known slot without a report in the window must remain visible'
    assert received['omp_local_3']['state'] == '期限外'
    assert received['omp_local_4']['state'] == '送ったが拒否された'
    assert received[inactive]['state'] == '判定不能（監視の欠落あり）', 'a report outside the window does not establish zero arrivals'
    assert all(received[source]['rejected'] == received[source]['expired'] == '未計測'
               for source in ('claude_code', 'codex')), 'legacy source rejection and expiry are not measured'
    assert all(received[source]['state'] != '利用なし' for source in ('claude_code', 'codex'))
    uncovered = reception_rows(round(end * 1000) + 31_000, round(end * 1000) + 32_000)
    assert uncovered['claude_code']['state'] == uncovered['codex']['state'] == uncovered[inactive]['state'] == '判定不能（監視の欠落あり）'
    assert uncovered[inactive]['last_report'] == -1, 'the missing scrapes cannot establish that no report arrived'
    for target, value in {'E': 2, 'F': 2, 'G': 1, 'H': 1, 'J': 0, 'K': -2, 'M': 1, 'N': -2, 'O': 3}.items():
        assert query_value(targets[target], start, end).get(active) == value, f'Health target {target} has the wrong value'
    assert query_value(targets['L'], start, end, reason='kind').get(active) == 1, 'Health must retain the reason for a rejected retry'
    invalid = 'last_over_time(omp_delivery_records_total{outcome="invalid_identity"}[$__range])'
    assert query_value(invalid, start, end).get(active) == 1, 'the sender must report the excluded SQLite identity'
    assert inactive not in query_value(targets['M'], start, end), 'an unreceived slot has no observed zero'
    assert inactive not in query_value(targets['M'], start - 60, end), 'a report alone does not observe retries'
    print('OK: actual Health queries distinguish marked arrivals, rejects, unmeasured duplicates and idle reports')


def verify_collector_refusals():
    panel, = (panel for panel in health_dashboard()['panels'] if panel['title'] == 'Accepted / refused records')
    target, = (target for target in panel['targets'] if target['refId'] == 'B')
    counter = 'otelcol_receiver_refused_log_records{receiver="otlp",transport="http"}'
    export_failures = 'otelcol_exporter_send_failed_log_records{exporter="otlphttp/loki"}'
    legacy_sources = ('claude_code', 'codex')

    def prometheus(query, stamp=None):
        params = {'query': query}
        if stamp is not None:
            params['time'] = stamp
        with urlopen(f'{PROMETHEUS}/api/v1/query?{urlencode(params)}', timeout=2) as response:
            return json.load(response)['data']['result']

    def wait_for(predicate):
        deadline = time.monotonic() + 21
        while time.monotonic() < deadline:
            if result := predicate():
                return result
            time.sleep(0.3)
        raise AssertionError('isolated Prometheus did not witness the Collector request and legacy export result')

    def latest(selector):
        rows = prometheus(selector + '[1m]')
        return rows[0]['values'][-1] if rows else None

    def send_request(resources):
        request = Request(f'{OTLP}/v1/logs', json.dumps({'resourceLogs': resources}).encode(),
                          {'Content-Type': 'application/json'})
        with urlopen(request, timeout=4) as response:
            assert response.status == 200

    def attribute(key, value):
        return {'key': key, 'value': value}

    def omp_log(stamp, key, sequence):
        return {'resource': {'attributes': [
            attribute('service.name', {'stringValue': 'llm-dashboard.omp'}),
            attribute('llmd.omp.slot', {'stringValue': 'omp_local_8'}),
        ]}, 'scopeLogs': [{'logRecords': [{'timeUnixNano': str(stamp), 'attributes': [
            attribute('source_key', {'stringValue': PARENT}),
            attribute('record_key', {'stringValue': key * 64}),
            attribute('event_kind', {'stringValue': 'tool_activity'}),
            attribute('agent_role', {'stringValue': 'main'}),
            attribute('seq', {'intValue': str(sequence)}),
        ]}]}]}

    now = time.time_ns() - 1_000_000_000
    # A successful request initializes the receiver's refused counter without adding a refusal.
    send_request([omp_log(now, '1', 1)])
    before, old_total = wait_for(lambda: latest(counter))
    prior_failures = latest(export_failures)
    legacy_failures_before = int(prior_failures[1]) if prior_failures else 0
    expired = now - 31 * 24 * 60 * 60 * 10**9
    old_logs = []
    for agent in ('claude', 'codex'):
        payload = json.loads(Path(f'tests/fixtures/{agent}-logs.json').read_text())
        resource = payload['resourceLogs'][0]
        scope = resource['scopeLogs'][0]
        scope['logRecords'] = scope['logRecords'][:1]
        scope['logRecords'][0]['timeUnixNano'] = str(expired)
        resource['scopeLogs'] = [scope]
        old_logs.append(resource)
    # The same incoming request carries both old sources and one synchronous omp record.
    # Legacy exports fail asynchronously; the omp rejection makes the receiver refuse the request as a whole.
    try:
        send_request([*old_logs, omp_log(expired, '2', 2)])
    except HTTPError as error:
        with error:
            assert error.code == 400, 'isolated Loki must reject the expired OTLP request'
    else:
        raise AssertionError('expired OTLP request was not refused')

    def refused():
        sample = latest(counter)
        return sample if sample and int(sample[1]) > int(old_total) else None

    after, total = wait_for(refused)
    assert int(total) - int(old_total) == 3, 'refusal must cover the whole mixed-source request'
    start_ms, end_ms = round(before * 1000) - 1, round(after * 1000)
    expr = target['expr'].replace('$__range', f'{end_ms - start_ms}ms')
    merged, = prometheus(expr, after)
    assert abs(float(merged['value'][1]) - 3) < 0.001, 'Health target B must return three combined refusals'
    assert '全観測元の合計' in target['legendFormat']

    def legacy_loki_failures():
        sample = latest(export_failures)
        return sample and int(sample[1]) - legacy_failures_before == 2

    wait_for(legacy_loki_failures)
    rows = reception_rows(start_ms, end_ms)
    assert all(rows[agent]['rejected'] == rows[agent]['expired'] == '未計測' for agent in legacy_sources)
    print('OK: Health shows three merged Collector refusals, two legacy export failures, and both old sources unmeasured')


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
                points = delivery['sum']['dataPoints']
                reports.append({point['attributes'][0]['value']['stringValue']: int(point['asInt'])
                                for point in points})
                if report_failure == 'disconnect':
                    return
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

            env['OMP_TELEMETRY_STATE'] = str(work / 'connect-failed-state.db')
            with socket.socket() as unused:
                unused.bind(('127.0.0.1', 0))
                env['OTLP_HTTP_PORT'] = str(unused.getsockname()[1])
            run(accepted=0, retransmitted=0, failed=1)
            env['OTLP_HTTP_PORT'] = str(server.server_port)
            failure = 'unavailable'
            run(accepted=0, retransmitted=0, failed=1)
            assert all(not any(a['key'] == 'delivery_retry' for a in log['attributes'])
                       for log in sender_records), 'a failed connection cannot mark a later arrival'
            with sqlite3.connect(stats) as db:
                db.execute('UPDATE messages SET output_tokens=2, total_tokens=19 WHERE entry_id=?', ('response',))
            run(accepted=0, retransmitted=1, failed=1)
            assert [any(a['key'] == 'delivery_retry' for a in log['attributes']) for log in sender_records] == [
                False, True
            ], 'only the unchanged record with a completed write is a retry'
            with sqlite3.connect(stats) as db:
                db.execute('UPDATE messages SET output_tokens=3, total_tokens=20 WHERE entry_id=?', ('response',))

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
                    (TOP, 'invalid role', now, 'unsupported', 'example', 'first', 2, 0, 0, 1, 3, None),
                    (b'bad SQLite file type', 'invalid file type', now, 'main', 'example', 'first', 2, 0, 0, 1, 3, None),
                    ('/', 'invalid root path', now, 'main', 'example', 'first', 2, 0, 0, 1, 3, None),
                    (TOP, 'invalid UTF-8', now, 'main', 'example', 'first', 2, 0, 0, 1, 3, None),
                ])
                db.execute("UPDATE messages SET session_file = CAST(X'FF' AS TEXT) WHERE entry_id = 'invalid UTF-8'")
            report_failure = 'unavailable'
            run(accepted=1, rejected=0, retransmitted=0, expired=1, invalid_identity=4,
                invalid_role=1, invalid_timestamp=1, failed=1)
            assert log_requests == [(now + 2,)], 'a deferred key must stay eligible; a changed acknowledged key cannot expire'
            with sqlite3.connect(stats) as db:
                db.execute('UPDATE messages SET timestamp = ? WHERE entry_id = ?', (now + 9, 'expired'))
                db.execute('DELETE FROM messages WHERE entry_id IN (?, ?, ?, ?, ?, ?)',
                           ('', 'invalid timestamp', 'invalid role',
                            'invalid file type', 'invalid root path', 'invalid UTF-8'))
            report_failure = None
            run(0, expired=0, failed=0)
            assert not log_requests, 'a previously expired key must not be sent after a timestamp change'
            assert reports[-1]['expired'] == 1 and reports[-1]['accepted'] == 2
            report_failure = 'partial'
            run(accepted=0, expired=0, failed=1)
            assert not log_requests and reports[-1]['expired'] == 1 and reports[-1]['accepted'] == 2

            report_failure = 'disconnect'
            run(accepted=0, expired=0, failed=1)
            committed_report = reports[-1]
            assert {k: committed_report[k] for k in ('accepted', 'rejected', 'retransmitted', 'expired',
                                                      'invalid_identity', 'invalid_role', 'invalid_timestamp')} == {
                'accepted': 2, 'rejected': 1, 'retransmitted': 8, 'expired': 1,
                'invalid_identity': 4, 'invalid_role': 1, 'invalid_timestamp': 1,
            }, 'the receiver obtained every outcome before the acknowledgement was lost'
            report_failure = None
            for _ in range(2):  # every invocation starts a fresh sender process
                run(0, accepted=0, rejected=0, expired=0, failed=0)
                assert reports[-1] == committed_report, 'retry and a later idle run must preserve but not double counts'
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
            run(0, accepted=1, late=0, retransmitted=0, failed=0)
            assert log_requests == [(now + 4,)], 'an attribute change to an acknowledged key is not newly late'

            # The old pending report only covers one expiry. The same
            # registration has two distinct expiry marks in its ledger.
            old_state = work / 'old-state.db'
            with sqlite3.connect(old_state) as db:
                db.execute('CREATE TABLE expired_records(record_key TEXT PRIMARY KEY)')
                db.executemany('INSERT INTO expired_records VALUES (?)', [('a' * 64,), ('b' * 64,)])
                db.execute('CREATE TABLE unreported(outcome TEXT PRIMARY KEY, count INTEGER NOT NULL)')
                db.executemany('INSERT INTO unreported VALUES (?, ?)', [('expired', 1), ('rejected', 3)])
            env['OMP_TELEMETRY_STATE'] = str(old_state)
            empty = work / 'empty.db'
            fixture(empty, now)
            with sqlite3.connect(empty) as db:
                db.execute('DELETE FROM messages')
                db.execute('DELETE FROM tool_calls')
            env['OMP_STATS_DB'] = str(empty)
            for _ in range(2):
                run(0, accepted=0, expired=0, failed=0)
                assert not log_requests and reports[-1]['expired'] == 2 and reports[-1]['rejected'] == 3, \
                    'reports must count all expiry marks once and retain pending rejection counts'
        finally:
            server.shutdown()
            thread.join()
    print('OK: bounded slots, delivery recovery, expiry, deferred timestamps and safe observation fields')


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
                           OMP_TELEMETRY_SLOT='omp_local', OTLP_HTTP_PORT=str(urlsplit(OTLP).port))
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
        with urlopen(f'{METRICS}/metrics', timeout=2) as response:
            metrics = response.read().decode().splitlines()
        for outcome, value in {'accepted': 6, 'retransmitted': 0, 'rejected': 0, 'expired': 1, 'late': 0}.items():
            assert f'omp_delivery_records_total{{outcome="{outcome}",source="omp_local"}} {value}' in metrics, \
                f'idle report lost cumulative {outcome}'
        assert 'omp_delivery_last_report_status{source="omp_local"} 0' in metrics, 'idle report must remain distinguishable'
        assert any(line.startswith('omp_delivery_last_report_seconds{source="omp_local"} ') for line in metrics), \
            'no last report receipt time'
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
        assert (roles['advisor']['provider'], roles['advisor']['model']) == ('unknown', 'x' * 128)
        orphan, = (e for e in records.values() if 'session_key' not in e)
        assert orphan['attribution'] == 'unknown' and orphan['usage_state'] == 'unknown'
        tool, = (e for e in parent if e['event_kind'] == 'tool_activity')
        assert (tool['operation'], tool['detection_source'], tool['success']) == ('read','tool_name',False)
        with sqlite3.connect(work / 'stats.db') as db:
            db.execute('UPDATE messages SET input_tokens=11, total_tokens=21 WHERE session_file=? AND entry_id=?',
                       (TOP, 'response'))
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
            with urlopen(f'{METRICS}/metrics', timeout=2) as response:
                metrics = response.read().decode().splitlines()
            for outcome, value in {'accepted': 12 + revision, 'rejected': 0, 'expired': 1, 'retransmitted': 0,
                                   'late': 5}.items():
                assert f'omp_delivery_records_total{{outcome="{outcome}",source="omp_local"}} {value}' in metrics, \
                    f'incorrect cumulative {outcome}'
            assert not any(line.startswith('omp_receiver_records_total{outcome="retransmitted",reason="none",source="omp_local"} ')
                           for line in metrics), 'value updates must not count as marked arrivals'
            persisted = events(query(late - 1, late + 1))
            assert len({e['record_key'] for e in persisted}) == 1
            assert len({e['record_digest'] for e in persisted}) == 1 + revision
            assert not events(query(future - 1, future + 1)), 'the future record must not advance the stored timeline'
        print('OK: omp synchronization, unique observations, conflicts, privacy, backfill and delivery metrics')


if __name__ == '__main__':
    if '--acknowledgements-only' in sys.argv:
        verify_acknowledgements()
    elif '--receipt-time-only' in sys.argv:
        verify_reception_time()
    elif '--print-health-gap-fixture' in sys.argv:
        print_health_gap_fixture(int(sys.argv[2]))
    elif '--health-gap-only' in sys.argv:
        verify_health_gaps(int(sys.argv[2]), sys.argv[3])
    elif '--collector-refusals-only' in sys.argv:
        verify_collector_refusals()
    else:
        if '--health-only' not in sys.argv:
            verify_acknowledgements()
            main()
        if '--health' in sys.argv or '--health-only' in sys.argv:
            verify_health()
