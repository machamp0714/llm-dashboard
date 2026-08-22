#!/usr/bin/env bash
set -euo pipefail

test_compose=(docker compose -p cc-telemetry-test -f tests/compose.yml)
tmp_dir=""
query_start=""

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

add_fixture_event_ids() {
  local source_file=$1
  local rendered_file=$2

  jq '
    (.resourceLogs[].resource.attributes[]
      | select(.key == "service.name").value.stringValue) =
        "codex_RAW_SERVICE_SHOULD_NOT_SURVIVE"
    | (.resourceLogs[].resource.attributes[]
      | select(.key == "service.version").value.stringValue) =
        "RESOURCE_ATTRIBUTE_SHOULD_NOT_SURVIVE"
    | .resourceLogs[].scopeLogs[].scope.name = "SCOPE_NAME_SHOULD_NOT_SURVIVE"
    | .resourceLogs[].scopeLogs[].scope.version = "SCOPE_VERSION_SHOULD_NOT_SURVIVE"
    | .resourceLogs[].scopeLogs[].scope.attributes = [{
        "key": "scope.secret",
        "value": {"stringValue": "SCOPE_ATTRIBUTE_SHOULD_NOT_SURVIVE"}
      }]
    | .resourceLogs[].scopeLogs[].logRecords[0].severityText =
        "SEVERITY_TEXT_SHOULD_NOT_SURVIVE"
    | .resourceLogs[].scopeLogs[].logRecords |= (
      to_entries
      | map(
          .value.attributes += [
            {
              "key": "event.id",
              "value": {"stringValue": ("codex-fixture-event-" + (.key | tostring))}
            },
            {
              "key": "tool_category",
              "value": {"stringValue": "RAW_LOG_TOOL_CATEGORY_SHOULD_NOT_SURVIVE"}
            },
            {
              "key": "success",
              "value": {"stringValue": "RAW_LOG_SUCCESS_SHOULD_NOT_SURVIVE"}
            }
          ]
          | .value
        )
    )
  ' "$source_file" >"$rendered_file"
}

add_privacy_boundary_cases() {
  local source_file=$1
  local rendered_file=$2

  jq '
    ([range(0; 128) | "a"] | join("")) as $source_event_prefix
    |
    ([range(0; 300) | "a"] | join("")) as $long_session
    | .resourceLogs[].scopeLogs[].logRecords |= [.[-1]]
    | (.resourceLogs[].scopeLogs[].logRecords[0].attributes[]
      | select(.key == "event.name").value.stringValue) =
        ($source_event_prefix + "/PROMPT_SHOULD_NOT_SURVIVE")
    | .resourceLogs[].scopeLogs[].logRecords[0].attributes += [
        {
          "key": "session.id",
          "value": {"stringValue": ($long_session + "SESSION_TAIL_SHOULD_NOT_SURVIVE")}
        },
        {
          "key": "turn.id",
          "value": {"stringValue": "source-event-boundary-fixture"}
        }
      ]
  ' "$source_file" >"$rendered_file"
}

make_unsupported_fixture() {
  local source_file=$1
  local rendered_file=$2

  jq '
    (.resourceLogs[].resource.attributes[]
      | select(.key == "service.name").value.stringValue) = "unsupported-fixture"
    | .resourceLogs[].scopeLogs[].logRecords |= .[:1]
    | .resourceLogs[].scopeLogs[].logRecords[0].body.stringValue =
        "UNSUPPORTED_EVENT_SHOULD_NOT_SURVIVE"
    | .resourceLogs[].scopeLogs[].logRecords[0].attributes = [{
        "key": "event.name",
        "value": {"stringValue": "unsafe.fixture"}
      }]
  ' "$source_file" >"$rendered_file"
}

make_service_name_client_fixture() {
  local source_file=$1
  local rendered_file=$2

  jq '
    (.resourceLogs[].resource.attributes[]
      | select(.key == "service.name").value.stringValue) = "codex_cli_rs"
    | .resourceLogs[].scopeLogs[].logRecords |= .[:1]
    | .resourceLogs[].scopeLogs[].logRecords[0].body.stringValue = "safe"
    | .resourceLogs[].scopeLogs[].logRecords[0].attributes = [
        {
          "key": "event.name",
          "value": {"stringValue": "codex.service_name_client"}
        },
        {
          "key": "event.id",
          "value": {"stringValue": "codex-service-name-client-fixture"}
        }
      ]
  ' "$source_file" >"$rendered_file"
}

