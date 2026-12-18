"""Run the investigation panels against synthetic events in the isolated Loki stack."""
import runpy
import sys
import time
import uuid

fixture = runpy.run_path('tests/session-query.py')
put, query = fixture['put'], fixture['query']
DASHBOARD = 'investigation-editing'
ACTIONS = {
    'Search Events': 'search', 'Write Events': 'write', 'Unique Files Lower Bound': 'unique',
    'External Reference Events': 'external', 'Exact / Heuristic': 'confidence',
}


def legacy(session, stamp, key, op, model, *, status='complete'):
    return {'session_id': session, 'event_timestamp': stamp, 'event_kind': 'tool_activity',
            'source_event': 'codex.tool_result:fixture', 'event_id': f'{session}-{key}', 'normalization_status': status,
            'model': model, 'operation': op, 'success': False, 'file_path': 'fixture/' + key,
            'reference_confidence': 'exact', 'path_scope': 'external'}


def action_counts():
    now = time.time_ns() - 2_000_000_000
    session, unrelated = uuid.uuid4().hex, uuid.uuid4().hex
    disputed = legacy(session, now + 1, 'split-model', 'search', 'alpha')
    moved = legacy(session, now + 3, 'split-operation', 'search', 'alpha')
    put([('codex', event) for event in (
        disputed, dict(disputed, model='beta'), moved,
        legacy(session, now + 4, 'search-confirmed', 'search', 'alpha'),
        legacy(session, now + 5, 'search-unconfirmed', 'search', 'alpha', status='partial'),
        legacy(session, now + 6, 'write-confirmed', 'write', 'alpha'),
        legacy(session, now + 7, 'write-unconfirmed', 'write', 'alpha', status='partial'),
        legacy(unrelated, now + 8, 'unrelated-search', 'search', 'alpha'),
    )], now + 1)
    # A conflict outside the chosen period still changes which operation can be confirmed.
    put([('codex', dict(moved, operation='write'))], now - 60_000_000_000)
    for title, key in ACTIONS.items():
        col = key + '_codex' + ('_exact' if key == 'confidence' else '')
        alpha, = query(DASHBOARD, title, now, now + 20, agent='codex', source='codex', session=session, model='alpha')
        assert alpha[col] == 1, (title, alpha)
        beta = query(DASHBOARD, title, now, now + 20, agent='codex', source='codex', session=session, model='beta')
        assert not any(row.get(col) is not None for row in beta), (title, beta)
    print('OK: legacy action counts and file lower bounds exclude unknown identity, model and operation')


def mixed_path_scopes():
    now = time.time_ns() - 2_000_000_000
    session = uuid.uuid4().hex
    reads = [
        dict(legacy(session, now + 1, 'tail', 'read', 'alpha'), file_path='app/main.ts', path_scope='relative_tail'),
        dict(legacy(session, now + 2, 'full', 'read', 'alpha'), file_path='src/app/main.ts', path_scope='workspace'),
        dict(legacy(session, now + 3, 'child-cwd', 'read', 'alpha'), file_path='main.ts', path_scope='workspace'),
        dict(legacy(session, now + 4, 'distinct-tail', 'read', 'alpha'), file_path='app/other.ts', path_scope='relative_tail'),
        dict(legacy(session, now + 5, 'distinct-same-name', 'read', 'alpha'), file_path='tests/main.ts', path_scope='workspace'),
    ]
    put([('codex', event) for event in reads], now + 1)
    files, = query(DASHBOARD, 'Unique Files Lower Bound', now, now + 20, agent='codex', session=session)
    assert files['unique_codex'] == 3, files
    print('OK: overlapping suffixes are not double counted; incompatible suffixes establish distinct files')


def capped_actions():
    now = time.time_ns() - 2_000_000_000
    session, source = str(uuid.uuid4()), str(uuid.uuid4())
    def tool(number, model, operation, success):
        key = f'{number:064x}'
        return {'event_kind': 'tool_activity', 'session_key': session, 'seq': number,
                'source_key': source, 'record_key': key, 'record_digest': key,
                'provider': 'test-provider', 'model': model, 'agent_role': 'main',
                'operation': operation, 'success': success}

    put([('omp', tool(1, 'alpha', 'read', False))], now + 1)
    put([('omp', dict(tool(1, 'beta', 'read', False), record_digest='b' * 64))], now + 1)
    put([('codex', dict(legacy(session, now + 2, 'independent', 'search', 'alpha'), success=True))], now + 2)
    put([('omp', tool(i, 'alpha', 'execute', True)) for i in range(2, 30)], now + 30)
    selection = {'session': session, 'model': 'alpha'}
    for stop in (now + 4, now + 70):
        actions = query(DASHBOARD, 'ツール実行順序', now, stop, **selection)
        assert all(row['agent'] != 'omp' or row['outcome'] != '失敗' for row in actions), actions
        rate, = query(DASHBOARD, 'ツール失敗率と成否不明', now, stop, **selection)
        assert '失敗 0／分母 1' in rate['value_codex'], rate
    refs, = query(DASHBOARD, 'Reference Events', now, now + 70, **selection)
    assert refs['value_omp'] == '取得分・不明', refs
    print('OK: a capped model-specific action scan cannot attribute a disputed failure; independently verified Codex remains')


def collector_fixture_counts():
    end = time.time_ns()
    start = end - 300_000_000_000
    files, = query(DASHBOARD, 'Unique Files Lower Bound', start, end, workspace='behavior-bench')
    writes, = query(DASHBOARD, 'Write Events', start, end, workspace='behavior-bench')
    assert (files['unique_claude_code'], files['unique_codex']) == (2, 1), files
    assert writes.get('write_claude_code') is None and writes['write_codex'] == 1, writes
    print('OK: confirmed file lower bounds and edit counts on normalized Collector fixtures')


if __name__ == '__main__':
    if sys.argv[1:] == ['--behavior-only']:
        collector_fixture_counts()
    else:
        if sys.argv[1:] != ['--capped-only']:
            action_counts()
            mixed_path_scopes()
        if sys.argv[1:] != ['--counts-only']:
            capped_actions()
