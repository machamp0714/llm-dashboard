#!/usr/bin/env python3
"""Loki read proxy with bounded queries for the built-in Grafana session panels."""
import collections
import concurrent.futures
import contextlib
import http.client
import json
import os
import re
import threading
import time
from dataclasses import dataclass, field
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlencode, urlsplit

AGENTS = ('claude_code', 'codex', 'omp')
FIELDS = ('agent', 'client', 'workspace', 'provider', 'model', 'originator', 'session_source', 'source', 'session')
READ_PATH = re.compile(r'/loki/api/v1/(?:query(?:_range)?|labels|label/[A-Za-z_][A-Za-z_0-9]*/values|series|index/stats|status/buildinfo)')
OPTION_PATH = re.compile(r'/loki/api/v1/label/(model|provider|source)/values')
OPTION_SELECTOR = re.compile(r'\{llm_dashboard_options="(token_usage|tool_activity|autonomy)", (.+)\}')
VIEW = re.compile(r'\{llm_dashboard_view="([a-z_]+)"\}\s*\|\s*label_format\s+(.+)')
DIRECTIVE = re.compile(r'([a-z_]+)="([A-Za-z0-9._%*+,!()\'~-]*)"')
LEGACY_SCOPE = re.compile(r' \| llmd_scope="([^"]*)" \| llmd_source="([^"]*)"( \| llmd_unscoped="true")?')
LOKI_HOST = os.environ.get('LOKI_HOST', 'loki')
ROW_LIMIT = min(5000, int(os.environ.get('SESSION_QUERY_ROW_LIMIT', '5000')))
MAX_RANGE = 30 * 24 * 60 * 60 * 10**9
QUERY_TIMEOUT = 7
KEY = ('agent', 'source', 'session_key')
TOKEN_FIELDS = ('logical', 'cached', 'uncached', 'output')
ROLES = ('main', 'subagent', 'advisor')
KINDS = ('token_usage', 'tool_activity')
MAX_BODY = 32 * 1024 * 1024
SKILL_LAUNCH = 'claude_code.skill_activated'
CACHE = collections.OrderedDict()
CACHE_LOCK = threading.Lock()
SLOTS = threading.BoundedSemaphore(6)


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
            fields['llmd_event'] = 'source_event'
            boundary = ' | llmd_event!=' + literal(SKILL_LAUNCH)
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
        # The session textbox is one opaque key, not a multi-choice variable.
        if match[1] == 'session':
            if len(decoded) > 256:
                raise ValueError('絞り込み条件の上限')
            filters['session'] = (decoded,) if decoded else ()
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
    if kind == 'tool_activity' and agent == 'claude_code':
        selection.fields['llmd_event'] = 'source_event'
        selection.predicates.append(('llmd_event', (SKILL_LAUNCH,), True))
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


def candidate_selector(agent, kind, clients, selection):
    selector = indexed(agent, (kind,), clients)
    if selection.fields:
        selector += (selection_pipeline(selection.fields, selection.formats) +
                     ' | ' + ' | '.join(matcher(*predicate) for predicate in selection.predicates) +
                     ' | drop ' + ','.join(selection.fields))
    return selector


def record_scope(event):
    agent, source, _ = identity(event)
    key = event.get('record_key' if agent == 'omp' else 'event_id')
    return (source, key) if key else None


def sequence_scope(event):
    _, source, session = identity(event)
    seq = event.get('seq')
    return (source, session, seq) if event['agent'] == 'omp' and session and seq is not None else None


def scope_matcher(label, tuples):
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
    return label + '=~' + literal('^' + pattern(prefixes) + '$')


