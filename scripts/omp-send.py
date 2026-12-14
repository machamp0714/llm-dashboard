#!/usr/bin/env python3
"""Send safe observations from the omp statistics DB, never its session files."""
import collections
import hashlib
import hmac
import http.client
import json
import os
import re
import secrets
import shlex
import sqlite3
import subprocess
import sys
import time
import uuid
from pathlib import Path

SESSION = re.compile(r'(?:\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}-\d{3}Z_)?([0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})')
MODEL = re.compile(r'[A-Za-z0-9][A-Za-z0-9._:+-]{0,120}(?:\[[A-Za-z0-9]{1,6}\])?')
SECRET = re.compile(r'(^|[._:+-])(api[-_]?key|access[-_]?key|bearer|credential|password|secret|token)([._:+-]|$)|(^|[^a-z0-9])sk-[a-z0-9_-]{8,}|akia[a-z0-9]{16}|gh[pousr]_[a-z0-9]{20,}', re.I)
TOOLS = {
    'read': ('file', 'read'), 'grep': ('search', 'grep'),
    'glob': ('search', 'glob'), 'edit': ('edit', 'edit'),
    'write': ('edit', 'write'), 'bash': ('shell', 'execute'),
    'web_search': ('web', 'search'), 'task': ('subagent', 'delegate'),
    'lsp': ('search', 'lsp'), 'ast_edit': ('edit', 'edit'),
}
TOKEN_FIELDS = ('input_tokens', 'cache_read_tokens', 'cache_write_tokens', 'output_tokens', 'total_tokens')
RETENTION_MS = 30*24*60*60*1000
DELIVERY_OUTCOMES = ('accepted', 'rejected', 'duplicate', 'expired', 'dropped_fields')
SENDER_SERVICE = 'llm-dashboard.omp'
COMMON = {'source_key', 'record_key', 'session_key', 'seq', 'agent_role', 'attribution', 'provider', 'model'}
EVENT_FIELDS = {
    'token_usage': COMMON | set(TOKEN_FIELDS) | {'logical_input_tokens', 'uncached_input_tokens', 'usage_state'},
    'tool_activity': COMMON | {'tool_category', 'operation', 'detection_source', 'success', 'outcome_state'},
}
ROLES = {'main', 'subagent', 'advisor'}
OBSERVATIONS = '''
    SELECT 'token_usage' AS kind, session_file, entry_id AS native_id, timestamp, agent_type,
           provider, model, input_tokens, cache_read_tokens, cache_write_tokens, output_tokens,
           total_tokens, NULL AS tool_name, NULL AS is_error
    FROM messages
    UNION ALL
    SELECT 'tool_activity', session_file, tool_call_id, timestamp, agent_type, provider, model,
           NULL, NULL, NULL, NULL, NULL, tool_name, is_error
    FROM tool_calls
    ORDER BY timestamp, kind, session_file, native_id
'''


def model_name(name):
    return name if isinstance(name, str) and len(name) <= 128 and MODEL.fullmatch(name) and not SECRET.search(name) else 'unknown'


def main_sessions(stats):
    parents = {}
    for (filename,) in stats.execute('''
        SELECT session_file FROM messages WHERE agent_type = 'main'
        UNION SELECT session_file FROM tool_calls WHERE agent_type = 'main'
    '''):
        path = Path(filename)
        if path.suffix == '.jsonl' and (match := SESSION.fullmatch(path.stem)):
            parents[path.parent / path.stem] = match[1]
            parents[path.parent / match[1]] = match[1]
    return parents


def session_key(filename, role, parents):
    path = Path(filename)
    if role == 'main':
        return parents.get(path.with_suffix(''))
    for directory in path.parents:
        if parent := parents.get(directory):
            return parent
    return None


