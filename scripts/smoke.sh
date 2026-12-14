#!/usr/bin/env bash
set -euo pipefail

mode="${1:-smoke}"
metric_prefixes=(claude_code codex agent_telemetry otelcol)
smoke_tmp_dir="$(mktemp -d)"
trap 'rm -rf "$smoke_tmp_dir"' EXIT

compose_http_endpoint() {
  local service=$1
  local container_port=$2
  local published
  local host
  local port

  published="$(docker compose port "$service" "$container_port" 2>/dev/null | tail -n 1)"
  if [[ -z "$published" || "$published" != *:* ]]; then
    printf 'NG: %s:%s のhost公開portを解決できません\n' "$service" "$container_port" >&2
    return 1
  fi

  host="${published%:*}"
  port="${published##*:}"
  case "$host" in
    0.0.0.0|::|'[::]') host=127.0.0.1 ;;
  esac
  printf 'http://%s:%s' "$host" "$port"
}

prometheus_endpoint() {
  compose_http_endpoint prometheus 9090
}

loki_endpoint() {
  compose_http_endpoint loki 3100
}

query_metric_names() {
  local prometheus_url=$1
  local result_file=$2

  if ! curl -fsS "$prometheus_url/api/v1/label/__name__/values" >"$result_file"; then
    echo 'NG: Prometheus metric name APIへ接続できません' >&2
    return 1
  fi
  if ! jq -e '.status == "success" and (.data | type == "array")' "$result_file" >/dev/null; then
    echo 'NG: Prometheus metric name APIがsuccessを返しません' >&2
    return 1
  fi
}

print_metric_names() {
  local prometheus_url
  local result_file
  local prefix
  local count

  prometheus_url="$(prometheus_endpoint)"
  result_file="$smoke_tmp_dir/metric-names.json"
  query_metric_names "$prometheus_url" "$result_file"

  echo 'Prometheus metric family:'
  for prefix in "${metric_prefixes[@]}"; do
    count="$(jq -r --arg prefix "$prefix" '[.data[] | select(startswith($prefix))] | length' "$result_file")"
    if (( count == 0 )); then
      printf '  %s: 未受信\n' "$prefix"
    else
      printf '  %s: %s件\n' "$prefix" "$count"
      jq -r --arg prefix "$prefix" '.data[] | select(startswith($prefix)) | "    " + .' "$result_file"
    fi
  done
}