def audit_selector(agent, kind, clients, selection, candidates):
    records = {scope for event in candidates if (scope := record_scope(event))}
    sequences = {scope for event in candidates if (scope := sequence_scope(event))}
    if not records and not sequences:
        return None
    # The successful candidate read already covered the selected predicate.
    # Fetch only additional evidence, from the same row and response budget.
    outside = [matcher('event_kind', (kind,), True),
               *(matcher(label, values, not negate) for label, values, negate in selection.predicates)]
    if clients:
        outside.append(matcher('client', clients, True))
    fields = dict(selection.fields)
    formats = dict(selection.formats)
    scopes = []
    if agent != 'omp':
        fields['llmd_record'] = 'event_id'
        scopes.append(matcher('llmd_record', sorted(record for _, record in records)))
    else:
        fields['llmd_source'] = 'source_key'
        if records:
            fields['llmd_record'] = 'record_key'
            formats['llmd_record_scope'] = '{{ .llmd_source }}/{{ .llmd_record }}'
            scopes.append(scope_matcher('llmd_record_scope', records))
        if sequences:
            fields.update(llmd_session='session_key', llmd_seq='seq')
            formats['llmd_seq_scope'] = '{{ .llmd_source }}/{{ .llmd_session }}/{{ .llmd_seq }}'
            scopes.append(scope_matcher('llmd_seq_scope', sequences))
    return (indexed(agent, KINDS) + selection_pipeline(fields, formats) +
            ' | (' + ' or '.join(scopes) + ') | (' + ' or '.join(outside) + ')' +
            ' | drop ' + ','.join(dict.fromkeys((*fields, *formats))))


@dataclass
class ScanBudget:
    deadline: float
    rows: int = ROW_LIMIT
    bytes: int = MAX_BODY


def fetch(selector, start, end, budget, *, candidate=False, control=False):
    if budget.bytes <= 0:
        return [], '応答サイズ上限'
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


@dataclass
class Observation:
    events: list = field(default_factory=list)
    received: bool = False
    errors: list = field(default_factory=list)


def observe(agent, start, end, filters, kind, deadline):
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
        if not result.errors and (selector := audit_selector(agent, kind, clients, selection, result.events)):
            evidence, reason = fetch(selector, start, end, budget)
            result.events.extend(evidence)
            if reason:
                result.errors.append('衝突の照合: ' + reason)
    elif not result.errors:
        received, reason = fetch(indexed(agent, (kind,)), start, end, budget, control=True)
        result.received = bool(received)
        if reason:
            result.errors.append('受信の確認: ' + reason)
    return result


def observations(start, end, filters, kind, deadline):
    agents = selected_agents(filters)
    if not agents:
        return {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(agents)) as pool:
        return dict(zip(agents, pool.map(lambda agent: observe(agent, start, end, filters, kind, deadline), agents)))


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


def promoted(records, field, updates, is_known):
    known = [event for event in records if is_known(event.get(field))]
    if len(known) == 1:
        observed = observation_fields(known[0], updates)
        if all(observation_fields(event, updates) == observed for event in records):
            return (known[0],)
    return records


def unique(events):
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
            # Legacy retransmissions can get a new arrival timestamp.
            signature = json.dumps(observation_fields(event, ('time', 'event_timestamp') if agent != 'omp' else ()),
                                   sort_keys=True)
        # Candidates precede evidence; an audit copy cannot add membership.
        by_record[key].setdefault(signature, event)
    collided = {key for values in by_sequence.values() if len(values) > 1 for key in values}
    for key, copies in by_record.items():
        records = tuple(copies.values())
        if records[0]['agent'] == 'omp' and len(records) > 1:
            # Attribution and outcome may become known, but no other
            # observation (including the occurrence time) may change.
            records = promoted(records, 'session_key', ('session_key', 'attribution', 'seq'), bool)
            if len(records) > 1 and all(record['event_kind'] == 'tool_activity' for record in records):
                records = promoted(records, 'success', ('success', 'outcome_state'), lambda value: type(value) is bool)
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


def prefixes(keys):
    values = sorted({session for agent, _, session in keys if agent == 'omp'})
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


