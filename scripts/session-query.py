#!/usr/bin/env python3
"""Read proxy with bounded queries for the built-in Grafana session and Health panels."""
import collections
import concurrent.futures
import contextlib
import http.client
import itertools
import json
import os
import re
import secrets
import threading
import time
from dataclasses import dataclass, field
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlencode, urlsplit

LEGACY_AGENTS = ('claude_code', 'codex')
AGENTS = (*LEGACY_AGENTS, 'omp')
FIELDS = ('agent', 'client', 'workspace', 'provider', 'model', 'originator', 'session_source', 'source',
          'session', 'session_scope')
READ_PATH = re.compile(r'/loki/api/v1/(?:query(?:_range)?|labels|label/[A-Za-z_][A-Za-z_0-9]*/values|series|index/stats|status/buildinfo)')
OPTION_PATH = re.compile(r'/loki/api/v1/label/(model|provider|source)/values')
OPTION_SELECTOR = re.compile(r'\{llm_dashboard_options="(token_usage|tool_activity|autonomy)", (.+)\}')
VIEW = re.compile(r'\{llm_dashboard_view="([a-z_]+)"\}\s*\|\s*label_format\s+(.+)')
DIRECTIVE = re.compile(r'([a-z_]+)="([A-Za-z0-9._%*+,!()\'~-]*)"')
LEGACY_SCOPE = re.compile(r' \| llmd_scope="([^"]*)" \| llmd_source="([^"]*)"( \| llmd_unscoped="true")?')
LOKI_HOST = os.environ.get('LOKI_HOST', 'loki')
OMP_RECEPTION_VIEW = '{llm_dashboard_view="omp_reception"}'
OMP_SUCCESS_METRIC = 'omp_loki_sent_log_records_total'
OMP_COLLECTOR_JOB = 'otel-collector-internal'
HEALTH_METRICS = ('up', OMP_SUCCESS_METRIC, 'target_info',
                  'omp_delivery_last_report_seconds', 'omp_delivery_last_report_status',
                  'agent_telemetry_reception_total', 'agent_telemetry_reception_start_seconds')
OMP_SCRAPE_GAP_MS = 30_000
OMP_SOURCES = ('omp_local', *(f'omp_local_{n}' for n in range(2, 9)))
ROW_LIMIT = min(5000, int(os.environ.get('SESSION_QUERY_ROW_LIMIT', '5000')))
MAX_RANGE = 30 * 24 * 60 * 60 * 10**9
QUERY_TIMEOUT = 7
TOKEN_FIELDS = ('logical', 'cached', 'uncached', 'output')
ROLES = ('main', 'subagent', 'advisor')
KINDS = ('token_usage', 'tool_activity')
LEGACY_KINDS = (*KINDS, 'session_start', 'approval', 'error')
MAX_BODY = 32 * 1024 * 1024
MAX_QUERY_BYTES = 128 * 1024  # Loki's LogQL expression limit, before URL encoding.
HOUR_NS = 3600 * 10**9
TOOL_COMPLETIONS = {
    'claude_code': re.compile(r'(?:claude_code[.:])?tool_result(?::[A-Za-z0-9_.-]+)?'),
    'codex': re.compile(r'codex[.:]tool_result(?::[A-Za-z0-9_.-]+)?'),
}
NON_COMPLETION = re.compile(
    r'(?:(?:claude_code|codex)[.:])?(?:tool_decision|skill_activated|subagent_started|subagent_completed|'
    r'skill[.:]injected|multi_agent[.:](?:spawn|completed)|approval_request|approval[.:]requested)'
)
CACHE = {}
CACHE_LOCK = threading.Lock()
SLOTS = threading.BoundedSemaphore(6)
SNAPSHOT_PATH = '/snapshot/loki/api/v1/labels'
SNAPSHOT_KEY = re.compile(r'snapshot="([0-9a-f]{48})"')
SESSION_VIEWS = frozenset(('session_bars', 'session_table', 'session_counts', 'session_models'))
SNAPSHOT_LIMIT = 16
SNAPSHOT_TTL = 15 * 60
SNAPSHOT_PREFIX = secrets.token_hex(16)
SNAPSHOT_SERIAL = itertools.count()
SNAPSHOTS = {}


def request(path, deadline, byte_limit=MAX_BODY):
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise TimeoutError
    with upstream(path, remaining) as response:
        body = response.read(byte_limit + 1)
        if time.monotonic() >= deadline:
            raise TimeoutError
        return response.status, body


@contextlib.contextmanager
def upstream(path, timeout):
    connection = http.client.HTTPConnection(LOKI_HOST, 3100, timeout=timeout)
    try:
        connection.request('GET', path)
        yield connection.getresponse()
    finally:
        connection.close()


def option_values(name, kind, directive, parameters):
    end, start = int(parameters['end'][0]), int(parameters['start'][0])
    if not 0 <= start < end:
        raise ValueError
    if end - start > MAX_RANGE:
        return 422, b'{"status":"error","error":"Options range exceeds retention"}'
    filters = dict(options(directive))
    agents = tuple(agent for agent in selected_agents(filters) if name != 'provider' or agent == 'omp')
    values = []
    if agents:
        kind_index = '' if kind == 'autonomy' else ',event_kind=' + literal(kind)
        selector = '{schema_version=~"1|2"' + kind_index + ',' + matcher('agent', agents) + index_client(filters['client']) + '}'
        fields = {'llmd_choice': 'source_key' if name == 'source' else name}
        if filters['workspace']:
            fields['llmd_workspace'] = 'workspace'
        if kind == 'token_usage':
            fields['llmd_usage'] = 'usage_scope'
            boundary = ' | (schema_version="2" or llmd_usage="model_response")'
        elif kind == 'tool_activity':
            boundary = ''
        else:
            # This dashboard also filters legacy API and approval panels.
            boundary = ' | (schema_version="1" or event_kind="tool_activity")'
        selector += extract(fields) + boundary
        if filters['workspace']:
            selector += ' | ' + matcher('llmd_workspace', filters['workspace'])
        choice = '{{ default .agent .llmd_choice }}' if name == 'source' else '{{ default "unknown" .llmd_choice }}'
        # Grafana's label-values request is already aligned to milliseconds.
        # A metric range is (start, end]; evaluating at end - 1ns shifts it to [start, end).
        duration_ms = (end - start + 999_999) // 1_000_000
        query = f'sum by (choice) (count_over_time({selector} | __error__="" | label_format choice=`{choice}` | keep choice [{duration_ms}ms]))'
        path = '/loki/api/v1/query?' + urlencode({'query': query, 'time': end - 1})
        if not SLOTS.acquire(blocking=False):
            return 503, b'{"status":"error","error":"Options query capacity exhausted"}'
        try:
            status, body = request(path, time.monotonic() + QUERY_TIMEOUT)
        finally:
            SLOTS.release()
        if status != 200:
            return status, b'{"status":"error","error":"Loki options unavailable"}'
        if len(body) > MAX_BODY:
            return 502, b'{"status":"error","error":"Loki response size limit exceeded"}'
        values = sorted(sample['metric']['choice'] for sample in json.loads(body)['data']['result'])
    return 200, json.dumps({'status': 'success', 'data': values}).encode()


def options(directive):
    filters = {}
    for token in directive.split(', '):
        match = DIRECTIVE.fullmatch(token)
        if not match or match[1] not in FIELDS or match[1] in filters:
            raise ValueError('不正な絞り込み条件')
        decoded = unquote(match[2], errors='strict')
        # A session and its linked scope are opaque, not multi-choice values.
        if match[1] in ('session', 'session_scope'):
            if len(decoded) > (384 if match[1] == 'session_scope' else 256):
                raise ValueError('絞り込み条件の上限')
            filters[match[1]] = (decoded,) if decoded else ()
            continue
        # Grafana joins multiple choices with commas and may enclose them in braces.
        if decoded.startswith('{') and decoded.endswith('}'):
            decoded = decoded[1:-1]
        values = tuple(decoded.split(','))
        if any(len(value) > 256 for value in values):
            raise ValueError('絞り込み条件の上限')
        filters[match[1]] = () if any(v in ('', '.*', '$__all') for v in values) else values
    return tuple((name, filters.get(name, ())) for name in FIELDS)


def literal(value):
    return json.dumps(value, ensure_ascii=False)


def regex_literal(value):
    return re.sub(r'([\\.^$|?*+()\[\]{}])', r'\\\1', value)


def matcher(label, values, negate=False):
    if len(values) == 1:
        return label + ('!=' if negate else '=') + literal(values[0])
    return label + ('!~' if negate else '=~') + literal('^(?:' + '|'.join(map(regex_literal, values)) + ')$')


