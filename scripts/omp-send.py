#!/usr/bin/env python3
"""Send safe observations from the omp statistics DB, never its session files."""
import collections
import contextlib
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
MODEL = re.compile(r'[A-Za-z0-9][A-Za-z0-9._:-]{0,127}')
SECRET = re.compile(r'(^|[._:-])(api[-_]?key|access[-_]?key|bearer|credential|password|secret|token|sk)([._:-]|$)|(^|[^a-z0-9])sk-[a-z0-9_-]{8,}|akia[a-z0-9]{16}|gh[pousr]_[a-z0-9]{20,}', re.I)
TOOLS = {
    'read': ('file', 'read'), 'grep': ('search', 'search'),
    'glob': ('search', 'search'), 'edit': ('edit', 'write'),
    'write': ('edit', 'write'), 'bash': ('shell', 'execute'),
    'web_search': ('web', 'search'), 'task': ('subagent', 'execute'),
    'lsp': ('search', 'search'), 'ast_edit': ('edit', 'write'),
    'skill': ('skill', 'execute'), 'mcp': ('mcp', 'execute'),
}
TOKEN_FIELDS = ('input_tokens', 'cache_read_tokens', 'cache_write_tokens', 'output_tokens', 'total_tokens')
RETENTION_MS = 30*24*60*60*1000
DELIVERY_OUTCOMES = ('accepted', 'rejected', 'retransmitted', 'late', 'expired', 'dropped_fields',
                     'invalid_identity', 'invalid_role', 'invalid_timestamp')
SENDER_SERVICE = 'llm-dashboard.omp'
SLOTS = {'omp_local', *(f'omp_local_{n}' for n in range(2, 9))}
COMMON = {'source_key', 'record_key', 'session_key', 'seq', 'agent_role', 'attribution', 'provider', 'model'}
EVENT_FIELDS = {
    'token_usage': COMMON | set(TOKEN_FIELDS) | {'logical_input_tokens', 'uncached_input_tokens', 'usage_state'},
    'tool_activity': COMMON | {'tool_category', 'operation', 'detection_source', 'success', 'outcome_state'},
}
ROLES = {'main', 'subagent', 'advisor'}
STAT_FIELDS = {'session_file', 'timestamp', 'agent_type', 'provider', 'model'}
MILLISECOND_LIMIT = (2**63 - 1) // 1_000_000

OBSERVATIONS = '''
    SELECT 'token_usage' AS kind, session_file, entry_id AS native_id, timestamp, agent_type,
           provider, model, input_tokens, cache_read_tokens, cache_write_tokens, output_tokens,
           total_tokens, NULL AS tool_name, NULL AS is_error, {messages}
    FROM messages
    UNION ALL
    SELECT 'tool_activity', session_file, tool_call_id, timestamp, agent_type, provider, model,
           NULL, NULL, NULL, NULL, NULL, tool_name, is_error, {tools}
    FROM tool_calls
    ORDER BY timestamp, kind, session_file, native_id
'''


def omission_count(stats, table, fields):
    # Test presence in SQLite; never read the contents of an excluded column.
    excluded = {row[1] for row in stats.execute(f'PRAGMA table_info({table})')} - STAT_FIELDS - fields
    return ' + '.join('("' + name.replace('"', '""') + '" IS NOT NULL)' for name in sorted(excluded)) or '0'


def model_name(name):
    return name if isinstance(name, str) and MODEL.fullmatch(name) and not SECRET.search(name) else 'unknown'


def decode_stat_text(raw):
    try:
        return raw.decode()
    except UnicodeDecodeError:
        # Keep malformed TEXT distinguishable from a valid identifier.
        return raw


def identity_text(value):
    return isinstance(value, str) and bool(value) and '\0' not in value


def main_sessions(stats):
    parents = {}
    for (filename,) in stats.execute('''
        SELECT session_file FROM messages WHERE agent_type = 'main'
        UNION SELECT session_file FROM tool_calls WHERE agent_type = 'main'
    '''):
        if not identity_text(filename):
            continue
        path = Path(filename)
        if path.suffix == '.jsonl' and (match := SESSION.fullmatch(path.stem)):
            parents[path.parent / path.stem] = match[1]
            parents[path.parent / match[1]] = match[1]
    return parents


def session_key(path, role, parents):
    if role == 'main':
        return parents.get(path.with_suffix('')) if path.suffix == '.jsonl' else None
    for directory in path.parents:
        if parent := parents.get(directory):
            return parent
    return None