def session_link_values(start, end, filters, agent, source, session):
    return [('from', start // 1_000_000), ('to', end // 1_000_000),
            ('var-agent', agent), ('var-source', source), ('var-session', session),
            *((f'var-{name}', value) for name in ('client', 'workspace', 'provider', 'model', 'originator', 'session_source')
              for value in filters[name])]


def agreement(values, disagree=None):
    values = iter(values)
    first = next(values)
    return first if all(value == first for value in values) else disagree


def stable_record(event):
    if not record_scope(event):
        return False
    if event['agent'] == 'omp':
        return True
    basis = event.get('event_id_basis')
    # The old Collector did not persist a basis; it marks the fallback hash
    # partial when there was no source event ID or trace/span identifier.
    return basis == 'native' or (basis is None and event.get('normalization_status') == 'complete')


def model_pair(event):
    provider = (event.get('provider') or 'unknown') if event['agent'] == 'omp' else '取得非対応'
    return provider, event.get('model') or 'unknown'


@dataclass
class Response:
    parts: tuple
    role: str | None
    first: int
    last: int
    conflict: bool
    stable: bool
    pair: tuple


def token_groups(results):
    groups = collections.defaultdict(list)
    unattributed = 0
    for result in results.values():
        for copies, sequence_conflict in unique(result.events):
            candidates = [event for event in copies if event['candidate'] and event['event_kind'] == 'token_usage']
            if not candidates:
                continue
            session_keys = {identity(event) for event in candidates}
            if any(not key[2] for key in session_keys):
                unattributed += 1
            for key in session_keys:
                if not key[2]:
                    continue
                selected = [event for event in candidates if identity(event) == key]
                comparable = (not sequence_conflict and
                              all(identity(event) == key and event['event_kind'] == 'token_usage' for event in copies))
                parts = tuple(map(agreement, zip(*(token_parts(event) for event in copies)))) if comparable else (None,) * len(TOKEN_FIELDS)
                role = agreement(event.get('agent_role') for event in copies) if comparable else None
                pair = tuple(agreement(values, '競合') for values in zip(*(model_pair(event) for event in copies))) if comparable else model_pair(selected[0])
                groups[key].append(Response(parts, role, min(event['time'] for event in selected),
                                            max(event['time'] for event in selected),
                                            sequence_conflict or len(copies) > 1,
                                            all(map(stable_record, selected)), pair))
    return groups, unattributed


def summarize_tokens(records, agent, filters):
    complete_count = sum(all(value is not None for value in record.parts[:3]) for record in records)
    observed = complete_count == len(records)
    stable = all(record.stable for record in records)
    reasons = []
    if not stable:
        reasons.append('推定した記録キー')
    if any(record.conflict for record in records):
        reasons.append('競合')
    if any(not record.conflict and None in record.parts[:3] for record in records):
        reasons.append('入力欠損')
    if any(not record.conflict and record.parts[3] is None for record in records):
        reasons.append('出力欠損')
    totals = {}
    for field, values in zip(TOKEN_FIELDS, zip(*(record.parts for record in records))):
        measured = [value for value in values if value is not None]
        totals[field] = sum(measured) if measured else None
    if any(record.parts[2] is None for record in records):
        totals['uncached'] = None
    denominator = totals['logical'] if observed else None
    if observed and not denominator:
        reasons.append('分母ゼロ')
    roles = {}
    known_roles = agent != 'omp' or all(record.role in ROLES for record in records)
    if agent == 'omp':
        if not known_roles and '競合' not in reasons:
            reasons.append('役割不明')
        roles = ({role: sum(record.parts[2] for record in records if record.role == role) for role in ROLES}
                 if known_roles and observed else dict.fromkeys(ROLES))
    selected_pair_disputed = any((filters['provider'] and provider == '競合') or (filters['model'] and model == '競合')
                                for provider, model in (record.pair for record in records))
    rankable = observed and stable and not selected_pair_disputed
    return dict(**totals, **roles, responses=len(records), observed=complete_count,
                cache_ratio=totals['cached'] / denominator if denominator else None, coverage=complete_count / len(records),
                first_seen=min(record.first for record in records) // 1_000_000,
                last_seen=max(record.last for record in records) // 1_000_000,
                missing_reason='、'.join(reasons) or 'なし', complete=rankable and known_roles), rankable


def tokens_rows(results, filters, errors, start, end):
    groups, unattributed = token_groups(results)
    names = prefixes(groups)
    summaries = []
    model_rows = []
    scope = '取得分' if errors else '選択モデルの応答分' if filters['provider'] or filters['model'] else '期間内の観測分'
    for (agent, source, session), records in groups.items():
        base = dict(agent=agent, source=source, session_key=session, session=names.get(session, session), scope=scope)
        summary, rankable = summarize_tokens(records, agent, filters)
        params = session_link_values(start, end, filters, agent, source, session)
        summaries.append((dict(**base, **summary, model_breakdown='内訳',
                               action_url='/d/agent-comparison-investigation-editing?' + urlencode(params),
                               model_url='/d/agent-comparison-tokens-cache?' + urlencode([*params, ('viewPanel', 'panel-21')])),
                          rankable))
        if filters['session'] and len(groups) == 1:
            by_pair = collections.defaultdict(list)
            for record in records:
                by_pair[record.pair].append(record)
            for (provider, model), response_set in sorted(by_pair.items()):
                pair_summary, _ = summarize_tokens(response_set, agent, filters)
                model_rows.append(dict(**base, **pair_summary, provider=provider, model=model))
    summaries.sort(key=lambda item: (not item[1], -(item[0]['uncached'] or 0), *(item[0][key] for key in KEY)))
    rows = [row for row, _ in summaries]
    for order, row in enumerate(rows):
        row['order'] = order
    ranked = sum(rankable for _, rankable in summaries)
    missing = len(rows) - ranked
    bars = rows[:min(10, ranked)] if not errors else []
    if errors:
        state = '取得分: ' + '、'.join(errors)
    elif not rows:
        state = 'セッションキー未観測' if unattributed else (
            '条件の不一致' if any(result.received for result in results.values()) else '未受信')
    else:
        state = '期間内の観測分' if ranked else '内訳のそろうセッションなし'
    table_summary = f'表：取得分 {len(rows)}、対象不明' if errors else f'表：対象{len(rows)}' if rows else '表：対象0件'
    counts = {'state':state, 'unattributed':None if errors else unattributed, 'ranked_count':None if errors else ranked,
              'missing_count':None if errors else missing, 'total_count':None if errors else len(rows),
              'bar_summary':'順位対象・内訳欠損: 不明' if errors else f'棒：表示{len(bars)}／順位対象{ranked}、内訳欠損{missing}',
              'table_summary':table_summary}
    return {'session_table': rows, 'session_bars': bars, 'session_counts': [counts], 'session_models': model_rows}


def tool_views(results, errors):
    views = {name: {} for name in ('tool_reference', 'tool_coverage', 'tool_reread', 'tool_failure')}
    rows = []
    for agent, result in results.items():
        records = []
        partial = bool(errors or result.errors)
        for copies, sequence_conflict in unique(result.events):
            if not any(event['candidate'] for event in copies):
                continue
            if sequence_conflict or len(copies) > 1:
                partial = True
            else:
                records.append(copies[0])
        references = sum(event.get('operation') in ('read', 'search', 'grep', 'glob') for event in records)
        observed = sum(type(event.get('success')) is bool for event in records)
        failed = sum(event.get('success') is False for event in records)
        rate = f'{failed/observed:.1%}' if observed else '分母ゼロ'
        column = f'value_{agent}'
        no_results = no_observation(result)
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
        views['tool_failure'][column] = ('取得分・不明' if partial else f'{rate} / 成否不明 {len(records)-observed}件'
                                         if records else no_results)
        for event in records:
            ok = event.get('success')
            rows.append(dict(time=event['time'], agent=agent, operation=event.get('operation','unknown'),
                             category=event.get('tool_category','unknown'),
                             detection=event.get('detection_source',event.get('reference_confidence','unknown')),
                             outcome='成功' if ok is True else '失敗' if ok is False else '不明',
                             scope='取得分' if partial else '期間内の観測分'))
    rows.sort(key=lambda row: (row['time'], row['agent'], row['operation']))
    for order, row in enumerate(rows):
        row['time'] //= 1_000_000
        row['order'] = order
    return {**{name:[row] for name,row in views.items()}, 'tool_sequence':rows,
            'tool_unique_support': [{'value_omp': '取得非対応'}] if 'omp' in results else []}


def query_window(start, end):
    now = time.time_ns()
    # Grafana resolves "now" before submitting, at millisecond precision.
    # Allow that in-flight clock difference, not an arbitrary historical end.
    anchor = end if now - QUERY_TIMEOUT * 10**9 <= end <= now else now
    cutoff = max(anchor, end) - MAX_RANGE
    return max(start, cutoff), start < cutoff


def project(results, filters, errors, start, end, kind):
    if kind == 'tool_activity':
        return tool_views(results, errors)
    errors += [f'{agent}: {reason}' for agent, result in results.items() for reason in result.errors]
    return tokens_rows(results, filters, errors, start, end)


def dataset(start, end, selections, kind):
    filters = dict(selections)
    window_start, partial = query_window(start, end)
    errors = ['保持期間外を含む'] if partial else []
    results = (observations(window_start, end, filters, kind, time.monotonic() + QUERY_TIMEOUT)
               if window_start < end else {agent: Observation() for agent in selected_agents(filters)})
    return project(results, filters, errors, start, end, kind)


def shared_data(start, end, filters, kind):
    key = start, end, filters, kind
    with CACHE_LOCK:
        now = time.monotonic()
        for expired, (until, future) in list(CACHE.items()):
            if future.done() and until < now:
                del CACHE[expired]
        if key in CACHE:
            future = CACHE[key][1]
            owner = False
        else:
            future = concurrent.futures.Future()
            CACHE[key] = (float('inf'), future)
            owner = True
    if owner:
        try:
            # Admission belongs to the common snapshot, not each of its panels.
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
        finally:
            with CACHE_LOCK:
                CACHE[key] = (time.monotonic() + 2, future)
    return future.result()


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
        if not READ_PATH.fullmatch(url.path):
            self.send_error(404)
            return
        match = None
        if url.path == '/loki/api/v1/query_range':
            raw = parse_qs(url.query)
            match = VIEW.fullmatch(raw.get('query', [''])[0])
        try:
            if option := OPTION_PATH.fullmatch(url.path):
                parameters = parse_qs(url.query)
                if selector := OPTION_SELECTOR.fullmatch(parameters.get('query', [''])[0]):
                    self.send_json(*option_values(option[1], selector[1], selector[2], parameters))
                    return
            if not match:
                self.forward(upstream_path(self.path, url))
                return
            filter_set = options(match[2])
            start, end = int(raw['start'][0]), int(raw['end'][0])
            if not 0 <= start < end:
                raise ValueError
            kind = 'tool_activity' if match[1].startswith('tool_') else 'token_usage'
            result = shared_data(start, end, filter_set, kind)
            body = json.dumps(streams(result[match[1]], start, end), ensure_ascii=False).encode()
            self.send_json(200, body)
        except (KeyError, ValueError, IndexError, TypeError):
            self.send_json(400, b'{"status":"error","error":"invalid query parameters"}')
        except (OSError, http.client.HTTPException):
            self.send_json(502, b'{"status":"error","error":"Loki query unavailable"}')


if __name__ == '__main__':
    ThreadingHTTPServer(('0.0.0.0', 8080), Handler).serve_forever()