def index_client(clients):
    return ',' + matcher('client', clients) if clients else ''


def extract(fields):
    return ' | json ' + ','.join(f'{alias}={literal(path)}' for alias, path in fields.items())


def selection_pipeline(fields, formats):
    return (extract(fields) + ' | __error__=""' +
            (' | label_format ' + ','.join(f'{key}=`{value}`' for key, value in formats.items()) if formats else ''))


def indexed(agent, kinds, clients=()):
    version = '2' if agent == 'omp' else '1'
    return f'{{agent="{agent}",schema_version="{version}",{matcher("event_kind", kinds)}{index_client(clients)}}}'


def session_scope_filters(filters):
    scope = filters['session_scope']
    if not (filters['session'] and scope):
        return filters
    parts = scope[0].split('/', 2)
    if len(parts) != 3 or (parts[2],) != filters['session']:
        return filters
    agent, source, _ = parts
    if (filters['agent'] and agent not in filters['agent']) or (filters['source'] and source not in filters['source']):
        return None
    return dict(filters, agent=(agent,), source=(source,))


def selected_agents(filters):
    return tuple(agent for agent in AGENTS if not filters['agent'] or agent in filters['agent'])


@dataclass
class Selection:
    fields: dict = field(default_factory=dict)
    formats: dict = field(default_factory=dict)
    predicates: list = field(default_factory=list)


def candidate_selection(agent, kind, filters):
    if agent != 'omp' and (filters['provider'] or (filters['source'] and agent not in filters['source'])):
        return None
    selection = Selection()
    if kind == 'token_usage' and agent != 'omp':
        selection.fields['llmd_usage'] = 'usage_scope'
        selection.predicates.append(('llmd_usage', ('model_response',), False))
    body_fields = {'session': 'session_key' if agent == 'omp' else 'session_id', 'source': 'source_key'}
    for name in ('workspace', 'provider', 'model', 'originator', 'session_source', 'source', 'session'):
        if not filters[name] or (name == 'source' and agent != 'omp'):
            continue
        alias = 'llmd_' + name
        selection.fields[alias] = body_fields.get(name, name)
        if name in ('provider', 'model'):
            selection.formats[alias] = f'{{{{ default "unknown" .{alias} }}}}'
        selection.predicates.append((alias, filters[name], False))
    return selection


def selection_query(selector, selection, extra=()):
    if selection.fields:
        selector += selection_pipeline(selection.fields, selection.formats)
        for predicate in selection.predicates:
            selector += ' | ' + matcher(*predicate)
        for stage in extra:
            selector += ' | ' + stage
        selector += ' | drop ' + ','.join(dict.fromkeys((*selection.fields, *selection.formats)))
    return selector


def observation_kinds(agent):
    return KINDS if agent == 'omp' else LEGACY_KINDS


def candidate_selector(agent, kind, clients, selection):
    return selection_query(indexed(agent, observation_kinds(agent) if kind == 'span' else (kind,), clients), selection)


def record_scope(event):
    if identity_gap(event):
        return None
    agent, source, _ = identity(event)
    return source, event['record_key' if agent == 'omp' else 'event_id']


def sequence_scope(event):
    _, source, session = identity(event)
    seq = event.get('seq')
    return (source, session, seq) if event['agent'] == 'omp' and session and seq is not None else None


def scope_matcher(label, tuples, exclude=False):
    # Repeated sources and sessions form shared regex prefixes; every leaf is
    # one source/key or source/session/sequence, never a cross-product.
    prefixes = {}
    for parts in sorted(tuples):
        node = prefixes
        for part in parts:
            node = node.setdefault(part, {})
    def pattern(node):
        branches = [regex_literal(str(part)) + ('/' + pattern(children) if children else '')
                    for part, children in node.items()]
        return '(?:' + '|'.join(branches) + ')' if len(branches) > 1 else branches[0]
    return label + ('!~' if exclude else '=~') + literal('^' + pattern(prefixes) + '$')


def bounded_selectors(scopes, build, reserve=0):
    """Split scoped reads by the final LogQL byte length, including quoting."""
    if not scopes:
        return
    pending = [sorted(scopes)]
    while pending:
        group = pending.pop()
        queries = build(group)
        if all(len(query.encode()) + reserve <= MAX_QUERY_BYTES for query in queries):
            yield queries
        elif len(group) > 1:
            middle = len(group) // 2
            pending.extend((group[middle:], group[:middle]))
        else:
            raise ValueError('LogQL 式長上限')


def audit_fields(agent, group):
    records = [parts[1:] for parts in group if parts[0] == 'record']
    sequences = [parts[1:] for parts in group if parts[0] == 'sequence']
    fields, formats, matchers = {}, {}, []
    if agent != 'omp':
        fields['llmd_record'] = 'event_id'
        matchers.append(matcher('llmd_record', [record for _, record in records]))
    else:
        fields['llmd_source'] = 'source_key'
        if records:
            fields['llmd_record'] = 'record_key'
            formats['llmd_record_scope'] = '{{ .llmd_source }}/{{ .llmd_record }}'
            matchers.append(scope_matcher('llmd_record_scope', records))
        if sequences:
            fields.update(llmd_session='session_key', llmd_seq='seq')
            formats['llmd_seq_scope'] = '{{ .llmd_source }}/{{ .llmd_session }}/{{ .llmd_seq }}'
            matchers.append(scope_matcher('llmd_seq_scope', sequences))
    return fields, formats, '(' + ' or '.join(matchers) + ')'


def audit_queries(agent, kind, clients, selection, scopes):
    # Within the selected period the candidate read already covered its predicate.
    outside = [] if kind == 'span' else [matcher('event_kind', (kind,), True)]
    outside.extend(matcher(label, values, not negate) for label, values, negate in selection.predicates)
    if clients:
        outside.append(matcher('client', clients, True))
    if not outside:
        return ()

    def selector(group):
        fields, formats, scope = audit_fields(agent, group)
        parsed = Selection({**fields, **selection.fields}, {**formats, **selection.formats})
        return (selection_query(indexed(agent, observation_kinds(agent)), parsed, (scope, '(' + ' or '.join(outside) + ')')),)

    return bounded_selectors(scopes, selector)