def initialize(state, slot):
    # Serialize runs using this private ledger, including across commits before HTTP.
    state.execute('PRAGMA locking_mode = EXCLUSIVE')
    state.executescript('''
        CREATE TABLE IF NOT EXISTS registration(source_key TEXT, salt BLOB);
        CREATE TABLE IF NOT EXISTS sequence(record_key TEXT PRIMARY KEY, scope TEXT NOT NULL,
                                            seq INTEGER NOT NULL, UNIQUE(scope, seq));
        CREATE TABLE IF NOT EXISTS delivered(record_key TEXT NOT NULL, digest BLOB NOT NULL,
                                            occurred INTEGER NOT NULL, PRIMARY KEY(record_key, digest));
        CREATE TABLE IF NOT EXISTS expired_records(record_key TEXT PRIMARY KEY);
        CREATE TABLE IF NOT EXISTS written_records(record_key TEXT NOT NULL, digest BLOB NOT NULL,
                                                  PRIMARY KEY(record_key, digest));
        -- The old key-only attempts do not prove that any content was written.
        DROP TABLE IF EXISTS attempted_records;
        CREATE TABLE IF NOT EXISTS delivery_totals(slot TEXT NOT NULL, outcome TEXT NOT NULL,
                                                   count INTEGER NOT NULL, PRIMARY KEY(slot, outcome));
        CREATE TABLE IF NOT EXISTS sync_watermark(started INTEGER NOT NULL);
    ''')
    state.execute('BEGIN IMMEDIATE')
    if state.execute("SELECT 1 FROM sqlite_schema WHERE type='table' AND name='unreported'").fetchone():
        # Expiry comes from the registration's marks, not the pending report.
        state.execute("INSERT INTO delivery_totals SELECT ?, outcome, count FROM unreported WHERE outcome != 'expired'",
                      (slot,))
        state.execute('DROP TABLE unreported')
    registration = state.execute('SELECT source_key, salt FROM registration').fetchone()
    if registration is None:
        registration = (str(uuid.uuid4()), secrets.token_bytes(32))
        state.execute('INSERT INTO registration VALUES (?, ?)', registration)
    return registration


def sequence_position(state, record_key, parent, provisional_scope):
    row = state.execute('SELECT scope, seq FROM sequence WHERE record_key = ?', (record_key,)).fetchone()
    if row and (row[0] != provisional_scope or parent is None):
        scope, seq = row
        return (None if scope == provisional_scope else scope), seq
    scope = parent or provisional_scope
    seq, = state.execute('SELECT coalesce(max(seq), 0) + 1 FROM sequence WHERE scope = ?', (scope,)).fetchone()
    if row:
        state.execute('UPDATE sequence SET scope = ?, seq = ? WHERE record_key = ?', (scope, seq, record_key))
    else:
        state.execute('INSERT INTO sequence VALUES (?, ?, ?)', (record_key, scope, seq))
    return parent, seq


def valid_tokens(value):
    return type(value) is int and value >= 0


def record(row, parents, state, source_key, salt, counts):
    kind, filename, native_id, timestamp, role, provider, model, *rest = row
    if not identity_text(filename) or not identity_text(native_id) or not (path := Path(filename)).name:
        counts['invalid_identity'] += 1
        return None
    if role not in ROLES:
        counts['invalid_role'] += 1
        return None
    if type(timestamp) is not int or not 0 < timestamp <= MILLISECOND_LIMIT:
        counts['invalid_timestamp'] += 1
        return None
    record_key = hmac.digest(salt, json.dumps([kind, filename, native_id]).encode(), hashlib.sha256).hex()
    parent = session_key(path, role, parents)
    provisional_scope = hmac.digest(salt, filename.encode(), hashlib.sha256).hex()
    parent, seq = sequence_position(state, record_key, parent, provisional_scope)
    attributes = {'source_key': source_key, 'record_key': record_key,
                  'seq': seq, 'agent_role': role,
                  'attribution': 'observed' if parent else 'unknown',
                  'provider': model_name(provider), 'model': model_name(model)}
    if parent:
        attributes['session_key'] = parent
    if kind == 'token_usage':
        tokens = rest[:5]
        input_, read, write, output, total = tokens
        if all(type(value) is int and value == 0 for value in tokens):
            attributes['usage_state'] = 'unknown'
        elif all(map(valid_tokens, tokens)) and total == input_ + read + write + output:
            attributes.update(zip(TOKEN_FIELDS, tokens))
            attributes.update(usage_state='observed', logical_input_tokens=input_+read+write,
                              uncached_input_tokens=input_+write)
        else:
            attributes['usage_state'] = 'invalid'
            if valid_tokens(read):
                attributes['cache_read_tokens'] = read
            if valid_tokens(output):
                attributes['output_tokens'] = output
    else:
        name, error = rest[5:7]
        if isinstance(name, str) and name.startswith('mcp__'):
            name = 'mcp'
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


