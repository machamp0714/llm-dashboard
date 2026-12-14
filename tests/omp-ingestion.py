"""Exercise the real sender, Collector and Loki using only synthetic statistics."""
import json
import os
import sqlite3
import subprocess
import tempfile
import time
from pathlib import Path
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


def query(start):
    params = urlencode({'query': '{agent="omp"}', 'start': start * 1_000_000,
                        'end': time.time_ns(), 'limit': 30})
    with urlopen(f'http://127.0.0.1:13100/loki/api/v1/query_range?{params}', timeout=2) as response:
        return json.load(response)['data']['result']


def events(streams):
    return [json.loads(line) for stream in streams for _, line, *_ in stream['values']]


def main():
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        now = time.time_ns() // 1_000_000 - 1_000
        fixture(work / 'stats.db', now)
        environment = dict(os.environ, OMP_STATS_DB=str(work / 'stats.db'),
                           OMP_TELEMETRY_STATE=str(work / 'state.db'),
                           OTLP_HTTP_PORT='14318')
        failed = subprocess.run(['make', '--silent', 'omp-send'],
                                env=dict(environment, OMP_STATS_SYNC='false'),
                                capture_output=True, text=True)
        assert failed.returncode != 0 and 'sync_failed=1' in failed.stdout, 'sync failure must stop the sender'
        assert not events(query(now)), 'failed sync must not write observations'
        for _ in range(2):
            sent = subprocess.run(['make', '--silent', 'omp-send'],
                                  env=dict(environment, OMP_STATS_SYNC='true'),
                                  capture_output=True, text=True)
            assert sent.returncode == 0 and 'dropped_fields=' in sent.stdout, 'sender did not report counts'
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
        assert sorted(e['seq'] for e in parent) == [1, 2, 3, 4], 'parent response and tool sequences must be contiguous'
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
        print('OK: omp synchronization, 5 unique observations, conflict identity, parent roles, privacy and tool outcome')


if __name__ == '__main__':
    main()
