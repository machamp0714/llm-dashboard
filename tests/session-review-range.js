// Run with playwright-cli run-code against Grafana 11.4 on the isolated tests/compose.yml network.
// Open that Grafana's /api/health first; seed only the isolated Loki published by tests/compose.yml.
async page => {
  const endpoint = page.url().match(/^(http:\/\/127\.0\.0\.1:\d+)\/api\/health(?:\?lokiPort=(\d{1,5}))?$/);
  const grafana = endpoint?.[1];
  const loki = `http://127.0.0.1:${endpoint?.[2] || 13100}`;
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
  values.push(observation(to - day / 2 + 2, 25, 1, { provider: 'other+local', usage_state: 'observed',
    logical_input_tokens: 35, cache_read_tokens: 5, output_tokens: 1 }));
  const tools = [observation(from + day / 2, 21, 1, { operation: 'read', success: true }),
    observation(to - day / 2, 22, 1, { operation: 'read', success: false }),
    observation(to - 1.5 * day, 23, 2, { operation: 'write', success: true }),
    observation(to - 1.5 * day + 1, 24, 2, { operation: 'write', success: true, model: 'tool-only' })];
  const wideModels = Array.from({length: 34}, (_, i) => `choice+${i}[1m]`);
  const wideFrom = to - 60_000;
  const wide = wideModels.map((name, i) => observation(wideFrom + 1 + i, i + 50, 50, {
    model: name, usage_state: 'observed', logical_input_tokens: 9, cache_read_tokens: 2, output_tokens: 4,
  }));
  assert(grafana, 'Open the isolated Grafana /api/health before running the probe');
  const seeded = await page.request.post(`${loki}/loki/api/v1/push`, {
    timeout: 4000, data: { streams: [['token_usage', values, 'cli'], ['tool_activity', tools, 'cli'],
      ['token_usage', wide, 'alternate']].map(([event_kind, lines, client]) => ({
      stream: { agent: 'omp', client, schema_version: '2', event_kind },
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
  async function view(url, name, start = from, end = to) {
    const prior = ranges.get(name)?.length || 0;
    const [answer] = await Promise.all([
      page.waitForResponse(r => bodyFor(r.request())?.queries?.some(q =>
        q.expr?.includes(`{llm_dashboard_view="${name}"}`)), { timeout: 5000 }),
      page.goto(url, { waitUntil: 'domcontentloaded', timeout: 5000 }),
    ]);
    const current = ranges.get(name)?.slice(prior);
    assert(JSON.stringify(current) === JSON.stringify([[start, end]]),
      `${name}: expected one exact-range request; got ${JSON.stringify(current)}`);
    assert(answer.ok(), `${name}: Grafana query returned HTTP ${answer.status()}`);
    return Object.values((await answer.json()).results).flatMap(result => (result.frames || []).flatMap(frame => {
      const line = frame.schema.fields.findIndex(field => field.name === 'Line');
      return (frame.data.values[line] || []).map(row => JSON.parse(row));
    }));
  }

  const pick = `?from=${from}&to=${to}&var-agent=omp&var-client=cli&var-model=${encodeURIComponent(model)}&var-provider=${encodeURIComponent(provider)}&var-source=${encodeURIComponent(source)}`;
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
    if (index === 3) {
      assert(await page.getByRole('option', {name: wideModels[0], exact: true}).count() === 0,
        'Token models must respect the selected client');
      assert(await page.getByRole('option', {name: 'tool-only', exact: true}).count() === 0,
        'The token dashboard must not offer tool-only models');
    }
    await picker.press('Escape');
  }
  const leader = table.filter(row => row.session_key === session(1));
  assert(table.length === 13 && leader.length === 1 && leader[0].uncached === 2000 && leader[0].responses === 2,
    'The table must include one row with both days of input for the split session');
  await page.getByRole('row').filter({hasText: session(1).slice(0, 8)})
    .getByText('なし', {exact: true}).waitFor({timeout: 3000});
  const selectedRow = page.getByRole('row').filter({hasText: session(1).slice(0, 8)});
  const href = await selectedRow.locator('a[href*="investigation-editing"]').getAttribute('href', {timeout: 4000});
  const modelHref = await selectedRow.locator('a[href*="viewPanel=panel-21"]').getAttribute('href', {timeout: 4000});
  assert(modelHref.includes(`var-session=${session(1)}`), 'The breakdown link must retain the complete session');
  const breakdownPath = await page.evaluate(href => {
    const url = new URL(href, location.origin);
    url.searchParams.delete('var-provider');
    return url.pathname + url.search;
  }, modelHref);
  const breakdown = await view(`${grafana}${breakdownPath}`, 'session_models');
  assert(breakdown.length === 2 && breakdown.every(row => row.session_key === session(1) && row.model === model)
    && breakdown.find(row => row.provider === provider)?.uncached === 2000
    && breakdown.find(row => row.provider === 'other+local')?.uncached === 30,
    'The native breakdown must distinguish providers of the same model within the selected session');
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
  const toolPicker = page.getByRole('combobox').nth(3);
  await toolPicker.click();
  await page.getByRole('option', {name: 'tool-only', exact: true}).waitFor({timeout: 3000});
  await toolPicker.press('Escape');
  for (const [id, name] of [[3, 'tool_reference'], [4, 'tool_unique_support'], [5, 'tool_coverage'], [6, 'tool_reread'], [18, 'tool_failure']]) {
    assert((await view(panel(linked.path, id), name)).length === 1, `${name}: expected one whole-period result`);
    if (id === 4) await page.getByText('取得非対応', {exact: true}).waitFor({timeout: 3000});
  }
  assert([...ranges.values()].every(requests => requests.length === 1), 'Grafana sent duplicate virtual requests');
  const wideQuery = `/d/agent-comparison-tokens-cache?from=${wideFrom}&to=${to}&var-agent=omp&var-client=alternate`
    + wideModels.map(value => `&var-model=${encodeURIComponent(value)}`).join('');
  const wideRows = await view(panel(wideQuery, 20), 'session_table', wideFrom, to);
  const linkedChoices = await page.evaluate(href => new URL(href, location.origin).searchParams.getAll('var-model'),
    wideRows[0]?.action_url);
  assert(linkedChoices.sort().join(',') === [...wideModels].sort().join(','),
    '34 URL selections must survive Grafana interpolation and return on the data link as repeated values');
  const live = tokens.replace(`from=${from}&to=${to}`, 'from=now-30d&to=now');
  const beforeLive = ranges.get('session_counts').length;
  const [liveAnswer] = await Promise.all([
    page.waitForResponse(r => bodyFor(r.request())?.queries?.some(q =>
      q.expr?.includes('{llm_dashboard_view="session_counts"}')), {timeout: 5000}),
    page.goto(panel(live, 18), {waitUntil: 'domcontentloaded', timeout: 5000}),
  ]);
  const liveRanges = ranges.get('session_counts').slice(beforeLive);
  assert(liveRanges.length === 1 && liveRanges[0][1] - liveRanges[0][0] === 30 * day,
    'The live 30-day period must stay an exact, whole-period range');
  assert(liveAnswer.ok() && JSON.stringify(await liveAnswer.json()).includes('期間内の観測分'),
    'The live 30-day period must not be reported as outside retention');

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
  return 'OK: whole-period counts, ranking, model breakdown and linked sequence; scoped pickers and repeated URL values; normal logs still split';
}