def initialize(state):
    state.executescript('''
        CREATE TABLE IF NOT EXISTS registration(source_key TEXT, salt BLOB);
        CREATE TABLE IF NOT EXISTS sequence(record_key TEXT PRIMARY KEY, scope TEXT NOT NULL,
                                            seq INTEGER NOT NULL, UNIQUE(scope, seq));
        CREATE TABLE IF NOT EXISTS delivered(record_key TEXT NOT NULL, digest BLOB NOT NULL,
                                            occurred INTEGER NOT NULL, PRIMARY KEY(record_key, digest));
    ''')
    state.execute('BEGIN IMMEDIATE')
    registration = state.execute('SELECT source_key, salt FROM registration').fetchone()
    if registration is None:
        registration = (str(uuid.uuid4()), secrets.token_bytes(32))
        state.execute('INSERT INTO registration VALUES (?, ?)', registration)
    return registration


def sequence_number(state, record_key, scope):
    row = state.execute('SELECT seq FROM sequence WHERE record_key = ?', (record_key,)).fetchone()
    if row:
        return row[0]
    seq, = state.execute('SELECT coalesce(max(seq), 0) + 1 FROM sequence WHERE scope = ?', (scope,)).fetchone()
    state.execute('INSERT INTO sequence VALUES (?, ?, ?)', (record_key, scope, seq))
    return seq


def record(row, parents, state, source_key, salt):
    kind, filename, native_id, timestamp, role, provider, model, *rest = row
    if role not in ROLES or type(timestamp) is not int or not 0 < timestamp < 18_446_744_073_709:
        return None
    record_key = hmac.digest(salt, json.dumps([kind, filename, native_id]).encode(), hashlib.sha256).hex()
    parent = session_key(filename, role, parents)
    scope = parent or hmac.digest(salt, filename.encode(), hashlib.sha256).hex()
    attributes = {'source_key': source_key, 'record_key': record_key,
                  'seq': sequence_number(state, record_key, scope), 'agent_role': role,
                  'attribution': 'observed' if parent else 'unknown',
                  'provider': model_name(provider), 'model': model_name(model)}
    if parent:
        attributes['session_key'] = parent
    if kind == 'token_usage':
        input_, read, write, output, total = rest[:5]
        attributes['usage_state'] = 'unknown'
        if all(type(number) is int and 0 <= number <= 2**53 - 1 for number in rest[:5]):
            if total > 0 and total == input_ + read + write + output:
                attributes.update(zip(TOKEN_FIELDS, rest[:5]))
                attributes.update(usage_state='observed', logical_input_tokens=input_+read+write,
                                  uncached_input_tokens=input_+write)
            elif any(rest[:5]):
                attributes['usage_state'] = 'invalid'
    else:
        name, error = rest[-2:]
        category, operation = TOOLS.get(name, ('unknown', 'unknown'))
        attributes.update(tool_category=category, operation=operation,
                          detection_source='tool_name' if operation != 'unknown' else 'unknown',
                          outcome_state='unknown')
        if type(error) is int and error in (0, 1):
            attributes.update(success=error == 0, outcome_state='observed')
    return kind, timestamp, attributes


def attribute(key, value):
    kind, datum = {bool: ('boolValue', value), int: ('intValue', str(value)),
                   str: ('stringValue', value)}[type(value)]
    return {'key': key, 'value': {kind: datum}}


def envelope(kind, timestamp, attributes, counts):
    safe = EVENT_FIELDS[kind]
    counts['dropped_fields'] += len(attributes.keys() - safe)
    return {'timeUnixNano': str(timestamp * 1_000_000),
            'attributes': [attribute('event_kind', kind),
                           *(attribute(key, value) for key, value in attributes.items() if key in safe)]}


def send(connection, signal, records):
    scope = {'logs': 'scopeLogs', 'metrics': 'scopeMetrics'}[signal]
    items = {'logs': 'logRecords', 'metrics': 'metrics'}[signal]
    payload = {f'resource{signal.capitalize()}': [{
        'resource': {'attributes': [attribute('service.name', SENDER_SERVICE)]},
        scope: [{items: records}],
    }]}
    connection.request('POST', f'/v1/{signal}', json.dumps(payload), {'Content-Type': 'application/json'})
    response = connection.getresponse()
    body = response.read()
    rejected = 'rejectedLogRecords' if signal == 'logs' else 'rejectedDataPoints'
    return response.status == 200 and not int(json.loads(body).get('partialSuccess', {}).get(rejected, 0))