def send(connection, slot, signal, records, *, on_written=None):
    scope = {'logs': 'scopeLogs', 'metrics': 'scopeMetrics'}[signal]
    items = {'logs': 'logRecords', 'metrics': 'metrics'}[signal]
    payload = {f'resource{signal.capitalize()}': [{
        'resource': {'attributes': [attribute('service.name', SENDER_SERVICE), attribute('llmd.omp.slot', slot)]},
        scope: [{items: records}],
    }]}
    connection.request('POST', f'/v1/{signal}', json.dumps(payload), {'Content-Type': 'application/json'})
    if on_written is not None:
        on_written()
    with connection.getresponse() as response:
        if response.status == 400:
            # The synchronous Collector maps a permanent data refusal to Bad Request.
            connection.close()  # Discard the diagnostic body without retaining it.
            return False
        if response.status != 200:
            raise http.client.HTTPException('OTLP delivery not acknowledged')
        rejected = 'rejectedLogRecords' if signal == 'logs' else 'rejectedDataPoints'
        try:
            partial = json.load(response).get('partialSuccess', {})
            count = partial.get(rejected, 0)
            if isinstance(count, str):
                count = int(count)
            if type(count) is not int or count < 0 or (signal == 'logs' and count > len(records)):
                raise ValueError
        except (AttributeError, TypeError, ValueError):
            raise http.client.HTTPException('Invalid OTLP acknowledgement') from None
        return count == 0


def save_counts(state, slot, counts, changes):
    state.executemany('''
        INSERT INTO delivery_totals VALUES (?, ?, ?)
        ON CONFLICT(slot, outcome) DO UPDATE SET count = count + excluded.count
    ''', ((slot, outcome, count) for outcome, count in changes.items() if count and outcome != 'expired'))
    state.commit()
    counts.update(changes)


def acknowledged(state, record_key):
    return state.execute('SELECT 1 FROM delivered WHERE record_key = ? LIMIT 1', (record_key,)).fetchone() is not None


def deliver(connection, slot, state, pending, counts, previous_sync, start, end):
    retransmitted = 0
    records = []
    for i in range(start, end):
        key, wire = pending[i]
        if state.execute('SELECT 1 FROM written_records WHERE record_key = ? AND digest = ?', key[:2]).fetchone():
            retransmitted += 1
            wire = dict(wire, attributes=[*wire['attributes'], attribute('delivery_retry', True)])
        records.append(wire)

    def save_written():
        # A complete local HTTP write is not evidence of remote acceptance.
        state.executemany('INSERT OR IGNORE INTO written_records VALUES (?, ?)',
                          (pending[i][0][:2] for i in range(start, end)))
        save_counts(state, slot, counts, {'retransmitted': retransmitted})

    if send(connection, slot, 'logs', records, on_written=save_written):
        late = 0
        for i in range(start, end):
            key, _ = pending[i]
            if previous_sync is not None and key[2] < previous_sync and not acknowledged(state, key[0]):
                late += 1
            state.execute('INSERT INTO delivered VALUES (?, ?, ?)', key)
            state.execute('DELETE FROM written_records WHERE record_key = ? AND digest = ?', key[:2])
        save_counts(state, slot, counts, {'accepted': end - start, 'late': late})
    elif end - start == 1:
        save_counts(state, slot, counts, {'rejected': 1})
    else:
        # A refused batch may have been partially stored. Only new, unambiguous
        # acknowledgements count. Splitting itself makes new sender attempts.
        middle = (start + end) // 2
        deliver(connection, slot, state, pending, counts, previous_sync, start, middle)
        deliver(connection, slot, state, pending, counts, previous_sync, middle, end)


