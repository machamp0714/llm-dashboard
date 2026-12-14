#!/usr/bin/env python3
"""Loki read proxy with bounded queries for the built-in Grafana session panels."""
import collections
import concurrent.futures
import http.client
import json
import os
import re
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlencode, urlsplit

AGENTS = ('claude_code', 'codex', 'omp')
FIELDS = ('agent', 'client', 'workspace', 'provider', 'model', 'originator', 'session_source', 'source', 'session')
READ_PATH = re.compile(r'/loki/api/v1/(?:query(?:_range)?|labels|label/[A-Za-z_][A-Za-z_0-9]*/values|series|index/stats|status/buildinfo)')
VIEW = re.compile(r'\{llm_dashboard_view="([a-z_]+)"\}\s*\|\s*label_format\s+(.+)')
DIRECTIVE = re.compile(r'([a-z_]+)="([A-Za-z0-9._%*+,!()\'~-]*)"')
LOKI_HOST = os.environ.get('LOKI_HOST', 'loki')
ROW_LIMIT = min(5000, int(os.environ.get('SESSION_QUERY_ROW_LIMIT', '5000')))
MAX_RANGE = 30 * 24 * 60 * 60 * 10**9
QUERY_TIMEOUT = 7
KEY = ('agent', 'source', 'session_key')
TOKEN_FIELDS = ('logical', 'cached', 'uncached', 'output')
CACHE = collections.OrderedDict()
CACHE_LOCK = threading.Lock()
SLOTS = threading.BoundedSemaphore(6)


def request(path):
    connection = http.client.HTTPConnection(LOKI_HOST, 3100, timeout=QUERY_TIMEOUT)
    try:
        connection.request('GET', path)
        response = connection.getresponse()
        return response.status, response.read(32 * 1024 * 1024 + 1)
    finally:
        connection.close()


def options(directive):
    filters = {}
    for token in directive.split(', '):
        match = DIRECTIVE.fullmatch(token)
        if not match or match[1] not in FIELDS or match[1] in filters:
            raise ValueError('不正な絞り込み条件')
        # Grafana percentencode joins a multi-select with commas before encoding.
        # The existing filter fields and session IDs do not admit commas.
        values = tuple(unquote(match[2], errors='strict').split(','))
        if len(values) > 32 or any(len(value) > 256 for value in values):
            raise ValueError('絞り込み条件の上限')
        filters[match[1]] = () if any(v in ('', '.*', '$__all') for v in values) else values
    return tuple((name, filters.get(name, ())) for name in FIELDS)


def client_selector(clients):
    if not clients:
        return ''
    # Fixed agents are indexed; arbitrary selector values can only be literals.
    return ',client=~' + json.dumps('(?:' + '|'.join(re.escape(client) for client in clients) + ')')


def fetch(agent, start, end, filters, kind):
    version = '2' if agent == 'omp' else '1'
    selector = f'{{agent="{agent}",schema_version="{version}",event_kind="{kind}"{client_selector(filters["client"])}}}'
    if filters['session'] and kind == 'tool_activity':
        field = 'session_key' if agent == 'omp' else 'session_id'
        pattern = '(?:' + '|'.join(re.escape(value) for value in filters['session']) + ')'
        selector += f' | json picked="{field}" | picked=~' + json.dumps(pattern)
    url = '/loki/api/v1/query_range?' + urlencode({'query': selector, 'start': start, 'end': end,
                                                    'limit': ROW_LIMIT, 'direction': 'forward'})
    try:
        status, body = request(url)
        if status != 200:
            return [], f'{agent}: Loki HTTP {status}'
        if len(body) > 32 * 1024 * 1024:
            return [], f'{agent}: 応答サイズ上限'
        data = json.loads(body)
        if data['status'] != 'success' or data['data']['resultType'] != 'streams':
            return [], f'{agent}: Loki 応答エラー'
        events = []
        for stream in data['data']['result']:
            for timestamp, line, *_ in stream['values']:
                stamp = int(timestamp)
                if start <= stamp < end:
                    event = json.loads(line)
                    event['time'] = stamp
                    event['agent'] = agent
                    event['client'] = stream['stream'].get('client', '')
                    events.append(event)
        return events, f'{agent}: ログ行数上限 ({ROW_LIMIT})' if sum(len(s['values']) for s in data['data']['result']) >= ROW_LIMIT else ''
    except (OSError, http.client.HTTPException, ValueError, KeyError, TypeError):
        return [], f'{agent}: Loki 問い合わせ失敗またはタイムアウト'