make_resource_label_fixture() {
  local source_file=$1
  local rendered_file=$2

  jq '
    .resourceLogs[].resource.attributes += [
      {
        "key": "tool_category",
        "value": {"stringValue": "RAW_RESOURCE_TOOL_CATEGORY_SHOULD_NOT_SURVIVE"}
      },
      {
        "key": "success",
        "value": {"stringValue": "RAW_RESOURCE_SUCCESS_SHOULD_NOT_SURVIVE"}
      }
    ]
    | .resourceLogs[].scopeLogs[].logRecords |= .[:1]
    | .resourceLogs[].scopeLogs[].logRecords[0].body.stringValue = "safe"
    | .resourceLogs[].scopeLogs[].logRecords[0].attributes = [
        {
          "key": "event.name",
          "value": {"stringValue": "codex.resource_label_fixture"}
        },
        {
          "key": "event.id",
          "value": {"stringValue": "codex-resource-label-fixture"}
        }
      ]
  ' "$source_file" >"$rendered_file"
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
    if curl -fsS -G --data-urlencode 'query={schema_version="1"}' http://127.0.0.1:13100/loki/api/v1/query_range \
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

assert_normalized_logs() {
  local result_file="$tmp_dir/loki-result.json"
  local allowed_keys
  local allowed_label_keys
  allowed_keys='[
    "event_id", "source_event", "normalization_status", "session_id", "turn_id",
    "event_timestamp", "model", "workspace", "workspace_basis", "originator",
    "session_source", "duration_ms", "app_version", "approval_policy", "sandbox_policy",
    "usage_scope", "input_tokens", "cached_input_tokens", "cache_write_input_tokens",
    "output_tokens", "reasoning_output_tokens", "reported_total_tokens",
    "logical_input_tokens", "uncached_input_tokens", "derived_total_tokens",
    "operation", "tool_native", "file_path", "target_paths", "path_scope",
    "reference_confidence", "search_pattern", "command_category", "detection_source",
    "targets_truncated"
  ]'
  allowed_label_keys='[
    "agent", "client", "event_kind", "tool_category", "success", "schema_version"
  ]'

  curl -fsS -G \
    --data-urlencode 'query={schema_version="1"}' \
    --data-urlencode "start=$query_start" \
    --data-urlencode 'direction=forward' \
    --data-urlencode 'limit=1000' \
    http://127.0.0.1:13100/loki/api/v1/query_range >"$result_file"

  if ! jq -e '
    (.data.result | length > 0)
    and all(.data.result[]; .stream.schema_version == "1")
  ' \
    "$result_file" >/dev/null; then
    echo 'NG: schema_version=1 以外のstreamが存在するか、正規化済みstreamがありません' >&2
    return 1
  fi

  if ! jq -e --argjson allowed "$allowed_label_keys" '
    all(.data.result[];
      (((.stream | keys) - $allowed) | length == 0)
      and (.stream.agent == "claude_code" or .stream.agent == "codex")
      and (
        .stream.client == "cli"
        or .stream.client == "desktop"
        or .stream.client == "ide"
        or .stream.client == "unknown"
      )
      and (
        (.stream | has("event_kind") | not)
        or .stream.event_kind == "session_start"
        or .stream.event_kind == "token_usage"
        or .stream.event_kind == "tool_activity"
        or .stream.event_kind == "approval"
        or .stream.event_kind == "error"
      )
      and (
        (.stream | has("tool_category") | not)
        or .stream.tool_category == "file"
        or .stream.tool_category == "search"
        or .stream.tool_category == "shell"
        or .stream.tool_category == "edit"
        or .stream.tool_category == "test"
        or .stream.tool_category == "vcs"
        or .stream.tool_category == "web"
        or .stream.tool_category == "mcp"
        or .stream.tool_category == "skill"
        or .stream.tool_category == "subagent"
        or .stream.tool_category == "other"
      )
      and (
        (.stream | has("success") | not)
        or .stream.success == "true"
        or .stream.success == "false"
      )
      and .stream.schema_version == "1"
    )
  ' "$result_file" >/dev/null; then
    echo 'NG: Loki stream labelのkeyまたは値が設計6.1の閉集合外です' >&2
    jq -c '[.data.result[].stream] | unique' "$result_file" >&2
    return 1
  fi

  if ! jq -e '
    any(.data.result[].values[]?[1];
      (fromjson | select(.turn_id == "source-event-boundary-fixture")) as $line
      | $line.source_event == "unknown"
        and $line.normalization_status == "partial"
    )
  ' "$result_file" >/dev/null; then
    echo 'NG: 129文字目が禁止文字のsource_eventがunknown/partialになりません' >&2
    jq -c '[
      .data.result[].values[]?[1]
      | fromjson
      | select(.turn_id == "source-event-boundary-fixture")
      | {source_event, normalization_status, turn_id}
    ]' "$result_file" >&2
    return 1
  fi

  local forbidden
  for forbidden in \
    PROMPT_SHOULD_NOT_SURVIVE OUTPUT_SHOULD_NOT_SURVIVE \
    PATCH_SHOULD_NOT_SURVIVE sk-fixture-secret-should-not-survive \
    SESSION_TAIL_SHOULD_NOT_SURVIVE UNSUPPORTED_EVENT_SHOULD_NOT_SURVIVE \
    RAW_SERVICE_SHOULD_NOT_SURVIVE RESOURCE_ATTRIBUTE_SHOULD_NOT_SURVIVE \
    RAW_LOG_TOOL_CATEGORY_SHOULD_NOT_SURVIVE RAW_LOG_SUCCESS_SHOULD_NOT_SURVIVE \
    RAW_RESOURCE_TOOL_CATEGORY_SHOULD_NOT_SURVIVE RAW_RESOURCE_SUCCESS_SHOULD_NOT_SURVIVE \
    SCOPE_NAME_SHOULD_NOT_SURVIVE SCOPE_VERSION_SHOULD_NOT_SURVIVE \
    SCOPE_ATTRIBUTE_SHOULD_NOT_SURVIVE SEVERITY_TEXT_SHOULD_NOT_SURVIVE \
    codex.user_prompt unsafe.fixture not-a-number \
    fixture-user@example.invalid /Users/fixture-user/; do
    if grep -Fq "$forbidden" "$result_file"; then
      echo "NG: 禁止値がLokiへ到達しました: $forbidden" >&2
      return 1
    fi
  done

  if ! jq -e --argjson allowed "$allowed_keys" '
    [.data.result[].values[]?[1] | try fromjson catch null] as $lines
    | ($lines | length > 0)
      and all($lines[];
        . != null
        and type == "object"
        and ((keys - $allowed) | length == 0)
        and (.event_id | type == "string" and test("^[0-9a-f]{64}$"))
        and (.normalization_status == "complete" or .normalization_status == "partial")
        and (.source_event | type == "string" and test("^[A-Za-z0-9._:-]+$") and length <= 128)
        and ((.session_id // "") | length <= 256)
        and ((.turn_id // "") | length <= 256)
      )
  ' "$result_file" >/dev/null; then
    echo 'NG: Loki本文が共通schemaのJSON objectではないか、許可外キーを含みます' >&2
    return 1
  fi

  if ! jq -e '
    [
      .data.result[].values[]?[1]
      | fromjson
      | select(.source_event == "codex.conversation_starts")
      | .event_id
    ] as $event_ids
    | ($event_ids | length == 2)
      and ($event_ids | unique | length == 1)
  ' "$result_file" >/dev/null; then
    echo 'NG: 同一fixture eventのevent_idが一致しません' >&2
    return 1
  fi

  if ! jq -e '
    any(.data.result[];
      .stream.client == "cli"
      and any(.values[]; (.[1] | fromjson | .source_event) == "codex.service_name_client")
    )
  ' "$result_file" >/dev/null; then
    echo 'NG: service.name=codex_cli_rs がclient=cliへ分類されません' >&2
    return 1
  fi

  if ! jq -e '
    def no_token_values:
      (has("input_tokens") | not)
      and (has("cached_input_tokens") | not)
      and (has("cache_write_input_tokens") | not)
      and (has("output_tokens") | not)
      and (has("reasoning_output_tokens") | not)
      and (has("reported_total_tokens") | not)
      and (has("logical_input_tokens") | not)
      and (has("uncached_input_tokens") | not)
      and (has("derived_total_tokens") | not);

    [.data.result[].values[]?[1] | fromjson] as $lines
    | [
        $lines[]
        | select(
            .session_id == "claude-token-negative"
            or .session_id == "claude-token-nonnumeric"
            or .session_id == "claude-token-missing-output"
            or .session_id == "codex-token-cached-overflow"
          )
      ] as $invalid
    | any($lines[];
        .session_id == "claude-token-primary"
        and .normalization_status == "complete"
        and .usage_scope == "model_response"
        and .input_tokens == 100
        and .cached_input_tokens == 60
        and .cache_write_input_tokens == 20
        and .output_tokens == 30
        and .reported_total_tokens == 210
        and .logical_input_tokens == 180
        and .uncached_input_tokens == 120
        and .derived_total_tokens == 210
        and (has("reasoning_output_tokens") | not)
      )
      and any($lines[];
        .session_id == "claude-token-fallback"
        and .normalization_status == "complete"
        and .usage_scope == "model_response"
        and .input_tokens == 11
        and .cached_input_tokens == 7
        and .cache_write_input_tokens == 3
        and .output_tokens == 5
        and .logical_input_tokens == 21
        and .uncached_input_tokens == 14
        and .derived_total_tokens == 26
      )
      and any($lines[];
        .session_id == "codex-token-primary"
        and .normalization_status == "complete"
        and .usage_scope == "model_response"
        and .input_tokens == 1000
        and .cached_input_tokens == 700
        and .cache_write_input_tokens == 100
        and .output_tokens == 200
        and .reasoning_output_tokens == 50
        and .reported_total_tokens == 1200
        and .logical_input_tokens == 1000
        and .uncached_input_tokens == 300
        and .derived_total_tokens == 1200
      )
      and any($lines[];
        .session_id == "codex-token-fallback"
        and .normalization_status == "complete"
        and .usage_scope == "model_response"
        and .input_tokens == 19
        and .cached_input_tokens == 7
        and .cache_write_input_tokens == 2
        and .output_tokens == 4
        and .reasoning_output_tokens == 1
        and .reported_total_tokens == 23
        and .logical_input_tokens == 19
        and .uncached_input_tokens == 12
        and .derived_total_tokens == 23
      )
      and any($lines[];
        .session_id == "codex-token-total-mismatch"
        and .normalization_status == "partial"
        and .usage_scope == "model_response"
        and .input_tokens == 20
        and .cached_input_tokens == 5
        and .cache_write_input_tokens == 4
        and .output_tokens == 10
        and .reasoning_output_tokens == 3
        and .reported_total_tokens == 99
        and .logical_input_tokens == 20
        and .uncached_input_tokens == 15
        and .derived_total_tokens == 30
      )
      and any($lines[];
        .session_id == "codex-token-no-cache-write"
        and .normalization_status == "complete"
        and .usage_scope == "model_response"
        and .input_tokens == 30
        and .cached_input_tokens == 10
        and .output_tokens == 6
        and .reported_total_tokens == 36
        and .logical_input_tokens == 30
        and .uncached_input_tokens == 20
        and .derived_total_tokens == 36
        and (has("cache_write_input_tokens") | not)
      )
      and ([$invalid[].session_id] | unique | sort) == [
        "claude-token-missing-output",
        "claude-token-negative",
        "claude-token-nonnumeric",
        "codex-token-cached-overflow"
      ]
      and all($invalid[];
        .normalization_status == "partial"
        and .usage_scope == "model_response"
        and no_token_values
      )
      and any($lines[];
        .session_id == "codex-turn-token-usage"
        and .normalization_status == "complete"
        and .usage_scope == "turn"
        and no_token_values
      )
  ' "$result_file" >/dev/null; then
    echo 'NG: token/cacheのliteral正規化値、partial判定、またはscope分離が一致しません' >&2
    jq -c '[
      .data.result[].values[]?[1]
      | fromjson
      | select((.session_id // "") | test("^(claude-token|codex-token|codex-turn-token)"))
    ]' "$result_file" >&2
    return 1
  fi

  if ! jq -e '
    all(.data.result[];
      . as $result
      | all(
          $result.values[]?[1]
          | fromjson
          | select(.usage_scope == "model_response" or .usage_scope == "turn");
          $result.stream.event_kind == "token_usage"
        )
    )
  ' "$result_file" >/dev/null; then
    echo 'NG: token eventのevent_kindがtoken_usageへ固定されていません' >&2
    jq -c '[.data.result[].stream] | unique' "$result_file" >&2
    return 1
  fi
}

assert_normalized_log_count() {
  local metrics_file="$tmp_dir/prometheus-metrics.txt"
  local deadline=$((SECONDS + 15))

  while (( SECONDS < deadline )); do
    if curl -fsS http://127.0.0.1:18889/metrics >"$metrics_file" \
      && grep -q '^agent_telemetry_events_total{' "$metrics_file"; then
      break
    fi
    sleep 1
  done

  if ! grep -Eq '^agent_telemetry_events_total\{agent="claude_code",client="cli",event_kind="token_usage"\} [0-9]+(\.[0-9]+)?$' "$metrics_file" \
    || ! grep -Eq '^agent_telemetry_events_total\{agent="codex",client="unknown",event_kind="token_usage"\} [0-9]+(\.[0-9]+)?$' "$metrics_file"; then
    echo 'NG: agent_telemetry_events_totalの実名またはtoken_usage dimensionが一致しません' >&2
    grep -E '^agent_telemetry_events(_total)?' "$metrics_file" >&2 || true
    return 1
  fi

  if grep '^agent_telemetry_events_total{' "$metrics_file" \
    | grep -Ev '^agent_telemetry_events_total\{agent="(claude_code|codex)",client="(cli|desktop|ide|unknown)",event_kind="(session_start|token_usage|tool_activity|approval|error)"\} [0-9]+(\.[0-9]+)?$' \
    >/dev/null; then
    echo 'NG: count connectorに許可外または高cardinality dimensionがあります' >&2
    grep '^agent_telemetry_events_total{' "$metrics_file" >&2
    return 1
  fi

  local forbidden
  for forbidden in \
    session_id workspace model source_event schema_version version normalization_status \
    claude-token-primary codex-token-primary api_request response.completed; do
    if grep '^agent_telemetry_events_total{' "$metrics_file" | grep -Fq "$forbidden"; then
      echo "NG: count metricへraw logまたは高cardinality値が到達しました: $forbidden" >&2
      return 1
    fi
  done
}

"${test_compose[@]}" up -d
wait_for_otlp_endpoint
query_start="$(date +%s)000000000"

render_fixture tests/fixtures/claude-logs.json "$tmp_dir/claude-logs-base.json"
add_privacy_boundary_cases "$tmp_dir/claude-logs-base.json" "$tmp_dir/claude-privacy-boundary.json"
make_unsupported_fixture "$tmp_dir/claude-logs-base.json" "$tmp_dir/unsupported-logs.json"
render_fixture tests/fixtures/codex-logs.json "$tmp_dir/codex-logs-base.json"
make_service_name_client_fixture "$tmp_dir/codex-logs-base.json" "$tmp_dir/codex-service-name-client.json"
make_resource_label_fixture "$tmp_dir/codex-logs-base.json" "$tmp_dir/codex-resource-labels.json"
add_fixture_event_ids "$tmp_dir/codex-logs-base.json" "$tmp_dir/codex-logs.json"
jq --arg duplicate_time "$(( $(date +%s) + 1 ))000000000" '
  (.resourceLogs[].scopeLogs[].logRecords[].timeUnixNano) = $duplicate_time
' "$tmp_dir/codex-logs.json" >"$tmp_dir/codex-logs-duplicate.json"
render_fixture tests/fixtures/claude-metrics.json "$tmp_dir/claude-metrics.json"
render_fixture tests/fixtures/codex-metrics.json "$tmp_dir/codex-metrics.json"

curl -fsS -H 'Content-Type: application/json' \
  --data-binary @"$tmp_dir/claude-logs-base.json" \
  http://127.0.0.1:14318/v1/logs
curl -fsS -H 'Content-Type: application/json' \
  --data-binary @"$tmp_dir/claude-privacy-boundary.json" \
  http://127.0.0.1:14318/v1/logs
curl -fsS -H 'Content-Type: application/json' \
  --data-binary @"$tmp_dir/codex-logs.json" \
  http://127.0.0.1:14318/v1/logs
curl -fsS -H 'Content-Type: application/json' \
  --data-binary @"$tmp_dir/codex-logs-duplicate.json" \
  http://127.0.0.1:14318/v1/logs
curl -fsS -H 'Content-Type: application/json' \
  --data-binary @"$tmp_dir/unsupported-logs.json" \
  http://127.0.0.1:14318/v1/logs
curl -fsS -H 'Content-Type: application/json' \
  --data-binary @"$tmp_dir/codex-service-name-client.json" \
  http://127.0.0.1:14318/v1/logs
curl -fsS -H 'Content-Type: application/json' \
  --data-binary @"$tmp_dir/codex-resource-labels.json" \
  http://127.0.0.1:14318/v1/logs
curl -fsS -H 'Content-Type: application/json' \
  --data-binary @"$tmp_dir/claude-metrics.json" \
  http://127.0.0.1:14318/v1/metrics
curl -fsS -H 'Content-Type: application/json' \
  --data-binary @"$tmp_dir/codex-metrics.json" \
  http://127.0.0.1:14318/v1/metrics

wait_for_ingestion
assert_normalized_logs
assert_normalized_log_count
