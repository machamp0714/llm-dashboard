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
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlencode, urlsplit

AGENTS = ('claude_code', 'codex', 'omp')
FIELDS = ('agent', 'client', 'workspace', 'provider', 'model', 'originator', 'session_source', 'source', 'session')
READ_PATH = re.compile(r'/loki/api/v1/(?:query(?:_range)?|labels|label/[A-Za-z_][A-Za-z_0-9]*/values|series|index/stats|status/buildinfo)')
OPTION_PATH = re.compile(r'/loki/api/v1/label/(model|provider|source)/values')
OPTION_SELECTOR = '{llm_dashboard_options="session"}'
VIEW = re.compile(r'\{llm_dashboard_view="([a-z_]+)"\}\s*\|\s*label_format\s+(.+)')
DIRECTIVE = re.compile(r'([a-z_]+)="([A-Za-z0-9._%*+,!()\'~-]*)"')
LEGACY_SCOPE = re.compile(r' \| llmd_scope="([^"]*)" \| llmd_source="([^"]*)"( \| llmd_unscoped="true")?')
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
    with upstream(path, QUERY_TIMEOUT) as response:
        return response.status, response.read(32 * 1024 * 1024 + 1)


@contextlib.contextmanager
def upstream(path, timeout):
    connection = http.client.HTTPConnection(LOKI_HOST, 3100, timeout=timeout)
    try:
        connection.request('GET', path)
        yield connection.getresponse()
    finally:
        connection.close()


def option_values(field, parameters):
    end = int(parameters['end'][0])
    start = max(int(parameters['start'][0]), end - MAX_RANGE)
    if not 0 <= start < end:
        raise ValueError
    selector = ('{schema_version="2",agent="omp",event_kind="token_usage"}' if field == 'provider' else
                '{schema_version=~"1|2",agent=~"claude_code|codex|omp",event_kind="token_usage"}')
    duration_ms = (end - start + 999_999) // 1_000_000
    choice = '{{ default .agent .source_key }}' if field == 'source' else f'{{{{ default "unknown" .{field} }}}}'
    query = f'sum by (choice) (count_over_time({selector} | json | label_format choice=`{choice}` [{duration_ms}ms]))'
    path = '/loki/api/v1/query?' + urlencode({'query': query, 'time': end - 1})
    status, body = request(path)
    if status != 200:
        return status, b'{"status":"error","error":"Loki options unavailable"}'
    if len(body) > 32 * 1024 * 1024:
        return 502, b'{"status":"error","error":"Loki response size limit exceeded"}'
    values = sorted({sample['metric']['choice'] for sample in json.loads(body)['data']['result']})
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
    if filters['workspace']:
        pattern = '(?:' + '|'.join(re.escape(value) for value in filters['workspace']) + ')'
        selector += ' | json candidate_workspace="workspace" | candidate_workspace=~' + json.dumps(pattern)
    if filters['session']:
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
            labels = stream['stream']
            for timestamp, line, *_ in stream['values']:
                stamp = int(timestamp)
                if start <= stamp < end:
                    event = json.loads(line)
                    event['time'] = stamp
                    event['agent'] = agent
                    event['client'] = labels.get('client', '')
                    event['event_kind'] = kind
                    if kind == 'tool_activity' and 'tool_category' not in event:
                        event['tool_category'] = labels.get('tool_category', 'unknown')
                    events.append(event)
        return events, f'{agent}: ログ行数上限 ({ROW_LIMIT})' if sum(len(s['values']) for s in data['data']['result']) >= ROW_LIMIT else ''
    except (OSError, http.client.HTTPException, ValueError, KeyError, TypeError):
        return [], f'{agent}: Loki 問い合わせ失敗またはタイムアウト'


def observations(start, end, filters, kind):
    agents = tuple(agent for agent in AGENTS if not filters['agent'] or agent in filters['agent'])
    if not agents:
        return [], []
    targets = [(agent, kind) for agent in agents]
    if 'omp' in agents:
        # The same sequence space is shared by omp responses and tools.
        targets.append(('omp', 'tool_activity' if kind == 'token_usage' else 'token_usage'))
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(targets)) as pool:
        results = list(pool.map(lambda target: fetch(target[0], start, end, filters, target[1]), targets))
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
    collided = {key for values in by_sequence.values() if len(values) > 1 for key in values}
    for key, copies in by_record.items():
        records = tuple(copies.values())
        if key[0] == 'omp' and len(records) > 1:
            attributed = [event for event in records if event.get('session_key')]
            provisional = [event for event in records if not event.get('session_key')]
            if len(attributed) == 1 and provisional:
                # A later sync may prove an existing orphan's parent without
                # changing its observation. Other changes remain conflicts.
                def observation(event):
                    return {name: value for name, value in event.items()
                            if name not in ('session_key', 'attribution', 'seq', 'record_digest', 'observed_at')}
                witnessed = observation(attributed[0])
                if all(observation(event) == witnessed for event in provisional):
                    records = (attributed[0],)
        yield records, key in collided