assert_compose_services() {
  local state_file

  echo '[1/5] Docker Compose service状態'
  docker compose ps
  state_file="$smoke_tmp_dir/compose-state.json"
  docker compose ps --format json | jq -s '.' >"$state_file"
  if ! jq -e '
    ["otelcol", "prometheus", "loki", "grafana"] as $expected
    | ([.[].Service] | unique) as $observed
    | ($expected - $observed | length) == 0
      and all(.[];
        .State == "running"
        and ((.Health // "") == "" or .Health == "healthy")
      )
  ' "$state_file" >/dev/null; then
    echo 'NG: 必須serviceがrunning/healthyではありません' >&2
    return 1
  fi
}

assert_http_health() {
  local collector_url
  local prometheus_url
  local loki_url
  local grafana_url
  local grafana_health

  echo '[2/5] Collector / Prometheus / Loki / Grafana health'
  collector_url="$(compose_http_endpoint otelcol 13133)"
  prometheus_url="$(prometheus_endpoint)"
  loki_url="$(loki_endpoint)"
  grafana_url="$(compose_http_endpoint grafana 3000)"

  curl -fsS "$collector_url/" >/dev/null || {
    echo 'NG: Collector health endpointが応答しません' >&2
    return 1
  }
  curl -fsS "$prometheus_url/-/ready" >/dev/null || {
    echo 'NG: Prometheus ready endpointが応答しません' >&2
    return 1
  }
  curl -fsS "$loki_url/ready" >/dev/null || {
    echo 'NG: Loki ready endpointが応答しません' >&2
    return 1
  }
  grafana_health="$(curl -fsS "$grafana_url/api/health")" || {
    echo 'NG: Grafana health endpointが応答しません' >&2
    return 1
  }
  if ! jq -e '.database == "ok"' <<<"$grafana_health" >/dev/null; then
    echo 'NG: Grafana database healthがokではありません' >&2
    return 1
  fi
  echo '  OK: 4 endpoint'
}

print_metric_summary() {
  local result_file
  local prometheus_url
  local prefix
  local count

  echo '[3/5] Prometheus telemetry family'
  prometheus_url="$(prometheus_endpoint)"
  result_file="$smoke_tmp_dir/metric-summary.json"
  query_metric_names "$prometheus_url" "$result_file"

  for prefix in claude_code codex agent_telemetry; do
    count="$(jq -r --arg prefix "$prefix" '[.data[] | select(startswith($prefix))] | length' "$result_file")"
    if (( count == 0 )); then
      printf '  %s: 未受信\n' "$prefix"
    else
      printf '  %s: 受信済み（%s family）\n' "$prefix" "$count"
    fi
  done
}

query_loki() {
  local loki_url=$1
  local query=$2
  local result_file=$3
  local eval_at="${4-}"
  local -a timing=()
  if [[ -n "$eval_at" ]]; then
    timing=(--max-time 12 --data-urlencode "time=${eval_at}000000000")
  fi

  if ! curl -fsS -G "$loki_url/loki/api/v1/query" \
    --data-urlencode "query=$query" ${timing[@]+"${timing[@]}"} >"$result_file"; then
    echo 'NG: Loki query APIへ接続できません' >&2
    return 1
  fi
  if ! jq -e '.status == "success" and (.data.result | type == "array")' "$result_file" >/dev/null; then
    echo 'NG: Loki query APIがsuccessを返しません' >&2
    return 1
  fi
}

print_log_summary() {
  local loki_url
  local result_file
  local agent
  local count
  local query

  echo '[4/5] schema_version=1 log'
  loki_url="$(loki_endpoint)"
  result_file="$smoke_tmp_dir/log-summary.json"
  query='sum by (agent) (count_over_time({schema_version="1"}[30d]))'
  query_loki "$loki_url" "$query" "$result_file"

  for agent in claude_code codex; do
    count="$(jq -r --arg agent "$agent" '[.data.result[] | select(.metric.agent == $agent) | .value[1] | tonumber] | add // 0' "$result_file")"
    if (( count == 0 )); then
      printf '  %s: 未受信\n' "$agent"
    else
      printf '  %s: 受信済み（%s event）\n' "$agent" "$count"
    fi
  done
}

assert_schema_privacy() {
  local loki_url
  local key_result_file
  local value_result_file
  local key_query
  local value_query
  local key_violation_count
  local value_violation_count
  local violation_count

  echo '[5/5] schema_version=1 privacy監査'
  loki_url="$(loki_endpoint)"
  key_result_file="$smoke_tmp_dir/privacy-keys.json"
  value_result_file="$smoke_tmp_dir/privacy-values.json"
  key_query='sum(count_over_time({schema_version="1"} |~ `(?i)"(?:[a-z0-9]+[._-])*(?:raw|prompt|user[._-]prompt|tool[._-](?:input|output|detail|args|arguments|parameters|command|patch)|input|output|args|arguments|parameters|command|patch(?:[._-]content)?|(?:request|response)(?:[._-](?:body|detail|data|payload))?|error(?:[._-](?:detail|message))?|(?:user|account|org|organization|tenant)(?:[._-](?:id|name|email|uuid))?|username|secret|token|credential|password|bearer|authorization|(?:access|api|private)[._-]key|(?:access|refresh|auth)[._-]token|client[._-]secret|absolute[._-]path|cwd|home)"[[:space:]]*:` [30d]))'
  value_query='sum(count_over_time({schema_version="1"} |~ `(?i):[[:space:]]*"(?:/|[a-z]:[\\/]|\\\\|file:|sk-[a-z0-9_-]{8,}|[^\"]*[^a-z0-9]sk-[a-z0-9_-]{8,}|[^\"]*(?:akia[a-z0-9]{16}|gh[pousr]_[a-z0-9]{20,}|(?:api[_-]?key|password|secret)[=:][^\"]+|bearer[[:space:]]+[a-z0-9._=-]{8,}|[^\"[:space:]@]+@[^\"[:space:]@]+[.][a-z]{2,}))` [30d]))'
  query_loki "$loki_url" "$key_query" "$key_result_file"
  query_loki "$loki_url" "$value_query" "$value_result_file"
  key_violation_count="$(jq -r '[.data.result[].value[1] | tonumber] | add // 0' "$key_result_file")"
  value_violation_count="$(jq -r '[.data.result[].value[1] | tonumber] | add // 0' "$value_result_file")"
  violation_count="$(( key_violation_count + value_violation_count ))"
  if (( violation_count > 0 )); then
    printf 'NG: schema v1 privacy違反: %s件\n' "$violation_count" >&2
    return 1
  fi
  echo '  OK: 禁止key/valueなし'
}

assert_omp_privacy() {
  local loki_url keys scalar valid value_query key_query
  local end offset slot kind query key_count value_count job
  local -a pids
  loki_url="$(loki_endpoint)"
  end="$(date +%s)"
  local observed="$smoke_tmp_dir/privacy-omp-observed.json"
  query_loki "$loki_url" 'sum(count_over_time({agent="omp",schema_version="2"} [30d]))' "$observed" "$end"
  if jq -e 'all(.data.result[]; (.value[1] | tonumber) == 0)' "$observed" >/dev/null; then
    echo '  omp schema v2 privacy違反: 形式=0件、値=0件（未受信）'
    return 0
  fi
  keys='agent|client|event_kind|schema_version|source_key|record_key|record_digest|session_key|seq|agent_role|attribution|provider|model|usage_state|input_tokens|cache_read_tokens|cache_write_tokens|output_tokens|total_tokens|logical_input_tokens|uncached_input_tokens|tool_category|operation|detection_source|success|outcome_state|observed_at'
  scalar='(?:true|false|[0-9]+|"[A-Za-z0-9][A-Za-z0-9._:+-]{0,120}(?:\[[A-Za-z0-9]{1,6}\])?")'
  valid='^[[:space:]]*\{[[:space:]]*"('"$keys"')"[[:space:]]*:[[:space:]]*'"$scalar"'([[:space:]]*,[[:space:]]*"('"$keys"')"[[:space:]]*:[[:space:]]*'"$scalar"')*[[:space:]]*\}[[:space:]]*$'
  key_query='sum(count_over_time({agent="omp",schema_version="2"} !~ `'"$valid"'` [3d]))'
  value_query='sum(count_over_time({agent="omp",schema_version="2"} |~ `(?i):[[:space:]]*"[^"]*(?:sk-[a-z0-9_-]{8,}|akia[a-z0-9]{16}|gh[pousr]_[a-z0-9]{20,}|(?:api[_-]?key|access[_-]?key|password|secret)[=:][^"]+|[^"[:space:]@]+@[^"[:space:]@]+[.][a-z]{2,})` [3d]))'
  # The ten adjacent windows cover the same 30 days without one long query.
  # Query independent windows with bounded concurrency and sum only counts.
  for ((offset = 0; offset < 10; offset += 2)); do
    pids=()
    for slot in "$offset" "$((offset+1))"; do
      for kind in key value; do
        if [[ "$kind" == key ]]; then query="$key_query"; else query="$value_query"; fi
        query_loki "$loki_url" "$query" "$smoke_tmp_dir/privacy-omp-$kind-$slot.json" \
          "$((end - slot * 3 * 86400))" &
        pids+=("$!")
      done
    done
    local failed=0
    for job in "${pids[@]}"; do
      wait "$job" || failed=1
    done
    (( failed == 0 )) || return 1
  done
  key_count="$(jq -sr '[.[].data.result[].value[1] | tonumber] | add // 0' "$smoke_tmp_dir"/privacy-omp-key-*.json)"
  value_count="$(jq -sr '[.[].data.result[].value[1] | tonumber] | add // 0' "$smoke_tmp_dir"/privacy-omp-value-*.json)"
  printf '  omp schema v2 privacy違反: 形式=%s件、値=%s件\n' "$key_count" "$value_count"
  (( key_count + value_count == 0 ))
}

run_smoke() {
  assert_compose_services
  assert_http_health
  print_metric_summary
  print_log_summary
  assert_schema_privacy
  assert_omp_privacy
  echo 'smoke summary: health/API/privacy=OK、未受信は上記参照'
}

run_with_timeout() {
  if command -v timeout >/dev/null 2>&1; then
    timeout 60 "$@"
  elif command -v gtimeout >/dev/null 2>&1; then
    gtimeout 60 "$@"
  else
    "$@"
  fi
}

run_live() {
  local client_failures=0
  local smoke_status=0

  echo '警告: smoke-liveはClaude/Codexのsubscription tokenを使用します。'
  if command -v claude >/dev/null 2>&1; then
    echo 'Claude Code: live sessionを1回実行'
    if ! run_with_timeout claude -p "reply with the single word: pong" >/dev/null; then
      echo 'NG: Claude Code live sessionが失敗しました' >&2
      client_failures=1
    fi
  else
    echo 'Claude Code: SKIP（claude commandなし）'
  fi

  if command -v codex >/dev/null 2>&1; then
    echo 'Codex: live sessionを1回実行'
    if ! run_with_timeout codex exec --sandbox read-only --skip-git-repo-check "Reply with the single word: pong" >/dev/null; then
      echo 'NG: Codex live sessionが失敗しました' >&2
      client_failures=1
    fi
  else
    echo 'Codex: SKIP（codex commandなし）'
  fi

  echo 'exportを15秒待ってread-only smokeを実行します'
  sleep 15
  make --no-print-directory smoke || smoke_status=$?
  if (( client_failures != 0 || smoke_status != 0 )); then
    return 1
  fi
}

case "$mode" in
  smoke) run_smoke ;;
  names) print_metric_names ;;
  live) run_live ;;
  *)
    printf 'usage: %s [smoke|names|live]\n' "$0" >&2
    exit 2
    ;;
esac