def flush(connection, state, pending, counts):
    state.commit()  # record keys and sequence must survive receiving a batch
    count = len(pending)
    if send(connection, 'logs', [body for _, body in pending]):
        state.executemany('INSERT OR IGNORE INTO delivered VALUES (?, ?, ?)', (key for key, _ in pending))
        state.commit()
        counts['accepted'] += count
    else:
        counts['rejected'] += count
    pending.clear()


def report(connection, counts):
    now = time.time_ns()
    points = [{'attributes': [attribute('outcome', outcome)], 'timeUnixNano': str(now),
               'asInt': str(counts[outcome])} for outcome in DELIVERY_OUTCOMES]
    return send(connection, 'metrics', [
        {'name': 'omp_delivery_records', 'gauge': {'dataPoints': points}},
        {'name': 'omp_delivery_last_received_seconds', 'gauge': {
            'dataPoints': [{'timeUnixNano': str(now), 'asInt': '0'}],
        }},
    ])


def main():
    counts = collections.Counter(dict.fromkeys(DELIVERY_OUTCOMES, 0))
    counts.update(sync_failed=0, failed=0)
    try:
        sync = shlex.split(os.environ.get('OMP_STATS_SYNC', 'omp stats --summary'))
        if subprocess.run(sync, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL, check=False).returncode != 0:
            counts['sync_failed'] += 1
            return 1
        db_path = Path(os.environ.get('OMP_STATS_DB', Path.home()/'.omp/stats.db')).resolve()
        state_root = Path(os.environ.get('XDG_STATE_HOME', Path.home()/'.local/state'))
        state_path = Path(os.environ.get('OMP_TELEMETRY_STATE', state_root/'llm-dashboard/omp.db'))
        os.umask(0o077)
        state_path.parent.mkdir(parents=True, exist_ok=True)
        connection = http.client.HTTPConnection('127.0.0.1', int(os.environ.get('OTLP_HTTP_PORT', 4318)), timeout=8)
        try:
            with sqlite3.connect(db_path.as_uri()+'?mode=ro', uri=True) as stats, sqlite3.connect(state_path) as state:
                stats.execute('BEGIN')
                source_key, salt = initialize(state)
                state.commit()
                parents = main_sessions(stats)
                cutoff = time.time_ns() // 1_000_000 - RETENTION_MS
                state.execute('BEGIN IMMEDIATE')
                state.execute('DELETE FROM delivered WHERE occurred < ?', (cutoff,))
                pending = []
                for row in stats.execute(OBSERVATIONS):
                    observed = record(row, parents, state, source_key, salt)
                    if observed is None:
                        counts['rejected'] += 1
                        continue
                    kind, timestamp, attributes = observed
                    if timestamp < cutoff:
                        counts['expired'] += 1
                        continue
                    digest = hashlib.sha256(json.dumps([kind, timestamp, attributes], sort_keys=True).encode()).digest()
                    key = (attributes['record_key'], digest, timestamp)
                    if state.execute('SELECT 1 FROM delivered WHERE record_key = ? AND digest = ?', key[:2]).fetchone():
                        counts['duplicate'] += 1
                        continue
                    pending.append((key, envelope(*observed, counts)))
                    if len(pending) == 256:
                        flush(connection, state, pending, counts)
                        state.execute('BEGIN IMMEDIATE')
                if pending:
                    flush(connection, state, pending, counts)
            if not report(connection, counts):
                counts['failed'] += 1
                return 1
        finally:
            connection.close()
        return int(counts['rejected'] != 0)
    except (OSError, sqlite3.Error, ValueError, http.client.HTTPException):
        counts['failed'] += 1
        return 1
    finally:
        print(' '.join(f'{key}={value}' for key, value in counts.items()))


if __name__ == '__main__':
    sys.exit(main())