def history_probes(agent, scopes):
    # Discover hours using compact prefixes. Use exact identities for the
    # log reads so unrelated records sharing a prefix cannot consume the row
    # budget. The exact regex only compiles for hours with possible matches.
    base = indexed(agent, observation_kinds(agent))

    prefixes = {(kind, source, key[:6] if kind == 'record' else f'{key[:8]}/{extra[0]}')
                for kind, source, key, *extra in scopes}

    def selector(group):
        selection = Selection({'llmd_record': 'record_key' if agent == 'omp' else 'event_id'})
        if agent == 'omp':
            selection.fields.update(llmd_source='source_key', llmd_session='session_key', llmd_seq='seq')
        by_source = collections.defaultdict(lambda: collections.defaultdict(list))
        for kind, source, prefix in group:
            by_source[source][kind].append(prefix)
        clauses = []
        for source, keys in by_source.items():
            conditions = []
            for kind, values in keys.items():
                needle = ('(printf "|%s|" (trunc 6 .llmd_record))' if kind == 'record'
                          else '(printf "|%s/%s|" (trunc 8 .llmd_session) .llmd_seq)')
                entries = literal('|' + '|'.join(values) + '|')
                conditions.append(f'(contains {needle} {entries})')
            matches = conditions[0] if len(conditions) == 1 else '(or ' + ' '.join(conditions) + ')'
            if agent == 'omp':
                matches = f'(and (eq .llmd_source {literal(source)}) {matches})'
            clauses.append(matches)
        expression = clauses[0] if len(clauses) == 1 else '(or ' + ' '.join(clauses) + ')'
        selection.formats['llmd_history'] = '{{ if ' + expression + ' }}true{{ end }}'
        return (selection_query(base, selection, ('llmd_history="true"',)),)

    return bounded_selectors(prefixes, selector, len(history_query('', MAX_RANGE // 1_000_000 + 2)))


def span_selection(agent):
    fields = {'llmd_session': 'session_key' if agent == 'omp' else 'session_id'}
    if agent == 'omp':
        fields['llmd_source'] = 'source_key'
        return Selection(fields, {'llmd_session_scope': '{{ .llmd_source }}/{{ .llmd_session }}'})
    return Selection(fields)


def span_match(agent, sessions, exclude=False):
    if agent == 'omp':
        return scope_matcher('llmd_session_scope', sessions, exclude)
    return matcher('llmd_session', [session for _, session in sessions], exclude)


def session_span_queries(agent, sessions):
    return bounded_selectors(sessions, lambda group: (
        selection_query(indexed(agent, observation_kinds(agent)), span_selection(agent), (span_match(agent, group),)),
    ))


def span_audit_queries(agent, sessions, scopes):
    base = indexed(agent, observation_kinds(agent))
    selection = span_selection(agent)
    outside = span_match(agent, sessions, exclude=True)

    def selector(group):
        fields, formats, matched = audit_fields(agent, group)
        parsed = Selection({**selection.fields, **fields}, {**selection.formats, **formats})
        return (selection_query(base, parsed, (outside, matched)),)

    return bounded_selectors(scopes, selector)


@dataclass
class ScanBudget:
    deadline: float
    rows: int = ROW_LIMIT
    bytes: int = MAX_BODY


def fetch(selector, start, end, budget, *, candidate=False, control=False):
    if budget.bytes <= 0:
        return [], '応答サイズ上限'
    if budget.rows <= 0 and not control:
        return [], f'ログ行数上限 ({ROW_LIMIT})'
    limit = 1 if control else budget.rows
    url = '/loki/api/v1/query_range?' + urlencode({'query': selector, 'start': start, 'end': end,
                                                   'limit': limit, 'direction': 'forward'})
    try:
        status, body = request(url, budget.deadline, budget.bytes)
        if status != 200:
            return [], f'Loki HTTP {status}'
        budget.bytes -= len(body)
        if budget.bytes < 0:
            return [], '応答サイズ上限'
        data = json.loads(body)
        if data['status'] != 'success' or data['data']['resultType'] != 'streams':
            return [], 'Loki 応答エラー'
        events = []
        count = 0
        for stream in data['data']['result']:
            labels = stream['stream']
            count += len(stream['values'])
            for timestamp, line, *_ in stream['values']:
                stamp = int(timestamp)
                if start <= stamp < end:
                    if control:
                        return True, ''
                    event = json.loads(line)
                    event['time'] = stamp
                    event['agent'] = labels['agent']
                    event['client'] = labels.get('client', '')
                    event['event_kind'] = labels['event_kind']
                    event['candidate'] = candidate
                    if event['event_kind'] == 'tool_activity' and 'tool_category' not in event:
                        event['tool_category'] = labels.get('tool_category', 'unknown')
                    events.append(event)
        budget.rows -= count
        return events, f'ログ行数上限 ({ROW_LIMIT})' if not control and budget.rows <= 0 else ''
    except (OSError, http.client.HTTPException, ValueError, KeyError, TypeError):
        return [], 'Loki 問い合わせ失敗またはタイムアウト'


def history_query(selector, duration_ms):
    bucket = ' | label_format llmd_hour=`{{ div (int (unixEpochNanos (__timestamp__))) 3600000000000 }}`'
    return f'sum by (llmd_hour) (count_over_time({selector}{bucket} | __error__="" [{duration_ms}ms]))'


def history_hours(coarse, start, end, budget):
    # One metric step in a range query avoids Loki splitting an instant
    # metric's entire lookback. Screen only for hours, then read records in
    # those hours. Round outward for Loki's metric clock and enforce the
    # exact half-open interval when fetching the evidence.
    ms = 1_000_000
    evaluation = ((end + ms - 1) // ms) * ms
    duration = evaluation // ms - start // ms + 1
    path = '/loki/api/v1/query_range?' + urlencode({'query': history_query(coarse, duration),
                                                   'start': evaluation, 'end': evaluation, 'step': '0.001'})
    if budget.bytes <= 0:
        return [], '応答サイズ上限'
    try:
        status, body = request(path, budget.deadline, budget.bytes)
        if status != 200:
            return [], f'Loki HTTP {status}'
        budget.bytes -= len(body)
        if budget.bytes < 0:
            return [], '応答サイズ上限'
        data = json.loads(body)
        if data['status'] != 'success' or data['data']['resultType'] != 'matrix':
            return [], 'Loki 応答エラー'
        return [int(sample['metric']['llmd_hour']) for sample in data['data']['result']], ''
    except (OSError, http.client.HTTPException, ValueError, KeyError, TypeError):
        return [], 'Loki 問い合わせ失敗またはタイムアウト'


def fetch_history(identity_scopes, start, end, budget):
    agent, scopes = identity_scopes
    hours = set()
    for coarse, in history_probes(agent, scopes):
        possible, reason = history_hours(coarse, start, end, budget)
        if reason:
            return [], reason
        hours.update(possible)
    ranges = []
    for hour in sorted(hours):
        first, last = max(start, hour * HOUR_NS), min(end, (hour + 1) * HOUR_NS)
        if first < last:
            if ranges and ranges[-1][1] == first:
                ranges[-1] = (ranges[-1][0], last)
            else:
                ranges.append((first, last))
    if not ranges:
        return [], ''

    def exact_query(group):
        fields, formats, scope = audit_fields(agent, group)
        return (selection_query(indexed(agent, observation_kinds(agent)), Selection(fields, formats), (scope,)),)

    records = []
    for exact, in bounded_selectors(scopes, exact_query):
        for first, last in ranges:
            additional, reason = fetch(exact, first, last, budget)
            records.extend(additional)
            if reason:
                return records, reason
    return records, ''


@dataclass
class Observation:
    events: list = field(default_factory=list)
    span: list = field(default_factory=list)
    span_errors: list = field(default_factory=list)
    received: bool = False
    errors: list = field(default_factory=list)


def append_reads(errors, budget, reads, events, context, *, candidates=False):
    try:
        for read, selector, start, end in reads:
            if start < end:
                if candidates:
                    additional, reason = fetch(selector, start, end, budget, candidate=True)
                else:
                    additional, reason = read(selector, start, end, budget)
                events.extend(additional)
                if reason:
                    errors.append(context + ': ' + reason)
                    return
    except ValueError as error:
        errors.append(context + ': ' + str(error))


def record_scopes(events):
    scopes = set()
    for event in events:
        if scope := record_scope(event):
            scopes.add(('record', *scope))
        if scope := sequence_scope(event):
            scopes.add(('sequence', *scope))
    return scopes


def audit_observations(agent, kind, selection, clients, scopes, start, end, history_start, history_end,
                       budget, events, errors):
    if not scopes:
        return
    in_period = ((fetch, query, start, end) for query, in audit_queries(agent, kind, clients, selection, scopes))
    append_reads(errors, budget, in_period, events, '衝突の照合')
    if not errors:
        history_reads = ((fetch_history, (agent, scopes), history_start, start),
                         (fetch_history, (agent, scopes), end, history_end))
        append_reads(errors, budget, history_reads, events, '衝突の照合')


def observe(agent, start, end, filters, kind, deadline, history_start, history_end):
    result = Observation()
    budget = ScanBudget(deadline)
    clients = filters['client']
    if selection := candidate_selection(agent, kind, filters):
        selector = candidate_selector(agent, kind, clients, selection)
        result.events, reason = fetch(selector, start, end, budget, candidate=True)
        if reason:
            result.errors.append(reason)
    if result.events:
        result.received = True
        if not result.errors:
            scopes = record_scopes(result.events)
            audit_observations(agent, kind, selection, clients, scopes, start, end, history_start, history_end,
                               budget, result.events, result.errors)
            if kind == 'token_usage' and not result.errors:
                sessions = {key[1:] for event in result.events if event['candidate'] and (key := identity(event))[2]}
                span_reads = ((fetch, query, start, end) for query, in session_span_queries(agent, sessions))
                append_reads(result.span_errors, budget, span_reads, result.span, '観測時刻', candidates=True)
                if result.span and not result.span_errors:
                    span_scopes = record_scopes(result.span)
                    # Only evidence outside these same session scopes is absent.
                    outside = ((fetch, query, start, end) for query, in span_audit_queries(agent, sessions, span_scopes))
                    append_reads(result.span_errors, budget, outside, result.span, '観測時刻の衝突の照合')
                    if not result.span_errors:
                        span_scopes.difference_update(scopes)
                        history = ((fetch_history, (agent, span_scopes), history_start, start),
                                   (fetch_history, (agent, span_scopes), end, history_end))
                        append_reads(result.span_errors, budget, history, result.span, '観測時刻の衝突の照合')
    elif not result.errors:
        unfiltered = dict.fromkeys(FIELDS, ())
        control = candidate_selector(agent, kind, (), candidate_selection(agent, kind, unfiltered))
        received, reason = fetch(control, start, end, budget, control=True)
        result.received = bool(received)
        if reason:
            result.errors.append('受信の確認: ' + reason)
        elif (received and kind == 'token_usage' and selection is not None and filters['session']
              and (filters['model'] or filters['provider'])):
            # A specifically selected session can have disputed membership
            # even when none of its responses match the selected model.
            unfiltered.update(session=filters['session'], source=filters['source'])
            span_selection = candidate_selection(agent, 'span', unfiltered)
            selector = candidate_selector(agent, 'span', (), span_selection)
            span_reads = ((fetch, selector, start, end),)
            append_reads(result.span_errors, budget, span_reads, result.span, '所属の照合', candidates=True)
            if result.span and not result.span_errors:
                audit_observations(agent, 'span', span_selection, (), record_scopes(result.span),
                                   start, end, history_start, history_end, budget, result.span, result.span_errors)
            result.errors.extend(result.span_errors)
    return result


def observations(start, end, filters, kind, deadline, history_start, history_end):
    agents = selected_agents(filters)
    if not agents:
        return {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(agents)) as pool:
        return dict(zip(agents, pool.map(
            lambda agent: observe(agent, start, end, filters, kind, deadline, history_start, history_end), agents)))


def identity(event):
    agent = event['agent']
    if agent == 'omp':
        return agent, event.get('source_key', ''), event.get('session_key')
    return agent, agent, event.get('session_id')


def no_observation(result):
    return '条件の不一致' if result.received else '未受信'


def observation_fields(event, updates=()):
    return {key: value for key, value in event.items()
            if key not in ('candidate', 'record_digest', 'observed_at') and key not in updates}


def merge_omp_lifecycle(records, sessions):
    """Join independently observed parent and completion facts, without choosing conflicting facts."""
    attribution = ('session_key', 'attribution', 'seq')
    outcome = ('success', 'outcome_state') if records[0]['event_kind'] == 'tool_activity' else ()
    fixed = observation_fields(records[0], (*attribution, *outcome))
    if any(observation_fields(event, (*attribution, *outcome)) != fixed for event in records[1:]):
        return records

    parents = {(event['session_key'], event['seq']) for event in records if event.get('session_key')}
    outcomes = {event['success'] for event in records if outcome and type(event.get('success')) is bool}
    if len(parents) > 1 or len(outcomes) > 1 or (
            not parents and len({event['seq'] for event in records}) > 1):
        return records

    merged = dict(records[0])
    if parents:
        merged['session_key'], merged['seq'] = parents.pop()
        merged['attribution'] = 'observed'
    if outcomes:
        merged['success'] = outcomes.pop()
        merged['outcome_state'] = 'observed'
    merged['candidate'] = (any(event['candidate'] for event in records)
                           and (not sessions or merged.get('session_key') in sessions))
    return (merged,)


def unique(events, sessions=()):
    by_record = collections.defaultdict(dict)
    by_sequence = collections.defaultdict(set)
    for index, event in enumerate(events):
        agent = event['agent']
        key = record_scope(event) or ('', index)
        if seq := sequence_scope(event):
            by_sequence[seq].add(key)
        if agent == 'omp' and event.get('record_digest'):
            signature = (event['time'], event['record_digest'])
        else:
            # Legacy copies can arrive at different times, but their recorded occurrence must agree.
            signature = json.dumps(observation_fields(event, ('time',) if agent != 'omp' else ()),
                                   sort_keys=True)
        # Candidates precede evidence; an audit copy cannot add membership.
        by_record[key].setdefault(signature, event)
    collided = {key for values in by_sequence.values() if len(values) > 1 for key in values}
    for key, copies in by_record.items():
        records = tuple(copies.values())
        if records[0]['agent'] == 'omp' and len(records) > 1:
            records = merge_omp_lifecycle(records, sessions)
        yield records, key in collided


def token_parts(event):
    logical = event.get('logical_input_tokens')
    cached = event.get('cache_read_tokens' if event['agent'] == 'omp' else 'cached_input_tokens')
    output = event.get('output_tokens')
    if event['agent'] == 'omp' and event.get('usage_state') != 'observed':
        return None, cached, None, output
    if logical is not None and cached is not None and 0 <= cached <= logical:
        uncached = logical - cached
    else:
        uncached = event.get('uncached_input_tokens') if event['agent'] == 'claude_code' else None
    return logical, cached, uncached, output


def distinct_prefixes(values):
    values = sorted(set(values))
    def shared(a, b):
        length = 0
        for left, right in zip(a, b):
            if left != right:
                break
            length += 1
        return length
    return {value: value[:max(8, shared(value, values[i-1]) + 1 if i else 0,
                               shared(value, values[i+1]) + 1 if i+1 < len(values) else 0)]
            for i, value in enumerate(values)}


def session_labels(keys):
    abbreviated = collections.defaultdict(list)
    for key in keys:
        _, source, session = key
        abbreviated[source[:8], session[:8]].append(key)
    labels = {}
    for (source_prefix, session_prefix), collisions in abbreviated.items():
        if len(collisions) == 1:
            key, = collisions
            labels[key] = (source_prefix if key[0] == 'omp' else key[1], session_prefix)
            continue
        by_source = collections.defaultdict(list)
        for agent, source, session in collisions:
            by_source[agent, source].append(session)
        source_labels = distinct_prefixes(source for _, source in by_source)
        for (agent, source), sessions in by_source.items():
            source_name = source_labels[source] if agent == 'omp' else source
            for session, name in distinct_prefixes(sessions).items():
                labels[agent, source, session] = (source_name, name)
    return labels


def session_link_values(start, end, filters, agent, source, session, *, detail=False):
    values = [('from', start // 1_000_000), ('to', end // 1_000_000), ('var-session', session)]
    kept = ('client', 'workspace', 'provider', 'model', 'originator', 'session_source')
    if detail:
        # Returning from the detail keeps the session condition. Clearing that
        # condition must also release the source picked by the link.
        values.extend((('viewPanel', 'panel-21'), ('var-session_scope', f'{agent}/{source}/{session}')))
        kept += ('agent', 'source')
    else:
        values.extend((('var-agent', agent), ('var-source', source)))
    values.extend((f'var-{name}', value) for name in kept for value in filters[name])
    return values


def agreement(values, disagree=None):
    values = iter(values)
    first = next(values)
    return first if all(value == first for value in values) else disagree


def identity_gap(event):
    agent = event['agent']
    if not event.get('record_key' if agent == 'omp' else 'event_id'):
        return '記録キー未観測'
    if agent == 'omp':
        return ''
    basis = event.get('event_id_basis')
    if basis == 'derived':
        return '推定した記録キー'
    # Fallback hashes are partial, but other missing observations can also
    # cause partial normalization of a native legacy identifier.
    if event.get('normalization_status') == 'complete':
        return ''
    return '記録キーの由来不明'


def model_pair(event):
    provider = (event.get('provider') or 'unknown') if event['agent'] == 'omp' else '取得非対応'
    return provider, event.get('model') or 'unknown'


@dataclass
class Response:
    parts: tuple
    role: str | None
    included: bool
    conflict: bool
    identity_gap: str
    pair: tuple
    time_conflict: bool
    membership_unknown: bool
    attribution_conflict: bool


def occurrence(event):
    # Legacy normalization writes zero when the occurrence time is missing.
    return event['time'] if event['agent'] == 'omp' else event.get('event_timestamp') or None


def reconciled_model_pair(copies):
    return tuple(agreement(values, '競合') for values in zip(*(model_pair(event) for event in copies)))


def visible_response(event, filters):
    return (event['candidate'] and event['event_kind'] == 'token_usage'
            and (event['agent'] == 'omp' or event.get('usage_scope') == 'model_response')
            and all(not filters[name] or event.get(name, '') in filters[name]
                    for name in ('client', 'workspace', 'originator', 'session_source')))


def token_groups(results, filters, model_selected):
    groups = collections.defaultdict(list)
    spans = {}
    unattributed = 0
    sessions = filters['session']
    for agent, result in results.items():
        selected_keys = set() if model_selected else None
        for copies, sequence_conflict in unique(result.events, sessions):
            candidates = [event for event in copies if event['candidate'] and event['event_kind'] == 'token_usage']
            if not candidates:
                continue
            if selected_keys is not None:
                selected_keys.add(record_scope(candidates[0]))
            all_selected = len(candidates) == len(copies)
            session_keys = {identity(event) for event in candidates}
            if all_selected and all(not key[2] for key in session_keys):
                unattributed += 1
            attribution_conflict = any(identity(event) not in session_keys for event in copies) or len(session_keys) > 1
            occurrence_times = {stamp for event in copies if (stamp := occurrence(event)) is not None}
            time_conflict = len(occurrence_times) > 1
            pair = reconciled_model_pair(copies)
            membership_unknown = '競合' in pair
            included = all_selected and not (sequence_conflict or attribution_conflict or time_conflict
                                             or (model_selected and membership_unknown))
            parts = tuple(map(agreement, zip(*(token_parts(event) for event in copies)))) if included else (None,) * len(TOKEN_FIELDS)
            role = agreement(event.get('agent_role') for event in copies) if included else None
            gap = next((gap for event in copies if (gap := identity_gap(event))), '')
            for key in session_keys:
                if key[2]:
                    groups[key].append(Response(parts, role, included,
                                                sequence_conflict or len(copies) > 1, gap, pair,
                                                time_conflict, membership_unknown, attribution_conflict))

        if result.errors or result.span_errors:
            continue
        spans[agent] = span = collections.defaultdict(SessionSpan)
        for copies, _ in span_records(result, sessions):
            collect_span(span, copies)
            # Include disputed model membership from the same session's
            # reconciled records even if none of their variants matched.
            if selected_keys is None or len(copies) < 2 or record_scope(copies[0]) in selected_keys:
                continue
            pair = reconciled_model_pair(copies)
            if '競合' not in pair:
                continue
            for key in {identity(event) for event in copies if visible_response(event, filters)}:
                if key[2] and (key in groups or sessions):
                    groups[key].append(Response((None,) * len(TOKEN_FIELDS), None, False, True, '', pair,
                                                False, True, False))

    return groups, spans, unattributed


@dataclass
class SessionSpan:
    first: int | None = None
    last: int | None = None
    count: int = 0
    attribution_conflicts: int = 0


def span_records(result, sessions):
    # In a Tokens query, the span's unfiltered candidates must come before
    # audit copies of the very same record, which cannot add membership.
    return unique(itertools.chain(result.span, result.events), sessions)


def collect_span(spans, copies):
    if any(identity_gap(event) for event in copies):
        return
    candidates = [event for event in copies if event['candidate']]
    keys = {key for event in candidates if (key := identity(event))[2]}
    if not keys:
        return
    if len(keys) != 1 or any(identity(event) not in keys for event in copies):
        for key in keys:
            spans[key].attribution_conflicts += 1
        return
    span = spans[next(iter(keys))]
    times = {stamp for event in copies if (stamp := occurrence(event)) is not None}
    if len(times) > 1:
        return
    stamp = (next(iter(times)) if times else candidates[0]['time']) // 1_000_000
    span.first = min(span.first, stamp) if span.first is not None else stamp
    span.last = max(span.last, stamp) if span.last is not None else stamp
    span.count += 1


def session_spans(result, sessions):
    spans = collections.defaultdict(SessionSpan)
    for copies, _ in span_records(result, sessions):
        collect_span(spans, copies)
    return spans


def span_columns(span, incomplete=False):
    if incomplete:
        return dict(first_seen=None, last_seen=None, time_observed=None, span_status='取得分・未照合',
                    terminal_times='未計測', span_attribution_conflicts=None)
    return dict(first_seen=span.first, last_seen=span.last, time_observed=span.count,
                span_status='期間内の観測分' if span.count else '判定不能',
                terminal_times='未計測', span_attribution_conflicts=span.attribution_conflicts)


def summarize_tokens(records, agent, *, model_selected=False, incomplete=False, membership_incomplete=False):
    included = [record for record in records if record.included and not record.identity_gap] if not incomplete else []
    responses = len(included)
    complete_count = sum(None not in record.parts[:3] for record in included)
    observed = complete_count == responses and bool(responses)
    time_conflicts = sum(record.time_conflict for record in records)
    membership_unknown = sum(record.membership_unknown for record in records)
    attribution_conflicts = sum(record.attribution_conflict for record in records)
    identity_unconfirmed = sum(bool(record.identity_gap) for record in records)
    reference_count = None if membership_incomplete else sum(
        incomplete or not record.included or bool(record.identity_gap) or record.conflict or None in record.parts
        for record in records)
    reasons = []
    if incomplete:
        reasons.append(f'未照合 {len(records)}件')
    if membership_incomplete:
        reasons.append('所属の照合：取得分（参考件数は不明）')
    if time_conflicts:
        reasons.append(f'発生時刻の競合 {time_conflicts}件（正しい日は未計測）')
    if membership_unknown:
        reasons.append(f'所属不明 {membership_unknown}件')
    if attribution_conflicts:
        reasons.append(f'帰属競合 {attribution_conflicts}件')
    if identity_unconfirmed:
        reasons.append(f'同一性未確認 {identity_unconfirmed}件')
    if any(record.conflict and not (record.time_conflict or record.membership_unknown
                                   or record.attribution_conflict) for record in records):
        reasons.append('競合')
    if any(record.included and None in record.parts[:3] for record in records):
        reasons.append('入力欠損')
    if any(record.included and not record.conflict and record.parts[3] is None for record in records):
        reasons.append('出力欠損')
    totals = {}
    for index, name in enumerate(TOKEN_FIELDS):
        known = [record.parts[index] for record in included if record.parts[index] is not None]
        totals[name] = sum(known) if known else None
        totals[name + '_observed'] = len(known) if responses else None
    denominator = totals['logical'] if observed else None
    if observed and not denominator:
        reasons.append('分母ゼロ')
    roles = {}
    known_roles = agent != 'omp' or all(record.role in ROLES for record in included)
    if agent == 'omp':
        if not known_roles and '競合' not in reasons:
            reasons.append('役割不明')
        for role in ROLES:
            values = [record.parts[2] for record in included if record.role == role and record.parts[2] is not None]
            roles[role] = sum(values) if values or (known_roles and observed) else None
            roles[role + '_observed'] = len(values) if responses else None
    eligible_count = len(records) - (membership_unknown if model_selected else 0)
    input_breakdown_complete = (not incomplete and bool(eligible_count)
                                and all(record.included and None not in record.parts[:3] for record in records
                                        if not (model_selected and record.membership_unknown)))
    rankable = observed and responses == eligible_count
    return dict(**totals, **roles, responses=responses or None, observed=complete_count if responses else None,
                input_breakdown_complete=input_breakdown_complete,
                reference_count=reference_count, time_conflicts=time_conflicts,
                membership_unknown=membership_unknown if membership_unknown or not membership_incomplete else None,
                attribution_conflicts=attribution_conflicts, identity_unconfirmed=identity_unconfirmed,
                rate_scope=f'所属不明 {membership_unknown}件を除く' if model_selected and membership_unknown and responses else None,
                cache_ratio=totals['cached'] / denominator if denominator else None,
                coverage=complete_count / responses if responses else None,
                missing_reason='、'.join(reasons) or 'なし', complete=rankable and known_roles), rankable


def tokens_rows(results, filters, errors, start, end, *, scope_mismatch=False):
    model_selected = bool(filters['provider'] or filters['model'])
    groups, spans, unattributed = token_groups(results, filters, model_selected)
    names = session_labels(groups)
    summaries = []
    model_rows = []
    scope = '取得分' if errors else '選択モデルの応答分' if model_selected else '期間内の観測分'
    for (agent, source, session), records in groups.items():
        source_display, session_display = names[agent, source, session]
        base = dict(agent=agent, source=source, source_display=source_display,
                    session_key=session, session=session_display, scope=scope)
        result = results[agent]
        incomplete = bool(result.errors)
        membership_incomplete = model_selected and bool(result.span_errors)
        summary, rankable = summarize_tokens(records, agent, model_selected=model_selected, incomplete=incomplete,
                                             membership_incomplete=membership_incomplete)
        if not errors and model_selected and summary['membership_unknown'] and not summary['responses']:
            base['scope'] = '参考'
        span = spans.get(agent)
        summary.update(span_columns(span[agent, source, session] if span is not None else None,
                                    incomplete=span is None))
        params = session_link_values(start, end, filters, agent, source, session)
        detail = session_link_values(start, end, filters, agent, source, session, detail=True)
        summaries.append((dict(**base, **summary, model_breakdown='内訳',
                               action_url='/d/agent-comparison-investigation-editing?' + urlencode(params),
                               model_url='/d/agent-comparison-tokens-cache?' + urlencode(detail)),
                          rankable))
        if filters['session'] and len(groups) == 1:
            by_pair = collections.defaultdict(list)
            for record in records:
                if not record.membership_unknown:
                    by_pair[record.pair].append(record)
            for (provider, model), response_set in sorted(by_pair.items()):
                pair_summary, _ = summarize_tokens(response_set, agent, model_selected=True, incomplete=incomplete,
                                                   membership_incomplete=membership_incomplete)
                unknown_count = summary['membership_unknown']
                if unknown_count and pair_summary['responses']:
                    pair_summary['rate_scope'] = f'所属不明 {unknown_count}件を除く'
                model_rows.append(dict(**base, **pair_summary, provider=provider, model=model))
            if summary['membership_unknown']:
                count = summary['membership_unknown']
                reason = f'所属不明 {count}件'
                if membership_incomplete:
                    reason += '（確認できた分。参考件数は不明）'
                model_rows.append({**base, 'scope': '参考', 'reference_count': None if membership_incomplete else count,
                                   'missing_reason': reason})
    summaries.sort(key=lambda item: (not item[0]['input_breakdown_complete'], item[0]['uncached'] is None,
                                     -(item[0]['uncached'] or 0), item[0]['source'], item[0]['session_key']))
    rows = [row for row, _ in summaries]
    for order, row in enumerate(rows):
        row['order'] = order
    ranked = sum(rankable for _, rankable in summaries)
    missing = sum(not row['input_breakdown_complete'] for row in rows)
    unverified = len(rows) - ranked - missing
    bars = [] if errors else [dict(row, bar_label=f"{row['session']} ({row['source_display']})")
                              for row in itertools.islice((row for row, rankable in summaries if rankable), 10)]
    if errors:
        state = '取得分: ' + '、'.join(errors)
    elif not rows:
        state = 'セッションキー未観測' if unattributed else (
            '条件の不一致' if scope_mismatch or any(result.received for result in results.values()) else '未受信')
    else:
        state = '期間内の観測分' if ranked else '内訳のそろうセッションなし'
    table_summary = f'表：取得分 {len(rows)}、対象不明' if errors else f'表：対象{len(rows)}' if rows else '表：対象0件'
    bar_summary = ('棒：全体順位は不明、内訳欠損は不明（取得分）' if errors else
                   f'棒：表示{len(bars)}／順位対象{ranked}、内訳欠損{missing}、順位対象外（キー未確認）{unverified}')
    counts = {'state': state, 'unattributed': None if errors else unattributed,
              'ranked_count': None if errors else ranked, 'missing_count': None if errors else missing,
              'unverified_count': None if errors else unverified, 'total_count': None if errors else len(rows),
              'bar_summary': bar_summary, 'table_summary': table_summary,
              'session_filter': 'セッションで絞り込み中' if filters['session'] else ''}
    return {'session_table': rows, 'session_bars': bars, 'session_counts': [counts], 'session_models': model_rows}


def completion(event):
    if event['event_kind'] != 'tool_activity':
        return False
    if event['agent'] == 'omp':
        return True
    source_event = event.get('source_event') or ''
    if TOOL_COMPLETIONS[event['agent']].fullmatch(source_event):
        return True
    return False if NON_COMPLETION.fullmatch(source_event) else None


def tool_observations(events, sessions, start, end, model_selected):
    records = []
    uncertain = collections.Counter()
    for copies, sequence_conflict in unique(events, sessions):
        if not any(event['candidate'] and event['event_kind'] == 'tool_activity' for event in copies):
            continue
        statuses = {completion(event) for event in copies}
        if statuses == {False}:
            continue
        labels = {identity(event) for event in copies}
        if len(labels) != 1:
            uncertain['attribution'] += 1
            continue
        if statuses != {True}:
            uncertain['completion'] += 1
            continue
        if sequence_conflict or any(identity_gap(event) for event in copies):
            uncertain['identity'] += 1
            continue
        if model_selected and len(copies) > 1 and '競合' in reconciled_model_pair(copies):
            uncertain['membership'] += 1
            continue
        times = {stamp for event in copies if (stamp := occurrence(event)) is not None}
        if len(times) > 1:
            uncertain['time'] += 1
            # The competing time must not change whether this completion
            # belongs to the selected period.
            if not all(start <= stamp < end for stamp in times):
                continue
        record = dict(copies[0])
        record['time'] = (next(iter(times)) if len(times) == 1 else None if times else record['time'])
        for field in ('operation', 'tool_category', 'detection_source', 'reference_confidence'):
            record[field] = agreement((event.get(field) or 'unknown' for event in copies), 'unknown')
        successes = {event['success'] for event in copies if type(event.get('success')) is bool}
        record['success'] = next(iter(successes)) if len(successes) == 1 else None
        for field in ('file_path', 'target_paths', 'path_scope', 'workspace', 'workspace_basis'):
            record[field] = agreement(event.get(field) for event in copies)
        records.append(record)
    return records, uncertain


def legacy_action_counts(records, agent):
    counts = collections.Counter()
    files = collections.defaultdict(set)
    for event in records:
        operation = event['operation']
        if operation in ('search', 'write'):
            counts[f'{operation}_{agent}'] += 1
        if operation not in ('read', 'search'):
            continue
        if (session := event.get('session_id')) and (path := event['file_path']):
            # Relative paths represented from different roots can identify the
            # same file only if one sequence of path components ends in the other.
            # Reverse the components so possible aliases form adjacent prefixes.
            suffix = '/'.join(part for part in reversed(path.split('/')) if part not in ('', '.'))
            if suffix:
                files[session].add(suffix + '/')
        if event['path_scope'] == 'external':
            counts[f'external_{agent}'] += 1
        if (confidence := event['reference_confidence']) in ('exact', 'heuristic'):
            counts[f'confidence_{agent}_{confidence}'] += 1
    if files:
        counts[f'unique_{agent}'] = sum(
            1 + sum(not longer.startswith(shorter) for shorter, longer in itertools.pairwise(sorted(paths)))
            for paths in files.values()
        )
    return counts


def tool_views(results, errors, filters, start, end):
    model_selected = bool(filters['provider'] or filters['model'])
    views = {name: {} for name in ('tool_reference', 'tool_coverage', 'tool_reread', 'tool_failure', 'tool_action_counts')}
    rows = []
    for agent, result in results.items():
        partial = bool(errors or result.errors)
        # A partial model query cannot establish which completions belong to its selected model.
        if partial and model_selected:
            records, uncertain = (), {}
        else:
            records, uncertain = tool_observations(result.events, filters['session'], start, end, model_selected)
        if agent == 'omp':
            views['tool_action_counts']['unique_omp'] = '取得非対応'
        elif not partial and records:
            views['tool_action_counts'].update(legacy_action_counts(records, agent))
        references = sum(event.get('operation') in ('read', 'search', 'grep', 'glob') for event in records)
        observed = sum(type(event.get('success')) is bool for event in records)
        failed = sum(event.get('success') is False for event in records)
        rate = f'{failed/observed:.1%}' if observed else '分母ゼロ' if records else '確定した完了なし'
        column = f'value_{agent}'
        no_results = ('参考のみ' if uncertain else '完了なし' if any(event['candidate'] for event in result.events)
                      else no_observation(result))
        views['tool_reference'][column] = (f'取得分 {references}' if records else '取得分・不明') if partial else (
            str(references) if records else no_results)
        if agent == 'omp':
            coverage = reread = '取得非対応'
        elif partial:
            coverage = reread = '取得分・不明'
        elif not records:
            coverage = reread = no_results
        else:
            reads = [event for event in records if event.get('operation') == 'read']
            confirmed = sum(bool((event.get('file_path') or event.get('target_paths'))
                                 and event.get('reference_confidence') == 'exact'
                                 and event.get('workspace')
                                 and event.get('workspace_basis') in ('repo', 'cwd')) for event in reads)
            coverage = f'{confirmed/len(reads):.1%}' if reads else '分母ゼロ'
            # A root basename and a relative path cannot prove equality.
            reread = '不明' if reads else '分母ゼロ'
        views['tool_coverage'][column] = coverage
        views['tool_reread'][column] = reread
        if partial:
            views['tool_failure'][column] = '取得分・不明'
        elif records or uncertain:
            if observed:
                rate = f'{rate}（失敗 {failed}／分母 {observed}）'
            detail = (f'{rate} / 成否不明 {len(records)-observed}件'
                      f' / 完了か判別できない {uncertain["completion"]}件'
                      f' / 同一性未確認 {uncertain["identity"]}件 / 帰属競合 {uncertain["attribution"]}件')
            if uncertain['time']:
                detail += f' / 発生時刻の競合 {uncertain["time"]}件'
            if uncertain['membership']:
                detail += f' / 所属不明 {uncertain["membership"]}件を除く'
            views['tool_failure'][column] = detail
        else:
            views['tool_failure'][column] = no_results
        for event in records:
            ok = event.get('success')
            rows.append(dict(time=event['time'], agent=agent, operation=event.get('operation','unknown'),
                             category=event.get('tool_category','unknown'),
                             detection=(event['detection_source'] if event['detection_source'] != 'unknown'
                                        else event['reference_confidence']),
                             outcome='成功' if ok is True else '失敗' if ok is False else '不明',
                             scope='取得分' if partial else '期間内の観測分'))
    rows.sort(key=lambda row: (row['time'] is None, row['time'], row['agent'], row['operation']))
    for order, row in enumerate(rows):
        if row['time'] is not None:
            row['time'] //= 1_000_000
        row['order'] = order
    return {**{name: [row] for name, row in views.items()}, 'tool_sequence': rows}


def query_window(start, end, now):
    # Grafana resolves "now" before submitting, at millisecond precision.
    # Allow that in-flight clock difference, not an arbitrary historical end.
    anchor = end if now - QUERY_TIMEOUT * 10**9 <= end <= now else now
    cutoff = anchor - MAX_RANGE
    return max(start, cutoff), cutoff


def project(results, filters, errors, start, end, kind):
    if kind == 'tool_activity':
        return tool_views(results, errors, filters, start, end)
    if kind == 'span':
        rows = []
        for agent, result in results.items():
            if errors or result.errors:
                rows.append({'agent': agent, **span_columns(None, incomplete=True)})
            else:
                for span in session_spans(result, filters['session']).values():
                    rows.append({'agent': agent, **span_columns(span)})
        if not rows:
            rows.append({**span_columns(SessionSpan()), 'span_status': '未受信'})
        return {'session_span': rows}
    errors += [f'{agent}: {reason}' for agent, result in results.items() for reason in result.errors]
    return tokens_rows(results, filters, errors, start, end)


def dataset(start, end, selections, kind):
    filters = dict(selections)
    if kind == 'span':
        if not filters['session']:
            return {'session_span': [{'span_status': 'セッションを選ぶと観測時刻を表示', 'terminal_times': '未計測'}]}
        filters.update(provider=(), model=(), client=(), workspace=(), originator=(), session_source=())
    now = time.time_ns()
    window_start, cutoff = query_window(start, end, now)
    errors = ['保持期間外を含む'] if start < cutoff else []
    window_end = min(end, now)
    effective = session_scope_filters(filters) if kind == 'token_usage' else filters
    if effective is None:
        return tokens_rows({}, filters, errors, start, end, scope_mismatch=True)
    results = (observations(window_start, window_end, effective, kind, time.monotonic() + QUERY_TIMEOUT, max(cutoff, 0), now)
               if window_start < window_end else {agent: Observation() for agent in selected_agents(effective)})
    return project(results, filters, errors, start, end, kind)


@dataclass
class Snapshot:
    window: tuple[int, int]
    expires: float
    filters: tuple | None = None
    future: concurrent.futures.Future | None = None


class SnapshotError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


def query_bounds(raw):
    start, end = int(raw['start'][0]), int(raw['end'][0])
    if not 0 <= start < end:
        raise ValueError
    return start, end


def admit_snapshot(window):
    with CACHE_LOCK:
        now = time.monotonic()
        for key, snapshot in list(SNAPSHOTS.items()):
            if snapshot.expires <= now:
                del SNAPSHOTS[key]
        if len(SNAPSHOTS) == SNAPSHOT_LIMIT:
            # Keep observations already in flight ahead of unopened or completed ones.
            key = next((key for key, snapshot in SNAPSHOTS.items()
                        if snapshot.future is None or snapshot.future.done()), None)
            if key is None:
                raise SnapshotError(503, '問い合わせ同時実行の上限')
            del SNAPSHOTS[key]
        # Serial numbers never repeat in the process; after a restart the prefix changes.
        key = SNAPSHOT_PREFIX + f'{next(SNAPSHOT_SERIAL):016x}'
        SNAPSHOTS[key] = Snapshot(window, now + SNAPSHOT_TTL)
    return key


def lookup_snapshot(key, window, filters):
    with CACHE_LOCK:
        snapshot = SNAPSHOTS.get(key)
        if snapshot is None or snapshot.expires <= time.monotonic():
            SNAPSHOTS.pop(key, None)
            raise SnapshotError(410, '同じ取得結果を参照できません。ダッシュボードを更新してください。')
        if snapshot.window != window or (snapshot.filters is not None and snapshot.filters != filters):
            raise SnapshotError(409, '取得結果の期間または条件が一致しません。ダッシュボードを更新してください。')
        owner = snapshot.future is None
        if owner:
            # Loki label-name variables carry the range, but not the selector.
            snapshot.filters = filters
            snapshot.future = concurrent.futures.Future()
        return snapshot.future, owner


def complete_dataset(future, start, end, filters, kind):
    try:
        if SLOTS.acquire(blocking=False):
            try:
                result = dataset(start, end, filters, kind)
            finally:
                SLOTS.release()
        else:
            selections = dict(filters)
            agents = {agent: Observation() for agent in selected_agents(selections)}
            result = project(agents, selections, ['問い合わせ同時実行の上限'], start, end, kind)
        future.set_result(result)
    except Exception as error:
        future.set_exception(error)


def shared_data(start, end, filters, kind, *, snapshot=None):
    if snapshot is not None:
        future, owner = lookup_snapshot(snapshot, (start, end), filters)
        if owner:
            complete_dataset(future, start, end, filters, kind)
        return future.result()

    key = start, end, filters, kind
    with CACHE_LOCK:
        now = time.monotonic()
        for expired, (until, future) in list(CACHE.items()):
            if until < now:
                del CACHE[expired]
        owner = key not in CACHE
        if owner:
            future = concurrent.futures.Future()
            CACHE[key] = (float('inf'), future)
        else:
            future = CACHE[key][1]
    if owner:
        complete_dataset(future, start, end, filters, kind)
        with CACHE_LOCK:
            CACHE[key] = (time.monotonic() + 2, future)
    return future.result()


def prometheus_data(path):
    connection = http.client.HTTPConnection('prometheus', 9090, timeout=QUERY_TIMEOUT)
    try:
        connection.request('GET', path)
        with connection.getresponse() as response:
            if response.status != 200:
                raise ValueError('Prometheus query failed')
            body = response.read(MAX_BODY + 1)
            if len(body) > MAX_BODY:
                raise ValueError('Prometheus query exceeds the response limit')
        return json.loads(body)['data']
    finally:
        connection.close()


def health_samples(start_ms, end_ms):
    # An instant range selector returns native samples, not query_range evaluation points.
    duration = end_ms - start_ms + 1
    selector = f'{{job=~"omp-delivery|otel-collector|{OMP_COLLECTOR_JOB}",__name__=~"{"|".join(HEALTH_METRICS)}"}}[{duration}ms]'
    data = prometheus_data('/api/v1/query?' + urlencode({
        'query': selector, 'time': f'{end_ms // 1000}.{end_ms % 1000:03d}', 'timeout': f'{QUERY_TIMEOUT}s',
    }))
    if data['resultType'] != 'matrix':
        raise ValueError('Prometheus did not return native samples')
    samples = {}
    for series in data['result']:
        labels = series['metric']
        name = labels['__name__']
        if name == 'target_info':
            if labels['job'] == OMP_COLLECTOR_JOB and (instance := labels.get('service_instance_id')):
                epochs = samples.setdefault((name, OMP_COLLECTOR_JOB), {})
                epochs.update((round(timestamp * 1000), instance) for timestamp, value in series['values']
                              if value == '1')
            continue
        source = labels.get('source') or labels.get('agent') or labels['job']
        if source in OMP_SOURCES or source in LEGACY_AGENTS or source in ('omp-delivery', 'otel-collector', OMP_COLLECTOR_JOB):
            samples[name, source] = {round(timestamp * 1000): value for timestamp, value in series['values']}
    return samples


def known_omp_sources(end_ms):
    # Retain registered sources even when there are no samples in the selected period.
    minute = 60_000
    result = prometheus_data('/api/v1/series?' + urlencode({
        'match[]': ['omp_delivery_records_total{job="omp-delivery",outcome="accepted"}',
                    f'{OMP_SUCCESS_METRIC}{{job="{OMP_COLLECTOR_JOB}"}}'],
        'start': max(0, end_ms - 90 * 24 * 60 * minute) / 1000, 'end': end_ms / 1000,
    }, doseq=True))
    return {series.get('source') for series in result}


def continuous_scrapes(scrapes, start, end):
    last = None
    for when, up in scrapes.items():
        if up != '1':
            continue
        if when > start and (last is None or when - last > OMP_SCRAPE_GAP_MS):
            return False
        last = when
    return last is not None and end - last <= OMP_SCRAPE_GAP_MS


def reception_counter(scrapes, totals, epochs, start, end, *, scrape_epochs=False):
    """Return observed increases, latest witnessed increase, and full continuity."""
    previous = None
    complete = False
    observed = 0
    last = -1
    for when, up in scrapes.items():
        epoch = epochs.get(when)
        if up != '1' or epoch in (None, '0'):
            continue
        if (total := totals.get(when)) is None:
            # The target can restart before it emits a new counter for this slot.
            if scrape_epochs and previous is not None and epoch != previous[2]:
                previous = None
                complete = False
                last = -1
            continue
        count = int(total)
        if when <= start:
            complete = True
        if when >= start and previous is not None:
            last_when, last_count, last_epoch = previous
            continuous = when - last_when <= OMP_SCRAPE_GAP_MS and epoch == last_epoch and count >= last_count
            if continuous:
                if count > last_count:
                    observed += count - last_count
                    last = when
            else:
                complete = False
                # Equal totals in the same exporter epoch rule out a later increase across this gap.
                if not scrape_epochs or epoch != last_epoch or count != last_count:
                    last = -1
                # A gap entirely in the selected range can prove the increase, not when it occurred.
                if last_when >= start and epoch == last_epoch and count > last_count:
                    observed += count - last_count
        previous = when, count, epoch
    if previous is None or end - previous[0] > OMP_SCRAPE_GAP_MS:
        last = -1
        complete = False
    return (observed if complete or observed else None), last, complete


def legacy_log_times(start, end):
    duration = end - start + 1
    query = ('max by (agent) (max_over_time({schema_version="1",agent=~"claude_code|codex"}'
             ' | label_format stamp=`{{ __timestamp__ | unixEpochNanos }}` | unwrap stamp'
             f' [{duration}ms])) / 1000000')
    path = '/loki/api/v1/query?' + urlencode({
        'query': query, 'time': str(end * 1_000_000), 'timeout': f'{QUERY_TIMEOUT}s',
    })
    with upstream(path, QUERY_TIMEOUT) as response:
        if response.status != 200:
            raise ValueError('Loki last observation unavailable')
        data = json.load(response)['data']
    return {item['metric']['agent']: round(float(item['value'][1])) for item in data['result']}


def omp_reception_rows(start_ns, end_ns):
    start = (start_ns + 999_999) // 1_000_000
    end = end_ns // 1_000_000
    samples, log_times, known = {}, None, set()
    if SLOTS.acquire(blocking=False):
        try:
            def read_or(default, read, *args):
                try:
                    return read(*args)
                except (OSError, http.client.HTTPException, KeyError, ValueError):
                    return default
            with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
                counters = pool.submit(read_or, samples, health_samples, start - OMP_SCRAPE_GAP_MS, end)
                logs = pool.submit(read_or, log_times, legacy_log_times, start, end)
                sources = pool.submit(read_or, known, known_omp_sources, end)
                samples, log_times, known = counters.result(), logs.result(), sources.result()
        finally:
            SLOTS.release()
    gap = '判定不能（監視の欠落あり）'
    rows = []
    for agent in LEGACY_AGENTS:
        count, _, complete = reception_counter(samples.get(('up', 'otel-collector'), {}),
                                               samples.get(('agent_telemetry_reception_total', agent), {}),
                                               samples.get(('agent_telemetry_reception_start_seconds', agent), {}),
                                               start, end)
        state = ('受信あり' if count else '到着なし（利用なしとは区別できない）') if complete else gap
        rows.append({'source': agent, 'received': count, 'scope': '観測分' if count and not complete else None,
                     'state': state, 'last_log': -1 if log_times is None else log_times.get(agent, -3),
                     'rejected': '未計測', 'expired': '未計測'})
    known.update(source for _, source in samples)
    reports_covered = continuous_scrapes(samples.get(('up', 'omp-delivery'), {}), start, end)
    collector_scrapes = samples.get(('up', OMP_COLLECTOR_JOB), {})
    collector_epochs = samples.get(('target_info', OMP_COLLECTOR_JOB), {})
    for source in OMP_SOURCES:
        if source not in known and source != 'omp_local':
            continue
        count, last, complete = reception_counter(collector_scrapes, samples.get((OMP_SUCCESS_METRIC, source), {}),
                                                   collector_epochs, start, end, scrape_epochs=True)
        reports = samples.get(('omp_delivery_last_report_seconds', source), {})
        statuses = samples.get(('omp_delivery_last_report_status', source), {})
        state = ('受信あり' if count else '未受信') if complete else gap
        last_report = -2 if reports_covered else -1
        for when, value in reversed(reports.items()):
            report_time = round(float(value) * 1000)
            if start <= report_time <= end:
                last_report = report_time
                status = statuses.get(when)
                # A successful idle report does not establish reception coverage.
                if status != '0' or complete:
                    state = {'0': '利用なし', '1': '報告あり', '2': '期限外', '3': '送ったが拒否された',
                             '4': '送信前に不正を除外'}.get(status, state)
                break
        scope = None if complete else '観測分' if count else gap if state != gap else None
        rows.append({'source': source, 'received': count, 'scope': scope,
                     'state': state, 'last_reception': last, 'last_report': last_report})
    return rows


def streams(rows, start, end):
    return {'status':'success', 'data':{'resultType':'streams', 'result':[
        {'stream':{'llm_dashboard_view':'session'}, 'values':[
            [str(min(end - 1, start + i)), json.dumps(row, ensure_ascii=False)]
            for i, row in enumerate(rows)]}] if rows else []}}


def upstream_path(path, url):
    if url.path not in ('/loki/api/v1/query', '/loki/api/v1/query_range'):
        return path
    parameters = parse_qs(url.query)
    expr = parameters.get('query', [''])[0]

    def scoped(match):
        filters = dict(options(f'session="{match[1]}", source="{match[2]}"'))
        sessions, sources = filters['session'], filters['source']
        if match[3] and sessions:
            return ' | session_id="" | session_id!=""'
        selected = ''
        for field, values in (('session_id', sessions), ('agent', sources)):
            if values:
                selected += ' | ' + matcher(field, values)
        return selected

    expr, changed = LEGACY_SCOPE.subn(scoped, expr)
    if not changed:
        return path
    parameters['query'] = [expr]
    return url.path + '?' + urlencode(parameters, doseq=True)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass  # URLs can contain Grafana filter values and complete session identifiers.

    def send_json(self, status, body):
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def forward(self, path):
        # Ordinary Loki reads must not inherit the aggregate scan limits.
        with upstream(path, 65) as response:
            self.send_response(response.status)
            for header in ('Content-Type', 'Content-Encoding', 'Content-Length'):
                if value := response.getheader(header):
                    self.send_header(header, value)
            self.end_headers()
            try:
                while chunk := response.read(64 * 1024):
                    self.wfile.write(chunk)
            except (OSError, http.client.HTTPException):
                self.close_connection = True

    def do_GET(self):
        url = urlsplit(self.path)
        try:
            if url.path == SNAPSHOT_PATH:
                key = admit_snapshot(query_bounds(parse_qs(url.query)))
                body = json.dumps({'status': 'success', 'data': [key]}).encode()
                self.send_response(200)
                self.send_header('Cache-Control', 'no-store')
                self.send_header('Content-Type', 'application/json')
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            if not READ_PATH.fullmatch(url.path):
                self.send_error(404)
                return
            if option := OPTION_PATH.fullmatch(url.path):
                parameters = parse_qs(url.query)
                if selector := OPTION_SELECTOR.fullmatch(parameters.get('query', [''])[0]):
                    self.send_json(*option_values(option[1], selector[1], selector[2], parameters))
                    return
            if url.path == '/loki/api/v1/query_range':
                raw = parse_qs(url.query)
                expr = raw.get('query', [''])[0]
                if expr == OMP_RECEPTION_VIEW:
                    start, end = query_bounds(raw)
                    body = json.dumps(streams(omp_reception_rows(start, end), start, end)).encode()
                    self.send_json(200, body)
                    return
                if match := VIEW.fullmatch(expr):
                    view, directive = match.groups()
                    key = None
                    if directive.startswith('snapshot='):
                        marker, _, directive = directive.partition(', ')
                        match_key = SNAPSHOT_KEY.fullmatch(marker)
                        if not match_key or view not in SESSION_VIEWS:
                            raise ValueError
                        key = match_key[1]
                    start, end = query_bounds(raw)
                    filters = options(directive)
                    kind = 'tool_activity' if view.startswith('tool_') else 'span' if view == 'session_span' else 'token_usage'
                    result = shared_data(start, end, filters, kind, snapshot=key)
                    body = json.dumps(streams(result[view], start, end), ensure_ascii=False).encode()
                    self.send_json(200, body)
                    return
            self.forward(upstream_path(self.path, url))
        except SnapshotError as error:
            self.send_json(error.status, json.dumps({'status': 'error', 'error': str(error)}).encode())
        except (KeyError, ValueError, IndexError, TypeError):
            self.send_json(400, b'{"status":"error","error":"invalid query parameters"}')
        except (OSError, http.client.HTTPException):
            self.send_json(502, b'{"status":"error","error":"Loki query unavailable"}')


if __name__ == '__main__':
    ThreadingHTTPServer(('0.0.0.0', 8080), Handler).serve_forever()
