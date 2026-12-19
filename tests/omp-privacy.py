"""Audit synthetic records in a disposable Loki (never a running deployment)."""
import json
import subprocess
import sys
import time
from pathlib import Path
from urllib.error import URLError
from urllib.parse import urlencode, urlsplit
from urllib.request import ProxyHandler, Request, build_opener


DAY_NS = 86400 * 10**9
LABELS = {'agent': 'omp', 'client': 'cli', 'event_kind': 'tool_activity', 'schema_version': '2',
          'tool_category': 'file'}
BODY = dict(LABELS, operation='lsp', success=True, record_key='a7' * 32)
LABEL_KEY = 'audit_fixture_label'
LABEL_PATH = '/audit-fixture/label-path'
METADATA_KEY = 'audit_fixture_metadata'
METADATA_PATH = '/audit-fixture/metadata-path'
TITLE = '/audit-fixture/title'
AUDIT = Path(__file__).resolve().parents[1] / 'scripts' / 'omp-privacy.sh'


def check(condition, message):
    if not condition:
        raise AssertionError(message)


def main(loki):
    endpoint = urlsplit(loki)
    check(endpoint.scheme == 'http' and endpoint.hostname == '127.0.0.1' and endpoint.port
          and not (endpoint.username or endpoint.password or endpoint.path or endpoint.query or endpoint.fragment),
          'an explicit loopback URL for the disposable Loki is required')
    http = build_opener(ProxyHandler({}))

    def save(when, labels, metadata=None):
        entry = [str(when), json.dumps(BODY)]
        if metadata is not None:
            entry.append(metadata)
        request = Request(f'{loki}/loki/api/v1/push', headers={'Content-Type': 'application/json'},
                          data=json.dumps({'streams': [{'stream': labels, 'values': [entry]}]}).encode())
        with http.open(request, timeout=4) as response:
            check(response.status == 204, 'Loki did not accept the synthetic audit fixture')

    def verify_storage(when, labels, metadata):
        params = urlencode({'query': '{agent="omp",schema_version="2"}', 'start': when - 10**6,
                            'end': when + 10**6})
        request = Request(f'{loki}/loki/api/v1/query_range?{params}',
                          headers={'X-Loki-Response-Encoding-Flags': 'categorize-labels'})
        with http.open(request, timeout=4) as response:
            streams = json.load(response)['data']['result']
        rows = [(stream['stream'], entry) for stream in streams for entry in stream['values']
                if entry[0] == str(when)]
        check(len(rows) == 1, 'expected one stored synthetic audit record')
        stream, entry = rows[0]
        check(stream == labels, 'the categorized stream labels did not match the fixture')
        check(json.loads(entry[1]) == BODY, 'the stored body did not match the clean fixture')
        check((entry[2].get('structuredMetadata', {}) if len(entry) == 3 else {}) == metadata,
              'the categorized response did not preserve structured metadata')

    def audit(case, expected_status, expected_counts):
        result = subprocess.run(['bash', str(AUDIT), loki], capture_output=True, text=True, timeout=35)
        output = result.stdout + result.stderr
        check(not any(marker in output for marker in
                      (LABEL_KEY, LABEL_PATH, METADATA_KEY, METADATA_PATH, TITLE, BODY['record_key'])),
              f'{case}: audit output exposed a fixture key or value')
        if not (result.returncode == expected_status and '監査済み=30区間、未監査=0区間' in result.stdout
                and '本文: 形式=0件、値=0件' in result.stdout
                and f'ラベル・構造化メタデータ: {expected_counts}' in result.stdout):
            return f'{case}: expected exit {expected_status} and counts {expected_counts}; got exit {result.returncode}'
        print(f'OK: {case}: exit {expected_status}, {expected_counts}')

    now = time.time_ns() - 2 * 10**9
    save(now, LABELS, {'success': 'true'})
    verify_storage(now, LABELS, {'success': 'true'})
    for index, shard in enumerate(('0', '12'), start=1):
        when = now - index * 10**7
        labels = dict(LABELS, __stream_shard__=shard)
        save(when, labels)
        verify_storage(when, labels, {})
    checks = [audit('clean with and without Loki stream shards', 0, '形式=0件、値=0件')]

    # Begin with a stream-label-only leak near the oldest end of the 30-day window.
    old = now - 30 * DAY_NS + 1800 * 10**9
    labels = dict(LABELS, **{LABEL_KEY: TITLE})
    save(old, labels)
    verify_storage(old, labels, {})
    checks.append(audit('stream label key', 1, '形式=1件、値=0件'))

    labels = dict(LABELS, client=LABEL_PATH)
    save(old + 10**7, labels)
    verify_storage(old + 10**7, labels, {})
    checks.append(audit('stream label value', 1, '形式=1件、値=1件'))

    metadata = {METADATA_KEY: TITLE}
    save(now + 10**7, LABELS, metadata)
    verify_storage(now + 10**7, LABELS, metadata)
    checks.append(audit('structured metadata key', 1, '形式=2件、値=1件'))

    metadata = {'success': METADATA_PATH}
    save(now + 2 * 10**7, LABELS, metadata)
    verify_storage(now + 2 * 10**7, LABELS, metadata)
    checks.append(audit('structured metadata value', 1, '形式=2件、値=2件'))

    labels = dict(LABELS, __stream_shard__='not-a-shard')
    save(now + 3 * 10**7, labels)
    verify_storage(now + 3 * 10**7, labels, {})
    checks.append(audit('invalid stream shard value', 1, '形式=2件、値=3件'))

    failures = [failure for failure in checks if failure]
    check(not failures, '\n'.join(failures))


if __name__ == '__main__':
    try:
        main(sys.argv[1])
    except (URLError, TimeoutError, subprocess.TimeoutExpired):
        raise SystemExit('disposable Loki or audit CLI did not respond successfully') from None
    except AssertionError as error:
        raise SystemExit(str(error)) from None