def observations(start, end, filters, kind):
    agents = tuple(agent for agent in AGENTS if not filters['agent'] or agent in filters['agent'])
    if not agents:
        return [], []
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(agents)) as pool:
        results = list(pool.map(lambda agent: fetch(agent, start, end, filters, kind), agents))
    return [event for events, _ in results for event in events], [reason for _, reason in results if reason]


def identity(event):
    agent = event['agent']
    if agent == 'omp':
        return agent, event.get('source_key', ''), event.get('session_key')
    return agent, agent, event.get('session_id')


def matches(event, filters):
    _, source, session = identity(event)
    values = dict(event, source=source, session=session, provider=event.get('provider') or 'unknown',
                  model=event.get('model') or 'unknown')
    return all(not selected or values.get(name) in selected for name, selected in filters.items())


def unique(events):
    by_record = collections.defaultdict(dict)
    by_sequence = collections.defaultdict(set)
    for index, event in enumerate(events):
        agent, source, session = identity(event)
        record = event.get('record_key' if agent == 'omp' else 'event_id')
        key = (agent, source, record) if record else (agent, source, index)
        if agent == 'omp':
            digest = event.get('record_digest')
            if session and event.get('seq') is not None:
                by_sequence[(source, session, event['seq'])].add(key)
        else:
            # Legacy retransmissions can get a new arrival timestamp.
            digest = json.dumps({k: v for k, v in event.items() if k not in ('time', 'event_timestamp')}, sort_keys=True)
        by_record[key].setdefault(digest, event)
    collided = set().union(*(values for values in by_sequence.values() if len(values) > 1))
    for key, copies in by_record.items():
        yield tuple(copies.values()), len(copies) > 1 or key in collided


def token_parts(event):
    logical = event.get('logical_input_tokens')
    cached = event.get('cache_read_tokens' if event['agent'] == 'omp' else 'cached_input_tokens')
    output = event.get('output_tokens')
    if event['agent'] == 'omp' and event.get('usage_state') != 'observed':
        return None, None, None, None
    uncached = logical - cached if logical is not None and cached is not None and 0 <= cached <= logical else None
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