def report(connection, slot, state, counts):
    totals = dict(state.execute("SELECT outcome, count FROM delivery_totals WHERE slot = ? AND outcome != 'expired'",
                                (slot,)))
    totals['expired'], = state.execute('SELECT count(*) FROM expired_records').fetchone()
    now = str(time.time_ns())
    points = [{'attributes': [attribute('outcome', outcome)], 'timeUnixNano': now,
               'asInt': str(totals.get(outcome, 0))} for outcome in DELIVERY_OUTCOMES]
    if any(counts[outcome] for outcome in ('invalid_identity', 'invalid_role', 'invalid_timestamp')):
        status = 4
    elif counts['rejected']:
        status = 3
    elif counts['expired']:
        status = 2
    else:
        status = int(bool(counts['accepted'] or counts['retransmitted']))
    # Sending an absolute total is idempotent if the Collector processed the report
    # but the acknowledgement was lost. An idle report carries the same totals.
    return send(connection, slot, 'metrics', [
        {'name': 'omp_delivery_records', 'sum': {
            'aggregationTemporality': 2, 'isMonotonic': True, 'dataPoints': points,
        }},
        {'name': 'omp_delivery_last_report_seconds', 'gauge': {
            'dataPoints': [{'timeUnixNano': now, 'asInt': '0'}],
        }},
        {'name': 'omp_delivery_last_report_status', 'gauge': {
            'dataPoints': [{'timeUnixNano': now, 'asInt': str(status)}],
        }},
    ])


def main():
    counts = collections.Counter(dict.fromkeys(DELIVERY_OUTCOMES, 0))
    counts.update(sync_failed=0, failed=0)
    try:
        slot = os.environ.get('OMP_TELEMETRY_SLOT', 'omp_local')
        if slot not in SLOTS:
            counts['failed'] += 1
            return 1
        started = time.time_ns() // 1_000_000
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
            with (contextlib.closing(sqlite3.connect(db_path.as_uri()+'?mode=ro', uri=True)) as stats,
                  contextlib.closing(sqlite3.connect(state_path)) as state, state):
                stats.text_factory = decode_stat_text
                stats.execute('BEGIN')
                source_key, salt = initialize(state, slot)
                parents = main_sessions(stats)
                now = time.time_ns() // 1_000_000
                cutoff = now - RETENTION_MS
                sql = OBSERVATIONS.format(messages=omission_count(stats, 'messages', set(TOKEN_FIELDS) | {'entry_id'}),
                                          tools=omission_count(stats, 'tool_calls', {'tool_call_id', 'tool_name', 'is_error'}))
                previous_sync, = state.execute('SELECT max(started) FROM sync_watermark').fetchone()
                pending = []
                scanned = collections.Counter()
                for row in stats.execute(sql):
                    observed = record(row, parents, state, source_key, salt, scanned)
                    if observed is None:
                        continue
                    kind, timestamp, attributes = observed
                    if timestamp > now:
                        # A future write could move Loki's out-of-order window forward.
                        continue
                    record_key = attributes['record_key']
                    if timestamp < cutoff:
                        if not acknowledged(state, record_key):
                            scanned['expired'] += state.execute(
                                'INSERT OR IGNORE INTO expired_records VALUES (?)', (record_key,)
                            ).rowcount
                        continue
                    # Expiry is recorded for the key, not its current timestamp.
                    if state.execute('SELECT 1 FROM expired_records WHERE record_key = ?', (record_key,)).fetchone():
                        continue
                    digest = hashlib.sha256(json.dumps([kind, timestamp, attributes], sort_keys=True).encode()).digest()
                    key = (record_key, digest, timestamp)
                    if state.execute('SELECT 1 FROM delivered WHERE record_key = ? AND digest = ?', key[:2]).fetchone():
                        continue
                    scanned['dropped_fields'] += row[-1]
                    pending.append((key, envelope(*observed, scanned)))
                    if len(pending) == 256:
                        save_counts(state, slot, counts, scanned)
                        scanned.clear()
                        deliver(connection, slot, state, pending, counts, previous_sync, 0, len(pending))
                        pending.clear()
                save_counts(state, slot, counts, scanned)
                if pending:
                    deliver(connection, slot, state, pending, counts, previous_sync, 0, len(pending))
                state.execute('DELETE FROM sync_watermark')
                state.execute('INSERT INTO sync_watermark VALUES (?)', (max(started, previous_sync or 0),))
                state.commit()
                if not report(connection, slot, state, counts):
                    counts['failed'] += 1
                    return 1
        finally:
            connection.close()
        return int(any(counts[outcome] for outcome in ('rejected', 'invalid_identity', 'invalid_role', 'invalid_timestamp')))
    except (OSError, sqlite3.Error, ValueError, http.client.HTTPException):
        counts['failed'] += 1
        return 1
    finally:
        print(' '.join(f'{key}={value}' for key, value in counts.items()))


if __name__ == '__main__':
    sys.exit(main())
