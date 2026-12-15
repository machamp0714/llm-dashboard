// Run with playwright-cli run-code against Grafana 11.4 on the isolated tests/compose.yml network.
// Open that Grafana's /api/health first; seed only the isolated Loki published by tests/compose.yml.
async page => {
  const grafana = page.url().match(/^(http:\/\/127\.0\.0\.1:\d+)\/api\/health$/)?.[1];
  const day = 86_400_000;
  const to = Date.now() - 60_000;
  const from = to - 3 * day;
  const session = n => `314159${String(n).padStart(2, '0')}-0000-4000-8000-000000000000`;
  const source = '00000000-0000-4000-8000-000000000009';
  const provider = 'example+local';
  const model = 'example[1m]';
  const assert = (condition, message) => { if (!condition) throw new Error(message); };
  const digest = n => n.toString(16).padStart(64, '0');
  const observation = (time, id, n, fields) => [String(BigInt(time) * 1_000_000n), JSON.stringify({
    session_key: session(n), source_key: source, record_key: digest(id), record_digest: digest(id),
    seq: id, agent_role: 'main', provider, model, ...fields,
  })];
  const token = (time, id, n, uncached, cached = 5) => observation(time, id, n, {
    usage_state: 'observed', logical_input_tokens: uncached + 5, cache_read_tokens: cached, output_tokens: 1,
  });
  const values = [token(from + day / 2, 1, 1, 1000), token(to - day / 2, 2, 1, 1000),
    token(to - 1.5 * day, 3, 2, 1500), token(to - day / 2 + 1, 4, 3, 2500, null)];
  for (let n = 10; n < 20; n++) values.push(token(to - (n < 15 ? 2.5 : 0.5) * day + n, n, n, n));
  const tools = [observation(from + day / 2, 21, 1, { operation: 'read', success: true }),
    observation(to - day / 2, 22, 1, { operation: 'read', success: false }),
    observation(to - 1.5 * day, 23, 2, { operation: 'write', success: true })];
  assert(grafana, 'Open the isolated Grafana /api/health before running the probe');
  const seeded = await page.request.post('http://127.0.0.1:13100/loki/api/v1/push', {
    timeout: 4000, data: { streams: [['token_usage', values], ['tool_activity', tools]].map(([event_kind, lines]) => ({
      stream: { agent: 'omp', client: 'cli', schema_version: '2', event_kind },
      values: lines.sort(([a], [b]) => a.localeCompare(b)),
    })) },
  });
  assert(seeded.status() === 204, `Isolated Loki fixture push returned HTTP ${seeded.status()}`);
  await page.setViewportSize({ width: 1920, height: 1000 });

  const bodyFor = request => request.url().split('?')[0] === `${grafana}/api/ds/query` && request.postDataJSON();
  const ranges = new Map();
  page.on('request', request => {
    const body = bodyFor(request);
    if (!body) return;
    for (const { expr } of body.queries || []) {
      const view = expr?.match(/\{llm_dashboard_view="([a-z_]+)"\}/)?.[1];
      if (!view) continue;
      if (!ranges.has(view)) ranges.set(view, []);
      ranges.get(view).push([Number(body.from), Number(body.to)]);
    }
  });
  const panel = (path, id) => `${grafana}${path}&viewPanel=panel-${id}`;
  async function view(url, name) {
    const [answer] = await Promise.all([
      page.waitForResponse(r => bodyFor(r.request())?.queries?.some(q =>
        q.expr?.includes(`{llm_dashboard_view="${name}"}`)), { timeout: 5000 }),
      page.goto(url, { waitUntil: 'domcontentloaded', timeout: 5000 }),
    ]);
    assert(JSON.stringify(ranges.get(name)) === JSON.stringify([[from, to]]),
      `${name}: expected one request for the exact 3-day range; got ${JSON.stringify(ranges.get(name))}`);
    assert(answer.ok(), `${name}: Grafana query returned HTTP ${answer.status()}`);
    return Object.values((await answer.json()).results).flatMap(result => (result.frames || []).flatMap(frame => {
      const line = frame.schema.fields.findIndex(field => field.name === 'Line');
      return (frame.data.values[line] || []).map(row => JSON.parse(row));
    }));
  }

  const pick = `?from=${from}&to=${to}&var-agent=omp&var-model=${encodeURIComponent(model)}&var-provider=${encodeURIComponent(provider)}&var-source=${encodeURIComponent(source)}`;
  const tokens = `/d/agent-comparison-tokens-cache${pick}`;
  const counts = await view(panel(tokens, 18), 'session_counts');
  assert(counts.length === 1 && counts[0].total_count === 13 && counts[0].ranked_count === 12 && counts[0].missing_count === 1,
    'Counts must describe the same whole-period set as the bars and table');
  const bars = (await view(panel(tokens, 19), 'session_bars')).sort((a, b) => a.order - b.order);
  assert(bars.length === 10 && bars[0].uncached === 2000 && bars[1].uncached === 1500,
    'A split session must lead the single top 10 with both days of input');
  const table = await view(panel(tokens, 20), 'session_table');
  for (const [index, value] of [[3, model], [4, provider], [5, source]]) {
    const picker = page.getByRole('combobox').nth(index);
    await picker.click();
    await page.getByRole('option', {name: value, exact: true}).waitFor({timeout: 3000});
    await picker.press('Escape');
  }
  const leader = table.filter(row => row.session_key === session(1));
  assert(table.length === 13 && leader.length === 1 && leader[0].uncached === 2000 && leader[0].responses === 2,
    'The table must include one row with both days of input for the split session');
  await page.getByRole('row').filter({hasText: session(1).slice(0, 8)})
    .getByText('なし', {exact: true}).waitFor({timeout: 3000});
  const href = await page.locator(`a[href*="var-session=${session(1)}"]`).first().getAttribute('href', { timeout: 4000 });
  const linked = await page.evaluate(url => {
    const { pathname, search, searchParams } = new URL(url, location.origin);
    return { path: pathname + search, bounds: ['from', 'to'].map(key => Number(searchParams.get(key))),
      session: searchParams.get('var-session'), source: searchParams.get('var-source'),
      model: searchParams.get('var-model'), provider: searchParams.get('var-provider') };
  }, href);
  assert(linked.bounds[0] === from && linked.bounds[1] === to && linked.session === session(1) && linked.source === source &&
    linked.model === model && linked.provider === provider,
    'The rendered session link must preserve both range bounds and the full session and source keys');
  const sequence = await view(panel(linked.path, 17), 'tool_sequence');
  assert(sequence.map(row => row.outcome).sort().join(',') === '失敗,成功',
    'The linked session sequence must include only the selected session on both days');
  for (const [id, name] of [[3, 'tool_reference'], [5, 'tool_coverage'], [6, 'tool_reread'], [18, 'tool_failure']]) {
    assert((await view(panel(linked.path, id), name)).length === 1, `${name}: expected one whole-period result`);
  }
  assert([...ranges.values()].every(requests => requests.length === 1), 'Grafana sent duplicate virtual requests');

  // An unchanged ordinary Loki logs panel must still use three 24-hour requests.
  const normal = [];
  await Promise.all([
    page.waitForResponse(response => {
      const body = bodyFor(response.request());
      if (!body || !body.queries.some(q => q.legendFormat === 'new / safe tool event')) return false;
      assert(response.ok(), `Normal Loki query returned HTTP ${response.status()}`);
      normal.push([Number(body.from), Number(body.to)]);
      return normal.length === 3;
    }, { timeout: 5000 }),
    page.goto(panel(`/d/cc-tools-activity${pick}`, 4), { waitUntil: 'domcontentloaded', timeout: 5000 }),
  ]);
  normal.sort(([a], [b]) => a - b);
  assert(normal.every(([start, end], index) => start === from + index * day && end === from + (index + 1) * day),
    'Normal Loki requests must still cover three adjacent daily ranges');
  return 'OK: 8 virtual views used the exact 3-day range once; counts, ranking, session link and linked sequence are whole-period; normal logs still split';
}
