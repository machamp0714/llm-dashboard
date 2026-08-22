#!/usr/bin/env bash
set -euo pipefail

test_compose=(docker compose -p cc-telemetry-test -f tests/compose.yml)
tmp_dir=""

cleanup() {
  "${test_compose[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
  if [[ -n "$tmp_dir" ]]; then
    rm -rf "$tmp_dir"
  fi
}

show_diagnostics() {
  printf 'テレメトリfixtureの取り込みが30秒以内に完了しませんでした。\n' >&2
  "${test_compose[@]}" logs >&2 || true
}

trap cleanup EXIT
cleanup
tmp_dir="$(mktemp -d)"

render_fixture() {
  local source_file=$1
  local rendered_file=$2
  local now
  now="$(date +%s)000000000"
  jq --arg now "$now" \
    'walk(if type == "string" and . == "__TIME_UNIX_NANO__" then $now else . end)' \
    "$source_file" >"$rendered_file"
}

wait_for_otlp_endpoint() {
  local deadline=$((SECONDS + 30))

  while (( SECONDS < deadline )); do
    if curl -s -o /dev/null http://127.0.0.1:14318/; then
      return 0
    fi
    sleep 1
  done

  show_diagnostics
  return 1
}

wait_for_ingestion() {
  local deadline=$((SECONDS + 30))

  while (( SECONDS < deadline )); do
    if curl -fsS -G --data-urlencode 'query={service_name=~".+"}' http://127.0.0.1:13100/loki/api/v1/query_range \
      | jq -e '.status == "success" and (.data.result | length > 0)' >/dev/null \
      && curl -fsS http://127.0.0.1:18889/metrics \
      | grep -q 'claude_code_token_usage' \
      && curl -fsS http://127.0.0.1:18889/metrics \
      | grep -q 'codex_turn_token_usage'; then
      return 0
    fi
    sleep 1
  done

  show_diagnostics
  return 1
}

"${test_compose[@]}" up -d
wait_for_otlp_endpoint

render_fixture tests/fixtures/claude-logs.json "$tmp_dir/claude-logs.json"
render_fixture tests/fixtures/codex-logs.json "$tmp_dir/codex-logs.json"
render_fixture tests/fixtures/claude-metrics.json "$tmp_dir/claude-metrics.json"
render_fixture tests/fixtures/codex-metrics.json "$tmp_dir/codex-metrics.json"

curl -fsS -H 'Content-Type: application/json' \
  --data-binary @"$tmp_dir/claude-logs.json" \
  http://127.0.0.1:14318/v1/logs
curl -fsS -H 'Content-Type: application/json' \
  --data-binary @"$tmp_dir/codex-logs.json" \
  http://127.0.0.1:14318/v1/logs
curl -fsS -H 'Content-Type: application/json' \
  --data-binary @"$tmp_dir/claude-metrics.json" \
  http://127.0.0.1:14318/v1/metrics
curl -fsS -H 'Content-Type: application/json' \
  --data-binary @"$tmp_dir/codex-metrics.json" \
  http://127.0.0.1:14318/v1/metrics

wait_for_ingestion