def tokens_rows(events, filters, errors, _start, _end):
    groups = collections.defaultdict(list)
    unattributed = 0
    for copies, conflict in unique(event for event in events
                                   if event['agent'] == 'omp' or event.get('usage_scope') == 'model_response'):
        keys = {identity(event) for event in copies if matches(event, filters)}
        if any(not session for _, _, session in keys):
            unattributed += 1
        for identity_key in keys:
            if identity_key[2]:
                groups[identity_key].append((None if conflict else copies[0], conflict))
    names = prefixes(groups)
    rows = []
    for (agent, source, session), records in groups.items():
        samples = [token_parts(event) if event else (None,) * len(TOKEN_FIELDS) for event, _ in records]
        complete_count = sum(sample[2] is not None for sample in samples)
        complete = complete_count == len(samples)
        conflicts = sum(conflict for _, conflict in records)
        reasons = []
        if conflicts:
            reasons.append('競合')
        if len(samples) - complete_count > conflicts:
            reasons.append('入力欠損')
        if any(sample[3] is None for sample in samples) and not conflicts:
            reasons.append('出力欠損')
        totals = {}
        for field, samples_by_field in zip(TOKEN_FIELDS, zip(*samples)):
            measured = [value for value in samples_by_field if value is not None]
            totals[field] = sum(measured) if measured else None
        if not complete:
            totals['uncached'] = None
        paired = [sample for sample in samples if sample[2] is not None]
        denominator = sum(sample[0] for sample in paired)
        ratio = sum(sample[1] for sample in paired) / denominator if denominator else None
        if complete and not denominator:
            reasons.append('分母ゼロ')
        roles = {role: sum(sample[2] for (event, _), sample in zip(records, samples)
                           if event and event.get('agent_role') == role and sample[2] is not None)
                 for role in ('main', 'subagent', 'advisor')} if agent == 'omp' and complete else {}
        rows.append(dict(agent=agent, source=source, session_key=session, session=names.get(session, session) if agent == 'omp' else session,
                         **totals, **roles, responses=len(records), observed=complete_count, cache_ratio=ratio,
                         missing_reason='、'.join(reasons), complete=complete,
                         scope='取得分' if errors else '選択モデルの応答分' if filters['provider'] or filters['model'] else '期間内の観測分'))
    rows.sort(key=lambda row: (row['uncached'] is None, -(row['uncached'] or 0), *(row[key] for key in KEY)))
    for order, row in enumerate(rows):
        row['order'] = order
    ranked = sum(row['complete'] for row in rows)
    missing = len(rows) - ranked
    bars = rows[:min(10, ranked)] if not errors else []
    state = ('取得分: ' + '、'.join(errors)) if errors else '対象0件' if not rows else '内訳のそろうセッションなし' if not ranked else '期間内の観測分'
    counts = {'state':state, 'unattributed':unattributed, 'ranked_count':None if errors else ranked,
              'missing_count':None if errors else missing, 'total_count':None if errors else len(rows),
              'bar_summary':'順位対象・内訳欠損: 不明' if errors else f'棒：表示{len(bars)}／順位対象{ranked}、内訳欠損{missing}',
              'table_summary':f'表：取得分 {len(rows)}、対象不明' if errors else f'表：対象{len(rows)}'}
    return {'session_table':rows, 'session_bars':bars, 'session_counts':[counts]}


def dataset(start, end, selections):
    filters = dict(selections)
    cutoff = time.time_ns() - MAX_RANGE
    if end <= cutoff:
        return tokens_rows([], filters, ['保持期間外'], start, end)
    events, errors = observations(max(start, cutoff), end, filters, 'token_usage')
    if start < cutoff:
        errors.append('保持期間外を含む')
    return tokens_rows(events, filters, errors, start, end)


def shared_data(start, end, filters):
    key = start, end, filters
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
            future.set_result(dataset(start, end, filters))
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


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass  # URLs can contain Grafana filter values and complete session identifiers.

    def send_json(self, status, body):
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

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
            if not match:
                self.send_json(*request(self.path))
                return
            filter_set = options(match[2])
            start, end = int(raw['start'][0]), int(raw['end'][0])
            if not 0 <= start < end:
                raise ValueError
            if not SLOTS.acquire(blocking=False):
                self.send_json(503, b'{"status":"error","error":"query capacity exceeded"}')
                return
            try:
                if end - start > MAX_RANGE:
                    result = tokens_rows([], dict(filter_set), ['保持期間外を含む範囲。期間を絞ってください'], start, end)
                else:
                    result = shared_data(start, end, filter_set)
                body = json.dumps(streams(result[match[1]], start, end), ensure_ascii=False).encode()
                self.send_json(200, body)
            finally:
                SLOTS.release()
        except (KeyError, ValueError, IndexError, TypeError):
            self.send_json(400, b'{"status":"error","error":"invalid query parameters"}')
        except (OSError, http.client.HTTPException):
            self.send_json(502, b'{"status":"error","error":"Loki query unavailable"}')


if __name__ == '__main__':
    ThreadingHTTPServer(('0.0.0.0', 8080), Handler).serve_forever()