def token_parts(event):
    logical = event.get('logical_input_tokens')
    cached = event.get('cache_read_tokens' if event['agent'] == 'omp' else 'cached_input_tokens')
    output = event.get('output_tokens')
    if event['agent'] == 'omp' and event.get('usage_state') != 'observed':
        return None, None, None, output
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


def action_link(start, end, filters, agent, source, session):
    values = [('from', start // 1_000_000), ('to', end // 1_000_000),
              ('var-agent', agent), ('var-source', source), ('var-session', session)]
    values += [(f'var-{name}', value) for name in ('client', 'workspace', 'provider', 'model', 'originator', 'session_source')
               for value in filters[name]]
    return '/d/agent-comparison-investigation-editing?' + urlencode(values)


def tokens_rows(events, filters, errors, start, end):
    groups = collections.defaultdict(list)
    unattributed = 0
    for copies, sequence_conflict in unique(event for event in events
                                            if event['agent'] == 'omp' or event.get('usage_scope') == 'model_response'):
        relevant = [event for event in copies if event['event_kind'] == 'token_usage' and matches(event, filters)]
        if not relevant:
            continue
        keys = {identity(event) for event in relevant}
        if any(not session for _, _, session in keys):
            unattributed += 1
        for identity_key in keys:
            if not identity_key[2]:
                continue
            session_records = [event for event in relevant if identity(event) == identity_key]
            conflict = sequence_conflict or len(copies) > 1
            sample = (None,) * len(TOKEN_FIELDS)
            if not sequence_conflict and len(session_records) == len(copies):
                observed = [token_parts(event) for event in session_records]
                sample = tuple(values[0] if all(value == values[0] for value in values) else None
                               for values in zip(*observed))
            roles = {event.get('agent_role') for event in session_records}
            groups[identity_key].append((sample, conflict, roles.pop() if len(roles) == 1 else None,
                                         min(event['time'] for event in session_records),
                                         max(event['time'] for event in session_records),
                                         any(event.get('event_id_basis') == 'derived' for event in session_records)))
    names = prefixes(groups)
    rows = []
    for (agent, source, session), records in groups.items():
        samples = [sample for sample, *_ in records]
        complete_count = sum(all(value is not None for value in sample[:3]) for sample in samples)
        complete = complete_count == len(samples)
        derived = any(record[5] for record in records)
        conflicts = sum(record[1] for record in records)
        reasons = []
        if derived:
            reasons.append('推定した記録キー')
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
        if any(sample[2] is None for sample in samples):
            totals['uncached'] = None
        denominator = totals['logical'] if complete else None
        ratio = totals['cached'] / denominator if denominator else None
        if complete and not denominator:
            reasons.append('分母ゼロ')
        roles = {role: sum(record[0][2] for record in records if record[2] == role)
                 for role in ('main', 'subagent', 'advisor')} if agent == 'omp' and complete else {}
        rows.append(dict(agent=agent, source=source, session_key=session, session=names.get(session, session) if agent == 'omp' else session,
                         **totals, **roles, responses=len(records), observed=complete_count, cache_ratio=ratio,
                         coverage=complete_count / len(records), first_seen=min(record[3] for record in records) // 1_000_000,
                         last_seen=max(record[4] for record in records) // 1_000_000,
                         missing_reason='、'.join(reasons) or 'なし', complete=complete and not derived,
                         action_url=action_link(start, end, filters, agent, source, session),
                         scope='取得分' if errors else '選択モデルの応答分' if filters['provider'] or filters['model'] else '期間内の観測分'))
    rows.sort(key=lambda row: (not row['complete'], -(row['uncached'] or 0), *(row[key] for key in KEY)))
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


def tool_views(events, filters, errors):
    views = {name: {} for name in ('tool_reference', 'tool_coverage', 'tool_reread', 'tool_failure')}
    selected = collections.defaultdict(list)
    received = set()
    for copies, sequence_conflict in unique(events):
        tools = [event for event in copies if event['event_kind'] == 'tool_activity']
        if not tools:
            continue
        received.update(event['agent'] for event in tools)
        if sequence_conflict or len(copies) > 1:
            if any(matches(event, filters) for event in tools):
                errors.append('ツール完了の競合')
        elif matches(tools[0], filters):
            selected[tools[0]['agent']].append(tools[0])
    rows = []
    for agent in AGENTS:
        if filters['agent'] and agent not in filters['agent']:
            continue
        records = selected[agent]
        references = [event for event in records if event.get('operation') in ('read', 'search', 'grep', 'glob')]
        observed = sum(type(event.get('success')) is bool for event in records)
        failed = sum(event.get('success') is False for event in records)
        rate = f'{failed/observed:.1%}' if observed else '分母ゼロ'
        column = f'value_{agent}'
        no_results = '条件の不一致' if agent in received else '未受信'
        views['tool_reference'][column] = (('取得分 ' + str(len(references)) if records else '取得分・不明') if errors
                                           else str(len(references)) if records else no_results)
        if agent == 'omp':
            coverage = reread = '取得非対応'
        elif errors:
            coverage = reread = '取得分・不明'
        elif not records:
            coverage = reread = no_results
        elif filters['session']:
            reads = [event for event in references if event['operation'] == 'read']
            confirmed = sum(bool((event.get('file_path') or event.get('target_paths'))
                                 and event.get('reference_confidence') == 'exact'
                                 and event.get('workspace')
                                 and event.get('workspace_basis') in ('repo', 'cwd')) for event in reads)
            coverage = f'{confirmed/len(reads):.1%}' if reads else '分母ゼロ'
            # Legacy records keep a root basename and a relative path, not a
            # stable input identity. Report coverage without guessing equality.
            reread = '不明' if reads else '分母ゼロ'
        else:
            known = [event for event in references if event.get('file_path') or event.get('target_paths')]
            known_reads = [event for event in known if event['operation'] == 'read']
            destinations = collections.Counter(
                (*identity(event), event.get('workspace'), path)
                for event in known_reads
                if identity(event)[2] and event.get('reference_confidence') == 'exact'
                for path in set(event.get('target_paths') or [event['file_path']])
            )
            coverage = f'{len(known)/len(references):.1%}' if references else '分母ゼロ'
            reread = f'{sum(count-1 for count in destinations.values())}件（下限）' if known_reads else '不明'
        views['tool_coverage'][column] = coverage
        views['tool_reread'][column] = reread
        views['tool_failure'][column] = ('取得分・不明' if errors else f'{rate} / 成否不明 {len(records)-observed}件'
                                         if records else no_results)
        for event in records:
            ok = event.get('success')
            rows.append(dict(time=event['time'], agent=agent, operation=event.get('operation','unknown'),
                             category=event.get('tool_category','unknown'),
                             detection=event.get('detection_source',event.get('reference_confidence','unknown')),
                             outcome='成功' if ok is True else '失敗' if ok is False else '不明'))
    rows.sort(key=lambda row: (row['time'], row['agent'], row['operation']))
    for order, row in enumerate(rows):
        row['time'] //= 1_000_000
        row['order'] = order
        row['scope'] = '取得分' if errors else '期間内の観測分'
    return {**{name:[row] for name,row in views.items()}, 'tool_sequence':rows}


def dataset(start, end, selections, kind):
    filters = dict(selections)
    cutoff = time.time_ns() - MAX_RANGE
    events, errors = observations(max(start, cutoff), end, filters, kind) if end > cutoff else ([], [])
    if start < cutoff:
        errors.append('保持期間外を含む')
    if kind == 'tool_activity':
        return tool_views(events, filters, errors)
    return tokens_rows(events, filters, errors, start, end)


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
                errors = ['問い合わせ同時実行の上限']
                result = (tool_views([], dict(filters), errors) if kind == 'tool_activity'
                          else tokens_rows([], dict(filters), errors, start, end))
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
                pattern = '(?:' + '|'.join(re.escape(value) for value in values) + ')'
                selected += f' | {field}=~' + json.dumps(pattern)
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
                if parameters.get('query') == [OPTION_SELECTOR]:
                    self.send_json(*option_values(option[1], parameters))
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
